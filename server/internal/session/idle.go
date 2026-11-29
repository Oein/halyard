package session

import (
	"log"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// Sessions left idle have their Claude stopped after the time the owner
// set (store.IdleStopMinutes), freeing its memory; the next message
// starts it again where it was. Only a session with nothing under way is
// idle: anything Claude still runs, or might be serving, keeps it up.

// idleEvery is how often sessions are looked at.
const idleEvery = 30 * time.Second

func (m *Manager) watchIdle() {
	tick := time.NewTicker(idleEvery)
	defer tick.Stop()
	for range tick.C {
		m.StopIdle(time.Now())
	}
}

// StopIdle stops the sessions idle past the owner's limit, as of now.
func (m *Manager) StopIdle(now time.Time) {
	minutes := m.store.IdleStopMinutes()
	if minutes <= 0 {
		return
	}
	limit := time.Duration(minutes) * time.Minute
	m.mu.Lock()
	lives := make([]*live, 0, len(m.lives))
	for _, l := range m.lives {
		lives = append(lives, l)
	}
	m.mu.Unlock()
	for _, l := range lives {
		why, since := l.idleSince()
		if why != "" || now.Sub(since) < limit {
			continue
		}
		log.Printf("session %s: idle for %s; stopping Claude", l.id, now.Sub(since).Round(time.Second))
		if _, err := m.store.UpdateSession(l.id, func(s *store.Session) { s.IdleStopped = true }); err != nil {
			log.Printf("session %s: %v", l.id, err)
			continue
		}
		l.proc.Stop()
	}
}

// touch marks the session in use: a message, a key, typing in its terminal.
func (l *live) touch() {
	l.mu.Lock()
	l.activeAt = time.Now()
	l.mu.Unlock()
}

// idleSince says what keeps the session busy (why), or, when nothing does,
// since when it has been idle. Busy: Claude working, starting or waiting
// on an answer; a subagent, a background task or a workflow run under way;
// a "!" command or /btw going; a rewind; a port it shares (stopping Claude
// would stop that server too).
func (l *live) idleSince() (why string, since time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	switch {
	case l.state != proto.StateIdle:
		return "state " + l.state, time.Time{}
	case len(l.pending) > 0:
		return "a question", time.Time{}
	case l.shell != nil:
		return "a ! command", time.Time{}
	case l.btw != nil:
		return "/btw", time.Time{}
	case l.rewinding:
		return "a rewind", time.Time{}
	case len(l.ports) > 0:
		return "a shared port", time.Time{}
	}
	for _, a := range l.agents {
		if a.Running {
			return "a subagent", time.Time{}
		}
	}
	for _, t := range l.tasks {
		if t.Running {
			return "a background task", time.Time{}
		}
	}
	for _, w := range l.workflows {
		if w.Running {
			return "a workflow", time.Time{}
		}
	}
	since = l.activeAt
	if since.Before(l.startedAt) {
		since = l.startedAt
	}
	return "", since
}
