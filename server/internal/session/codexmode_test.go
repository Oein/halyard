package session

import (
	"context"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

const codexFooterLine = "  GPT-6.2-Sol default · /w"

// codexHistory draws Codex's history lines over its empty input box.
func codexHistory(l *live, lines ...string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H" + strings.Join(append([]string{"• Hello"}, lines...), "\r\n") +
		"\r\n\r\n› \r\n" + codexFooterLine + "\r\n"))
}

// codexAsking draws Codex's full access confirmation.
func codexAsking(l *live) {
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H• Hello\r\n\r\n" +
		"  Enable full access?\r\n" +
		"  When Codex runs with full access, it can edit any file on your computer.\r\n\r\n" +
		"› 1. Yes, continue anyway  Apply full access for this session\r\n" +
		"  2. Cancel                Go back without enabling full access\r\n\r\n" +
		"  enter select · esc back\r\n"))
}

var (
	codexAsk     = agents.CodexState{Model: "gpt-6.2-sol", ApprovalPolicy: "on-request", ApprovalsReviewer: "user", PermissionProfile: ":workspace", Collab: "default", SettingsSeq: 2}
	codexAutoRev = agents.CodexState{Model: "gpt-6.2-sol", ApprovalPolicy: "on-request", ApprovalsReviewer: "auto_review", PermissionProfile: ":workspace", Collab: "default", SettingsSeq: 3}
)

// settle waits for checkMenu, run once a drive ends.
func settle() { time.Sleep(150 * time.Millisecond) }

func storedMode(t *testing.T, m *Manager) string {
	t.Helper()
	s, err := m.store.Session("c1")
	if err != nil {
		t.Fatal(err)
	}
	return s.PermissionMode
}

func TestCodexSetModeBypass(t *testing.T) {
	m, l, rec, tty := newCodexLive(t)
	codexHistory(l)
	l.mode, l.codex = "default", codexAsk
	tty.onWrite = func(s string) {
		switch s {
		case "\r":
			go codexAsking(l)
		case "1":
			go func() {
				codexHistory(l, "• Permission selection requested: Full Access")
				st := codexAsk
				st.PermissionProfile, st.ApprovalPolicy, st.SettingsSeq = ":danger-full-access", "never", st.SettingsSeq+1
				l.applyCodexState(context.Background(), st)
			}()
		}
	}
	if err := m.SetMode("c1", "bypassPermissions"); err != nil {
		t.Fatal(err)
	}
	w := tty.got()
	if len(w) < 3 || w[0] != "\x1b[200~/permissions :danger-full-access\x1b[201~" || w[1] != "\r" || w[2] != "1" {
		t.Fatalf("writes %q", w)
	}
	settle()
	if l.currentMode() != "bypassPermissions" || storedMode(t, m) != "bypassPermissions" {
		t.Fatalf("mode %q stored %q", l.currentMode(), storedMode(t, m))
	}
	if len(rec.asked) != 0 {
		t.Fatalf("asked %+v", rec.asked)
	}
	ones := 0
	for _, x := range tty.got() {
		if x == "1" {
			ones++
		}
	}
	if ones != 1 {
		t.Fatalf("answered %d times: %q", ones, tty.got())
	}
}

func TestCodexSetModeAuto(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexHistory(l)
	l.mode, l.codex = "default", codexAsk
	tty.onWrite = func(s string) {
		if s == "\r" {
			go l.applyCodexState(context.Background(), codexAutoRev)
		}
	}
	if err := m.SetMode("c1", "auto"); err != nil {
		t.Fatal(err)
	}
	if w := tty.got(); len(w) < 2 || w[0] != "\x1b[200~/permissions :approve-for-me\x1b[201~" {
		t.Fatalf("writes %q", w)
	}
	if info, _ := m.Info("c1"); info.PermissionMode != "auto" || storedMode(t, m) != "auto" {
		t.Fatalf("info %q stored %q", info.PermissionMode, storedMode(t, m))
	}
}

