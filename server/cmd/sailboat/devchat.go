package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"remotecl/server/internal/vt10x"

	"remotecl/server/internal/client"
	"remotecl/server/internal/config"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// devIdentity is the dev client's own pairing, kept next to the config.
type devIdentity struct {
	Private   []byte `json:"private"`
	Public    []byte `json:"public"`
	ServerKey []byte `json:"serverKey"`
}

// devChat is a small terminal client, mainly for exercising the server end
// to end: it pairs itself through the control socket on first use.
func devChat(args []string) error {
	fs := flag.NewFlagSet("dev chat", flag.ExitOnError)
	url := fs.String("url", "", "server URL (default: the running server's public URL)")
	project := fs.String("project", "", "start a session in this directory (registered as a project)")
	sessionID := fs.String("session", "", "attach to an existing session (resumed if stopped)")
	mode := fs.String("mode", "", "permission mode for a new session")
	worktree := fs.String("worktree", "", "with -project: run the new session in a worktree with this name")
	prompt := fs.String("p", "", "send this prompt, wait for the turn to finish, then exit")
	yes := fs.Bool("yes", false, "allow every permission request (and pick the first answer to questions)")
	kill := fs.Bool("kill", false, "with -p: stop the session afterwards")
	fs.Parse(args)

	cfg, err := config.Load()
	if err != nil {
		return err
	}
	ctx := context.Background()
	var info statusInfo
	if err := ipc.Call(cfg.SocketPath(), 5*time.Second, ipc.Request{Op: ipc.OpInfo}, &info); err != nil && *url == "" {
		return errors.New("sailboat is not running; start it or pass -url")
	}
	if *url == "" {
		*url = info.PublicURL
		if *url == "" {
			*url = "http://" + info.Listen
		}
	}

	c, err := devConnect(ctx, cfg, *url)
	if err != nil {
		return err
	}
	defer c.Close()
	fmt.Printf("connected to %s as device %s\n", *url, c.Welcome.DeviceID)

	var sess proto.SessionInfo
	switch {
	case *sessionID != "":
		if err := c.Call(ctx, "session.get", proto.IDParams{ID: *sessionID}, &sess); err != nil {
			return err
		}
		if sess.State == proto.StateExited {
			if err := c.Call(ctx, "session.resume", proto.IDParams{ID: *sessionID}, &sess); err != nil {
				return err
			}
		}
	default:
		params := proto.SessionCreateParams{PermissionMode: *mode}
		if *worktree != "" {
			on := true
			params.Worktree, params.WorktreeName = &on, *worktree
		}
		if *project != "" {
			var p proto.Project
			if err := c.Call(ctx, "project.add", proto.ProjectAddParams{Path: *project}, &p); err != nil {
				return err
			}
			params.ProjectID = p.ID
		}
		if err := c.Call(ctx, "session.create", params, &sess); err != nil {
			return err
		}
	}
	fmt.Printf("session %s (%s) in %s\n", sess.ID, sess.Title, sess.Cwd)

	var sub proto.SessionSubscribeResult
	if err := c.Call(ctx, "session.subscribe", proto.SessionSubscribeParams{ID: sess.ID}, &sub); err != nil {
		return err
	}
	lastSeq := int64(0)
	for _, e := range sub.Events {
		printEvent(e)
		lastSeq = e.Seq
	}

	lines := make(chan string)
	go func() {
		sc := bufio.NewScanner(os.Stdin)
		for sc.Scan() {
			lines <- sc.Text()
		}
		close(lines)
	}()

	sentPrompt := false
	sawWork := false
	if *prompt != "" {
		if err := c.Call(ctx, "session.input", proto.SessionInputParams{ID: sess.ID, Text: *prompt}, nil); err != nil {
			return err
		}
		sentPrompt = true
	} else {
		fmt.Println("type a prompt and press enter; /esc interrupts, /quit leaves (the session keeps running)")
	}

	var pendingReq *proto.PermissionRequest
	for {
		select {
		case p, ok := <-c.Pushes:
			if !ok {
				return errors.New("connection closed")
			}
			switch p.Event {
			case proto.PushSessionEvent:
				var se proto.SessionEvent
				_ = json.Unmarshal(p.Data, &se)
				if se.SessionID != sess.ID {
					continue
				}
				for _, e := range se.Events {
					if e.Seq > lastSeq {
						printEvent(e)
						lastSeq = e.Seq
					}
				}
			case proto.PushSessionState:
				var s proto.SessionInfo
				_ = json.Unmarshal(p.Data, &s)
				if s.ID != sess.ID {
					continue
				}
				if s.State != sess.State {
					fmt.Printf("  [%s]\n", s.State)
				}
				sess = s
				if s.State == proto.StateWorking || s.State == proto.StateWaiting {
					sawWork = true
				}
				if s.State == proto.StateExited {
					fmt.Println("claude exited", s.ExitError)
					return nil
				}
				if sentPrompt && sawWork && s.State == proto.StateIdle {
					// Give the transcript tail a moment to deliver the reply.
					time.Sleep(time.Second)
					drain(c, sess.ID, &lastSeq)
					if *kill {
						_ = c.Call(ctx, "session.kill", proto.IDParams{ID: sess.ID}, nil)
					}
					return nil
				}
			case proto.PushPermission:
				var r proto.PermissionRequest
				_ = json.Unmarshal(p.Data, &r)
				if r.SessionID != sess.ID {
					continue
				}
				if *yes {
					resp := proto.PermissionRespondParams{SessionID: r.SessionID, RequestID: r.RequestID, Behavior: "allow"}
					if r.Kind == "question" {
						resp.Answers = firstAnswers(r.Input)
					}
					fmt.Printf("  ? %s %s — allowed (-yes)\n", r.ToolName, summarize(r.Input))
					if err := c.Call(ctx, "permission.respond", resp, nil); err != nil {
						fmt.Println("  !", err)
					}
					continue
				}
				pendingReq = &r
				if r.Kind == "question" {
					fmt.Printf("  ? question: %s\n    answer with the option text, or n to decline\n", summarize(r.Input))
				} else {
					fmt.Printf("  ? allow %s %s ? [y/n/t=terminal]\n", r.ToolName, summarize(r.Input))
				}
			case proto.PushPermissionResolved:
				var r map[string]string
				_ = json.Unmarshal(p.Data, &r)
				if pendingReq != nil && r["requestId"] == pendingReq.RequestID {
					pendingReq = nil
				}
			}
		case line, ok := <-lines:
			if !ok {
				if *prompt == "" {
					return nil
				}
				lines = nil // keep waiting for the turn to finish
				continue
			}
			line = strings.TrimSpace(line)
			switch {
			case line == "":
			case line == "/quit":
				return nil
			case line == "/esc":
				_ = c.Call(ctx, "session.interrupt", proto.IDParams{ID: sess.ID}, nil)
			case pendingReq != nil:
				r := *pendingReq
				resp := proto.PermissionRespondParams{SessionID: r.SessionID, RequestID: r.RequestID}
				switch {
				case r.Kind == "question" && line != "n":
					resp.Behavior = "allow"
					resp.Answers = map[string]string{}
					var in struct {
						Questions []struct{ Question string } `json:"questions"`
					}
					_ = json.Unmarshal(r.Input, &in)
					for _, q := range in.Questions {
						resp.Answers[q.Question] = line
					}
				case line == "y":
					resp.Behavior = "allow"
				case line == "t":
					resp.Behavior = "terminal"
				default:
					resp.Behavior = "deny"
				}
				if err := c.Call(ctx, "permission.respond", resp, nil); err != nil {
					fmt.Println("  !", err)
				}
				pendingReq = nil
			default:
				if err := c.Call(ctx, "session.input", proto.SessionInputParams{ID: sess.ID, Text: line}, nil); err != nil {
					fmt.Println("  !", err)
				}
			}
		}
	}
}

