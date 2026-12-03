package session

import (
	"context"
	"encoding/json"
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

const testCodexModels = `{"models":[
 {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Fast, go-to model.","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"}],"visibility":"list","context_window":500000,"service_tiers":[{"id":"priority","name":"Fast"}]},
 {"slug":"gpt-reserve","display_name":"GPT-Reserve","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium"}],"visibility":"hide"},
 {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","description":"Fast and affordable.","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"}],"visibility":"list"}
]}`

// codexRecorder hears what a Codex session tells the apps.
type codexRecorder struct {
	Notifier
	mu    sync.Mutex
	usage [][]proto.AgentUsage
	asked []proto.PermissionRequest
}

func (r *codexRecorder) SessionState(proto.SessionInfo)            {}
func (r *codexRecorder) PermissionResolved(string, string, string) {}
func (r *codexRecorder) Alert(string, string, string, string)      {}
func (r *codexRecorder) Permission(req proto.PermissionRequest) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.asked = append(r.asked, req)
}
func (r *codexRecorder) UsageChanged(u []proto.AgentUsage) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.usage = append(r.usage, u)
}

// fakeTTY records what sailboat types; onWrite runs after each write, onKey
// after each key.
type fakeTTY struct {
	mu      sync.Mutex
	writes  []string
	keys    []string
	onWrite func(string)
	onKey   func(string)
}

func (f *fakeTTY) Write(b []byte) error {
	f.mu.Lock()
	f.writes = append(f.writes, string(b))
	fn := f.onWrite
	f.mu.Unlock()
	if fn != nil {
		fn(string(b))
	}
	return nil
}
func (f *fakeTTY) Key(k string) error {
	f.mu.Lock()
	f.keys = append(f.keys, k)
	fn := f.onKey
	f.mu.Unlock()
	if fn != nil {
		fn(k)
	}
	return nil
}
func (f *fakeTTY) gotKeys() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.keys...)
}
func (f *fakeTTY) got() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.writes...)
}

// newCodexLive is a running Codex session with no process: its screen,
// its keys and its rollout's state are the test's.
func newCodexLive(t *testing.T) (*Manager, *live, *codexRecorder, *fakeTTY) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	if err := os.WriteFile(filepath.Join(home, "models_cache.json"), []byte(testCodexModels), 0o600); err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	s := store.Session{ID: "c1", Title: "t", Agent: "codex", Started: true}
	if err := st.PutSession(s); err != nil {
		t.Fatal(err)
	}
	rec := &codexRecorder{}
	m := &Manager{store: st, n: rec, lives: map[string]*live{}, seqs: map[string]seqCache{}}
	l := newLive(m, s, "")
	l.agent, _ = agents.Find("codex")
	l.term = vt10x.New(vt10x.WithSize(100, 16))
	l.state = proto.StateIdle
	l.transcript = filepath.Join(home, "rollout.jsonl")
	l.streamTimer = time.NewTimer(time.Hour)
	l.streamTimer.Stop()
	tty := &fakeTTY{}
	l.tty = tty
	l.markReady()
	m.lives[s.ID] = l
	t.Cleanup(func() {
		l.mu.Lock()
		if l.stateTimer != nil {
			l.stateTimer.Stop()
		}
		l.mu.Unlock()
	})
	return m, l, rec, tty
}

// codexScreen draws Codex's input box (text as written, escapes and
// all) and its footer.
func codexScreen(l *live, box, footer string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = l.term.Write(l.dim.Rewrite([]byte("\x1b[2J\x1b[H• Hello\r\n\r\n" + box + "\r\n" + footer + "\r\n")))
}

