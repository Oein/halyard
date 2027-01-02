package session

import (
	"bytes"
	"encoding/base64"
	"errors"
	"log"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// /btw side questions. Claude Code answers them in a side panel, or on a
// narrow terminal in an overlay, and writes nothing to the transcript, so sailboat reads the answer off the terminal:
// once the panel has it, it presses ctrl+x c, takes the markdown from the
// OSC 52 clipboard sequence that follows, and closes the panel (ctrl+x x).
// Those keys work only while the panel has the focus, which it takes when
// it opens; ctrl+x tab moves it to the main input and back. The overlay
// takes plain c and Esc, and nothing else can be typed while it is up.

const (
	btwTimeout      = 3 * time.Minute
	btwRefocusAfter = time.Second
	btwDrawnWithin  = 2 * time.Second
)

// btwWait is the side question whose answer is on its way.
type btwWait struct {
	id      string
	asked   time.Time
	copying bool        // the answer is being copied, or given up on
	copied  bool        // ctrl+x c was pressed
	out     []byte      // raw output since then
	answer  chan string // what the clipboard was given
	refocus *time.Timer // set while the focus is to be taken back
	timer   *time.Timer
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
	w := &btwWait{id: b.ID, answer: make(chan string, 1), asked: time.Now()}
	w.timer = time.AfterFunc(btwTimeout, func() { l.failBtw(w) })
	l.btw = w
	l.mu.Unlock()
	l.m.putBtw(l.id, b)
}

// btwOutput follows the panel; called with l.mu held, after l.term took b.
func (l *live) btwOutputLocked(b []byte) {
	w := l.btw
	if w == nil {
		return
	}
	if !w.copying {
		switch claude.ReadBtwPanel(l.term.String()) {
		case claude.BtwAnswered, claude.BtwOverlayAnswered:
			w.copying = true
			go l.copyBtw(w)
		case claude.BtwNoAnswer:
			w.copying = true
			go l.failBtw(w)
		case claude.BtwUnfocused:
			if w.refocus == nil {
				w.refocus = time.AfterFunc(btwRefocusAfter, func() { l.refocusBtw(w) })
			}
		}
		return
	}
	if !w.copied {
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
	w.copied, w.out = false, nil
	if answer, err := base64.StdEncoding.DecodeString(string(payload)); err == nil {
		w.answer <- string(answer)
	}
}

// btwKeyGap keeps two keys from arriving as one read, and gives the TUI
// time to act on the first.
const btwKeyGap = 150 * time.Millisecond

func (l *live) btwPanel() claude.BtwPanel {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.term == nil {
		return claude.BtwNone
	}
	return claude.ReadBtwPanel(l.term.String())
}

// btwChord presses ctrl+x and then key. Called with l.typing held.
func (l *live) btwChord(key string) {
	_ = l.proc.Write([]byte{0x18})
	time.Sleep(btwKeyGap)
	_ = l.proc.Write([]byte(key))
	time.Sleep(btwKeyGap)
}

// awaitBtwOverlay waits for an answer in the overlay to be in and taken,
// as what is typed until then would be lost.
func (l *live) awaitBtwOverlay() error {
	if l.agent.ID != "" && l.agent.ID != agents.Claude {
		return nil
	}
	for end := time.Now().Add(time.Minute); ; time.Sleep(100 * time.Millisecond) {
		l.mu.Lock()
		waiting := l.btw != nil
		// Asked just now, it may not be on screen yet.
		fresh := waiting && time.Since(l.btw.asked) < btwDrawnWithin
		l.mu.Unlock()
		switch p := l.btwPanel(); {
		case p == claude.BtwOverlay, p == claude.BtwOverlayAnswered && waiting,
			p == claude.BtwNone && fresh:
		default:
			return nil
		}
		if time.Now().After(end) {
			return errors.New("/btw 답변을 기다리는 중입니다. 잠시 후 다시 보내 주세요")
		}
	}
}

// leaveBtwPanel moves the focus off the side panel, or closes an overlay
// nobody waits on, so that what is typed next reaches the conversation. While an answer is awaited it is taken
// back afterwards (refocusBtw). Called with l.typing held.
func (l *live) leaveBtwPanel() {
	if l.agent.ID != "" && l.agent.ID != agents.Claude {
		return
	}
	switch p := l.btwPanel(); {
	case p == claude.BtwOverlayAnswered:
		l.closeBtw()
	case p >= claude.BtwAnswering:
		l.btwChord("\t")
	}
}

// refocusBtw gives the panel the focus back, for its answer to be copied:
// a message sent meanwhile took it away.
func (l *live) refocusBtw(w *btwWait) {
	l.typing.Lock()
	defer l.typing.Unlock()
	l.mu.Lock()
	w.refocus = nil
	waiting := l.btw == w
	l.mu.Unlock()
	if waiting && l.btwPanel() == claude.BtwUnfocused {
		l.btwChord("\t")
	}
}

// copyBtw copies the answer and closes the panel in one go: for a while
// after the copy the footer says "Copied to clipboard" instead, so the
// screen would not tell that the panel is there, and focused.
func (l *live) copyBtw(w *btwWait) {
	time.Sleep(btwKeyGap) // the footer can be drawn before the rest
	l.typing.Lock()
	defer l.typing.Unlock()
	panel := l.btwPanel()
	focused := panel == claude.BtwAnswered || panel == claude.BtwOverlayAnswered
	l.mu.Lock()
	if l.btw != w || !focused {
		// The focus has moved away; try again when it is back.
		w.copying = false
		l.mu.Unlock()
		return
	}
	w.copied = true
	l.mu.Unlock()
	if panel == claude.BtwOverlayAnswered {
		_ = l.proc.Write([]byte("c"))
	} else {
		l.btwChord("c")
	}
	var answer string
	var ok bool
	select {
	case answer = <-w.answer:
		ok = true
	case <-time.After(5 * time.Second):
	}
	// Close it; the app shows the answer.
	if panel == claude.BtwOverlayAnswered {
		l.closeOverlay()
	} else {
		l.btwChord("x")
	}
	if l.takeBtw(w) {
		l.endBtw(w.id, answer, ok)
	}
}

// closeBtw closes whichever of the two is up. Called with l.typing held.
func (l *live) closeBtw() {
	switch l.btwPanel() {
	case claude.BtwNone:
	case claude.BtwOverlay, claude.BtwOverlayAnswered:
		l.closeOverlay()
	case claude.BtwUnfocused:
		l.btwChord("\t")
		l.btwChord("x")
	default:
		l.btwChord("x")
	}
}

func (l *live) closeOverlay() {
	_ = l.proc.Key("esc")
	time.Sleep(btwKeyGap)
}

// takeBtw ends the wait for w, false when it was over already.
func (l *live) takeBtw(w *btwWait) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.btw != w {
		return false
	}
	l.btw = nil
	w.timer.Stop()
	return true
}

// failBtw gives up on w: no answer, or none in time.
func (l *live) failBtw(w *btwWait) {
	if !l.takeBtw(w) {
		return
	}
	l.typing.Lock()
	l.closeBtw()
	l.typing.Unlock()
	l.endBtw(w.id, "", false)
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
