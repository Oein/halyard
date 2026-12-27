package session

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
	"remotecl/server/internal/vt10x"
)

// The agents package's real rollouts (trimmed): a thread with two
// subagents and the first one's own; a thread rewound twice.
const (
	cxParent = "rollout-2026-12-01T16-39-56-01a2327a-2afc-7070-9f36-a6d8684943bf.jsonl"
	cxChild  = "rollout-2026-12-01T16-42-39-01a2327c-a54d-7072-a4d5-8a8d8c33bebc.jsonl"
	cxBase   = "rollout-2026-12-01T18-19-09-01a232d4-ff21-70e1-a200-1f8e1418d81c.jsonl"
	cxSeg1   = "rollout-2026-12-01T18-20-12-01a232d4-ff21-70e1-a200-1f8e1418d81c_01a232d5-f5ac-7550-8af5-8c431525fc45.jsonl"
	cxSeg2   = "rollout-2026-12-01T18-20-37-01a232d4-ff21-70e1-a200-1f8e1418d81c_01a232d6-5843-7e33-a5dd-1617d54252b4.jsonl"

	cxParentID = "01a2327a-2afc-7070-9f36-a6d8684943bf"
	cxChildID  = "01a2327c-a54d-7072-a4d5-8a8d8c33bebc"
	cxChainID  = "01a232d4-ff21-70e1-a200-1f8e1418d81c"
)

func cxFixture(name string) string { return filepath.Join("..", "agents", "testdata", "codex", name) }

// cxPut writes fixtures into CODEX_HOME's day folder.
func cxPut(t *testing.T, names ...string) []string {
	t.Helper()
	dir := filepath.Join(os.Getenv("CODEX_HOME"), "sessions", "2026", "12", "01")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, n := range names {
		b, err := os.ReadFile(cxFixture(n))
		if err != nil {
			t.Fatal(err)
		}
		p := filepath.Join(dir, n)
		if err := os.WriteFile(p, b, 0o644); err != nil {
			t.Fatal(err)
		}
		out = append(out, p)
	}
	return out
}

// cxEvents hears the events a session tells the apps.
type cxEvents struct {
	*codexRecorder
	mu     sync.Mutex
	states []proto.SessionInfo
}

func (r *cxEvents) SessionEvents(string, []proto.Event) {}
func (r *cxEvents) SessionState(info proto.SessionInfo) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.states = append(r.states, info)
}

func newCodexWatchLive(t *testing.T, agentSession string) (*Manager, *live, *fakeTTY) {
	t.Helper()
	m, l, rec, tty := newCodexLive(t)
	m.n = &cxEvents{codexRecorder: rec}
	if _, err := m.store.UpdateSession("c1", func(s *store.Session) { s.AgentSession = agentSession }); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		l.mu.Lock()
		cancel, done := l.tailCancel, l.tailDone
		l.mu.Unlock()
		if cancel != nil {
			cancel()
			<-done
		}
	})
	return m, l, tty
}

func waitUntil(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatalf("timed out waiting for %s", what)
}

func prompts(l *live) string {
	var out []string
	for _, e := range l.snapshot() {
		if e.Kind == proto.KindUser {
			out = append(out, strings.TrimPrefix(e.Text, "Reply with just the word: "))
		}
	}
	return strings.Join(out, ",")
}

func TestCodexAgentsList(t *testing.T) {
	_, l, _ := newCodexWatchLive(t, cxParentID)
	paths := cxPut(t, cxChild)
	soon := time.Now().Add(time.Minute)
	_ = os.Chtimes(paths[0], soon, soon)
	started := time.Now()
	l.applyCodexState(context.Background(), agents.CodexState{Agents: []agents.CodexAgent{
		{ThreadID: cxChildID, Path: "/root/counter", CallID: "call_2aa5", Status: agents.CodexAgentRunning, StartedAt: started},
		{ThreadID: "01a2327c-ae13-7293-a92d-5628c34fda96", Path: "/root/lister", CallID: "call_bd6c", Status: agents.CodexAgentCompleted, StartedAt: started},
	}})
	var cache agents.CodexChildCache
	l.updateCodexAgents(&cache)
	l.mu.Lock()
	list := append([]proto.AgentInfo(nil), l.agents...)
	l.mu.Unlock()
	if len(list) != 2 {
		t.Fatalf("agents %+v", list)
	}
	a := list[0]
	if a.ID != cxChildID || a.Type != "Banach" || a.Description != "counter" || a.ToolUseID != "call_2aa5" || !a.Running ||
		a.Tools != 1 || a.Activity != "`wc -l a.txt` reported 1 line." || a.UpdatedAt.IsZero() {
		t.Fatalf("counter %+v", a)
	}
	// One without a rollout yet: named by its path.
	if b := list[1]; b.Type != "subagent" || b.Description != "lister" || b.Running || b.ToolUseID != "call_bd6c" {
		t.Fatalf("lister %+v", b)
	}
	if !l.agentsRunning() {
		t.Fatal("none running")
	}
	// From an earlier run (sailboat or Codex started again since): not running.
	old := l.startedAt.Add(-time.Hour)
	_ = os.Chtimes(paths[0], old, old)
	l.updateCodexAgents(&cache)
	l.mu.Lock()
	running := l.agents[0].Running
	l.mu.Unlock()
	if running {
		t.Fatal("an earlier run's agent still running")
	}
}