// Before its first turn Codex writes no rollout: its history line confirms.
func TestCodexSetModeBeforeRollout(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	l.transcript = ""
	codexHistory(l, "• Permission selection requested: Read Only")
	l.mode = "default"
	tty.onWrite = func(s string) {
		if s == "\r" {
			go codexHistory(l, "• Permission selection requested: Read Only", "• Permission selection requested: Approve for me")
		}
	}
	if err := m.SetMode("c1", "auto"); err != nil {
		t.Fatal(err)
	}
	if l.currentMode() != "auto" || storedMode(t, m) != "auto" {
		t.Fatalf("mode %q", l.currentMode())
	}
}

func TestCodexSetModeSameProfile(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexHistory(l)
	l.mode, l.codex = "default", codexAsk
	if err := m.SetMode("c1", "acceptEdits"); err != nil {
		t.Fatal(err)
	}
	if len(tty.got()) != 0 || len(tty.gotKeys()) != 0 {
		t.Fatalf("typed %q %q", tty.got(), tty.gotKeys())
	}
	if l.currentMode() != "acceptEdits" || storedMode(t, m) != "acceptEdits" {
		t.Fatalf("mode %q stored %q", l.currentMode(), storedMode(t, m))
	}
	// The state read back keeps it: Codex does not tell the two apart.
	st := codexAsk
	st.Context = &agents.CodexContext{Used: 1, Window: 100000}
	l.applyCodexState(context.Background(), st)
	if l.currentMode() != "acceptEdits" {
		t.Fatalf("read back as %q", l.currentMode())
	}
}

func TestCodexSetModeLeavesPlanCollab(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexHistory(l)
	planned := codexAutoRev
	planned.Collab = "plan"
	l.mode, l.codex = "plan", planned
	tty.onKey = func(k string) {
		if k == "shift-tab" {
			go func() {
				st := planned
				st.Collab, st.SettingsSeq = "default", st.SettingsSeq+1
				l.applyCodexState(context.Background(), st)
			}()
		}
	}
	tty.onWrite = func(s string) {
		if s == "\r" {
			go func() {
				st := codexAsk
				st.SettingsSeq = planned.SettingsSeq + 2
				l.applyCodexState(context.Background(), st)
			}()
		}
	}
	if err := m.SetMode("c1", "default"); err != nil {
		t.Fatal(err)
	}
	if k := tty.gotKeys(); len(k) != 1 || k[0] != "shift-tab" {
		t.Fatalf("keys %q", k)
	}
	if w := tty.got(); len(w) < 1 || w[0] != "\x1b[200~/permissions :workspace\x1b[201~" {
		t.Fatalf("writes %q", w)
	}
	if l.currentMode() != "default" || storedMode(t, m) != "default" {
		t.Fatalf("mode %q", l.currentMode())
	}

	// Plan, left for the profile it has already: no /permissions, whose
	// unchanged selection Codex would not confirm.
	_, l2, _, tty2 := newCodexLive(t)
	codexHistory(l2)
	planned2 := codexAutoRev
	planned2.Collab = "plan"
	l2.mode, l2.codex = "plan", planned2
	tty2.onKey = func(string) {
		go func() {
			st := planned2
			st.Collab, st.SettingsSeq = "default", st.SettingsSeq+1
			l2.applyCodexState(context.Background(), st)
		}()
	}
	if err := l2.codexSetMode("auto"); err != nil {
		t.Fatal(err)
	}
	if len(tty2.got()) != 0 || l2.currentMode() != "auto" {
		t.Fatalf("writes %q mode %q", tty2.got(), l2.currentMode())
	}
}

