package session

import (
	"bytes"
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"remotecl/server/internal/vt10x"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// Sessions of agents other than Claude Code run the same way, in a PTY,
// but without Claude Code's hooks and transcript: the app shows them as
// their terminal, and rcld follows their state from the screen.

// launchAgent starts session s's agent (s.Agent is not Claude Code).
func (m *Manager) launchAgent(s store.Session, firstPrompt string) error {
	a, ok := agents.Find(s.Agent)
	if !ok {
		return fmt.Errorf("unknown agent %q", s.Agent)
	}
	path := a.Path()
	if path == "" {
		return fmt.Errorf("%s is not installed on the server", a.Name)
	}
	var args []string
	switch {
	case s.Started && s.AgentSession != "" && a.Resume != nil:
		args = append(args, a.Resume(s.AgentSession)...)
	case s.Started && a.ID == "codex":
		// The last conversation in this folder (resume looks there by
		// default).
		args = []string{"resume", "--last"}
	}
	if s.Effort != "" && a.ID == "codex" {
		args = append(args, "-c", "model_reasoning_effort="+s.Effort)
	}
	if m.cfg.AutoTrust {
		if err := agents.Trust(a.ID, s.Cwd); err != nil {
			log.Printf("session %s: trusting %s for %s: %v", s.ID, s.Cwd, a.Name, err)
		}
	}
	l := newLive(m, s, randHex(16))
	l.agent = a
	l.transcript = ""
	if agents.HasTranscript(a.ID) && s.Started && s.AgentSession != "" {
		l.transcript = agents.TranscriptPath(a.ID, s.AgentSession)
	}
	m.mu.Lock()
	if m.lives[s.ID] != nil {
		m.mu.Unlock()
		return ErrRunning
	}
	m.lives[s.ID] = l
	m.mu.Unlock()
	proc, err := claude.Start(claude.Spec{Path: path, Args: args, Dir: s.Cwd})
	if err != nil {
		m.mu.Lock()
		delete(m.lives, s.ID)
		m.mu.Unlock()
		return fmt.Errorf("start %s: %w", a.Name, err)
	}
	if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) {
		x.Started = true
		x.IdleStopped = false
		x.LastActiveAt = time.Now()
	}); err != nil {
		log.Printf("session %s: %v", s.ID, err)
	}
	log.Printf("session %s: %s started (pid %d) in %s", s.ID, a.Name, proc.Pid(), s.Cwd)
	l.startAgent(proc, firstPrompt)
	return nil
}

// agentSettle is how long an agent's screen stays still before rcld reads
// its state off it.
const agentSettle = 400 * time.Millisecond

func (l *live) startAgent(proc *claude.Process, firstPrompt string) {
	l.proc = proc
	cols, rows := proc.Size()
	l.term = vt10x.New(vt10x.WithSize(cols, rows))
	proc.Subscribe(l.watchAgentScreen)
	if agents.HasTranscript(l.agent.ID) {
		l.mu.Lock()
		if l.transcript != "" {
			l.startTailLocked()
		}
		l.mu.Unlock()
		go l.findAgentTranscript()
	}
	l.broadcast()
	go func() {
		// An agent that never settles (a spinner from the start) still
		// takes input after a while.
		select {
		case <-l.ready:
		case <-time.After(20 * time.Second):
			l.markReady()
			l.setState(proto.StateIdle, false)
		case <-proc.Done():
		}
	}()
	if firstPrompt != "" {
		go func() {
			// A trust dialog first would take the paste as its answer:
			// the prompt waits for it to be answered in the terminal.
			for end := time.Now().Add(5 * time.Minute); time.Now().Before(end); time.Sleep(500 * time.Millisecond) {
				select {
				case <-l.ready:
				case <-proc.Done():
					return
				}
				l.mu.Lock()
				asking := agentAsking(l.term.String())
				l.mu.Unlock()
				if !asking {
					break
				}
			}
			if err := l.input(firstPrompt); err != nil {
				log.Printf("session %s: first prompt: %v", l.id, err)
			}
		}()
	}
	go l.wait()
}

// agentAsking tells a dialog on the agent's screen that a paste would
// answer: its folder trust question.
func agentAsking(screen string) bool {
	s := strings.ToLower(screen)
	return strings.Contains(s, "do you trust") || strings.Contains(s, "trust this folder") || strings.Contains(s, "trust the contents")
}

// watchAgentScreen follows an agent's output: the screen, its OSC 7501
// status reports, and, once the screen settles, its state.
func (l *live) watchAgentScreen(b []byte) {
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = l.term.Write(b)
	if st, ok := programStatus(b); ok {
		l.osc = st
	}
	if l.menuCheck == nil {
		l.menuCheck = time.AfterFunc(agentSettle, l.checkAgentScreen)
	} else {
		l.menuCheck.Reset(agentSettle)
	}
}

// checkAgentScreen reads the agent's state once its screen has settled:
// the first time, it is ready for input.
func (l *live) checkAgentScreen() {
	l.mu.Lock()
	screen := l.term.String()
	osc := l.osc
	l.mu.Unlock()
	l.markReady()
	state := proto.StateIdle
	switch {
	case osc == "working":
		state = proto.StateWorking
	case osc == "blocked":
		state = proto.StateWaiting
	case osc == "idle" || osc == "done" || osc == "error":
	case agentBusy(screen):
		state = proto.StateWorking
	case agentAsking(screen):
		state = proto.StateWaiting
	}
	l.setState(state, false)
}

