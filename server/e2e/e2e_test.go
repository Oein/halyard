// Package e2e runs rcld's server components against a fake claude, over a
// real encrypted WebSocket, without touching anyone's Claude usage.
package e2e

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/api"
	"remotecl/server/internal/client"
	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
)

// The test binary doubles as claude and as "rcld hook".
func TestMain(m *testing.M) {
	if len(os.Args) >= 3 && os.Args[1] == "hook" {
		hooks.RunHook(os.Args[2])
		return
	}
	if len(os.Args) >= 2 && os.Args[1] == "statusline" {
		hooks.RunStatusline()
		return
	}
	if os.Getenv("FAKE_CLAUDE") == "1" {
		fakeClaude(os.Args[1:])
		return
	}
	os.Exit(m.Run())
}

type env struct {
	t      *testing.T
	cfg    *config.Config
	hub    *api.Hub
	mgr    *session.Manager
	url    string
	cancel context.CancelFunc
}

func start(t *testing.T) *env {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("RCLD_CONFIG_DIR", filepath.Join(dir, "cfg"))
	t.Setenv("RCLD_DATA_DIR", filepath.Join(dir, "data"))
	t.Setenv("CLAUDE_CONFIG_DIR", filepath.Join(dir, "claude"))
	t.Setenv("FAKE_CLAUDE", "1")
	t.Setenv("FAKE_TRUST", "1")
	self, _ := os.Executable()
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	cfg.ClaudePath = self
	cfg.Tunnel.Mode = config.TunnelNone
	cfg.ProjectsDir = filepath.Join(dir, "projects")
	cfg.PermissionTimeoutSec = 30
	st, err := store.Open(cfg.StatePath())
	if err != nil {
		t.Fatal(err)
	}
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	hub := &api.Hub{Key: kp, Pairer: secure.NewPairer(), Store: st, Version: "test"}
	mgr := session.New(cfg, st, self, hub)
	hub.SetManager(mgr)
	ctx, cancel := context.WithCancel(context.Background())
	go ipc.Serve(ctx, cfg.SocketPath(), func(ctx context.Context, req ipc.Request) (any, error) {
		return mgr.HandleHook(ctx, req)
	})
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: hub.Handler()}
	go srv.Serve(ln)
	e := &env{t: t, cfg: cfg, hub: hub, mgr: mgr, url: "http://" + ln.Addr().String(), cancel: cancel}
	hub.SetPublicURL(e.url)
	t.Cleanup(func() {
		mgr.Shutdown()
		srv.Close()
		cancel()
	})
	return e
}

func (e *env) pair(name string) (*client.Client, secure.Keypair) {
	e.t.Helper()
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	code, _ := e.hub.Pairer.NewCode()
	return e.dial(kp, name, code), kp
}

func (e *env) dial(kp secure.Keypair, name, code string) *client.Client {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	c, err := client.Dial(ctx, e.url, kp, e.hub.Key.Public, secure.Hello{Name: name, Pair: code})
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { c.Close() })
	return c
}

func call[T any](t *testing.T, c *client.Client, method string, params any) T {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	var out T
	if err := c.Call(ctx, method, params, &out); err != nil {
		t.Fatalf("%s: %v", method, err)
	}
	return out
}

// await reads pushes until match returns true.
func await(t *testing.T, c *client.Client, what string, match func(client.Push) bool) client.Push {
	t.Helper()
	timeout := time.After(20 * time.Second)
	for {
		select {
		case p, ok := <-c.Pushes:
			if !ok {
				t.Fatalf("connection closed waiting for %s", what)
			}
			if match(p) {
				return p
			}
		case <-timeout:
			t.Fatalf("timed out waiting for %s", what)
		}
	}
}

func stateIs(id, state string) func(client.Push) bool {
	return func(p client.Push) bool {
		if p.Event != proto.PushSessionState {
			return false
		}
		var s proto.SessionInfo
		_ = json.Unmarshal(p.Data, &s)
		return s.ID == id && s.State == state
	}
}

func eventKind(id, kind, text string) func(client.Push) bool {
	return func(p client.Push) bool {
		if p.Event != proto.PushSessionEvent {
			return false
		}
		var se proto.SessionEvent
		_ = json.Unmarshal(p.Data, &se)
		for _, e := range se.Events {
			if se.SessionID == id && e.Kind == kind && (text == "" || e.Text == text) {
				return true
			}
		}
		return false
	}
}

func TestPairing(t *testing.T) {
	e := start(t)
	c, kp := e.pair("phone")
	if c.Welcome.DeviceID != secure.DeviceID(kp.Public) {
		t.Fatal("device id mismatch")
	}
	c.Close()
	// A paired device reconnects without a code.
	e.dial(kp, "phone", "")

	// An unpaired device without a valid code is turned away.
	other, _ := secure.Suite.GenerateKeypair(rand.Reader)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := client.Dial(ctx, e.url, other, e.hub.Key.Public, secure.Hello{Pair: "WRONGCODE1"}); err == nil {
		t.Fatal("unpaired device was let in")
	}
}