func drain(c *client.Client, id string, lastSeq *int64) {
	for {
		select {
		case p, ok := <-c.Pushes:
			if !ok {
				return
			}
			if p.Event != proto.PushSessionEvent {
				continue
			}
			var se proto.SessionEvent
			_ = json.Unmarshal(p.Data, &se)
			for _, e := range se.Events {
				if se.SessionID == id && e.Seq > *lastSeq {
					printEvent(e)
					*lastSeq = e.Seq
				}
			}
		default:
			return
		}
	}
}

func devConnect(ctx context.Context, cfg *config.Config, url string) (*client.Client, error) {
	path := filepath.Join(config.ConfigDir(), "devclient.json")
	var id devIdentity
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, &id)
	}
	hello := secure.Hello{Name: "sailboat dev chat", App: "sailboat-dev/" + version}
	if len(id.Private) != 32 {
		kp, err := secure.Suite.GenerateKeypair(rand.Reader)
		if err != nil {
			return nil, err
		}
		id = devIdentity{Private: kp.Private, Public: kp.Public}
	}
	if len(id.ServerKey) != 32 {
		var p pairing
		if err := ipc.Call(cfg.SocketPath(), 5*time.Second, ipc.Request{Op: ipc.OpPair}, &p); err != nil {
			return nil, fmt.Errorf("pairing: %w", err)
		}
		u, err := secure.ParsePairURI(p.URI)
		if err != nil {
			return nil, err
		}
		id.ServerKey = u.PublicKey
		hello.Pair = u.Code
	}
	kp := secure.Keypair{Private: id.Private, Public: id.Public}
	dctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	c, err := client.Dial(dctx, url, kp, id.ServerKey, hello)
	if err != nil {
		return nil, err
	}
	b, _ := json.MarshalIndent(id, "", "  ")
	if err := config.WriteFileAtomic(path, b, 0o600); err != nil {
		return nil, err
	}
	return c, nil
}

