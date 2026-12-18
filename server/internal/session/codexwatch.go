package session

import (
	"errors"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// While Codex runs, sailboat follows what its rollout alone does not tell:
// a rewind goes on in a new file (a segment, agents/codex_meta.go), its
// subagents run in rollouts of their own, and it names the thread in
// session_index.jsonl.

// codexWatch is what watchCodex keeps between its ticks.
type codexWatch struct {
	children  agents.CodexChildCache
	indexMod  time.Time
	titleAt   time.Time
	titleSeen string
}

// codexTitleEvery is how often Codex's names for its threads are looked
// at.
const codexTitleEvery = 5 * time.Second

// watchCodex follows a running Codex's thread until it exits.
func (l *live) watchCodex() {
	var w codexWatch
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-l.procDone():
			return
		case <-tick.C:
		}
		l.codexTick(&w)
	}
}

// codexTick looks once at what watchCodex follows.
func (l *live) codexTick(w *codexWatch) {
	s, err := l.m.store.Session(l.id)
	if err != nil {
		return
	}
	l.checkCodexSegment(s)
	l.updateCodexAgents(&w.children)
	if time.Since(w.titleAt) >= codexTitleEvery {
		w.titleAt = time.Now()
		l.checkCodexTitle(s, w)
	}
}

// checkCodexSegment follows the thread's newest file: a rewind's segment
// written since.
func (l *live) checkCodexSegment(s store.Session) {
	if s.AgentSession == "" {
		return
	}
	l.mu.Lock()
	cur := l.transcript
	l.mu.Unlock()
	if cur == "" {
		return // none yet: findAgentTranscript looks
	}
	if p := agents.CodexNewerFile(s.AgentSession, cur); p != "" {
		l.switchCodexTranscript(s.AgentSession, p)
	}
}

// switchCodexTranscript follows Codex's thread id in the file at path
// instead: a newer one of the thread's (a rewind's segment), or another
// thread's. The conversation is read again from its start, under a new
// TranscriptID, which has the apps fetch it again.
func (l *live) switchCodexTranscript(id, path string) {
	s, err := l.m.store.Session(l.id)
	if err != nil {
		return
	}
	l.mu.Lock()
	if l.state == proto.StateExited || path == l.transcript ||
		id == s.AgentSession && l.transcript != "" && filepath.Base(path) <= filepath.Base(l.transcript) {
		// Exited: the tail is stopped for good (wait), and must stay so.
		l.mu.Unlock()
		return
	}
	l.transcript = path
	l.events = nil
	l.leaf = ""
	l.startTailLocked()
	l.mu.Unlock()
	log.Printf("session %s: %s conversation %s (%s)", l.id, l.agent.Name, id, path)
	if _, err := l.m.store.UpdateSession(l.id, func(x *store.Session) {
		x.AgentSession, x.AgentTranscript = id, path
	}); err != nil {
		log.Printf("session %s: %v", l.id, err)
	}
	l.broadcast()
}

// updateCodexAgents lists Codex's subagents for the apps: those its
// rollout tells, with what their own rollouts tell.
func (l *live) updateCodexAgents(cache *agents.CodexChildCache) {
	l.mu.Lock()
	all := append([]agents.CodexAgent(nil), l.codex.Agents...)
	l.mu.Unlock()
	var list []proto.AgentInfo
	for _, a := range all {
		info := cache.Info(a)
		last := info.UpdatedAt
		if last.IsZero() {
			last = info.StartedAt
		}
		// Codex (or sailboat) was started again since: it went with the run.
		if info.Running && last.Before(l.startedAt) {
			info.Running = false
		}
		list = append(list, info)
	}
	l.mu.Lock()
	changed := !reflect.DeepEqual(list, l.agents)
	if changed {
		l.agents = list
	}
	l.mu.Unlock()
	if changed {
		l.broadcastSoon()
	}
}

// checkCodexTitle names the session as Codex names its thread, unless
// the user named it.
func (l *live) checkCodexTitle(s store.Session, w *codexWatch) {
	fi, err := os.Stat(agents.CodexIndexPath())
	if err != nil || s.AgentSession == "" || fi.ModTime().Equal(w.indexMod) {
		return
	}
	w.indexMod = fi.ModTime()
	name := agents.CodexThreadName(s.AgentSession)
	if name == "" || name == w.titleSeen {
		return
	}
	w.titleSeen = name
	l.setTitle(name)
}

// setTitle names the session as its agent did, unless the user named it.
func (l *live) setTitle(title string) {
	changed := false
	if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) {
		if !s.TitleSet && s.Title != title {
			s.Title, changed = title, true
		}
	}); err == nil && changed {
		l.broadcast()
	}
}

// codexThreadID: what a Codex thread's id looks like (a UUID).
var codexThreadID = regexp.MustCompile(`^[0-9A-Fa-f-]{8,64}$`)

// codexAgent returns one of a Codex session's subagents with its
// timeline: its own rollout, without the copy of the parent's history it
// starts with.
func (m *Manager) codexAgent(s store.Session, agentID string) (proto.SessionAgentResult, error) {
	if !codexThreadID.MatchString(agentID) {
		return proto.SessionAgentResult{}, ErrNotFound
	}
	l := m.get(s.ID)
	var known *agents.CodexAgent
	if l != nil {
		l.mu.Lock()
		for _, a := range l.codex.Agents {
			if a.ThreadID == agentID {
				a := a
				known = &a
			}
		}
		l.mu.Unlock()
	}
	info, evs, meta, err := agents.CodexChild(agentID, known, m.readCodexAgent)
	if errors.Is(err, os.ErrNotExist) {
		return proto.SessionAgentResult{}, ErrNotFound
	}
	// Only this session's own (its subagents', and theirs).
	if s.AgentSession == "" || meta.ParentThreadID != s.AgentSession && meta.SessionID != s.AgentSession {
		return proto.SessionAgentResult{}, ErrNotFound
	}
	if l != nil {
		l.mu.Lock()
		for _, a := range l.agents {
			if a.ID == agentID {
				info = a
			}
		}
		l.mu.Unlock()
	} else {
		info.Running = false
	}
	evs, _ = claude.Active(evs, "")
	if evs == nil {
		evs = []proto.Event{}
	}
	return proto.SessionAgentResult{Agent: info, Events: evs}, err
}
