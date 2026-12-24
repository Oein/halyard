package e2e

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/term"

	"remotecl/server/internal/claude"
)

// fakeClaude imitates the parts of Claude Code's TUI that sailboat relies on:
// the folder trust dialog, hooks from the --settings file, a transcript,
// bracketed-paste prompts, Esc, the permission-mode footer and Shift+Tab,
// and --worktree (a real git worktree under .claude/worktrees, refused in
// an untrusted folder). Prompts containing "perm" ask for permission to
// run a Bash command first.
func fakeClaude(args []string) {
	if len(args) >= 2 && args[0] == "auth" {
		fakeAuth(args[1:])
		return
	}
	if len(args) >= 2 && args[0] == "-p" && args[1] == "/usage" {
		fakeUsage(args[2:])
		return
	}
	if len(args) >= 2 && args[0] == "daemon" {
		_ = os.WriteFile(claude.ConfigDir()+".daemon", []byte(strings.Join(args, " ")), 0o600)
		return
	}
	if len(args) == 2 && args[0] == "rm" {
		// `claude rm <id>`: forget a background session. Like Claude Code,
		// it refuses one still marked working that its daemon lost.
		if b, _ := os.ReadFile(filepath.Join(claude.JobsDir(), args[1], "state.json")); strings.Contains(string(b), `"stuck"`) {
			fmt.Printf("couldn't remove %s — the background service may be restarting. Try again in a moment.\n", args[1])
			os.Exit(1)
		}
		if err := os.RemoveAll(filepath.Join(claude.JobsDir(), args[1])); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if len(args) == 2 && args[0] == "attach" {
		// `claude attach <id>`: a background session's screen, echoing keys.
		old, err := term.MakeRaw(0)
		if err == nil {
			defer term.Restore(0, old)
		}
		fmt.Printf("attached to %s\r\n", args[1])
		buf := make([]byte, 256)
		for {
			n, err := os.Stdin.Read(buf)
			if err != nil {
				return
			}
			fmt.Printf("got %q\r\n", buf[:n])
		}
	}
	var id, settingsPath, worktree, mcpPath, effort string
	mode := "default"
	resume, allowBypass := false, false
	for i := 0; i < len(args); i++ {
		next := ""
		if i+1 < len(args) {
			next = args[i+1]
		}
		switch args[i] {
		case "--session-id":
			id = next
		case "--resume":
			id, resume = next, true
		case "--settings":
			settingsPath = next
		case "--mcp-config":
			mcpPath = next
		case "--effort":
			effort = next
		case "--worktree":
			worktree = next
		case "--permission-mode":
			mode = next
		case "--allow-dangerously-skip-permissions":
			allowBypass = true
		}
	}
	if id == "" {
		id = "00000000-0000-4000-8000-000000000000"
	}
	cwd, _ := os.Getwd()
	if worktree != "" {
		if !claude.Trusted(cwd) {
			fmt.Println("Error creating worktree: Workspace trust not yet accepted.")
			os.Exit(1)
		}
		wt := filepath.Join(cwd, ".claude", "worktrees", worktree)
		if out, err := exec.Command("git", "-C", cwd, "worktree", "add", "-b", "worktree-"+worktree, wt).CombinedOutput(); err != nil {
			fmt.Printf("git worktree add: %v %s\n", err, out)
			os.Exit(1)
		}
		os.Chdir(wt)
		cwd = wt
	}
	var settings struct {
		StatusLine struct {
			Command string `json:"command"`
		} `json:"statusLine"`
		Hooks map[string][]struct {
			Hooks []struct {
				Command string `json:"command"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	b, _ := os.ReadFile(settingsPath)
	_ = json.Unmarshal(b, &settings)
	// Like Claude Code, a resumed session keeps writing where it began,
	// whichever folder it was resumed in.
	transcript := claude.TranscriptPath(cwd, id)
	if resume {
		transcript = claude.FindTranscript(cwd, id)
		if _, err := os.Stat(transcript); err != nil {
			fmt.Printf("No conversation found with session ID: %s\n", id)
			os.Exit(1)
		}
	}
	_ = os.MkdirAll(filepath.Dir(transcript), 0o700)
	hookCwd, hookTranscript := cwd, transcript

	hook := func(event string, payload map[string]any) []byte {
		payload["session_id"] = id
		payload["transcript_path"] = hookTranscript
		payload["cwd"] = hookCwd
		payload["hook_event_name"] = event
		in, _ := json.Marshal(payload)
		var out []byte
		for _, m := range settings.Hooks[event] {
			for _, h := range m.Hooks {
				cmd := exec.Command("sh", "-c", h.Command)
				if os.Getenv("FAKE_SCRUB") == "1" {
					// CLAUDE_CODE_SUBPROCESS_ENV_SCRUB: no secret-looking
					// variables for hooks.
					for _, kv := range os.Environ() {
						if !strings.HasPrefix(kv, "RCLD_") {
							cmd.Env = append(cmd.Env, kv)
						}
					}
				}
				cmd.Stdin = bytes.NewReader(in)
				out, _ = cmd.Output()
			}
		}
		return out
	}
	// Entries chain by uuid, as Claude Code's do; a rewind makes the next
	// one a child of an earlier entry.
	var lastUUID string
	if resume {
		// Claude Code goes on from the transcript's last entry.
		if b, err := os.ReadFile(transcript); err == nil {
			for _, ln := range strings.Split(string(b), "\n") {
				var e struct {
					UUID string `json:"uuid"`
				}
				if json.Unmarshal([]byte(ln), &e) == nil && e.UUID != "" {
					lastUUID = e.UUID
				}
			}
		}
	}
	var writeMu sync.Mutex
	write := func(v any) string {
		writeMu.Lock()
		defer writeMu.Unlock()
		f, err := os.OpenFile(transcript, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			return ""
		}
		var u string
		if m, ok := v.(map[string]any); ok {
			m["cwd"] = hookCwd
			if m["type"] == "user" || m["type"] == "assistant" {
				u = fmt.Sprintf("u-%d-%d", os.Getpid(), time.Now().UnixNano())
				m["uuid"] = u
				if lastUUID != "" {
					m["parentUuid"] = lastUUID
				}
				lastUUID = u
			}
		}
		b, _ := json.Marshal(v)
		f.Write(append(b, '\n'))
		f.Close()
		return u
	}

	old, err := term.MakeRaw(0)
	if err == nil {
		defer term.Restore(0, old)
	}
	in := make(chan []byte, 16)
	go func() {
		buf := make([]byte, 4096)
		for {
			n, err := os.Stdin.Read(buf)
			if err != nil {
				close(in)
				return
			}
			in <- append([]byte(nil), buf[:n]...)
		}
	}()

	if os.Getenv("FAKE_TRUST") == "1" && !resume && !claude.Trusted(cwd) {
		draw := func(yes bool) {
			a, b := "❯", " "
			if yes {
				a, b = " ", "❯"
			}
			fmt.Printf("\x1b[2J\x1b[HQuick safety check: Is this a project you trust?\r\n\r\n %s No, exit\r\n %s Yes, I trust this folder\r\n", a, b)
		}
		draw(false)
		yes := false
	dialog:
		for chunk := range in {
			for _, c := range string(chunk) {
				switch c {
				case '\x1b', '[':
				case 'B':
					yes = true
					draw(true)
				case 'A':
					yes = false
					draw(false)
				case '\r':
					if !yes {
						os.Exit(1)
					}
					markTrusted(cwd)
					break dialog
				}
			}
		}
	}

	hook("SessionStart", map[string]any{"source": map[bool]string{true: "resume", false: "startup"}[resume], "permission_mode": mode})
	// Claude Code 2.1.353 on: a conversation started on another account is
	// only gone on with as a copy of its own, which it asks about a while
	// after the hook.
	if os.Getenv("FAKE_OWNER") == "1" {
		old, _ := os.ReadFile(transcript)
		_, owner, _ := strings.Cut(string(old[max(0, bytes.LastIndex(old, []byte(`"accountUuid":"`))):]), `:"`)
		if resume && !strings.HasPrefix(owner, fakeWhoami()+`"`) {
			time.Sleep(700 * time.Millisecond)
			ask := func(head string, sel int, options ...string) int {
				for {
					fmt.Print("\x1b[2J\x1b[H▔▔▔▔▔▔▔▔\r\n" + head + "\r\n\r\n")
					for i, o := range options {
						fmt.Printf("  %s %s\r\n", map[bool]string{true: "❯", false: " "}[i == sel], o)
					}
					fmt.Print("\r\n\r\n  enter to confirm · esc to cancel\r\n")
					switch c := string(<-in); c {
					case "\x1b[A":
						sel = max(0, sel-1)
					case "\x1b[B":
						sel = min(len(options)-1, sel+1)
					case "\r":
						return sel
					default: // typed text, its Enter included, or Esc
						os.Exit(0)
					}
				}
			}
			who := fakeWhoami() + "@example.test"
			for {
				if ask("  This session belongs to another account\r\n\r\n  Started as    another account\r\n  Logged in as  "+who, 0,
					"Exit Claude Code", "Change login", "Copy to "+who+" and continue") != 2 {
					os.Exit(0)
				}
				if ask("  Copy this session to "+who+"?\r\n\r\n  Continuing this conversation in a new account shares its history.", 1, "Continue", "Go Back") == 0 {
					break
				}
			}
			id = fmt.Sprintf("00000000-0000-4000-8000-%012d", time.Now().UnixNano()%1e12)
			transcript = filepath.Join(filepath.Dir(transcript), id+".jsonl")
			hookTranscript = transcript
			_ = os.WriteFile(transcript, old, 0o600)
			hook("SessionStart", map[string]any{"source": "fork", "permission_mode": mode})
		}
		write(map[string]any{"type": "session-owner", "accountUuid": fakeWhoami()})
	}
	footers := map[string]string{
		"default": "⏸ manual mode on", "acceptEdits": "⏵⏵ accept edits on", "plan": "⏸ plan mode on",
		"bypassPermissions": "⏵⏵ bypass permissions on", "auto": "⏵⏵ auto mode on",
	}
	cycle := []string{"default", "acceptEdits", "plan", "bypassPermissions", "auto"}
	footer := func() { fmt.Printf("\x1b[2J\x1b[H> \r\n\r\n  %s (shift+tab to cycle)\r\n", footers[mode]) }
	footer()
	if !resume {
		write(map[string]any{"type": "ai-title", "aiTitle": "Fake session"})
	}

	// Esc Esc: the rewind screens. A single Esc interrupts, once it is
	// clear no second one follows.
	type sent struct{ text, uuid, parent string }
	var prompts []sent
	var escTimer *time.Timer
	rewind, rwSel, rwOpt := 0, 0, 0 // rewind: 1 the list, 2 the confirm screen
	var rwOptions []string
	box := func(text string) {
		fmt.Print("\x1b[2J\x1b[H────────────────────────────────────────\r\n❯ " + text + "\r\n────────────────────────────────────────\r\n")
	}
	drawRewind := func() {
		fmt.Print("\x1b[2J\x1b[H▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\r\n   Rewind\r\n")
		if rewind == 1 {
			fmt.Print("   Restore the code and/or conversation to the point before…\r\n")
			for i, p := range prompts {
				cur := "  "
				if i == rwSel {
					cur = "❯ "
				}
				first, rest, _ := strings.Cut(p.text, "\n")
				if rest != "" {
					first += "…"
				}
				fmt.Print("   " + cur + first + "\r\n     No code changes\r\n")
			}
			cur := "  "
			if rwSel == len(prompts) {
				cur = "❯ "
			}
			fmt.Print("   " + cur + "(current)\r\n   Enter to continue · Esc to cancel\r\n")
			return
		}
		first, _, _ := strings.Cut(prompts[rwSel].text, "\n")
		fmt.Print("   Confirm you want to restore to the point before you sent this message:\r\n   │ " + first + "\r\n   │ (3s ago)\r\n\r\n")
		for i, o := range rwOptions {
			cur := "  "
			if i == rwOpt {
				cur = "❯ "
			}
			fmt.Printf("   %s%d. %s\r\n", cur, i+1, o)
		}
	}
	var text []byte
	pasting := false
	hanging := "" // the prompt being thought about, until Esc
	msg := 0
	// "/pick" opens a menu drawn only in the terminal, as /model does;
	// "/plan" one like ExitPlanMode's approval, whose last option takes
	// feedback typed in its place.
	fruits := []string{"Apple", "Banana", "Cherry"}
	planning := false
	var feedback []byte
	pick := 0 // the selected option, 1-based; 0 while no menu shows
	drawPick := func() {
		// Flush a redraw as a frame, so the harness does not leave the
		// terminal on a partially drawn menu between individual writes.
		var frame strings.Builder
		if planning {
			frame.WriteString("\x1b[2J\x1b[H────────────────\r\n Claude has written up a plan and is ready to execute. Would you like to proceed?\r\n")
			opts := []string{"Yes, and use auto mode", "Yes, manually approve edits", "Tell Claude what to change"}
			if len(feedback) > 0 {
				opts[2] = string(feedback)
			}
			for i, o := range opts {
				cur := " "
				if i+1 == pick {
					cur = "❯"
				}
				fmt.Fprintf(&frame, " %s %d. %s\r\n", cur, i+1, o)
			}
			frame.WriteString("    shift+tab to approve with this feedback\r\n ctrl+g to edit in Vim · ~/.claude/plans/fake.md\r\n")
			fmt.Print(frame.String())
			return
		}
		frame.WriteString("\x1b[2J\x1b[H> /pick\r\n\r\n  Pick a fruit\r\n  The one you like best.\r\n\r\n")
		for i, f := range fruits {
			cur := " "
			if i+1 == pick {
				cur = "❯"
			}
			fmt.Fprintf(&frame, "  %s %d. %s\r\n", cur, i+1, f)
		}
		frame.WriteString("\r\n  Enter to continue · Esc to cancel\r\n")
		fmt.Print(frame.String())
	}
	pickReply := func(text string) {
		pick = 0
		footer()
		msg++
		write(map[string]any{"type": "assistant", "message": map[string]any{"id": fmt.Sprintf("msg_%d", msg), "role": "assistant", "content": []any{map[string]any{"type": "text", "text": text}}}})
	}
	for chunk := range in {
		s := string(chunk)
		for len(s) > 0 {
			if rewind > 0 {
				switch {
				case strings.HasPrefix(s, "\x1b[A"):
					s = s[3:]
					if rewind == 1 {
						rwSel = max(0, rwSel-1)
					} else {
						rwOpt = max(0, rwOpt-1)
					}
					drawRewind()
				case strings.HasPrefix(s, "\x1b[B"):
					s = s[3:]
					if rewind == 1 {
						rwSel = min(len(prompts), rwSel+1)
					} else {
						rwOpt = min(len(rwOptions)-1, rwOpt+1)
					}
					drawRewind()
				case s[0] == '\x1b':
					s, rewind = s[1:], 0
					box("")
				case s[0] == '\r' && rewind == 1:
					s = s[1:]
					if rwSel == len(prompts) {
						rewind = 0
						box("")
						continue
					}
					rewind, rwOpt = 2, 0
					rwOptions = []string{"Restore conversation", "Summarize from here", "Never mind"}
					if strings.Contains(prompts[rwSel].text, "edit") {
						rwOptions = []string{"Restore code and conversation", "Restore conversation", "Restore code", "Never mind"}
					}
					drawRewind()
				case s[0] == '\r':
					s = s[1:]
					rewind = 0
					p, choice := prompts[rwSel], rwOptions[rwOpt]
					if strings.HasPrefix(choice, "Restore code") {
						_ = os.WriteFile(filepath.Join(cwd, "restored-code"), []byte(p.text), 0o644)
					}
					if strings.HasSuffix(choice, "conversation") {
						writeMu.Lock()
						lastUUID = p.parent
						writeMu.Unlock()
						prompts = prompts[:rwSel]
						text = []byte(p.text)
						box(p.text)
						continue
					}
					box("")
				default:
					s = s[1:]
				}
				continue
			}
			if pick > 0 {
				switch {
				case strings.HasPrefix(s, "\x1b[A"):
					s, pick = s[3:], max(1, pick-1)
					drawPick()
				case strings.HasPrefix(s, "\x1b[B"):
					s, pick = s[3:], min(len(fruits), pick+1)
					drawPick()
				case strings.HasPrefix(s, "\x1b[200~"):
					s = s[6:]
					end := strings.Index(s, "\x1b[201~")
					if end < 0 {
						end = len(s)
					}
					if planning && pick == 3 {
						feedback = append(feedback, s[:end]...)
						drawPick()
					}
					s = strings.TrimPrefix(s[end:], "\x1b[201~")
				case s[0] == '\x1b':
					s = s[1:]
					pickReply("picked nothing")
				case s[0] == '\r' && planning:
					s = s[1:]
					reply := []string{"", "approved in auto mode", "approved, edits by hand", "feedback: " + string(feedback)}[pick]
					planning, feedback = false, nil
					pickReply(reply)
				case s[0] == '\r':
					s = s[1:]
					pickReply("picked " + fruits[pick-1])
				default:
					s = s[1:]
				}
				continue
			}
			switch {
			case !pasting && strings.HasPrefix(s, "\x1b[Z"):
				s = s[3:]
				for i, m := range cycle {
					if m == mode {
						mode = cycle[(i+1)%len(cycle)]
						if mode == "bypassPermissions" && !allowBypass {
							mode = "auto"
						}
						break
					}
				}
				footer()
			case strings.HasPrefix(s, "\x1b[200~"):
				pasting, s = true, s[6:]
			case strings.HasPrefix(s, "\x1b[201~"):
				pasting, s = false, s[6:]
			case !pasting && s[0] == '\x1b' && hanging != "":
				// Esc before any reply, as Claude Code does it: nothing in the
				// transcript, no hook, and the prompt back in the input box.
				fmt.Printf("\x1b[2J\x1b[H❯ %s\r\n\r\n  ⎿  Interrupted · What should Claude do instead?\r\n\r\n────────────────\r\n❯ %s\r\n────────────────\r\n  %s\r\n", hanging, hanging, footers[mode])
				text, hanging = []byte(hanging), ""
				s = s[1:]
			case !pasting && s[0] == '\x1b' && escTimer != nil && escTimer.Stop():
				// The second Esc: the rewind list, on "(current)".
				escTimer = nil
				s = s[1:]
				rewind, rwSel = 1, len(prompts)
				drawRewind()
			case !pasting && s[0] == '\x1b':
				escTimer = time.AfterFunc(500*time.Millisecond, func() {
					write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "text", "text": "[Request interrupted by user]"}}}})
					hook("Stop", map[string]any{})
				})
				s = s[1:]
			case !pasting && s[0] == 0x18 && hanging != "":
				s = s[1:] // the first key of Ctrl+X Ctrl+S
			case !pasting && s[0] == 0x13 && hanging != "":
				// Send now: the turn ends where it was, and the message typed
				// meanwhile goes in.
				s = s[1:]
				queued := string(text)
				text, hanging = nil, ""
				msg++
				write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": queued}})
				write(map[string]any{"type": "assistant", "message": map[string]any{"id": fmt.Sprintf("msg_%d", msg), "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "sent now: " + queued}}}})
				hook("Stop", map[string]any{})
			case !pasting && s[0] == 0x03:
				// Ctrl+C empties the input box.
				text = nil
				box("")
				s = s[1:]
			case !pasting && s[0] == 0x15:
				// Ctrl+U clears the input box (a line at a time in Claude Code).
				text = nil
				s = s[1:]
			case !pasting && s[0] == '\r':
				s = s[1:]
				prompt := string(text)
				text = nil
				if prompt == "" {
					continue
				}
				if prompt == "/compact" {
					// A manual compaction: no Stop after it.
					hook("PreCompact", map[string]any{"trigger": "manual"})
					time.Sleep(300 * time.Millisecond)
					hook("PostCompact", map[string]any{"trigger": "manual"})
					continue
				}
				if prompt == "/pick" || prompt == "/plan" {
					pick, planning, feedback = 1, prompt == "/plan", nil
					drawPick()
					continue
				}
				if sub, ok := strings.CutPrefix(prompt, "/cd "); ok {
					// A command cd'd somewhere and the context was then
					// compacted: hooks report the new folder, and a
					// transcript path for it, while the transcript stays put.
					hookCwd = filepath.Join(hookCwd, sub)
					hookTranscript = claude.TranscriptPath(hookCwd, id)
					hook("SessionStart", map[string]any{"source": "compact", "permission_mode": mode})
					continue
				}
				if cmd, ok := strings.CutPrefix(prompt, "!"); ok {
					// Like Claude Code: a "!" command reaches the transcript
					// only once it ends, input and output together.
					// Meanwhile its output goes to a file in the tasks folder,
					// deleted once it ends.
					started := time.Now()
					out := claude.TaskOutputPath(transcript, "bbang"+fmt.Sprint(msg))
					_ = os.MkdirAll(filepath.Dir(out), 0o700)
					_ = os.WriteFile(out, []byte("first\n"), 0o644)
					time.Sleep(1500 * time.Millisecond)
					_ = os.WriteFile(out, []byte("first\nsecond\n"), 0o644)
					time.Sleep(1500 * time.Millisecond)
					_ = os.Remove(out)
					cmd = strings.TrimSpace(cmd)
					write(map[string]any{"type": "user", "timestamp": started, "message": map[string]any{"role": "user", "content": "<bash-input>" + cmd + "</bash-input>"}})
					write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": "<bash-stdout>ran " + cmd + "</bash-stdout><bash-stderr></bash-stderr>"}})
					continue
				}
				msg++
				mid := fmt.Sprintf("msg_%d", msg)
				writeMu.Lock()
				parent := lastUUID
				writeMu.Unlock()
				u := write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": prompt}})
				prompts = append(prompts, sent{prompt, u, parent})
				hook("UserPromptSubmit", map[string]any{"prompt": prompt})
				if prompt == "realfooter" {
					// Claude Code 2.1's screen in the default mode: the box, and
					// under it no mode at all.
					rule := strings.Repeat("─", 40)
					fmt.Print("\x1b[2J\x1b[H● hi\r\n\r\n" + rule + "\r\n❯ \r\n" + rule + "\r\n  ? for shortcuts\r\n")
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "footer drawn"}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if prompt == "whoami" {
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "account: " + fakeWhoami()}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if prompt == "whateffort" {
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "effort: " + effort}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if prompt == "limits" {
					// Claude Code 2.1.80+ puts the account's limits in the
					// statusline payload.
					cmd := exec.Command("sh", "-c", settings.StatusLine.Command)
					cmd.Stdin = strings.NewReader(`{"session_id":"` + id + `","rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1796284918},"seven_day":{"used_percentage":13,"resets_at":1796800000}}}`)
					_ = cmd.Run()
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "limits sent"}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if port, ok := strings.CutPrefix(prompt, "share port "); ok {
					// Calls sailboat's MCP server the way Claude Code does.
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "mcp: " + callMCP(mcpPath, "share_port", `{"port":`+port+`,"label":"dev server"}`)}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if strings.Contains(prompt, "hang") {
					// Thinks until Esc, never replying.
					hanging = prompt
					fmt.Print("\x1b[2J\x1b[H❯ " + prompt + "\r\n\r\n✻ Kerfuffling…\r\n")
					continue
				}
				if strings.Contains(prompt, "termanswer") {
					// Asks through the hook, but the user answers in the
					// terminal, and the hook is left hanging, not dropped.
					input := map[string]any{"command": "echo hi"}
					hook("PreToolUse", map[string]any{"tool_name": "Bash", "tool_input": input, "tool_use_id": "toolu_" + mid})
					go hook("PermissionRequest", map[string]any{"tool_name": "Bash", "tool_input": input})
					time.Sleep(1500 * time.Millisecond)
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "tool_use", "id": "toolu_" + mid, "name": "Bash", "input": input}}}})
					write(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "tool_result", "tool_use_id": "toolu_" + mid, "content": "hi"}}}})
					time.Sleep(500 * time.Millisecond)
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid + "b", "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "ran it"}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if strings.Contains(prompt, "perm") {
					input := map[string]any{"command": "echo hi"}
					hook("PreToolUse", map[string]any{"tool_name": "Bash", "tool_input": input, "tool_use_id": "toolu_" + mid})
					out := hook("PermissionRequest", map[string]any{"tool_name": "Bash", "tool_input": input})
					var d struct {
						HookSpecificOutput struct {
							Decision struct {
								Behavior string `json:"behavior"`
								Message  string `json:"message"`
							} `json:"decision"`
						} `json:"hookSpecificOutput"`
					}
					_ = json.Unmarshal(out, &d)
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "tool_use", "id": "toolu_" + mid, "name": "Bash", "input": input}}}})
					result, isErr := "hi", false
					if d.HookSpecificOutput.Decision.Behavior != "allow" {
						result, isErr = d.HookSpecificOutput.Decision.Message, true
					}
					write(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "tool_result", "tool_use_id": "toolu_" + mid, "content": result, "is_error": isErr}}}})
				}
				if strings.Contains(prompt, "bg") {
					// A background command: started now, its end announced a
					// moment later the way Claude Code does.
					out := filepath.Join(os.TempDir(), "fake-bg-"+mid+".output")
					_ = os.WriteFile(out, []byte("tick 1\ntick 2\n"), 0o644)
					id, use := "bfake"+mid, "toolu_bg"+mid
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "tool_use", "id": use, "name": "Bash", "input": map[string]any{"command": "./ticks", "description": "Print ticks", "run_in_background": true}}}}})
					write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "tool_result", "tool_use_id": use, "content": "Command running in background with ID: " + id + ". Output is being written to: " + out + ". You will be notified when it completes."}}}})
					hook("Stop", map[string]any{})
					if strings.Contains(prompt, "quiet") {
						// It ends, Claude Code closing its output file, but no
						// notification reaches the transcript.
						go func() {
							time.Sleep(3 * time.Second)
							_ = os.WriteFile(out, []byte("tick 1\ntick 2\n\n[exited with code 3]\n"), 0o644)
						}()
						continue
					}
					go func() {
						time.Sleep(3 * time.Second) // past the 2s between session updates
						write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": "<task-notification>\n<task-id>" + id + "</task-id>\n<tool-use-id>" + use + "</tool-use-id>\n<output-file>" + out + "</output-file>\n<status>completed</status>\n<summary>Background command \"Print ticks\" completed (exit code 0)</summary>\n</task-notification>"}})
					}()
					continue
				}
				if strings.Contains(prompt, "suggest") {
					// Claude Code's prompt suggestion: dim in the empty input box.
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "echo: " + prompt}}}})
					hook("Stop", map[string]any{})
					time.Sleep(500 * time.Millisecond)
					fmt.Print("\x1b[2J\x1b[H● echo\r\n\r\n" + strings.Repeat("─", 40) + "\r\n❯ \x1b[2mnow write the tests\x1b[22m\r\n" + strings.Repeat("─", 40) + "\r\n")
					continue
				}
				if strings.Contains(prompt, "stream") {
					// Like Claude Code: the reply is drawn word by word, and
					// written to the transcript only once it is whole.
					words := strings.Fields("Streaming replies show up before the transcript has them.")
					for i := range words {
						if i == 4 && strings.Contains(prompt, "flicker") {
							// A frame without the reply: a spinner's
							// redraw, a list over it.
							fmt.Print("\x1b[2J\x1b[H✻ Thinking…\r\n" + strings.Repeat("─", 40) + "\r\n❯ \r\n")
							time.Sleep(300 * time.Millisecond)
						}
						fmt.Print("\x1b[2J\x1b[H❯ " + prompt + "\r\n\r\n● " + strings.Join(words[:i+1], " ") +
							"\r\n\r\n" + strings.Repeat("─", 40) + "\r\n❯ \r\n")
						time.Sleep(300 * time.Millisecond)
					}
					time.Sleep(600 * time.Millisecond)
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": strings.Join(words, " ")}}}})
					hook("Stop", map[string]any{})
					continue
				}
				if strings.Contains(prompt, "demo") {
					// A richer turn for looking at the client's rendering.
					tool := func(id, name string, input map[string]any, result string) {
						write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "tool_use", "id": id, "name": name, "input": input}}}})
						write(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "tool_result", "tool_use_id": id, "content": result}}}})
					}
					tool("t1"+mid, "TodoWrite", map[string]any{"todos": []any{
						map[string]any{"content": "Read the handler", "status": "completed"},
						map[string]any{"content": "Fix the off-by-one", "status": "in_progress"},
						map[string]any{"content": "Run the tests", "status": "pending"},
					}}, "Todos updated")
					tool("t2"+mid, "Read", map[string]any{"file_path": cwd + "/server/handler.go"}, "1\tpackage server\n2\t\n3\tfunc page(n int) int {\n4\t\treturn n * size\n5\t}")
					tool("t3"+mid, "Edit", map[string]any{"file_path": cwd + "/server/handler.go", "old_string": "func page(n int) int {\n\treturn n * size\n}", "new_string": "func page(n int) int {\n\treturn (n - 1) * size\n}"}, "The file has been updated.")
					tool("t4"+mid, "Bash", map[string]any{"command": "go test ./...", "description": "Run the tests"}, "ok  \texample/server\t0.412s")
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "Fixed the pagination bug: pages are **1-based**, so the offset is now\n\n```go\nreturn (n - 1) * size\n```\n\nAll tests pass. Next steps:\n\n- add a test for page 1\n- check `limit` handling"}}}})
					hook("Stop", map[string]any{})
					continue
				}
				write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "echo: " + prompt}}}})
				hook("Stop", map[string]any{})
			default:
				text = append(text, s[0])
				s = s[1:]
			}
		}
	}
}