func TestCodexStatusSynth(t *testing.T) {
	m, l, _, _ := newCodexLive(t)
	l.applyCodexState(context.Background(), agents.CodexState{
		Model: "gpt-6.2-sol", ServiceTier: "default", SettingsSeq: 1,
		Context: &agents.CodexContext{Used: 18796, Window: 475000, Total: 166219},
	})
	var status struct {
		Model struct {
			ID          string `json:"id"`
			DisplayName string `json:"display_name"`
		} `json:"model"`
		Context struct {
			Used    float64 `json:"used_percentage"`
			Size    int64   `json:"context_window_size"`
			Current int64   `json:"current_tokens"`
			Total   int64   `json:"total_tokens"`
		} `json:"context_window"`
		Effort string `json:"effort"`
	}
	l.mu.Lock()
	raw := l.status
	l.mu.Unlock()
	if err := json.Unmarshal(raw, &status); err != nil {
		t.Fatal(err)
	}
	if status.Model.DisplayName != "GPT-6.2-Sol" || status.Context.Size != 475000 || status.Context.Current != 18796 ||
		status.Context.Total != 166219 || status.Context.Used < 1.3 || status.Context.Used > 1.6 {
		t.Fatalf("status %s", raw)
	}
	info, err := m.Info("c1")
	if err != nil {
		t.Fatal(err)
	}
	if info.Model != "gpt-6.2-sol" || info.Effort != "auto" || len(info.Models) != 2 || len(info.Efforts) != 7 || info.Efforts[0] != "auto" {
		t.Fatalf("info model %q effort %q models %d efforts %v", info.Model, info.Effort, len(info.Models), info.Efforts)
	}
	l.applyCodexState(context.Background(), agents.CodexState{Model: "gpt-6-luna", Effort: "high"})
	info, _ = m.Info("c1")
	if info.Model != "gpt-6-luna" || info.Effort != "high" || len(info.Efforts) != 4 {
		t.Fatalf("info model %q effort %q efforts %v", info.Model, info.Effort, info.Efforts)
	}
	l.mu.Lock()
	raw = l.status
	l.mu.Unlock()
	if strings.Contains(string(raw), "context_window") {
		t.Fatalf("a context with none known: %s", raw)
	}
	// A replaced tail's state is let go.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	l.applyCodexState(ctx, agents.CodexState{Model: "gpt-6.2-sol"})
	if info, _ := m.Info("c1"); info.Model != "gpt-6-luna" {
		t.Fatalf("an old tail's state taken: %q", info.Model)
	}
}

func TestCodexRateLimitsToUsage(t *testing.T) {
	m, l, rec, _ := newCodexLive(t)
	limits := func(at time.Time) *agents.CodexRateLimits {
		return &agents.CodexRateLimits{PlanType: "promax", At: at,
			Primary:   &agents.CodexWindow{UsedPercent: 79, WindowMinutes: 10080, ResetsAt: 1796284918},
			Secondary: &agents.CodexWindow{UsedPercent: 140, WindowMinutes: 300}}
	}
	// An old rollout's limits: not shown.
	l.applyCodexState(context.Background(), agents.CodexState{Model: "gpt-6.2-sol", RateLimits: limits(time.Now().Add(-time.Hour))})
	if len(rec.usage) != 0 || len(m.usageList()) != 0 {
		t.Fatalf("stale limits shown: %+v", rec.usage)
	}
	l.applyCodexState(context.Background(), agents.CodexState{Model: "gpt-6.2-sol", RateLimits: limits(time.Now())})
	if len(rec.usage) != 1 {
		t.Fatalf("usage told %d times", len(rec.usage))
	}
	u := rec.usage[0][0]
	if u.Agent != "codex" || u.Plan != "promax" || len(u.Windows) != 2 || u.Windows[0].Minutes != 10080 || u.Windows[0].UsedPercent != 79 ||
		u.Windows[0].ResetsAt.Unix() != 1796284918 || u.Windows[1].UsedPercent != 100 || !u.Windows[1].ResetsAt.IsZero() {
		t.Fatalf("usage %+v", u)
	}
}

