package session

import (
	"errors"
	"path/filepath"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Codex rewinds as Claude Code does, from its transcript browser: Esc Esc
// opens it on the last prompt, ← goes to the one before, ↵ takes the
// conversation back to before the prompt chosen ("Conversation reverted
// to this point. File changes are unchanged.") and puts it back in the
// input box. Codex then writes the thread on in a new file (a segment,
// agents/codex_meta.go), which sailboat follows. Files are left as they are.

var (
	errCodexRewindCode = errors.New("Codex는 코드를 되돌리지 않습니다")
	errCodexBusy       = errors.New("Codex가 일하는 중입니다. 끝나기를 기다리거나 멈춘 뒤 되돌리세요")
)

// codexReverted is the line Codex prints once it rewound.
func codexReverted(l string) bool { return strings.Contains(l, "Conversation reverted to this point") }

// codexRewind takes Codex's conversation back to before the prompt with
// uuid target, and returns that prompt's text for the app's input box.
func (l *live) codexRewind(target, restore string) (string, error) {
	if restore != "" && restore != claude.RestoreConversation {
		return "", errCodexRewindCode
	}
	select {
	case <-l.ready:
	default:
		return "", errors.New("Codex가 아직 시작하는 중입니다")
	}
	l.mu.Lock()
	switch {
	case l.state != proto.StateIdle || l.rewinding || l.driving:
		l.mu.Unlock()
		return "", errCodexBusy
	case len(l.pending) > 0:
		l.mu.Unlock()
		return "", errWaitingAnswer
	case agents.CodexComposerText(l.term) != "":
		l.mu.Unlock()
		return "", errors.New("Codex 입력창에 쓰던 글이 있습니다. 비운 뒤 다시 시도하세요")
	}
	var prompt proto.Event
	after := 0 // prompts after it: ← presses from the last one
	for _, e := range l.activeLocked() {
		if e.Kind != proto.KindUser || e.Sidechain {
			continue
		}
		switch {
		case e.UUID == target:
			prompt, after = e, 0
		case prompt.UUID != "":
			after++
		}
	}
	if prompt.UUID == "" {
		l.mu.Unlock()
		return "", errors.New("그 메시지는 대화에 없습니다")
	}
	before := l.term.String()
	l.rewinding = true
	l.mu.Unlock()
	defer func() {
		l.mu.Lock()
		l.rewinding = false
		l.mu.Unlock()
		go l.checkMenu()
	}()

	tty := l.ttyIO()
	screen := func() string {
		l.mu.Lock()
		defer l.mu.Unlock()
		return l.term.String()
	}
	selection := func() (string, int, bool) {
		l.mu.Lock()
		defer l.mu.Unlock()
		return agents.CodexBacktrackSelection(l.term)
	}
	waitFor := func(d time.Duration, ok func() bool) bool {
		for end := time.Now().Add(d); ; time.Sleep(50 * time.Millisecond) {
			if ok() {
				return true
			}
			if !time.Now().Before(end) {
				return false
			}
			select {
			case <-l.procDone():
				return false
			default:
			}
		}
	}
	browsing := func() bool { return agents.CodexBrowsing(screen()) }
	cancel := func(err error) (string, error) {
		for i := 0; i < 4 && browsing(); i++ {
			_ = tty.Key("esc")
			waitFor(400*time.Millisecond, func() bool { return !browsing() })
		}
		return "", err
	}

	_ = tty.Key("esc")
	time.Sleep(150 * time.Millisecond)
	_ = tty.Key("esc")
	if !waitFor(3*time.Second, browsing) {
		return cancel(errors.New("Codex가 대화 기록 화면을 열지 않았습니다"))
	}
	sel, row := "", -1
	if !waitFor(time.Second, func() bool {
		var ok bool
		sel, row, ok = selection()
		return ok
	}) {
		return cancel(errors.New("Codex의 대화 기록에서 고를 메시지가 없습니다"))
	}
	// From the last prompt back to the one wanted, each step waiting for
	// the choice to be drawn again.
	for i := 0; i < after; i++ {
		_ = tty.Key("left")
		waitFor(time.Second, func() bool {
			s, r, ok := selection()
			if ok && (s != sel || r != row) {
				sel, row = s, r
				return true
			}
			return false
		})
	}
	if !agents.CodexSameStart(sel, prompt.Text) {
		return cancel(errors.New("Codex의 대화 기록에서 그 메시지를 찾지 못했습니다"))
	}
	_ = tty.Key("enter")
	if !waitFor(5*time.Second, func() bool {
		now := screen()
		if agents.CodexBrowsing(now) {
			return false
		}
		_, ok := agents.CodexNewLine(before, now, codexReverted)
		return ok
	}) {
		return cancel(errors.New("Codex가 되돌렸다고 알리지 않았습니다"))
	}
	// The prompt is back in Codex's input box; the app gets it instead, so
	// it is not sent again by accident.
	composer := func() string {
		l.mu.Lock()
		defer l.mu.Unlock()
		return agents.CodexComposerText(l.term)
	}
	if waitFor(1500*time.Millisecond, func() bool { return composer() != "" }) {
		for i := 0; i < 2 && composer() != ""; i++ {
			// Ctrl+C clears the box (on an empty one it would ask to quit).
			_ = tty.Key("ctrl-c")
			waitFor(time.Second, func() bool { return composer() == "" })
		}
	}
	// Follow the segment Codex goes on in at once.
	l.mu.Lock()
	cur := l.transcript
	l.mu.Unlock()
	waitFor(2*time.Second, func() bool {
		s, err := l.m.store.Session(l.id)
		if err != nil {
			return true
		}
		l.checkCodexSegment(s)
		l.mu.Lock()
		defer l.mu.Unlock()
		return cur == "" || filepath.Base(l.transcript) != filepath.Base(cur)
	})
	return prompt.Text, nil
}
