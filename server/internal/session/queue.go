package session

import (
	"errors"
	"slices"
	"strings"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// popWait is how long the up arrow gets to take Claude Code's queue back
// into the input box, as its transcript tells.
var popWait = 3 * time.Second

// DropQueued takes the message text out of the queue of messages typed
// while Claude works, leaving the others waiting in their order.
func (m *Manager) DropQueued(id, text string) error {
	l := m.get(id)
	if l == nil {
		return ErrStopped
	}
	l.touch()
	return l.dropQueued(text)
}

// dropQueued: Claude Code takes out no single message, only its whole
// queue, back into the input box (the up arrow, which leaves the turn
// running). So the box is emptied of it, and the messages kept are typed
// again, to wait as before.
func (l *live) dropQueued(text string) error {
	if l.agent.ID != "" {
		return errors.New("대기 메시지 취소는 Claude Code 세션에서만 됩니다")
	}
	l.typing.Lock()
	defer l.typing.Unlock()
	l.mu.Lock()
	working := l.state == proto.StateWorking
	queue := slices.Clone(l.queue)
	pops := l.popAlls
	l.mu.Unlock()
	i := slices.Index(queue, text)
	if i < 0 {
		return errors.New("이미 전송되었거나 대기열에 없는 메시지입니다")
	}
	if !working {
		return errors.New("Claude가 작업 중일 때만 대기 메시지를 취소할 수 있습니다")
	}
	keep := slices.Delete(slices.Clone(queue), i, i+1)
	tty := l.ttyIO()
	if err := tty.Key("up"); err != nil {
		return err
	}
	popped := false
	for end := time.Now().Add(popWait); ; time.Sleep(50 * time.Millisecond) {
		l.mu.Lock()
		popped = l.popAlls != pops
		l.mu.Unlock()
		if popped || time.Now().After(end) {
			break
		}
	}
	if !popped {
		// The box was not empty (typed in at the terminal), so the up
		// arrow moved in it instead: nothing is cleared.
		return errors.New("대기 메시지를 꺼내지 못했습니다. 터미널 입력창에 쓰던 글이 있으면 비우고 다시 시도하세요")
	}
	// Enough for every line taken back, whatever the box held before.
	lines := 2
	for _, q := range queue {
		lines += strings.Count(q, "\n") + 1
	}
	if err := claude.ClearLines(tty, lines); err != nil {
		return err
	}
	time.Sleep(100 * time.Millisecond)
	for _, q := range keep {
		if err := claude.TypeText(tty, q); err != nil {
			return err
		}
	}
	return nil
}
