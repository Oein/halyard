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