func TestCodexSetModeUnavailable(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	// An old refusal on the screen is not this one's.
	codexHistory(l, "■ Unknown permission profile `:x`. Run `/permissions` to see available profiles.")
	l.mode, l.codex = "default", codexAsk
	defer func(d time.Duration) { codexModeTimeout = d }(codexModeTimeout)
	codexModeTimeout = 600 * time.Millisecond
	if err := l.codexSetMode("auto"); err == nil {
		t.Fatal("no confirmation, no error")
	} else if strings.Contains(err.Error(), "Unknown") {
		t.Fatalf("an old line taken: %v", err)
	}
	tty.mu.Lock()
	tty.writes = nil
	tty.onWrite = func(s string) {
		if s == "\r" {
			go codexHistory(l, "■ Unknown permission profile `:x`. Run `/permissions` to see available profiles.",
				"■ Approve for me is unavailable. Run `/permissions` to see available profiles.")
		}
	}
	tty.mu.Unlock()
	start := time.Now()
	err := m.SetMode("c1", "auto")
	if err == nil || !strings.Contains(err.Error(), "Approve for me is unavailable. Run `/permissions` to see available profiles.") {
		t.Fatalf("err %v", err)
	}
	if time.Since(start) > 3*time.Second {
		t.Fatal("waited for the timeout")
	}
	if l.currentMode() != "default" || storedMode(t, m) == "auto" {
		t.Fatalf("mode %q stored %q", l.currentMode(), storedMode(t, m))
	}
}

func TestCodexSetModeComposerBusy(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexScreen(l, "› half a thought", codexFooterLine)
	l.mode, l.codex = "default", codexAsk
	if err := m.SetMode("c1", "bypassPermissions"); err == nil || !strings.Contains(err.Error(), "입력창") {
		t.Fatalf("err %v", err)
	}
	if len(tty.got()) != 0 || l.currentMode() != "default" {
		t.Fatalf("writes %q mode %q", tty.got(), l.currentMode())
	}
	if err := m.SetMode("c1", "nonsense"); err == nil {
		t.Fatal("an unknown mode")
	}
}

func TestCodexModeReadback(t *testing.T) {
	m, l, _, _ := newCodexLive(t)
	l.mode = "default"
	l.applyCodexState(context.Background(), codexAutoRev)
	if l.currentMode() != "auto" || storedMode(t, m) != "auto" {
		t.Fatalf("mode %q stored %q", l.currentMode(), storedMode(t, m))
	}
	if info, _ := m.Info("c1"); info.PermissionMode != "auto" {
		t.Fatalf("info %q", info.PermissionMode)
	}
	// Shift+Tab to Plan in the terminal.
	st := codexAutoRev
	st.Collab, st.SettingsSeq = "plan", st.SettingsSeq+1
	l.applyCodexState(context.Background(), st)
	if l.currentMode() != "plan" {
		t.Fatalf("mode %q", l.currentMode())
	}
	// A resumed thread's last run's settings, before this run: not read.
	old := codexAsk
	old.PermissionProfile, old.ApprovalPolicy, old.SettingsAt = ":danger-full-access", "never", time.Now().Add(-time.Hour)
	l.applyCodexState(context.Background(), old)
	if l.currentMode() != "plan" || storedMode(t, m) != "plan" {
		t.Fatalf("an old run's mode read: %q", l.currentMode())
	}
}

func TestCommandsByAgent(t *testing.T) {
	m, l, _, _ := newCodexLive(t)
	l.codex.Model = "gpt-6.2-sol"
	has := func(cs []proto.SlashCommand, name string) bool {
		for _, c := range cs {
			if c.Name == name {
				return true
			}
		}
		return false
	}
	cs, err := m.Commands("c1")
	if err != nil || !has(cs, "permissions") || has(cs, "security-review") {
		t.Fatalf("codex: %v %+v", err, cs)
	}
	for _, s := range []struct{ id, agent string }{{"a1", "antigravity"}, {"k1", ""}} {
		if err := m.store.PutSession(store.Session{ID: s.id, Title: "t", Agent: s.agent, Cwd: t.TempDir()}); err != nil {
			t.Fatal(err)
		}
	}
	if cs, err := m.Commands("a1"); err != nil || cs == nil || len(cs) != 0 {
		t.Fatalf("antigravity: %v %+v", err, cs)
	}
	if cs, err := m.Commands("k1"); err != nil || !has(cs, "security-review") || has(cs, "approve") {
		t.Fatalf("claude: %v", err)
	}
}

