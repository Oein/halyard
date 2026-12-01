package session

import (
	"context"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

type stateRecorder struct {
	Notifier
	mu     sync.Mutex
	states []proto.SessionInfo
}

func (r *stateRecorder) SessionEvents(string, []proto.Event) {}
func (r *stateRecorder) SessionState(info proto.SessionInfo) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.states = append(r.states, info)
}

func (r *stateRecorder) last(t *testing.T) proto.SessionInfo {
	t.Helper()
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.states) == 0 {
		t.Fatal("no state sent")
	}
	return r.states[len(r.states)-1]
}

// Ultracode shows as Claude Code turns it in this run; a transcript it
// resumes does not turn it on.
func TestUltracodeFromTranscript(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "s1", Title: "t"}); err != nil {
		t.Fatal(err)
	}
	rec := &stateRecorder{}
	start := time.Now()
	l := &live{m: &Manager{store: st, n: rec}, id: "s1", startedAt: start}
	ctx := context.Background()

	// From the resumed transcript, before this run: not on.
	l.onEvents(ctx, []proto.Event{{Kind: proto.KindUltracode, Text: "on", Time: start.Add(-time.Hour)}})
	if l.info(store.Session{ID: "s1"}).Ultracode {
		t.Fatal("an earlier run's ultracode counted")
	}

	l.onEvents(ctx, []proto.Event{{Kind: proto.KindUltracode, Text: "on", Time: start.Add(time.Second)}})
	if !rec.last(t).Ultracode {
		t.Fatal("turned on: not sent")
	}
	l.onEvents(ctx, []proto.Event{{Kind: proto.KindUltracode, Text: "off", Time: start.Add(2 * time.Second)}})
	if rec.last(t).Ultracode {
		t.Fatal("turned off: not sent")
	}
}
