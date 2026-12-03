package session

import (
	"bytes"
	"encoding/base64"
	"log"
	"strings"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// /btw side questions. Claude Code answers them in an overlay and writes
// nothing to the transcript, so sailboat reads the answer off the terminal:
// once the overlay offers "c to copy", it presses c, takes the markdown
// from the OSC 52 clipboard sequence that follows, and closes the overlay.

const btwTimeout = 3 * time.Minute

// btwWait is the side question whose answer is on its way.
type btwWait struct {
	id     string
	copied bool   // c was pressed
	out    []byte // raw output since then
	timer  *time.Timer
}

var osc52 = []byte("\x1b]52;")

func isBtw(text string) (string, bool) {
	t := strings.TrimSpace(text)
	if !strings.HasPrefix(t, "/btw ") {
		return "", false
	}
	return strings.TrimSpace(t[len("/btw "):]), true
}

// Btws lists a session's side questions, oldest first.
func (m *Manager) Btws(id string) []proto.Btw {
	s, err := m.store.Session(id)
	if err != nil {
		return nil
	}
	return s.Btws
}

func (m *Manager) putBtw(sessionID string, b proto.Btw) {
	_, err := m.store.UpdateSession(sessionID, func(s *store.Session) {
		for i := range s.Btws {
			if s.Btws[i].ID == b.ID {
				s.Btws[i] = b
				return
			}
		}
		s.Btws = append(s.Btws, b)
	})
	if err != nil {
		log.Printf("session %s: saving /btw: %v", sessionID, err)
	}
	m.n.SessionBtw(sessionID, b)
}

// startBtw records a side question about to be sent.
func (l *live) startBtw(question string) {
	b := proto.Btw{ID: randHex(6), Question: question, State: proto.BtwAsking, Time: time.Now()}
	l.mu.Lock()
	if old := l.btw; old != nil {
		// The overlay shows one question at a time.
		old.timer.Stop()
		go l.endBtw(old.id, "", false)
	}
	w := &btwWait{id: b.ID}
	w.timer = time.AfterFunc(btwTimeout, func() { l.finishBtw(w, "", false) })
	l.btw = w
	l.screen.WatchBtw()
	l.mu.Unlock()
	l.m.putBtw(l.id, b)
}

// btwOutput follows the overlay; called with l.mu held.
func (l *live) btwOutputLocked(b []byte) {
	w := l.btw
	if w == nil {
		return
	}
	if !w.copied {
		if l.screen.BtwReady() {
			w.copied = true
			go func() { _ = l.proc.Write([]byte("c")) }()
		}
		return
	}
	w.out = append(w.out, b...)
	i := bytes.Index(w.out, osc52)
	if i < 0 {
		if len(w.out) > 64<<10 {
			w.out = w.out[len(w.out)-len(osc52):]
		}
		return
	}
	seq := w.out[i+len(osc52):]
	end := bytes.IndexAny(seq, "\x07\x1b")
	if end < 0 {
		return // the rest is still coming
	}
	// "c;<base64>": the selection, then the text.
	payload := seq[:end]
	if j := bytes.IndexByte(payload, ';'); j >= 0 {
		payload = payload[j+1:]
	}
	answer, err := base64.StdEncoding.DecodeString(string(payload))
	go l.finishBtw(w, string(answer), err == nil)
}

func (l *live) finishBtw(w *btwWait, answer string, ok bool) {
	l.mu.Lock()
	if l.btw != w {
		l.mu.Unlock()
		return
	}
	l.btw = nil
	w.timer.Stop()
	l.mu.Unlock()
	if ok {
		_ = l.proc.Key("esc") // close the overlay; the app shows the answer
	}
	l.endBtw(w.id, answer, ok)
}

func (l *live) endBtw(id, answer string, ok bool) {
	for _, b := range l.m.Btws(l.id) {
		if b.ID != id {
			continue
		}
		b.State, b.Answer = proto.BtwFailed, ""
		if ok {
			b.State, b.Answer = proto.BtwDone, strings.TrimSpace(answer)
		}
		l.m.putBtw(l.id, b)
		return
	}
}
