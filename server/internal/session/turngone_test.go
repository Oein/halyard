package session

import (
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
	"remotecl/server/internal/vt10x"
)

// A prompt sent and dropped before any reply leaves no Stop hook: the
// screen showing the prompt and no turn for a while makes it idle; a turn
// on screen (its spinner's "esc to interrupt") keeps it working.
func TestTurnGoneOnScreen(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "c1", Title: "t"}); err != nil {
		t.Fatal(err)
	}
	rec := &stateRecorder{}
	l := newLive(&Manager{store: st, n: rec}, store.Session{ID: "c1"}, "")
	l.term = vt10x.New(vt10x.WithSize(80, 12))
	draw := func(s string) {
		l.mu.Lock()
		_, _ = l.term.Write([]byte("\x1b[2J\x1b[H" + s))
		l.mu.Unlock()
	}

	// Working, with the turn on screen: stays working.
	l.state = proto.StateWorking
	draw("✻ Cogitating… (12s · ↓ 1.2k tokens · esc to interrupt)\r\n────\r\n❯ \r\n────\r\n")
	l.mu.Lock()
	gone := l.turnGoneLocked(l.term.String())
	l.mu.Unlock()
	if gone {
		t.Fatal("a turn on screen counted as gone")
	}

	// A narrow terminal cuts the hint off: the spinner line still counts.
	draw("✻ Cogitating… (12s · ↓ 1.2k\r\n────\r\n❯ \r\n────\r\n")
	l.mu.Lock()
	gone = l.turnGoneLocked(l.term.String())
	l.mu.Unlock()
	if gone {
		t.Fatal("a spinner cut short counted as gone")
	}

	// The turn done, the message put back in the input: gone, once nothing
	// has happened for a while.
	draw("✻ Cogitated for 2m 3s · done 8:01 AM\r\n────\r\n❯ 빌드 어떻게 됨?\r\n────\r\n")
	l.mu.Lock()
	gone = l.turnGoneLocked(l.term.String())
	l.activeAt = time.Now().Add(-time.Minute)
	l.mu.Unlock()
	if !gone {
		t.Fatal("no turn on screen, not seen")
	}
	l.confirmTurnGone()
	if l.state != proto.StateIdle || rec.last(t).State != proto.StateIdle {
		t.Fatalf("state %s", l.state)
	}

	// Something just happened (a hook, the transcript): not yet.
	l.state = proto.StateWorking
	l.activeAt = time.Now()
	l.confirmTurnGone()
	if l.state != proto.StateWorking {
		t.Fatal("went idle right after activity")
	}
	// A request waiting for an answer is not a finished turn.
	l.activeAt = time.Now().Add(-time.Minute)
	l.pending["r1"] = &pending{}
	l.confirmTurnGone()
	if l.state != proto.StateWorking {
		t.Fatal("went idle with a request pending")
	}
}