func TestCodexSegmentSwitch(t *testing.T) {
	m, l, _ := newCodexWatchLive(t, cxChainID)
	paths := cxPut(t, cxBase, cxSeg1)
	l.mu.Lock()
	l.transcript = paths[1]
	l.startTailLocked()
	l.mu.Unlock()
	waitUntil(t, "the first segment", func() bool { return prompts(l) == "one,four" })
	info, _ := m.Info("c1")
	if info.TranscriptID != cxSeg1 {
		t.Fatalf("transcript id %q", info.TranscriptID)
	}
	var w codexWatch
	l.codexTick(&w)
	if l.transcript != paths[1] {
		t.Fatal("switched with nothing newer")
	}
	seg2 := cxPut(t, cxSeg2)[0]
	l.codexTick(&w)
	l.mu.Lock()
	now := l.transcript
	l.mu.Unlock()
	if now != seg2 {
		t.Fatalf("following %s", now)
	}
	waitUntil(t, "the second segment", func() bool { return prompts(l) == "one,five" })
	info, _ = m.Info("c1")
	if info.TranscriptID != cxSeg2 {
		t.Fatalf("transcript id %q", info.TranscriptID)
	}
	if s, _ := m.store.Session("c1"); s.AgentTranscript != seg2 {
		t.Fatalf("stored %q", s.AgentTranscript)
	}
	// Stopped: read the same way.
	delete(m.lives, "c1")
	evs, err := m.Events("c1", 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, e := range evs {
		if e.Kind == proto.KindUser {
			got = append(got, e.Text)
		}
	}
	if strings.Join(got, "|") != "Reply with just the word: one|Reply with just the word: five" {
		t.Fatalf("stopped %v", got)
	}
	if info, _ := m.Info("c1"); info.TranscriptID != cxSeg2 || info.LastSeq != evs[len(evs)-1].Seq {
		t.Fatalf("stopped info %q %d", info.TranscriptID, info.LastSeq)
	}
}

func TestCodexTitle(t *testing.T) {
	m, l, _ := newCodexWatchLive(t, cxParentID)
	idx := filepath.Join(os.Getenv("CODEX_HOME"), "session_index.jsonl")
	_ = os.WriteFile(idx, []byte(`{"id":"`+cxParentID+`","thread_name":"Run parallel file checks"}`+"\n"), 0o644)
	var w codexWatch
	l.codexTick(&w)
	if s, _ := m.store.Session("c1"); s.Title != "Run parallel file checks" {
		t.Fatalf("title %q", s.Title)
	}
	// Named by the user: left be.
	_, _ = m.store.UpdateSession("c1", func(s *store.Session) { s.Title, s.TitleSet = "Mine", true })
	_ = os.WriteFile(idx, []byte(`{"id":"`+cxParentID+`","thread_name":"Another"}`+"\n"), 0o644)
	later := time.Now().Add(time.Minute)
	_ = os.Chtimes(idx, later, later)
	w.titleAt = time.Time{}
	l.codexTick(&w)
	if s, _ := m.store.Session("c1"); s.Title != "Mine" {
		t.Fatalf("title %q", s.Title)
	}
}

func TestRewindOtherAgentRefused(t *testing.T) {
	m, l, _, _ := newCodexLive(t)
	if _, err := m.Rewind("c1", "x", claude.RestoreCode); err == nil || !strings.Contains(err.Error(), "코드") {
		t.Fatalf("codex code rewind: %v", err)
	}
	if _, err := m.Rewind("c1", "x", claude.RestoreBoth); err == nil {
		t.Fatal("codex code-and-conversation rewind")
	}
	l.agent, _ = agents.Find("antigravity")
	if _, err := m.Rewind("c1", "x", claude.RestoreConversation); err == nil || err.Error() != "이 에이전트는 되감기를 지원하지 않습니다" {
		t.Fatalf("antigravity: %v", err)
	}
}

func TestCodexAgentEndpoint(t *testing.T) {
	m, l, _ := newCodexWatchLive(t, cxParentID)
	cxPut(t, cxParent, cxChild)
	l.applyCodexState(context.Background(), agents.CodexState{Agents: []agents.CodexAgent{
		{ThreadID: cxChildID, Path: "/root/counter", CallID: "call_2aa5", Status: agents.CodexAgentCompleted},
	}})
	var cache agents.CodexChildCache
	l.updateCodexAgents(&cache)
	r, err := m.Agent("c1", cxChildID)
	if err != nil {
		t.Fatal(err)
	}
	if r.Agent.Type != "Banach" || r.Agent.ToolUseID != "call_2aa5" || len(r.Events) == 0 || r.Events[0].Text != "작업: /root/counter" {
		t.Fatalf("agent %+v events %+v", r.Agent, r.Events)
	}
	bash := false
	for _, e := range r.Events {
		if strings.Contains(e.Text, "Do these steps") {
			t.Fatalf("the parent's history: %+v", e)
		}
		bash = bash || e.ToolName == "Bash"
	}
	if !bash {
		t.Fatal("no Bash call")
	}
	// Stopped: from its rollout alone.
	delete(m.lives, "c1")
	r, err = m.Agent("c1", cxChildID)
	if err != nil || r.Agent.Running || r.Agent.Description != "counter" || r.Agent.Type != "Banach" || r.Agent.Model != "gpt-6.2-sol" {
		t.Fatalf("stopped %+v %v", r.Agent, err)
	}
	if _, err := m.Agent("c1", cxParentID); err != ErrNotFound {
		t.Fatalf("the parent as an agent: %v", err)
	}
	if _, err := m.Agent("c1", "../x"); err != ErrNotFound {
		t.Fatalf("a bad id: %v", err)
	}
	// Another session's thread's agents are not this one's.
	_, _ = m.store.UpdateSession("c1", func(s *store.Session) { s.AgentSession = cxChainID })
	if _, err := m.Agent("c1", cxChildID); err != ErrNotFound {
		t.Fatalf("another thread's agent: %v", err)
	}
}

// drawAnsi draws a screen tmux captured (escapes and all) on the
// session's terminal.
func drawAnsi(t *testing.T, l *live, name string, edit func(string) string) {
	t.Helper()
	b, err := os.ReadFile(cxFixture(name))
	if err != nil {
		t.Fatal(err)
	}
	s := strings.ReplaceAll(strings.TrimRight(string(b), "\n"), "\n", "\r\n")
	if edit != nil {
		s = edit(s)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = l.term.Write(l.dim.Rewrite([]byte("\x1b[2J\x1b[H" + s)))
}

// The app's rewind drives Codex's own (screens captured from a real run):
// Esc Esc, ← once to "two", ↵, the prompt taken out of Codex's input box,
// and the segment Codex writes then followed.
func TestCodexRewindDrives(t *testing.T) {
	m, l, tty := newCodexWatchLive(t, cxChainID)
	paths := cxPut(t, cxBase)
	l.mu.Lock()
	l.term = vt10x.New(vt10x.WithSize(120, 40))
	l.transcript = paths[0]
	l.startTailLocked()
	l.mu.Unlock()
	waitUntil(t, "the thread", func() bool { return prompts(l) == "one,two,three" })
	main := func(s string) string {
		// The main view: no browser, nothing chosen.
		s = strings.ReplaceAll(s, "\x1b[0;7m", "\x1b[0m")
		i := strings.LastIndex(s, "\r\n")
		return s[:i]
	}
	drawAnsi(t, l, "backtrack-bt0.ansi", main)
	escs := 0
	tty.onKey = func(k string) {
		switch k {
		case "esc":
			if escs++; escs == 2 {
				drawAnsi(t, l, "backtrack-bt0.ansi", nil)
			}
		case "left":
			drawAnsi(t, l, "backtrack-bt1.ansi", nil)
		case "enter":
			cxPut(t, cxSeg1)
			drawAnsi(t, l, "backtrack-bt2.ansi", nil)
		case "ctrl-c":
			drawAnsi(t, l, "backtrack-bt2.ansi", func(s string) string {
				return strings.Replace(s, "\x1b[1m›\x1b[0m Reply with just the word: two", "\x1b[1m›\x1b[0;2m Ask Codex to do anything\x1b[0m", 1)
			})
		}
	}
	var two string
	for _, e := range l.snapshot() {
		if e.Kind == proto.KindUser && strings.HasSuffix(e.Text, "two") {
			two = e.UUID
		}
	}
	text, err := m.Rewind("c1", two, claude.RestoreConversation)
	if err != nil {
		t.Fatalf("rewind: %v (keys %v)", err, tty.gotKeys())
	}
	if text != "Reply with just the word: two" {
		t.Fatalf("prompt %q", text)
	}
	if got := strings.Join(tty.gotKeys(), " "); got != "esc esc left enter ctrl-c" {
		t.Fatalf("keys %q", got)
	}
	l.mu.Lock()
	now, rewinding := l.transcript, l.rewinding
	l.mu.Unlock()
	if filepath.Base(now) != cxSeg1 || rewinding {
		t.Fatalf("following %s (rewinding %v)", now, rewinding)
	}
	waitUntil(t, "the segment", func() bool { return prompts(l) == "one,four" })
}

// A prompt Codex's browser does not show as wanted: nothing is rewound,
// and the browser is closed.
func TestCodexRewindMismatch(t *testing.T) {
	m, l, tty := newCodexWatchLive(t, cxChainID)
	paths := cxPut(t, cxBase)
	l.mu.Lock()
	l.term = vt10x.New(vt10x.WithSize(120, 40))
	l.transcript = paths[0]
	l.startTailLocked()
	l.mu.Unlock()
	waitUntil(t, "the thread", func() bool { return prompts(l) == "one,two,three" })
	escs := 0
	tty.onKey = func(k string) {
		switch k {
		case "esc":
			escs++
			if escs == 2 {
				drawAnsi(t, l, "backtrack-bt0.ansi", nil)
			} else if escs > 2 {
				drawAnsi(t, l, "backtrack-bt2.ansi", nil)
			}
		case "left":
			// Not moved.
		}
	}
	var one string
	for _, e := range l.snapshot() {
		if e.Kind == proto.KindUser && strings.HasSuffix(e.Text, "one") {
			one = e.UUID
		}
	}
	if _, err := m.Rewind("c1", one, claude.RestoreConversation); err == nil {
		t.Fatal("rewound to another prompt")
	}
	keys := tty.gotKeys()
	if keys[len(keys)-1] != "esc" || strings.Contains(strings.Join(keys, " "), "enter") {
		t.Fatalf("keys %v", keys)
	}
}

func TestCodexHistoryImport(t *testing.T) {
	m, _, _ := newCodexWatchLive(t, "")
	t.Setenv("CLAUDE_CONFIG_DIR", t.TempDir())
	cxPut(t, cxParent, cxChild, cxBase, cxSeg1, cxSeg2)
	if err := m.store.PutProject(store.Project{ID: "p1", Name: "w", Path: "/work"}); err != nil {
		t.Fatal(err)
	}
	h, err := m.History("p1")
	if err != nil {
		t.Fatal(err)
	}
	if len(h) != 2 || h[0].Agent != "codex" || h[1].Agent != "codex" || h[0].Known {
		t.Fatalf("history %+v", h)
	}
	var chain proto.HistoryEntry
	for _, e := range h {
		if e.ClaudeSessionID == cxChainID {
			chain = e
		}
	}
	if filepath.Base(chain.Path) != cxSeg2 || chain.Title != "Reply with just the word: one" {
		t.Fatalf("rewound thread %+v", chain)
	}
	info, err := m.Import(proto.SessionImportParams{ProjectID: "p1", ClaudeSessionID: cxChainID, Agent: "codex"})
	if err != nil {
		t.Fatal(err)
	}
	s, _ := m.store.Session(info.ID)
	if s.Agent != "codex" || s.AgentSession != cxChainID || filepath.Base(s.AgentTranscript) != cxSeg2 || !s.Started || s.Cwd != "/work" {
		t.Fatalf("imported %+v", s)
	}
	if info.TranscriptID != cxSeg2 || info.LastSeq == 0 {
		t.Fatalf("info %+v", info)
	}
	again, err := m.Import(proto.SessionImportParams{ProjectID: "p1", ClaudeSessionID: cxChainID, Agent: "codex"})
	if err != nil || again.ID != info.ID {
		t.Fatalf("imported twice: %v %s", err, again.ID)
	}
	if h, _ := m.History("p1"); !h[0].Known && !h[1].Known {
		t.Fatalf("not known after import: %+v", h)
	}
	if _, err := m.Import(proto.SessionImportParams{ProjectID: "p1", ClaudeSessionID: cxChildID, Agent: "codex"}); err == nil {
		t.Fatal("a subagent imported")
	}
	// Another folder's thread is not this project's.
	if err := m.store.PutProject(store.Project{ID: "p2", Name: "x", Path: "/elsewhere"}); err != nil {
		t.Fatal(err)
	}
	if _, err := m.Import(proto.SessionImportParams{ProjectID: "p2", ClaudeSessionID: cxParentID, Agent: "codex"}); err == nil {
		t.Fatal("another folder's thread imported")
	}
}
