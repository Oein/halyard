package session

import (
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
	"remotecl/server/internal/vt10x"
)

// Codex's approval on its screen becomes a menu the app can answer.
func TestAgentApprovalIsAMenu(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "x1", Title: "t", Agent: "codex"}); err != nil {
		t.Fatal(err)
	}
	rec := &permRecorder{}
	l := newLive(&Manager{store: st, n: rec}, store.Session{ID: "x1", Agent: "codex"}, "")
	l.agent, _ = agents.Find("codex")
	l.term = vt10x.New(vt10x.WithSize(100, 16))
	l.state = proto.StateWorking
	// The reply streaming off the screen is Claude Code's; no process here.
	l.streamTimer = time.NewTimer(time.Hour)
	l.streamTimer.Stop()
	_, _ = l.term.Write([]byte("\x1b[2J\x1b[H" +
		"  $ gh repo view Oein/slyder-android --json nameWithOwner\r\n\r\n" +
		"› 1. Yes, proceed (y)\r\n" +
		"  2. Yes, and don't ask again for commands that start with `gh repo view` (p)\r\n" +
		"  3. No, and tell Codex what to do differently (esc)\r\n\r\n" +
		"  Press enter to confirm or esc to cancel\r\n"))
	l.checkMenu()
	if rec.count() != 1 || rec.asked[0].Kind != "menu" {
		t.Fatalf("asked %+v", rec.asked)
	}
	if l.state != proto.StateWaiting {
		t.Fatalf("state %s", l.state)
	}
	if !approvalMenu(l.screenMenuLocked()) {
		t.Fatal("not taken for an approval")
	}
}

func TestCodexThreadConflictRecovery(t *testing.T) {
	_, l, rec, tty := newCodexLive(t)
	codexScreen(l, "  This conversation is open in\r\n  another app",
		"  Close it there and press R to continue here.\r\n\r\n  r retry  f fork  ←/esc command center")
	l.checkAgentScreen()
	if len(rec.asked) != 1 || l.state != proto.StateWaiting {
		t.Fatalf("requests %+v, state %s", rec.asked, l.state)
	}
	r := proto.PermissionRespondParams{RequestID: rec.asked[0].RequestID, Behavior: "allow"}
	if err := l.agentInput("hello"); err != errWaitingAnswer {
		t.Fatalf("input during conflict: %v", err)
	}
	for i := 1; i <= 3; i++ {
		r.Option = i
		if err := l.respond(r); err != nil {
			t.Fatal(err)
		}
	}
	if writes, keys := tty.got(), tty.gotKeys(); len(writes) != 2 || writes[0] != "r" || writes[1] != "f" ||
		len(keys) != 1 || keys[0] != "esc" {
		t.Fatalf("wrote %q, keys %q", writes, keys)
	}

	codexScreen(l, "› ", "")
	if err := l.respond(r); err == nil {
		t.Fatal("accepted a stale recovery action")
	}
	l.checkAgentScreen()
	if len(l.pending) != 0 || l.state != proto.StateIdle {
		t.Fatalf("pending %d, state %s", len(l.pending), l.state)
	}
}