func firstAnswers(input json.RawMessage) map[string]string {
	var in struct {
		Questions []struct {
			Question string `json:"question"`
			Options  []struct {
				Label string `json:"label"`
			} `json:"options"`
		} `json:"questions"`
	}
	_ = json.Unmarshal(input, &in)
	out := map[string]string{}
	for _, q := range in.Questions {
		if len(q.Options) > 0 {
			out[q.Question] = q.Options[0].Label
		}
	}
	return out
}

func summarize(input json.RawMessage) string {
	var in map[string]any
	_ = json.Unmarshal(input, &in)
	for _, k := range []string{"command", "file_path", "path", "pattern", "url"} {
		if s, ok := in[k].(string); ok {
			return oneLine(s, 100)
		}
	}
	if qs, ok := in["questions"].([]any); ok && len(qs) > 0 {
		if q, ok := qs[0].(map[string]any); ok {
			s, _ := q["question"].(string)
			var opts []string
			if list, ok := q["options"].([]any); ok {
				for _, o := range list {
					if m, ok := o.(map[string]any); ok {
						l, _ := m["label"].(string)
						opts = append(opts, l)
					}
				}
			}
			return s + " [" + strings.Join(opts, " / ") + "]"
		}
	}
	return oneLine(string(input), 100)
}

func oneLine(s string, n int) string {
	s = strings.Join(strings.Fields(s), " ")
	if r := []rune(s); len(r) > n {
		return string(r[:n]) + "…"
	}
	return s
}

func printEvent(e proto.Event) {
	prefix := ""
	if e.Sidechain {
		prefix = "    │ "
	}
	switch e.Kind {
	case proto.KindUser:
		fmt.Printf("%s> %s\n", prefix, e.Text)
	case proto.KindAssistantText:
		fmt.Printf("%s● %s\n", prefix, e.Text)
	case proto.KindThinking:
		fmt.Printf("%s✻ (thinking) %s\n", prefix, oneLine(e.Text, 120))
	case proto.KindToolUse:
		fmt.Printf("%s⚙ %s %s\n", prefix, e.ToolName, summarize(e.Input))
	case proto.KindToolResult:
		lines := strings.Count(e.Text, "\n") + 1
		mark := "⎿"
		if e.IsError {
			mark = "⎿ ✗"
		}
		fmt.Printf("%s  %s %s (%d lines)\n", prefix, mark, oneLine(e.Text, 100), lines)
	case proto.KindTitle:
		fmt.Printf("  [title: %s]\n", e.Text)
	case proto.KindInterrupted:
		fmt.Printf("  [%s]\n", e.Text)
	case proto.KindCommand:
		fmt.Printf("> %s\n", e.Text)
	case proto.KindCommandOutput:
		fmt.Printf("  %s\n", e.Text)
	case proto.KindCompact:
		fmt.Println("  [context compacted]")
	}
}