// Switched to skipping permissions while an approval waits: answered yes
// first, then switched.
func TestCodexSetModeBypassAnswersWaiting(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	l.mode, l.codex = "default", codexAsk
	l.mu.Lock()
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H  $ ls\r\n\r\n" +
		"› 1. Yes, proceed (y)\r\n" +
		"  2. No, and tell Codex what to do differently (esc)\r\n\r\n" +
		"  Press enter to confirm or esc to cancel\r\n"))
	l.mu.Unlock()
	l.checkMenu()
	if len(l.pending) != 1 {
		t.Fatalf("pending %d", len(l.pending))
	}
	tty.onKey = func(k string) {
		if k == "enter" {
			go func() {
				codexHistory(l)
				l.checkMenu()
			}()
		}
	}
	tty.onWrite = func(s string) {
		if s == "\r" {
			go codexAsking(l)
		}
		if s == "1" {
			go func() {
				codexHistory(l, "• Permission selection requested: Full Access")
				st := codexAsk
				st.PermissionProfile, st.ApprovalPolicy, st.SettingsSeq = ":danger-full-access", "never", st.SettingsSeq+1
				l.applyCodexState(context.Background(), st)
			}()
		}
	}
	if err := m.SetMode("c1", "bypassPermissions"); err != nil {
		t.Fatal(err)
	}
	if k := tty.gotKeys(); len(k) != 1 || k[0] != "enter" {
		t.Fatalf("keys %q", k)
	}
	if l.currentMode() != "bypassPermissions" {
		t.Fatalf("mode %q", l.currentMode())
	}
}

// A resumed thread's rollout tells its last run's settings until Codex
// records this run's: not taken for where Codex is now.
func TestCodexSetModeStaleState(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexHistory(l)
	old := codexAsk
	old.PermissionProfile, old.ApprovalPolicy, old.SettingsAt = ":danger-full-access", "never", time.Now().Add(-time.Hour)
	old.Collab = "plan"
	l.mode, l.codex = "default", old
	tty.onWrite = func(s string) {
		if s == "\r" {
			go codexAsking(l)
		}
		if s == "1" {
			go func() {
				st := codexAsk
				st.PermissionProfile, st.ApprovalPolicy, st.SettingsSeq = ":danger-full-access", "never", old.SettingsSeq+1
				st.SettingsAt = time.Now()
				l.applyCodexState(context.Background(), st)
			}()
		}
	}
	if err := m.SetMode("c1", "bypassPermissions"); err != nil {
		t.Fatal(err)
	}
	if w := tty.got(); len(w) < 1 || w[0] != "\x1b[200~/permissions :danger-full-access\x1b[201~" {
		t.Fatalf("writes %q", w)
	}
	if k := tty.gotKeys(); len(k) != 0 {
		t.Fatalf("an old run's Plan left: keys %q", k)
	}
	if l.currentMode() != "bypassPermissions" {
		t.Fatalf("mode %q", l.currentMode())
	}
}

// Started with flags, Codex names no profile: its sandbox tells the mode.
func TestCodexSetModeFlagsSame(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexHistory(l)
	st := codexAsk
	st.PermissionProfile, st.SandboxType = "", "workspace-write"
	l.mode, l.codex = "acceptEdits", st
	if err := m.SetMode("c1", "default"); err != nil {
		t.Fatal(err)
	}
	if len(tty.got()) != 0 || l.currentMode() != "default" {
		t.Fatalf("writes %q mode %q", tty.got(), l.currentMode())
	}
}

// One switch at a time: a second one while the first waits is refused.
func TestCodexSetModeOneAtATime(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexHistory(l)
	l.mode, l.codex = "default", codexAsk
	release := make(chan struct{})
	tty.onWrite = func(s string) {
		if s == "\r" {
			go func() {
				<-release
				l.applyCodexState(context.Background(), codexAutoRev)
			}()
		}
	}
	done := make(chan error, 1)
	go func() { done <- m.SetMode("c1", "auto") }()
	for end := time.Now().Add(2 * time.Second); len(tty.got()) == 0 && time.Now().Before(end); time.Sleep(10 * time.Millisecond) {
	}
	if err := m.SetMode("c1", "bypassPermissions"); err == nil || !strings.Contains(err.Error(), "진행 중") {
		t.Fatalf("second switch: %v", err)
	}
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if l.currentMode() != "auto" {
		t.Fatalf("mode %q", l.currentMode())
	}
}
