package session

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Some of Claude Code's choices appear only in its terminal UI: /model, a
// slash command asking how to go on, a permission prompt no hook took. Read
// off the screen, they become "menu" requests the app can answer.

const codexThreadConflictMenu = "codex_thread_conflict"

// screenMenuLocked is the menu on the TUI's screen now, if any.
func (l *live) screenMenuLocked() *claude.Menu {
	screen := l.term.String()
	if l.codexThreadConflict(screen) {
		return &claude.Menu{
			Kind:  codexThreadConflictMenu,
			Title: "다른 앱에서 이 대화가 열려 있습니다",
			Body:  "다른 앱에서 대화를 닫은 뒤 재시도하거나, 포크해서 새 대화로 이어갈 수 있습니다.",
			Options: []claude.MenuOption{
				{Number: 1, Label: "재시도"},
				{Number: 2, Label: "대화 포크"},
				{Number: 3, Label: "명령 센터로 돌아가기"},
			},
		}
	}
	if l.agent.ID == "" {
		if m := claude.ParseAccountMenu(screen); m != nil {
			return m
		}
	}
	return claude.ParseMenu(screen)
}

// checkMenu runs after the TUI draws: it opens a request for a menu that
// appeared, and closes it once the menu is gone.
func (l *live) checkMenu() {
	l.mu.Lock()
	if l.proc != nil {
		cols, rows := l.proc.Size()
		if c, r := l.term.Size(); c != cols || r != rows {
			l.term.Resize(cols, rows)
		}
	}
	screen := l.term.String()
	if l.state == proto.StateWorking && !l.cutShort && claude.InterruptedAtPrompt(screen) {
		l.cutShort = true
		go l.interruptedOnScreen()
	}
	if l.state == proto.StateWorking && l.idleCheck == nil && l.turnGoneLocked(screen) {
		l.idleCheck = time.AfterFunc(idleOnScreenAfter, l.confirmTurnGone)
	}
	menu := l.screenMenuLocked()
	if l.rewinding || l.driving {
		// sailboat is going through the rewind screens itself, or typing a
		// command into the agent (codexdrive.go).
		menu = nil
	}
	if menu != nil {
		// Hook requests and the trust dialog are answered their own way.
		for _, p := range l.pending {
			if p.req.Kind != "menu" {
				menu = nil
				break
			}
		}
	}
	if menu != nil && strings.Contains(menu.Options[0].Label, "trust this folder") {
		menu = nil
	}
	key := ""
	if menu != nil {
		// The cursor moving is not a new menu.
		sel := menu.Selected
		menu.Selected = 0
		b, _ := json.Marshal(menu)
		key = string(b)
		menu.Selected = sel
	}
	if key == l.menuKey {
		l.mu.Unlock()
		return
	}
	old := l.menuReq
	if old != "" {
		l.removePendingLocked(old)
	} else {
		l.menuPrev = l.state
	}
	l.menuKey, l.menuReq = key, ""
	var req proto.PermissionRequest
	if menu != nil && l.agent.ID != "" && l.agent.ID != agents.Claude && l.mode == "bypassPermissions" && approvalMenu(menu) {
		// Skipping permissions, another agent's approval is answered yes
		// (Codex's, before it was started in its yolo mode).
		n := menu.Options[0].Number
		l.menuKey = key
		l.mu.Unlock()
		go func() {
			if err := l.chooseMenu(n, ""); err != nil {
				log.Printf("session %s: approving: %v", l.id, err)
			}
		}()
		return
	}
	if menu != nil {
		in, _ := json.Marshal(menu)
		req = proto.PermissionRequest{SessionID: l.id, RequestID: randHex(8), Kind: "menu", Input: in, CreatedAt: time.Now()}
		l.addPendingLocked(req)
		l.menuReq = req.RequestID
	}
	prev := l.menuPrev
	l.mu.Unlock()

	if old != "" {
		l.m.n.PermissionResolved(l.id, old, "terminal")
	}
	switch {
	case menu != nil:
		l.setState(proto.StateWaiting, false)
		l.m.n.Permission(req)
		if old == "" {
			l.alertWorded(proto.AlertQuestion, firstLine(menu.Title, 180), menu.Title, fmt.Sprintf("%s is waiting for a choice.", l.agentName()))
		}
	case old != "":
		if prev == "" || prev == proto.StateWaiting || prev == proto.StateStarting {
			prev = proto.StateIdle
		}
		l.setState(prev, true)
	}
}

