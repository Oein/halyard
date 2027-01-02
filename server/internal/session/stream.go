package session

import (
	"slices"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// streamEvery is how often a reply streaming into the terminal is read.
const streamEvery = 200 * time.Millisecond

// streamLinger keeps a reply up after the turn ends, until the transcript
// has it; a reply cut short never reaches the transcript.
const streamLinger = 5 * time.Second

// streamHold keeps a reply up through a reading of the screen that lost
// it: one taken while Claude Code redraws, or with a spinner or a list
// coming and going, would otherwise take the reply away and put it back.
const streamHold = 1500 * time.Millisecond

// checkStream reads the reply Claude is writing off the screen and sends
// it on when it changed. Claude Code writes a reply to the transcript
// only once it is whole; until then, the screen is the only place it is.
func (l *live) checkStream() {
	if l.proc == nil {
		return
	}
	cols, rows := l.proc.Size()
	l.mu.Lock()
	l.streamTimer = nil
	if l.agent.ID == agents.Pi {
		// Pi's extension tells the reply (pihooks.go), not its screen.
		changed := l.streaming.Text != "" && (l.state != proto.StateWorking || claude.SettledIn(l.streaming, l.lastText))
		if changed {
			l.streaming = claude.Streaming{}
		}
		l.mu.Unlock()
		if changed {
			l.broadcastNow()
		}
		return
	}
	if l.btw != nil {
		// The side panel is drawn over or beside the reply.
		l.mu.Unlock()
		return
	}
	if c, r := l.term.Size(); c != cols || r != rows {
		l.term.Resize(cols, rows)
	}
	parse := claude.ParseStreaming
	if l.agent.ID == "codex" {
		// Codex's reply, off its screen as Claude Code's is off its own.
		parse = func(screen string, _ int) (claude.Streaming, bool) {
			text, ok := agents.CodexStreaming(screen)
			return claude.Streaming{Text: text}, ok
		}
	}
	var next claude.Streaming
	switch {
	case l.state == proto.StateWorking:
		s, ok := parse(l.term.String(), cols)
		held := l.streaming.Text != "" && time.Since(l.streamSeen) < streamHold && !claude.SettledIn(l.streaming, l.lastText)
		switch {
		case ok && claude.SettledIn(s, l.lastText):
			// In the transcript now.
		case ok && held && len(s.Text) < len(l.streaming.Text) && strings.HasPrefix(l.streaming.Text, s.Text):
			next = l.streaming // part of it, mid-redraw
		case ok:
			next, l.streamSeen = s, time.Now()
		case held:
			next = l.streaming
		}
		if next.Text != "" && next == l.streaming && l.streamTimer == nil {
			// Look again once the hold is over, output or not.
			l.streamTimer = time.AfterFunc(streamHold, l.checkStream)
		}
	case time.Since(l.workEnded) < streamLinger && !claude.SettledIn(l.streaming, l.lastText):
		next = l.streaming
		if next.Text != "" && l.streamTimer == nil {
			l.streamTimer = time.AfterFunc(streamLinger, l.checkStream)
		}
	}
	changed := next != l.streaming
	l.streaming = next
	if l.agent.ID == "codex" {
		screen := l.term.String()
		var held []string
		if l.state == proto.StateWorking {
			held = agents.CodexPending(screen)
		}
		if queue, ok := agents.CodexQueuedInputs(screen); ok && !slices.Equal(l.codexQueue, queue) {
			l.codexQueue, changed = queue, true
		}
		if !slices.Equal(held, l.held) {
			l.held, changed = held, true
		}
	}
	l.mu.Unlock()
	if changed {
		l.broadcastNow()
	}
}

// broadcastNow sends the session's state without waiting its turn.
func (l *live) broadcastNow() {
	if s, err := l.m.store.Session(l.id); err == nil {
		l.m.n.SessionState(l.info(s))
	}
}

// checkSuggestion reads the prompt Claude Code suggests in its input box,
// once the screen has settled, and sends it on when it changed.
func (l *live) checkSuggestion() {
	l.mu.Lock()
	s := ""
	if l.state == proto.StateIdle && !l.rewinding {
		s = claude.Suggestion(l.term)
	}
	changed := s != l.suggestion
	l.suggestion = s
	l.mu.Unlock()
	if changed {
		l.broadcastNow()
	}
}