// markTrusted records dir as trusted the way Claude Code does.
func markTrusted(dir string) {
	path := filepath.Join(os.Getenv("CLAUDE_CONFIG_DIR"), ".claude.json")
	cfg := map[string]any{}
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, &cfg)
	}
	projects, _ := cfg["projects"].(map[string]any)
	if projects == nil {
		projects = map[string]any{}
	}
	projects[dir] = map[string]any{"hasTrustDialogAccepted": true}
	cfg["projects"] = projects
	b, _ := json.Marshal(cfg)
	_ = os.MkdirAll(filepath.Dir(path), 0o700)
	_ = os.WriteFile(path, b, 0o600)
}

// callMCP starts the MCP server in the config at path, as Claude Code
// does, calls tool on it and returns the text it answered.
func callMCP(path, tool, args string) string {
	var cfg struct {
		MCPServers map[string]struct {
			Command string   `json:"command"`
			Args    []string `json:"args"`
		} `json:"mcpServers"`
	}
	b, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(b, &cfg) != nil {
		return "no mcp config"
	}
	srv, ok := cfg.MCPServers["halyard"]
	if !ok {
		return "no halyard server"
	}
	cmd := exec.Command(srv.Command, srv.Args...)
	cmd.Stdin = strings.NewReader(
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}` + "\n" +
			`{"jsonrpc":"2.0","method":"notifications/initialized"}` + "\n" +
			`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"` + tool + `","arguments":` + args + `}}` + "\n")
	out, err := cmd.Output()
	if err != nil {
		return "mcp failed: " + err.Error()
	}
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	var res struct {
		Result struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
			IsError bool `json:"isError"`
		} `json:"result"`
	}
	if json.Unmarshal([]byte(lines[len(lines)-1]), &res) != nil || len(res.Result.Content) == 0 {
		return "bad answer: " + string(out)
	}
	if res.Result.IsError {
		return "error: " + res.Result.Content[0].Text
	}
	return res.Result.Content[0].Text
}

// fakeUsage imitates "claude -p /usage --output-format stream-json
// --verbose" (2.1.352): a local command with no model turn. The limits
// depend on whose login it is; without FAKE_USAGE it fails, as an older
// Claude Code would.
func fakeUsage(args []string) {
	flags := strings.Join(args, " ")
	for _, want := range []string{"--safe-mode", "--setting-sources  ", "--strict-mcp-config", "--no-session-persistence", "--model sailboat-usage-only"} {
		if !strings.Contains(flags+" ", want) {
			fmt.Fprintln(os.Stderr, "missing "+want)
			os.Exit(1)
		}
	}
	name := fakeAccount(filepath.Join(claude.ConfigDir(), ".credentials.json"))
	if os.Getenv("FAKE_USAGE") == "" || name == "" {
		fmt.Fprintln(os.Stderr, "error: unknown option '/usage'")
		os.Exit(1)
	}
	used := map[string]int{"main": 11, "kim": 22}[name]
	emit := func(v any) {
		b, _ := json.Marshal(v)
		fmt.Println(string(b))
	}
	reset := time.Now().Add(3 * time.Hour).UTC().Format(time.RFC3339)
	limits := []map[string]any{
		{"kind": "session", "group": "session", "percent": used, "resets_at": reset, "scope": nil},
		{"kind": "weekly_all", "group": "weekly", "percent": used + 1, "resets_at": reset, "scope": nil},
	}
	if name == "kim" {
		limits = append(limits, map[string]any{"kind": "weekly_scoped", "group": "weekly", "percent": 5, "resets_at": reset,
			"scope": map[string]any{"model": map[string]any{"display_name": "Fable"}, "surface": nil}})
	}
	emit(map[string]any{"type": "system", "subtype": "init"})
	emit(map[string]any{"type": "assistant", "usage_report": map[string]any{"rate_limits": map[string]any{"limits": limits}}})
	emit(map[string]any{"type": "result", "subtype": "success", "num_turns": 0, "local_command": "usage"})
}