// devScreen prints what a session's terminal shows now: Claude Code's own
// screen, for seeing why a session is stuck without the app.
func devScreen(args []string) error {
	fs := flag.NewFlagSet("dev screen", flag.ExitOnError)
	sessionID := fs.String("session", "", "the session (default: the newest running one)")
	cols := fs.Int("cols", 100, "terminal width")
	rows := fs.Int("rows", 40, "terminal height")
	wait := fs.Duration("wait", 2*time.Second, "how long to collect output")
	raw := fs.String("raw", "", "also save the bytes received to this file")
	fs.Parse(args)
	var rawOut []byte
	if *raw != "" {
		defer func() { _ = os.WriteFile(*raw, rawOut, 0o600) }()
	}
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	var info statusInfo
	if err := ipc.Call(cfg.SocketPath(), 5*time.Second, ipc.Request{Op: ipc.OpInfo}, &info); err != nil {
		return errors.New("sailboat is not running")
	}
	url := info.PublicURL
	if url == "" {
		url = "http://" + info.Listen
	}
	ctx := context.Background()
	c, err := devConnect(ctx, cfg, url)
	if err != nil {
		return err
	}
	defer c.Close()
	if *sessionID == "" {
		var list []proto.SessionInfo
		if err := c.Call(ctx, "session.list", nil, &list); err != nil {
			return err
		}
		var newest time.Time
		for _, s := range list {
			if s.State != proto.StateExited && s.State != proto.StateNew && s.LastActiveAt.After(newest) {
				*sessionID, newest = s.ID, s.LastActiveAt
			}
		}
		if *sessionID == "" {
			return errors.New("no running session")
		}
	}
	term := vt10x.New(vt10x.WithSize(*cols, *rows))
	got := 0
	if err := c.Call(ctx, "terminal.attach", proto.TerminalAttachParams{ID: *sessionID, Cols: *cols, Rows: *rows}, nil); err != nil {
		return err
	}
	for end := time.After(*wait); ; {
		select {
		case p, ok := <-c.Pushes:
			if !ok {
				return errors.New("disconnected")
			}
			if p.Event != proto.PushTerminalData {
				continue
			}
			var d proto.TerminalData
			if json.Unmarshal(p.Data, &d) == nil && d.SessionID == *sessionID {
				got += len(d.Data)
				if *raw != "" {
					rawOut = append(rawOut, d.Data...)
				}
				_, _ = term.Write(d.Data)
			}
			continue
		case <-end:
		}
		break
	}
	_ = c.Call(ctx, "terminal.detach", proto.IDParams{ID: *sessionID}, nil)
	fmt.Printf("session %s (%d bytes)\n", *sessionID, got)
	for _, l := range strings.Split(term.String(), "\n") {
		fmt.Println(strings.TrimRight(l, " "))
	}
	return nil
}

// devEvents prints what a client is told about a session: its info and
// its last events, to see what the app shows without the app.
func devEvents(args []string) error {
	fs := flag.NewFlagSet("dev events", flag.ExitOnError)
	sessionID := fs.String("session", "", "the session")
	n := fs.Int("n", 15, "how many of the last events")
	watch := fs.Duration("watch", 0, "then print the streaming reply as it changes, for this long")
	fs.Parse(args)
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	var info statusInfo
	if err := ipc.Call(cfg.SocketPath(), 5*time.Second, ipc.Request{Op: ipc.OpInfo}, &info); err != nil {
		return errors.New("sailboat is not running")
	}
	url := info.PublicURL
	if url == "" {
		url = "http://" + info.Listen
	}
	ctx := context.Background()
	c, err := devConnect(ctx, cfg, url)
	if err != nil {
		return err
	}
	defer c.Close()
	var sub proto.SessionSubscribeResult
	if err := c.Call(ctx, "session.subscribe", proto.SessionSubscribeParams{ID: *sessionID}, &sub); err != nil {
		return err
	}
	s := sub.Session
	fmt.Printf("state=%s transcript=%s lastSeq=%d pending=%d streaming=%dB suggestion=%q shell=%v tasks=%d agents=%d\n",
		s.State, s.TranscriptID, s.LastSeq, len(s.Pending), len(s.Streaming), s.Suggestion, s.Shell != nil, len(s.Tasks), len(s.Agents))
	for _, p := range s.Pending {
		fmt.Printf("  pending %s %s\n", p.Kind, p.ToolName)
	}
	evs := sub.Events
	fmt.Printf("subscribe gave %d events", len(evs))
	if len(evs) > 0 {
		fmt.Printf(", seq %d..%d", evs[0].Seq, evs[len(evs)-1].Seq)
	}
	fmt.Println()
	for _, e := range evs[max(0, len(evs)-*n):] {
		t := strings.ReplaceAll(e.Text, "\n", " ")
		if len(t) > 70 {
			t = t[:70]
		}
		fmt.Printf("  %5d %-15s %s %s\n", e.Seq, e.Kind, e.ToolName, t)
	}
	if *watch > 0 {
		start, last := time.Now(), s.Streaming
		for end := time.After(*watch); ; {
			select {
			case p, ok := <-c.Pushes:
				if !ok {
					return errors.New("disconnected")
				}
				var info proto.SessionInfo
				if p.Event != proto.PushSessionState || json.Unmarshal(p.Data, &info) != nil || info.ID != *sessionID {
					if p.Event == proto.PushSessionEvent {
						fmt.Printf("%6dms events\n", time.Since(start).Milliseconds())
					}
					continue
				}
				if info.Streaming != last {
					tail := info.Streaming
					if r := []rune(tail); len(r) > 40 {
						tail = string(r[len(r)-40:])
					}
					fmt.Printf("%6dms %-8s %5dB cut=%v …%q\n", time.Since(start).Milliseconds(), info.State, len(info.Streaming), info.StreamingCut, tail)
					last = info.Streaming
				}
				continue
			case <-end:
			}
			break
		}
	}
	return nil
}