// agentBusy tells, from its screen, whether an agent is in a turn: the
// TUIs show how to stop one while it runs ("esc to interrupt", "Esc to
// cancel").
func agentBusy(screen string) bool {
	s := strings.ToLower(screen)
	return strings.Contains(s, "esc to interrupt") || strings.Contains(s, "esc to cancel") ||
		strings.Contains(s, "to interrupt)") || strings.Contains(s, "esc to stop")
}

// programStatus reads the last OSC 7501 status report in b
// ("ESC ] 7501 ; state=working : kind=… ST"), which Codex and others send.
func programStatus(b []byte) (string, bool) {
	i := bytes.LastIndex(b, []byte("\x1b]7501;"))
	if i < 0 {
		return "", false
	}
	rest := b[i+len("\x1b]7501;"):]
	if j := bytes.IndexAny(rest, "\x07\x1b"); j >= 0 {
		rest = rest[:j]
	}
	for _, f := range strings.Split(string(rest), ":") {
		if v, ok := strings.CutPrefix(f, "state="); ok {
			return v, true
		}
	}
	return "", false
}

// agentInput sends a prompt to an agent: pasted then submitted, or typed,
// as its composer expects.
func (l *live) agentInput(text string) error {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	if strings.TrimSpace(text) == "" {
		return errors.New("empty message")
	}
	if !l.agent.Paste {
		return l.proc.SendText(text)
	}
	if err := l.proc.Write([]byte("\x1b[200~" + text + "\x1b[201~")); err != nil {
		return err
	}
	// Enter in the same write as the paste is dropped by some (Codex).
	time.Sleep(200 * time.Millisecond)
	if err := l.proc.Write([]byte("\r")); err != nil {
		return err
	}
	l.setState(proto.StateWorking, false)
	return nil
}

// SetAgent picks the agent of a session that has not started yet.
func (m *Manager) SetAgent(id, agent string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if s.Started || m.get(id) != nil {
		return proto.SessionInfo{}, errors.New("the session has already started")
	}
	if agent == agents.Claude {
		agent = ""
	}
	if agent != "" {
		a, ok := agents.Find(agent)
		if !ok {
			return proto.SessionInfo{}, fmt.Errorf("unknown agent %q", agent)
		}
		if a.Path() == "" {
			return proto.SessionInfo{}, fmt.Errorf("%s is not installed on the server", a.Name)
		}
	}
	if _, err := m.store.UpdateSession(id, func(x *store.Session) { x.Agent = agent }); err != nil {
		return proto.SessionInfo{}, err
	}
	return m.notifyState(id)
}

var efforts = map[string]bool{"low": true, "medium": true, "high": true, "xhigh": true, "max": true, "auto": true}

// SetEffort sets a session's effort level, for its next start and, in a
// running Claude Code, at once (its /effort command). "ultracode on" and
// "ultracode off" go to a running Claude Code only.
func (m *Manager) SetEffort(id, effort string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	ultracode := effort == "ultracode on" || effort == "ultracode off"
	if !efforts[effort] && !ultracode {
		return proto.SessionInfo{}, fmt.Errorf("unknown effort %q", effort)
	}
	l := m.get(id)
	claudeCode := s.Agent == "" || s.Agent == agents.Claude
	if ultracode && (l == nil || !claudeCode) {
		return proto.SessionInfo{}, errors.New("ultracode is for a running Claude Code session")
	}
	if l != nil && claudeCode {
		if err := l.input("/effort " + effort); err != nil {
			return proto.SessionInfo{}, err
		}
	}
	if !ultracode {
		stored := effort
		if stored == "auto" {
			stored = ""
		}
		if _, err := m.store.UpdateSession(id, func(x *store.Session) { x.Effort = stored }); err != nil {
			return proto.SessionInfo{}, err
		}
	}
	return m.notifyState(id)
}

// findAgentTranscript waits for the file the agent keeps this
// conversation in, when not known yet, then follows it, and remembers its
// id to resume it by.
func (l *live) findAgentTranscript() {
	s, err := l.m.store.Session(l.id)
	if err != nil {
		return
	}
	l.mu.Lock()
	known := l.transcript != ""
	l.mu.Unlock()
	if known {
		return
	}
	since := l.startedAt.Add(-2 * time.Second)
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-l.proc.Done():
			return
		case <-tick.C:
		}
		id, path := agents.FindNew(l.agent.ID, s.Cwd, since)
		if path == "" {
			continue
		}
		log.Printf("session %s: %s conversation %s (%s)", l.id, l.agent.Name, id, path)
		if _, err := l.m.store.UpdateSession(l.id, func(x *store.Session) {
			x.AgentSession, x.AgentTranscript = id, path
		}); err != nil {
			log.Printf("session %s: %v", l.id, err)
		}
		l.mu.Lock()
		l.transcript = path
		l.events = nil
		l.startTailLocked()
		l.mu.Unlock()
		l.broadcast()
		return
	}
}
