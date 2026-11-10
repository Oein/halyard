package session

import (
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// streamEvery is how often a reply streaming into the terminal is read.
const streamEvery = 200 * time.Millisecond

// streamLinger keeps a reply up after the turn ends, until the transcript
// has it; a reply cut short never reaches the transcript.
const streamLinger = 5 * time.Second

// checkStream reads the reply Claude is writing off the screen and sends
// it on when it changed. Claude Code writes a reply to the transcript
// only once it is whole; until then, the screen is the only place it is.
func (l *live) checkStream() {
	cols, rows := l.proc.Size()
	l.mu.Lock()
	l.streamTimer = nil
	if c, r := l.term.Size(); c != cols || r != rows {
		l.term.Resize(cols, rows)
	}
	var next claude.Streaming
	switch {
	case l.state == proto.StateWorking:
		if s, ok := claude.ParseStreaming(l.term.String(), cols); ok && !claude.SettledIn(s, l.lastText) {
			next = s
		}
	case time.Since(l.workEnded) < streamLinger && !claude.SettledIn(l.streaming, l.lastText):
		next = l.streaming
		if next.Text != "" && l.streamTimer == nil {
			l.streamTimer = time.AfterFunc(streamLinger, l.checkStream)
		}
	}
	changed := next != l.streaming
	l.streaming = next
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
