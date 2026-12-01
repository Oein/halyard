package session

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// turnRecorder hears a Codex session's alerts, push wording included.
type turnRecorder struct {
	*codexRecorder
	mu     sync.Mutex
	calls  []alertCall
	pushes []string // the push bodies AlertWorded was given
}

func (r *turnRecorder) SessionEvents(string, []proto.Event) {}
func (r *turnRecorder) Alert(id, kind, title, detail string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.calls = append(r.calls, alertCall{id, kind, title, detail})
}
func (r *turnRecorder) AlertWorded(id, kind, title, detail, pushTitle, pushBody string) {
	r.Alert(id, kind, title, detail)
	r.mu.Lock()
	defer r.mu.Unlock()
	r.pushes = append(r.pushes, pushBody)
}

func (r *turnRecorder) alerts() []alertCall {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]alertCall(nil), r.calls...)
}

func newTurnLive(t *testing.T) (*Manager, *live, *turnRecorder) {
	t.Helper()
	m, l, rec, _ := newCodexLive(t)
	tr := &turnRecorder{codexRecorder: rec}
	m.n = tr
	m.cfg = &config.Config{}
	return m, l, tr
}

func liveState(l *live) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.state
}

// Codex's turns start and end as its rollout tells: working, then idle
// with the turn's reply as its alert. Turns of an earlier run, read again,
// tell nothing; an interrupted one goes idle without a word; one ended
// with its subagents running is not done yet; the goal's budget and an
// error are errors.
func TestCodexTurnEdgesAlert(t *testing.T) {
	_, l, rec := newTurnLive(t)
	ctx := context.Background()
	now := time.Now()
	l.startedAt = now.Add(-time.Minute)
	turn := func(tu agents.CodexTurn) {
		t.Helper()
		l.applyCodexState(ctx, agents.CodexState{Turn: tu})
	}

	// The last run's turn, read as the tail starts.
	turn(agents.CodexTurn{ID: "t0", LastMessage: "old", StartedAt: now.Add(-time.Hour), EndedAt: now.Add(-time.Hour + time.Second)})
	if got := rec.alerts(); len(got) != 0 || liveState(l) != proto.StateIdle {
		t.Fatalf("an earlier run's turn: alerts %+v state %s", got, liveState(l))
	}
	l.mu.Lock()
	turns := l.codexTurns
	l.mu.Unlock()
	if turns {
		t.Fatal("an earlier run's turn taken for this run's")
	}

	turn(agents.CodexTurn{ID: "t1", Active: true, StartedAt: now})
	if liveState(l) != proto.StateWorking {
		t.Fatalf("started: %s", liveState(l))
	}
	turn(agents.CodexTurn{ID: "t1", LastMessage: "Done.\nThe details.", StartedAt: now, EndedAt: now.Add(time.Second)})
	if liveState(l) != proto.StateIdle {
		t.Fatalf("ended: %s", liveState(l))
	}
	if got := rec.alerts(); len(got) != 1 || got[0] != (alertCall{"c1", proto.AlertDone, "t", "Done."}) {
		t.Fatalf("done: %+v", got)
	}
	// Told again (the same state read again): nothing more.
	turn(agents.CodexTurn{ID: "t1", LastMessage: "Done.\nThe details.", StartedAt: now, EndedAt: now.Add(time.Second)})
	if got := rec.alerts(); len(got) != 1 {
		t.Fatalf("told twice: %+v", got)
	}

	// Interrupted.
	turn(agents.CodexTurn{ID: "t2", Active: true, StartedAt: now})
	turn(agents.CodexTurn{ID: "t2", Aborted: "interrupted", StartedAt: now, EndedAt: now.Add(time.Second)})
	if got := rec.alerts(); len(got) != 1 || liveState(l) != proto.StateIdle {
		t.Fatalf("interrupted: %+v %s", got, liveState(l))
	}

	// Its subagents go on.
	l.mu.Lock()
	l.agents = []proto.AgentInfo{{ID: "a1", Running: true}}
	l.mu.Unlock()
	turn(agents.CodexTurn{ID: "t3", Active: true, StartedAt: now})
	turn(agents.CodexTurn{ID: "t3", LastMessage: "Waiting on the agent.", StartedAt: now, EndedAt: now.Add(time.Second)})
	if got := rec.alerts(); len(got) != 2 || got[1].kind != proto.AlertBackground || got[1].detail != "Waiting on the agent." {
		t.Fatalf("background: %+v", got)
	}
	l.mu.Lock()
	l.agents = nil
	l.mu.Unlock()

	// Begun and over between two reads of the rollout: still told.
	turn(agents.CodexTurn{ID: "t4", Aborted: "budget_limited", StartedAt: now, EndedAt: now.Add(time.Second)})
	if got := rec.alerts(); len(got) != 3 || got[2].kind != proto.AlertError || got[2].detail != codexBudgetText {
		t.Fatalf("budget: %+v", got)
	}

	// An error ends the turn: told once, though the screen tells it too.
	turn(agents.CodexTurn{ID: "t5", Active: true, StartedAt: now})
	turn(agents.CodexTurn{ID: "t5", Error: "The 'x' model is not supported.", StartedAt: now, EndedAt: now.Add(time.Second)})
	got := rec.alerts()
	if len(got) != 4 || got[3].kind != proto.AlertError || got[3].detail != "The 'x' model is not supported." {
		t.Fatalf("error: %+v", got)
	}
	l.agentErrorAlert("■ The 'x' model is not supported.\n")
	if got := rec.alerts(); len(got) != 4 {
		t.Fatalf("error told twice: %+v", got)
	}
}