func TestScratchSessionConversation(t *testing.T) {
	e := start(t)
	c, _ := e.pair("phone")

	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	if !s.Scratch {
		t.Fatal("expected a scratch session")
	}
	sub := call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	if sub.Session.ID != s.ID {
		t.Fatal("subscribe returned another session")
	}
	// The trust dialog is accepted, then SessionStart makes it idle.
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))

	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hello\nworld"})
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: hello\nworld"))

	// Permission round trip: deny with a message.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "needs perm"})
	p := await(t, c, "permission request", func(p client.Push) bool { return p.Event == proto.PushPermission })
	var req proto.PermissionRequest
	_ = json.Unmarshal(p.Data, &req)
	if req.ToolName != "Bash" || req.ToolUseID == "" {
		t.Fatalf("request %+v", req)
	}
	info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.State != proto.StateWaiting || len(info.Pending) != 1 {
		t.Fatalf("state %s pending %d", info.State, len(info.Pending))
	}
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: req.RequestID, Behavior: "deny", Message: "no thanks"})
	await(t, c, "denied result", func(p client.Push) bool {
		var se proto.SessionEvent
		_ = json.Unmarshal(p.Data, &se)
		for _, ev := range se.Events {
			if ev.Kind == proto.KindToolResult && ev.IsError && ev.Text == "no thanks" {
				return true
			}
		}
		return false
	})

	// Interrupt.
	call[struct{}](t, c, "session.interrupt", proto.IDParams{ID: s.ID})
	await(t, c, "interrupted", eventKind(s.ID, proto.KindInterrupted, ""))

	// Title from the transcript.
	info = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.Title != "Fake session" {
		t.Errorf("title %q", info.Title)
	}

	// Resynchronising after a gap returns only the newer events.
	all := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if len(all) < 6 {
		t.Fatalf("only %d events", len(all))
	}
	mid := all[len(all)/2].Seq
	sub = call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID, SinceSeq: mid})
	if len(sub.Events) == 0 || sub.Events[0].Seq != mid+1 {
		t.Fatalf("resync from %d returned %+v", mid, sub.Events)
	}

	// Kill and resume: same session, transcript keeps its numbering.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	info = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.State != proto.StateExited || info.ExitError != "" {
		t.Fatalf("after kill: %s %q", info.State, info.ExitError)
	}
	before := info.LastSeq
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle after resume", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "again"})
	await(t, c, "echo after resume", eventKind(s.ID, proto.KindAssistantText, "echo: again"))
	info = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.LastSeq <= before {
		t.Fatalf("lastSeq %d after resume, was %d", info.LastSeq, before)
	}

	// Promote the scratch session into a project.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	info = call[proto.SessionInfo](t, c, "session.promote", proto.SessionPromoteParams{ID: s.ID, Name: "kept"})
	if info.Scratch || info.ProjectID == "" {
		t.Fatalf("not promoted: %+v", info)
	}
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if int64(len(evs)) != info.LastSeq || len(evs) == 0 {
		t.Fatalf("transcript did not follow the move: %d events, lastSeq %d", len(evs), info.LastSeq)
	}
	projects := call[[]proto.Project](t, c, "project.list", nil)
	if len(projects) != 1 || projects[0].Name != "kept" {
		t.Fatalf("projects %+v", projects)
	}
}

func TestProjectSessionsAndHistory(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	again := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	if again.ID != p.ID {
		t.Fatal("adding the same path twice made two projects")
	}
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first", PermissionMode: "acceptEdits"})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "first prompt echo", eventKind(s.ID, proto.KindAssistantText, "echo: first"))

	list := call[[]proto.SessionInfo](t, c, "session.list", proto.SessionListParams{ProjectID: p.ID})
	if len(list) != 1 || list[0].ID != s.ID {
		t.Fatalf("list %+v", list)
	}
	hist := call[[]proto.HistoryEntry](t, c, "project.history", proto.IDParams{ID: p.ID})
	if len(hist) != 1 || !hist[0].Known || hist[0].Title != "Fake session" {
		t.Fatalf("history %+v", hist)
	}
	fs := call[proto.FSListResult](t, c, "fs.list", proto.FSListParams{Path: filepath.Dir(dir)})
	if len(fs.Entries) != 1 || !fs.Entries[0].Dir {
		t.Fatalf("fs.list %+v", fs)
	}
	// Removing a project with a running session is refused.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := c.Call(ctx, "project.remove", proto.IDParams{ID: p.ID}, nil); err == nil {
		t.Fatal("removed a project with a running session")
	}
	call[struct{}](t, c, "session.delete", proto.IDParams{ID: s.ID})
	call[struct{}](t, c, "project.remove", proto.IDParams{ID: p.ID})
	if _, err := os.Stat(dir); err != nil {
		t.Fatal("removing a project must not delete its directory")
	}
}

func TestTerminalAttach(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: s.ID, Cols: 100, Rows: 30})
	await(t, c, "terminal snapshot", func(p client.Push) bool {
		if p.Event != proto.PushTerminalData {
			return false
		}
		var d proto.TerminalData
		_ = json.Unmarshal(p.Data, &d)
		return d.Reset
	})
}

func TestUploadAttachment(t *testing.T) {
	e := start(t)
	c, _ := e.pair("phone")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	up := call[proto.UploadPutResult](t, c, "upload.put", proto.UploadPutParams{SessionID: s.ID, Name: "../../shot.png", Data: []byte("png")})
	if filepath.Base(up.Path) != up.ID || filepath.Dir(up.Path) != filepath.Join(e.cfg.UploadsDir(), s.ID) {
		t.Fatalf("upload escaped its directory: %+v", up)
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "see", Attachments: []string{up.ID}})
	await(t, c, "echo with attachment", eventKind(s.ID, proto.KindAssistantText, "echo: see\n\nAttached file: "+up.Path))
}