func TestCodexComposerText(t *testing.T) {
	_, l, _, _ := newCodexLive(t)
	text := func() string {
		l.mu.Lock()
		defer l.mu.Unlock()
		return agents.CodexComposerText(l.term)
	}
	codexScreen(l, "› ", "  GPT-6.2-Sol default · /w")
	if got := text(); got != "" {
		t.Fatalf("empty box: %q", got)
	}
	codexScreen(l, "› \x1b[2mAsk Codex to do anything\x1b[0m", "  GPT-6.2-Sol default · /w")
	if got := text(); got != "" {
		t.Fatalf("placeholder: %q", got)
	}
	codexScreen(l, "› /model 한글", "  GPT-6.2-Sol default · /w")
	if got := text(); got != "/model 한글" {
		t.Fatalf("typed: %q", got)
	}
	if name, effort, ok := agents.CodexFooter(l.term.String()); !ok || name != "GPT-6.2-Sol" || effort != "" {
		t.Fatalf("footer %q %q %v", name, effort, ok)
	}
	l.mu.Lock()
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H  $ ls\r\n\r\n" +
		"› 1. Yes, proceed (y)\r\n" +
		"  2. No, and tell Codex what to do differently (esc)\r\n\r\n" +
		"  Press enter to confirm or esc to cancel\r\n"))
	l.mu.Unlock()
	if got := text(); got != "" {
		t.Fatalf("a menu read as the box: %q", got)
	}
}

// waitWrites waits until sailboat has typed n things.
func waitWrites(t *testing.T, tty *fakeTTY, n int) {
	t.Helper()
	for end := time.Now().Add(3 * time.Second); len(tty.got()) < n; time.Sleep(10 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("writes %q", tty.got())
		}
	}
}

func TestSetEffortCodexDrives(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexScreen(l, "› \x1b[2mAsk Codex to do anything\x1b[0m", "  GPT-6.2-Sol default · /w")
	l.codex = agents.CodexState{Model: "gpt-6.2-sol", SettingsSeq: 3}
	go func() {
		waitWrites(t, tty, 2)
		l.mu.Lock()
		st := l.codex
		l.mu.Unlock()
		st.Effort, st.SettingsSeq = "high", st.SettingsSeq+1
		l.storeCodexState(st)
	}()
	info, err := m.SetEffort("c1", "high")
	if err != nil {
		t.Fatal(err)
	}
	if w := tty.got(); len(w) != 2 || w[0] != "\x1b[200~/model --reasoning=high\x1b[201~" || w[1] != "\r" {
		t.Fatalf("writes %q", w)
	}
	if s, _ := m.store.Session("c1"); s.Effort != "high" || info.Effort != "high" {
		t.Fatalf("stored %q, info %q", s.Effort, info.Effort)
	}
	// Already at it: nothing typed.
	if _, err := m.SetEffort("c1", "high"); err != nil || len(tty.got()) != 2 {
		t.Fatalf("again: %v %q", err, tty.got())
	}
	// A level the model does not take.
	l.codex.Model = "gpt-6-luna"
	if _, err := m.SetEffort("c1", "ultra"); err == nil {
		t.Fatal("ultra for a model without it")
	}
}

// Before its first turn Codex has no rollout: its footer confirms.
func TestSetEffortCodexBeforeRollout(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	l.transcript = ""
	codexScreen(l, "› ", "  GPT-6.2-Sol default · /w")
	tty.onWrite = func(s string) {
		if s == "\r" {
			go codexScreen(l, "› ", "  GPT-6.2-Sol xhigh · /w")
		}
	}
	info, err := m.SetEffort("c1", "xhigh")
	if err != nil {
		t.Fatal(err)
	}
	if info.Effort != "xhigh" || info.Model != "gpt-6.2-sol" {
		t.Fatalf("info %q %q", info.Model, info.Effort)
	}
}

