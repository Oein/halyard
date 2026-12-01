package session

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Some of Claude Code's choices appear only in its terminal UI: /model, a
// slash command asking how to go on, a permission prompt no hook took. Read
// off the screen, they become "menu" requests the app can answer.

// screenMenuLocked is the menu on the TUI's screen now, if any.
func (l *live) screenMenuLocked() *claude.Menu {
	return claude.ParseMenu(l.term.String()) // String locks the terminal itself
}

// checkMenu runs after the TUI draws: it opens a request for a menu that
// appeared, and closes it once the menu is gone.
func (l *live) checkMenu() {
	cols, rows := l.proc.Size()
	l.mu.Lock()
	if c, r := l.term.Size(); c != cols || r != rows {
		l.term.Resize(cols, rows)
	}
	if l.state == proto.StateWorking && !l.cutShort && claude.InterruptedAtPrompt(l.term.String()) {
		l.cutShort = true
		go l.interruptedOnScreen()
	}
	menu := l.screenMenuLocked()
	if l.rewinding {
		menu = nil // rcld is going through the rewind screens itself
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
			l.alertWorded(proto.AlertQuestion, firstLine(menu.Title, 180), menu.Title, "Claude Code is waiting for a choice.")
		}
	case old != "":
		if prev == "" || prev == proto.StateWaiting || prev == proto.StateStarting {
			prev = proto.StateIdle
		}
		l.setState(prev, true)
	}
}

// chooseMenu moves the menu's cursor to option n and presses Enter,
// checking the screen at each step: Enter on the wrong option could do
// something else entirely. An option that takes text gets text typed in
// first.
func (l *live) chooseMenu(n int, text string) error {
	for steps := 0; steps < 40; steps++ {
		l.mu.Lock()
		m := l.screenMenuLocked()
		l.mu.Unlock()
		if m == nil {
			return errors.New("the menu is no longer on screen")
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
			if err := l.proc.Write([]byte("\x1b[200~" + strings.ReplaceAll(text, "\r\n", "\n") + "\x1b[201~")); err != nil {
				return err
			}
			time.Sleep(150 * time.Millisecond)
			return l.proc.Key("enter")
		case m.Selected == n:
			return l.proc.Key("enter")
		case m.Selected == 0 && n <= 9 && text == "":
			// No cursor drawn: the number picks the option.
			return l.proc.Write([]byte(strconv.Itoa(n)))
		case m.Selected == 0:
			return errors.New("cannot tell which option is selected")
		}
		key := "down"
		if n < m.Selected {
			key = "up"
		}
		if err := l.proc.Key(key); err != nil {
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
