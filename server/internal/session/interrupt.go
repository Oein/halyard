package session

import (
	"log"
	"slices"
	"strings"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// interruptedOnScreen handles a turn the screen shows cut short by Esc.
// No hook reports it, so the session is idle from here. Esc during a reply
// is in the transcript a moment later; Esc before one is not, and Claude
// Code puts the prompt back in its input box. Then sailboat records the
// interruption itself and clears the box, or the next message from the
// app would be typed after the old one.
func (l *live) interruptedOnScreen() {
	l.setState(proto.StateIdle, false)
	time.Sleep(1500 * time.Millisecond)
	l.mu.Lock()
	l.cutShort = false
	recorded, prompt, last := false, "", int64(0)
	if n := len(l.events); n > 0 {
		last = l.events[n-1].Seq
	}
	for i := len(l.events) - 1; i >= 0; i-- {
		e := l.events[i]
		if e.Sidechain {
			continue
		}
		if e.Kind == proto.KindInterrupted {
			recorded = true
			break
		}
		if e.Kind == proto.KindUser {
			prompt = e.Text
			break
		}
	}
	l.mu.Unlock()
	if recorded || last == 0 {
		return
	}
	if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) {
		if !slices.Contains(s.Interrupts, last) {
			s.Interrupts = append(s.Interrupts, last)
			if len(s.Interrupts) > 100 {
				s.Interrupts = s.Interrupts[len(s.Interrupts)-100:]
			}
		}
	}); err != nil {
		log.Printf("session %s: %v", l.id, err)
	}
	// Ctrl+U clears a line, and again joins it to the one above; extra
	// presses on an empty box do nothing.
	for range 2*(strings.Count(prompt, "\n")+1) + 2 {
		if err := l.proc.Write([]byte{0x15}); err != nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	l.broadcast()
}