func TestCodexDriveRefusesTypedText(t *testing.T) {
	_, l, _, tty := newCodexLive(t)
	codexScreen(l, "› half a thought", "  GPT-6.2-Sol default · /w")
	err := l.codexDrive("/model --reasoning=high", func(agents.CodexState) bool { return true }, time.Second)
	if err == nil || !strings.Contains(err.Error(), "입력창") || len(tty.got()) != 0 {
		t.Fatalf("err %v, writes %q", err, tty.got())
	}
	// One at a time.
	l.driving = true
	codexScreen(l, "› ", "  GPT-6.2-Sol default · /w")
	if err := l.codexDrive("/model", func(agents.CodexState) bool { return true }, time.Second); err == nil || len(tty.got()) != 0 {
		t.Fatalf("a second drive: %v", err)
	}
	l.driving = false
	// Unconfirmed: an error once the time is up.
	if err := l.codexDrive("/model --reasoning=high", func(agents.CodexState) bool { return true }, 500*time.Millisecond); err == nil {
		t.Fatal("no confirmation, no error")
	}
}

func TestSetModelCodex(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexScreen(l, "› ", "  GPT-6.2-Sol xhigh · /w")
	l.codex = agents.CodexState{Model: "gpt-6.2-sol", Effort: "xhigh", SettingsSeq: 1}
	go func() {
		waitWrites(t, tty, 2)
		l.mu.Lock()
		st := l.codex
		l.mu.Unlock()
		st.Model, st.Effort, st.SettingsSeq = "gpt-6-luna", "medium", 2
		l.storeCodexState(st)
	}()
	// xhigh is not Luna's: its default instead.
	info, err := m.SetModel("c1", "gpt-6-luna", "")
	if err != nil {
		t.Fatal(err)
	}
	if w := tty.got(); len(w) != 2 || w[0] != "\x1b[200~/model gpt-6-luna --reasoning=medium\x1b[201~" {
		t.Fatalf("writes %q", w)
	}
	if s, _ := m.store.Session("c1"); s.Model != "gpt-6-luna" || info.Model != "gpt-6-luna" || info.Effort != "medium" {
		t.Fatalf("stored %q, info %q %q", s.Model, info.Model, info.Effort)
	}
	// The model and effort it has already: nothing typed, no wait for a
	// confirmation Codex would not write.
	if _, err := m.SetModel("c1", "gpt-6-luna", "medium"); err != nil {
		t.Fatal(err)
	}
	if w := tty.got(); len(w) != 2 {
		t.Fatalf("writes for no change %q", w)
	}
	if _, err := m.SetModel("c1", "gpt-9", ""); err == nil {
		t.Fatal("a model Codex does not list")
	}
	// Stopped: kept for the next start.
	delete(m.lives, "c1")
	if _, err := m.SetModel("c1", "gpt-6.2-sol", "high"); err != nil {
		t.Fatal(err)
	}
	if s, _ := m.store.Session("c1"); s.Model != "gpt-6.2-sol" || s.Effort != "high" {
		t.Fatalf("stored %q %q", s.Model, s.Effort)
	}
	// Luna takes no ultra: its default at the next start.
	if _, err := m.SetEffort("c1", "ultra"); err != nil {
		t.Fatal(err)
	}
	if _, err := m.SetModel("c1", "gpt-6-luna", ""); err != nil {
		t.Fatal(err)
	}
	if s, _ := m.store.Session("c1"); s.Model != "gpt-6-luna" || s.Effort != "" {
		t.Fatalf("stored %q %q", s.Model, s.Effort)
	}
}

// A menu on screen while sailboat types a command is sailboat's own doing.
func TestDrivingHidesMenu(t *testing.T) {
	_, l, rec, _ := newCodexLive(t)
	l.driving = true
	l.mode = "bypassPermissions" // not answered either
	l.mu.Lock()
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H  $ ls\r\n\r\n" +
		"› 1. Yes, proceed (y)\r\n" +
		"  2. No, and tell Codex what to do differently (esc)\r\n\r\n" +
		"  Press enter to confirm or esc to cancel\r\n"))
	l.mu.Unlock()
	l.checkMenu()
	if len(rec.asked) != 0 || len(l.pending) != 0 {
		t.Fatalf("asked %+v", rec.asked)
	}
	if claude.ParseMenu(l.term.String()) == nil {
		t.Fatal("no menu on screen")
	}
}
