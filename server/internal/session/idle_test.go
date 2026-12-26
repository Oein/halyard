package session

import (
	"testing"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

func TestIdleExitNotificationFollowsCleanup(t *testing.T) {
	l, _ := newClaudeLive(t)
	rec := l.m.n.(*stateRecorder)
	if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) { s.IdleStopped = true }); err != nil {
		t.Fatal(err)
	}
	// Simulate a pending status update firing while wait drains the tail.
	l.state = proto.StateExited
	l.broadcast()
	if len(rec.states) != 0 {
		t.Fatal("client saw an exit before the next input could relaunch the session")
	}
	l.m.exited(l)
	if info := rec.last(t); !info.IdleStopped || info.State != proto.StateExited || l.m.get(l.id) != nil {
		t.Fatalf("missing final exit after cleanup: %+v", info)
	}
	// A stray update from the old process must not mark a later run exited.
	l.broadcast()
	if len(rec.states) != 1 {
		t.Fatalf("sent %d exit notifications", len(rec.states))
	}
}