// A pending approval of a turn that ends (Esc in the terminal) is let go:
// the session goes idle, not back to waiting.
func TestCodexTurnEndSettlesApproval(t *testing.T) {
	_, l, _ := newTurnLive(t)
	ctx := context.Background()
	now := time.Now()
	l.applyCodexState(ctx, agents.CodexState{Turn: agents.CodexTurn{ID: "t1", Active: true, StartedAt: now}})
	done := make(chan []byte, 1)
	go func() {
		done <- l.hook(ctx, "PermissionRequest", hooks.Payload{ToolName: "Bash", ToolInput: json.RawMessage(`{"command":"curl -sI https://example.org","description":"May I?"}`)}, nil)
	}()
	waitUntil(t, "the request", func() bool { return liveState(l) == proto.StateWaiting })
	l.applyCodexState(ctx, agents.CodexState{Turn: agents.CodexTurn{ID: "t1", Aborted: "interrupted", StartedAt: now, EndedAt: now}})
	select {
	case out := <-done:
		if out != nil {
			t.Fatalf("answered %s", out)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the hook still waits")
	}
	time.Sleep(50 * time.Millisecond)
	l.mu.Lock()
	n := len(l.pending)
	l.mu.Unlock()
	if n != 0 || liveState(l) != proto.StateIdle {
		t.Fatalf("pending %d state %s", n, liveState(l))
	}
}

// Once Codex's rollout tells its turns, the screen going from working to
// idle is no turn done: the rollout's end says so, with the reply. A
// screen read idle mid-turn keeps the session working.
func TestCodexScreenNoDoubleDone(t *testing.T) {
	_, l, rec := newTurnLive(t)
	t.Cleanup(func() {
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.menuCheck != nil {
			l.menuCheck.Stop()
		}
	})
	working := func() {
		l.watchAgentScreen([]byte("\x1b[2J\x1b[H• Working (3s • esc to interrupt)\r\n"))
		time.Sleep(agentSettle + 200*time.Millisecond)
	}
	idle := func() {
		l.watchAgentScreen([]byte("\x1b[2J\x1b[H• ok\r\n\r\n› Ask Codex to do anything\r\n"))
		time.Sleep(agentSettle + 200*time.Millisecond)
	}
	l.mu.Lock()
	l.codexTurns = true
	l.codex.Turn = agents.CodexTurn{ID: "t1", Active: true, StartedAt: time.Now()}
	l.mu.Unlock()
	working()
	if liveState(l) != proto.StateWorking {
		t.Fatalf("working: %s", liveState(l))
	}
	idle()
	if liveState(l) != proto.StateWorking {
		t.Fatalf("idle on screen mid-turn: %s", liveState(l))
	}
	l.mu.Lock()
	l.codex.Turn.Active = false
	l.mu.Unlock()
	working()
	idle()
	if liveState(l) != proto.StateIdle {
		t.Fatalf("idle: %s", liveState(l))
	}
	// A turn an earlier run left unfinished (a thread resumed) is over.
	l.mu.Lock()
	l.codex.Turn = agents.CodexTurn{ID: "t0", Active: true, StartedAt: l.startedAt.Add(-time.Hour)}
	l.mu.Unlock()
	working()
	idle()
	if liveState(l) != proto.StateIdle {
		t.Fatalf("idle after an old turn: %s", liveState(l))
	}
	for _, a := range rec.alerts() {
		if a.kind == proto.AlertDone {
			t.Fatalf("done from the screen: %+v", rec.alerts())
		}
	}

	// Before the rollout tells any turn, the screen still does.
	l.mu.Lock()
	l.codexTurns = false
	l.mu.Unlock()
	working()
	idle()
	if got := rec.alerts(); len(got) != 1 || got[0].kind != proto.AlertDone {
		t.Fatalf("from the screen alone: %+v", got)
	}
}

// Codex's SessionStart hook names the thread it is on: the session
// follows it, and remembers it to resume it by. Claude Code's id is left
// alone, and the hook's permission mode is not taken.
func TestCodexSessionStartHookSwitches(t *testing.T) {
	m, l, _ := newCodexWatchLive(t, "old-thread")
	l.mu.Lock()
	l.claudeID = "claude-id"
	l.mode = "acceptEdits"
	l.mu.Unlock()
	paths := cxPut(t, cxParent)
	ctx := context.Background()
	l.hook(ctx, "SessionStart", hooks.Payload{
		SessionID: cxParentID, TranscriptPath: paths[0], Source: "startup", PermissionMode: "bypassPermissions",
	}, nil)
	l.mu.Lock()
	transcript, claudeID, mode := l.transcript, l.claudeID, l.mode
	l.mu.Unlock()
	if transcript != paths[0] || claudeID != "claude-id" || mode != "acceptEdits" {
		t.Fatalf("transcript %s claudeID %s mode %s", transcript, claudeID, mode)
	}
	s, _ := m.store.Session("c1")
	if s.AgentSession != cxParentID || s.AgentTranscript != paths[0] || s.ClaudeID != "" {
		t.Fatalf("stored %+v", s)
	}
	waitUntil(t, "the thread's timeline", func() bool { return len(l.snapshot()) > 0 })
	if liveState(l) != proto.StateIdle {
		t.Fatalf("state %s", liveState(l))
	}

	// A subagent's thread is not the session's.
	child := cxPut(t, cxChild)
	l.hook(ctx, "SessionStart", hooks.Payload{SessionID: cxChildID, TranscriptPath: child[0], Source: "startup"}, nil)
	l.mu.Lock()
	transcript = l.transcript
	l.mu.Unlock()
	if transcript != paths[0] {
		t.Fatalf("followed a subagent: %s", transcript)
	}

	// /new: a thread whose rollout is written a moment later.
	dir := filepath.Dir(paths[0])
	next := filepath.Join(dir, cxBase)
	l.hook(ctx, "SessionStart", hooks.Payload{SessionID: cxChainID, TranscriptPath: next, Source: "clear"}, nil)
	l.mu.Lock()
	transcript = l.transcript
	l.mu.Unlock()
	if transcript != paths[0] {
		t.Fatalf("followed before it was written: %s", transcript)
	}
	if s, _ := m.store.Session("c1"); s.AgentSession != cxParentID {
		t.Fatalf("stored before it was written: %s", s.AgentSession)
	}
	cxPut(t, cxBase)
	waitUntil(t, "the new thread", func() bool {
		s, _ := m.store.Session("c1")
		return s.AgentSession == cxChainID && s.AgentTranscript == next
	})
	l.mu.Lock()
	transcript = l.transcript
	l.mu.Unlock()
	if transcript != next {
		t.Fatalf("transcript %s", transcript)
	}
}

// Codex asks its PermissionRequest hook before it draws an approval:
// skipping permissions the answer is yes; otherwise it is a tool request
// for the app, with Codex's own description of it, tied to the command's
// item by its PreToolUse hook.
func TestCodexPermissionHook(t *testing.T) {
	_, l, rec := newTurnLive(t)
	ctx := context.Background()
	input := json.RawMessage(`{"command":"curl -sI https://example.com","description":"Do you want to allow this curl command to access example.com?"}`)
	ask := hooks.Payload{ToolName: "Bash", ToolInput: input, PermissionMode: "default"}

	l.mu.Lock()
	l.mode = "bypassPermissions"
	l.mu.Unlock()
	out := l.hook(ctx, "PermissionRequest", ask, nil)
	if !strings.Contains(string(out), `"behavior":"allow"`) {
		t.Fatalf("bypass: %s", out)
	}

	// Codex's auto-reviewer decides after the hook: not the app's to ask.
	l.mu.Lock()
	l.mode = "auto"
	l.mu.Unlock()
	if out := l.hook(ctx, "PermissionRequest", ask, nil); out != nil {
		t.Fatalf("auto: %s", out)
	}
	l.mu.Lock()
	n := len(l.pending)
	l.mode = "default"
	l.mu.Unlock()
	if n != 0 || len(rec.alerts()) != 0 {
		t.Fatalf("auto asked: %d %+v", n, rec.alerts())
	}
	l.hook(ctx, "PreToolUse", hooks.Payload{ToolName: "Bash", ToolInput: json.RawMessage(`{"command":"curl -sI https://example.com"}`), ToolUseID: "exec-93f5"}, nil)
	done := make(chan []byte, 1)
	go func() { done <- l.hook(ctx, "PermissionRequest", ask, nil) }()
	waitUntil(t, "the request", func() bool {
		l.mu.Lock()
		defer l.mu.Unlock()
		return len(l.order) == 1
	})
	l.mu.Lock()
	req := l.pending[l.order[0]].req
	l.mu.Unlock()
	var in struct{ Command, Description string }
	_ = json.Unmarshal(req.Input, &in)
	if req.Kind != "tool" || req.ToolName != "Bash" || req.ToolUseID != "exec-93f5" ||
		in.Command != "curl -sI https://example.com" || !strings.HasPrefix(in.Description, "Do you want") {
		t.Fatalf("request %+v", req)
	}
	if got := rec.alerts(); len(got) != 1 || got[0].kind != proto.AlertPermission || got[0].detail != "Bash: curl -sI https://example.com" {
		t.Fatalf("alerts %+v", got)
	}
	if liveState(l) != proto.StateWaiting {
		t.Fatalf("state %s", liveState(l))
	}
	if err := l.respond(proto.PermissionRespondParams{SessionID: "c1", RequestID: req.RequestID, Behavior: "allow"}); err != nil {
		t.Fatal(err)
	}
	select {
	case out := <-done:
		if !strings.Contains(string(out), `"behavior":"allow"`) || !strings.Contains(string(out), `"hookEventName":"PermissionRequest"`) {
			t.Fatalf("answer %s", out)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no answer")
	}

	// Switched to skipping permissions while one waits: answered yes.
	go func() { done <- l.hook(ctx, "PermissionRequest", ask, nil) }()
	waitUntil(t, "the second request", func() bool {
		l.mu.Lock()
		defer l.mu.Unlock()
		return len(l.order) == 1
	})
	l.answerToolRequests()
	select {
	case out := <-done:
		if !strings.Contains(string(out), `"behavior":"allow"`) {
			t.Fatalf("answer %s", out)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("not answered")
	}
}

// A menu on another agent's screen is pushed as that agent's.
func TestMenuAlertWording(t *testing.T) {
	_, l, rec := newTurnLive(t)
	l.mu.Lock()
	l.state = proto.StateWorking
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H" +
		"  $ curl -sI https://example.com\r\n\r\n" +
		"› 1. Yes, proceed (y)\r\n" +
		"  2. Yes, and don't ask again for commands that start with `curl -sI https://example.com` (p)\r\n" +
		"  3. No, and tell Codex what to do differently (esc)\r\n\r\n" +
		"  Press enter to confirm or esc to cancel\r\n"))
	l.mu.Unlock()
	l.checkMenu()
	rec.mu.Lock()
	pushes := append([]string(nil), rec.pushes...)
	rec.mu.Unlock()
	if len(pushes) != 1 || pushes[0] != "Codex is waiting for a choice." {
		t.Fatalf("pushes %q", pushes)
	}
	if l.title() != "t" {
		t.Fatalf("title %q", l.title())
	}
	// No session stored: the agent's name.
	l2 := &live{m: l.m, id: "gone", agent: l.agent}
	if l2.title() != "Codex" {
		t.Fatalf("fallback title %q", l2.title())
	}
	l3 := &live{m: l.m, id: "gone"}
	if l3.title() != "Claude Code" {
		t.Fatalf("Claude Code's fallback title %q", l3.title())
	}
}

func gitRun(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"}, args...)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v: %s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

// Another agent's worktree is made where claude -w makes its own, on its
// branch; made once, and made again from its branch when it is gone. A
// start whose worktree cannot be made fails.
func TestEnsureAgentWorktree(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	proj := t.TempDir()
	gitRun(t, proj, "init", "-q")
	if err := os.WriteFile(filepath.Join(proj, "a.txt"), []byte("a\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	gitRun(t, proj, "add", "a.txt")
	gitRun(t, proj, "commit", "-q", "-m", "first")

	path, err := ensureAgentWorktree(proj, "x")
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(proj, ".claude", "worktrees", "x"); path != want {
		t.Fatalf("path %s, want %s", path, want)
	}
	if b := gitRun(t, path, "rev-parse", "--abbrev-ref", "HEAD"); b != "worktree-x" {
		t.Fatalf("branch %s", b)
	}
	if _, err := os.Stat(filepath.Join(path, "a.txt")); err != nil {
		t.Fatal(err)
	}
	again, err := ensureAgentWorktree(proj, "x")
	if err != nil || again != path {
		t.Fatalf("again: %s %v", again, err)
	}
	// Removed (the session deleted), its branch left: made from it.
	gitRun(t, proj, "worktree", "remove", "--force", path)
	if again, err = ensureAgentWorktree(proj, "x"); err != nil || again != path {
		t.Fatalf("from its branch: %s %v", again, err)
	}
	if b := gitRun(t, path, "rev-parse", "--abbrev-ref", "HEAD"); b != "worktree-x" {
		t.Fatalf("branch %s", b)
	}
	// Its folder deleted by hand, still registered with git: made again.
	if err := os.RemoveAll(path); err != nil {
		t.Fatal(err)
	}
	if again, err = ensureAgentWorktree(proj, "x"); err != nil || again != path {
		t.Fatalf("after its folder went: %s %v", again, err)
	}
	if _, err := os.Stat(filepath.Join(path, "a.txt")); err != nil {
		t.Fatal(err)
	}
	if _, err := ensureAgentWorktree(proj, "../x"); err == nil {
		t.Fatal("a name with a slash")
	}
	if _, err := ensureAgentWorktree(t.TempDir(), "y"); err == nil {
		t.Fatal("not a git repository")
	}

	// A start whose worktree cannot be made fails, without falling back
	// to the project's own checkout.
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "codex"), []byte("#!/bin/sh\necho 'codex-cli 0.172.0'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	gone := filepath.Join(t.TempDir(), "gone")
	if err := st.PutProject(store.Project{ID: "p1", Path: gone}); err != nil {
		t.Fatal(err)
	}
	s := store.Session{ID: "w1", Agent: "codex", ProjectID: "p1", Cwd: gone, WantWorktree: true, Worktree: "z"}
	if err := st.PutSession(s); err != nil {
		t.Fatal(err)
	}
	m := &Manager{store: st, n: &turnRecorder{codexRecorder: &codexRecorder{}}, lives: map[string]*live{}, seqs: map[string]seqCache{}}
	err = m.launchAgent(s, "")
	if err == nil || !strings.Contains(err.Error(), "worktree") {
		t.Fatalf("launch: %v", err)
	}
	if m.get("w1") != nil {
		t.Fatal("running")
	}
	if got, _ := st.Session("w1"); got.WorktreePath != "" || got.Cwd != gone {
		t.Fatalf("stored %+v", got)
	}

	// Named from the first prompt when it was left for later.
	if err := st.PutProject(store.Project{ID: "p2", Path: proj}); err != nil {
		t.Fatal(err)
	}
	s2 := store.Session{ID: "w2", Agent: "codex", ProjectID: "p2", Cwd: proj, WantWorktree: true}
	if err := st.PutSession(s2); err != nil {
		t.Fatal(err)
	}
	got, err := m.agentWorktree(s2, "Fix the login bug")
	if err != nil {
		t.Fatal(err)
	}
	if got.Worktree == "" || got.WorktreePath != filepath.Join(proj, ".claude", "worktrees", got.Worktree) || got.Cwd != got.WorktreePath {
		t.Fatalf("session %+v", got)
	}
	if stored, _ := st.Session("w2"); stored.Worktree != got.Worktree || stored.WorktreePath != got.WorktreePath || stored.Cwd != got.WorktreePath {
		t.Fatalf("stored %+v", stored)
	}
}
