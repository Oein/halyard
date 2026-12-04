package session

import (
	"context"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// newClaudeLive is a working Claude Code session with no process: its
// keys go to a fake terminal.
func newClaudeLive(t *testing.T) (*live, *fakeTTY) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	s := store.Session{ID: "q1", Title: "t", Started: true}
	if err := st.PutSession(s); err != nil {
		t.Fatal(err)
	}
	m := &Manager{store: st, n: &stateRecorder{}, lives: map[string]*live{}, seqs: map[string]seqCache{}}
	l := newLive(m, s, "")
	l.state = proto.StateWorking
	tty := &fakeTTY{}
	l.tty = tty
	l.markReady()
	m.lives[s.ID] = l
	return l, tty
}

// Taking one message out of the queue takes them all back into the input
// box, empties it, and types the others again in their order.
func TestDropQueued(t *testing.T) {
	l, tty := newClaudeLive(t)
	ctx := context.Background()
	queue := []string{"first", "second\ntwo lines", "third"}
	for _, q := range queue {
		l.onEvents(ctx, []proto.Event{{Kind: proto.KindQueued, Text: q}})
	}
	tty.onKey = func(k string) {
		if k != "up" {
			return
		}
		var evs []proto.Event
		for _, q := range queue {
			evs = append(evs, proto.Event{Kind: proto.KindUnqueued, Text: q, Input: proto.PoppedAll})
		}
		go l.onEvents(ctx, evs)
	}
	if err := l.dropQueued("second\ntwo lines"); err != nil {
		t.Fatal(err)
	}
	if got := tty.gotKeys(); !slices.Equal(got, []string{"up"}) {
		t.Fatalf("keys %v", got)
	}
	w := strings.Join(tty.got(), "")
	clear := strings.Repeat("\x15\x7f", 2+4)
	if want := clear + "first\r" + "third\r"; w != want {
		t.Fatalf("typed %q, want %q", w, want)
	}
}

// With nothing taken back (the box held text typed at the terminal), the
// box is left alone.
func TestDropQueuedNotPopped(t *testing.T) {
	l, tty := newClaudeLive(t)
	l.onEvents(context.Background(), []proto.Event{{Kind: proto.KindQueued, Text: "first"}})
	defer func(d time.Duration) { popWait = d }(popWait)
	popWait = 100 * time.Millisecond
	if err := l.dropQueued("first"); err == nil {
		t.Fatal("no error")
	}
	if w := tty.got(); len(w) != 0 {
		t.Fatalf("typed %q", w)
	}
	if err := l.dropQueued("gone"); err == nil {
		t.Fatal("no error for a message not queued")
	}
	l.state = proto.StateIdle
	if err := l.dropQueued("first"); err == nil {
		t.Fatal("no error while idle")
	}
}