func (l *live) recoverCodexThread(option int) error {
	l.mu.Lock()
	conflict := l.codexThreadConflict(l.term.String())
	l.mu.Unlock()
	if !conflict {
		return errors.New("Codex 대화 충돌 화면이 이미 닫혔습니다")
	}
	tty := l.ttyIO()
	switch option {
	case 1:
		return tty.Write([]byte("r"))
	case 2:
		return tty.Write([]byte("f"))
	case 3:
		return tty.Key("esc")
	default:
		return errors.New("no such option")
	}
}

// chooseMenu moves the menu's cursor to option n and presses Enter,
// checking the screen at each step: Enter on the wrong option could do
// something else entirely. An option that takes text gets text typed in
// first.
func (l *live) chooseMenu(n int, text string) error {
	tty := l.ttyIO()
	for steps := 0; steps < 40; steps++ {
		l.mu.Lock()
		m := l.screenMenuLocked()
		l.mu.Unlock()
		if m == nil || m.Kind == codexThreadConflictMenu {
			return errors.New("the numbered menu is no longer on screen")
		}
		if n < m.Options[0].Number || n > m.Options[len(m.Options)-1].Number && m.More == "" {
			return errors.New("no such option")
		}
		var opt claude.MenuOption
		for _, o := range m.Options {
			if o.Number == n {
				opt = o
			}
		}
		if text != "" && opt.Number == n && !opt.Input {
			return errors.New("this option takes no text")
		}
		switch {
		case m.Selected == n && text != "":
			if err := tty.Write([]byte("\x1b[200~" + strings.ReplaceAll(text, "\r\n", "\n") + "\x1b[201~")); err != nil {
				return err
			}
			time.Sleep(150 * time.Millisecond)
			return tty.Key("enter")
		case m.Selected == n:
			return tty.Key("enter")
		case m.Selected == 0 && n <= 9 && text == "":
			// No cursor drawn: the number picks the option.
			return tty.Write([]byte(strconv.Itoa(n)))
		case m.Selected == 0:
			return errors.New("cannot tell which option is selected")
		}
		key := "down"
		if n < m.Selected {
			key = "up"
		}
		if err := tty.Key(key); err != nil {
			return err
		}
		// Wait for the cursor to move before the next step.
		for i := 0; i < 25; i++ {
			time.Sleep(40 * time.Millisecond)
			l.mu.Lock()
			now := l.screenMenuLocked()
			l.mu.Unlock()
			if now == nil || now.Selected != m.Selected {
				break
			}
		}
	}
	return errors.New("could not reach the option")
}

// idleOnScreenAfter is how long the screen must show no turn, with nothing
// else happening, before a session left "working" goes idle.
const idleOnScreenAfter = 4 * time.Second

// turnGoneLocked: the state says working, but Claude Code's screen shows
// its prompt with no turn under way. A turn always shows its spinner line
// with "esc to interrupt"; a prompt sent and then dropped before any reply
// (cancelled, or put back in the input) leaves no Stop hook and no
// "Interrupted" line, and the session stayed "working" for good.
func (l *live) turnGoneLocked(screen string) bool {
	if len(l.pending) > 0 || l.rewinding || l.btw != nil || l.cutShort {
		return false
	}
	if l.agent.ID != "" && l.agent.ID != agents.Claude {
		return false // other agents' states come from their own screens (agent.go)
	}
	return claude.PromptShown(screen) && !agentBusy(screen) && !claude.TurnShown(screen)
}

// confirmTurnGone goes idle if the screen still shows no turn and nothing
// (output read from the transcript, a hook) has happened meanwhile.
func (l *live) confirmTurnGone() {
	l.mu.Lock()
	l.idleCheck = nil
	gone := l.state == proto.StateWorking && l.turnGoneLocked(l.term.String()) &&
		time.Since(l.activeAt) >= idleOnScreenAfter
	l.mu.Unlock()
	if gone {
		log.Printf("session %s: no turn on screen while working; idle", l.id)
		l.setState(proto.StateIdle, false)
	}
}

// approvalMenu: a menu asking to let a tool run, its first option a yes
// ("Yes, proceed (y)").
func approvalMenu(m *claude.Menu) bool {
	return len(m.Options) > 1 && strings.HasPrefix(strings.ToLower(m.Options[0].Label), "yes")
}
