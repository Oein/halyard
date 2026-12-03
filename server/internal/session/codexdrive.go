package session

import (
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
)

// Codex has no way in from outside to change a running thread's settings:
// sailboat types its slash commands into the TUI ("/model gpt-6.2-sol
// --reasoning=high", session-only, so config.toml is left alone) and
// waits for the rollout to confirm them (thread_settings_applied).

// codexDriveTimeout is how long a settings change may take to confirm.
const codexDriveTimeout = 10 * time.Second

// errCodexUnconfirmed: Codex did not confirm a command sailboat typed in time.
var errCodexUnconfirmed = errors.New("Codex가 설정 변경을 확인해 주지 않았습니다. 터미널을 확인하세요")

// procDone is closed when the process exits; nil (never) without one.
func (l *live) procDone() <-chan struct{} {
	if l.proc == nil {
		return nil
	}
	return l.proc.Done()
}

func (l *live) ttyIO() ttyIO {
	if l.tty != nil {
		return l.tty
	}
	return l.proc
}

// waitReady waits until the agent takes input.
func (l *live) waitReady() error {
	select {
	case <-l.ready:
		return nil
	case <-l.procDone():
		return ErrStopped
	case <-time.After(60 * time.Second):
		return errors.New("에이전트가 아직 입력을 받을 준비가 되지 않았습니다")
	}
}

// codexSubmitSlash submits a slash command to Codex: pasted, then Enter.
// Codex's command popup can take the first Enter: a command still in the
// box a moment later gets another.
func (l *live) codexSubmitSlash(text string) error {
	tty := l.ttyIO()
	if err := tty.Write([]byte("\x1b[200~" + text + "\x1b[201~")); err != nil {
		return err
	}
	// Enter in the same write as the paste is dropped.
	time.Sleep(300 * time.Millisecond)
	if err := tty.Write([]byte("\r")); err != nil {
		return err
	}
	go func() {
		select {
		case <-time.After(1200 * time.Millisecond):
		case <-l.procDone():
			return
		}
		l.mu.Lock()
		left := l.term != nil && strings.HasPrefix(agents.CodexComposerText(l.term), "/")
		l.mu.Unlock()
		if left {
			_ = tty.Write([]byte("\r"))
		}
	}()
	return nil
}

// codexDrive types cmd into the running Codex and waits, up to timeout,
// for its rollout to confirm it: ok holding of a state read after a new
// thread_settings_applied (SettingsSeq past what it was when cmd went).
func (l *live) codexDrive(cmd string, ok func(agents.CodexState) bool, timeout time.Duration) error {
	return l.codexDriveOr(cmd, ok, nil, timeout)
}

// codexDriveOr is codexDrive, confirmed off the screen by onScreen while
// there is no rollout to follow: Codex writes one only once the first
// turn starts.
func (l *live) codexDriveOr(cmd string, ok func(agents.CodexState) bool, onScreen func(string) bool, timeout time.Duration) error {
	return l.codexDriveWatch(cmd, ok, onScreen, nil, timeout)
}

// codexDriveWatch is codexDriveOr with watch shown the screen meanwhile,
// rollout or not: the error it returns (Codex refusing the command) ends
// the wait.
func (l *live) codexDriveWatch(cmd string, ok func(agents.CodexState) bool, onScreen func(string) bool, watch func(string) error, timeout time.Duration) error {
	if err := l.waitReady(); err != nil {
		return err
	}
	l.mu.Lock()
	switch {
	case l.driving:
		l.mu.Unlock()
		return errors.New("다른 설정 변경이 진행 중입니다")
	case len(l.pending) > 0:
		l.mu.Unlock()
		return errWaitingAnswer
	}
	if agents.CodexComposerText(l.term) != "" {
		l.mu.Unlock()
		return errors.New("Codex 입력창에 쓰던 글이 있습니다. 비운 뒤 다시 시도하세요")
	}
	// Menus drawn meanwhile are sailboat's own doing, no requests (menu.go).
	l.driving = true
	before := l.codex.SettingsSeq
	l.mu.Unlock()
	defer func() {
		l.mu.Lock()
		l.driving = false
		l.mu.Unlock()
		go l.checkMenu()
	}()
	if err := l.codexSubmitSlash(cmd); err != nil {
		return err
	}
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	for {
		l.mu.Lock()
		st := l.codex
		wake := l.codexWakeLocked()
		screen := ""
		byScreen := onScreen != nil && l.transcript == ""
		if byScreen || watch != nil {
			screen = l.term.String()
		}
		l.mu.Unlock()
		if st.SettingsSeq > before && ok(st) {
			return nil
		}
		if watch != nil {
			if err := watch(screen); err != nil {
				return err
			}
		}
		if byScreen && onScreen(screen) {
			l.codexFromFooter(screen)
			return nil
		}
		select {
		case <-wake:
		case <-tick.C:
		case <-deadline.C:
			return errCodexUnconfirmed
		case <-l.procDone():
			return ErrStopped
		}
	}
}

// codexFromFooter takes the model and effort off Codex's footer while
// it has written no rollout (a new thread before its first turn), so the
// app shows them from the start.
func (l *live) codexFromFooter(screen string) {
	name, effort, ok := agents.CodexFooter(screen)
	if !ok {
		return
	}
	m, ok := agents.CodexModelByName(name)
	if !ok {
		return
	}
	// Checked and kept under one lock: the tail may meanwhile have found
	// the rollout, whose state is not to be overwritten.
	l.mu.Lock()
	st := l.codex
	st.Model, st.Effort = m.Slug, effort
	changed := l.transcript == "" && l.setCodexLocked(st)
	l.mu.Unlock()
	if changed {
		l.codexChanged(st)
	}
}

// codexCurrent is the running Codex's model and effort ("" for the
// model's default): from its rollout, else its footer, else stored (the
// model asked for at its start).
func (l *live) codexCurrent(stored string) (model, effort string) {
	l.mu.Lock()
	st := l.codex
	screen := ""
	if l.term != nil {
		screen = l.term.String()
	}
	l.mu.Unlock()
	if st.Model != "" {
		return st.Model, st.Effort
	}
	if name, e, ok := agents.CodexFooter(screen); ok {
		if m, ok := agents.CodexModelByName(name); ok {
			return m.Slug, e
		}
	}
	return stored, ""
}

// footerShows: Codex's footer names model m at effort.
func footerShows(m agents.CodexModel, effort string) func(string) bool {
	return func(screen string) bool {
		name, e, ok := agents.CodexFooter(screen)
		return ok && e == effort && (strings.EqualFold(name, m.DisplayName) || strings.EqualFold(name, m.Slug))
	}
}

// codexSetEffort switches the running Codex's effort ("auto": its
// model's default). storedModel is the session's, for a Codex that has
// not told its own yet.
func (l *live) codexSetEffort(effort, storedModel string) error {
	model, cur := l.codexCurrent(storedModel)
	m, ok := agents.FindCodexModel(model)
	if !ok {
		if model == "" {
			return errors.New("Codex가 어떤 모델을 쓰는지 아직 알 수 없습니다")
		}
		return fmt.Errorf("Codex 모델 %s을(를) 알 수 없습니다", model)
	}
	target := effort
	if effort == "auto" {
		target = m.DefaultEffort
	}
	if !m.SupportsEffort(target) {
		return fmt.Errorf("%s는 effort %s를 지원하지 않습니다", m.DisplayName, target)
	}
	if cur == target || cur == "" && target == m.DefaultEffort {
		return nil
	}
	return l.codexDriveOr("/model --reasoning="+target,
		func(st agents.CodexState) bool { return st.Effort == target },
		footerShows(m, target), codexDriveTimeout)
}

// codexSetModel switches the running Codex to model, at effort (""
// keeps the current one, when the new model takes it). It returns the
// effort to keep for the session's next start ("" for the default).
func (l *live) codexSetModel(model, effort, storedModel, storedEffort string) (string, error) {
	m, ok := agents.FindCodexModel(model)
	if !ok {
		return "", fmt.Errorf("Codex 모델 %s을(를) 알 수 없습니다", model)
	}
	curModel, cur := l.codexCurrent(storedModel)
	keep := storedEffort
	e := effort
	switch {
	case effort == "auto":
		e, keep = m.DefaultEffort, ""
	case effort != "":
		keep = effort
	default:
		e = cur
	}
	if !m.SupportsEffort(e) {
		e = m.DefaultEffort
	}
	if keep != "" && !m.SupportsEffort(keep) {
		keep = ""
	}
	if curModel == m.Slug && (cur == e || cur == "" && e == m.DefaultEffort) {
		// Nothing to change: Codex would write no settings to confirm it.
		return keep, nil
	}
	err := l.codexDriveOr("/model "+m.Slug+" --reasoning="+e,
		func(st agents.CodexState) bool { return st.Model == m.Slug },
		footerShows(m, e), codexDriveTimeout)
	return keep, err
}

// codexModeTimeout is how long a permission change may take to confirm:
// full access asks first, and sailboat answers it.
var codexModeTimeout = 8 * time.Second

// codexRefusals are what Codex prints when it will not switch permissions.
var codexRefusals = []string{"Approve for me is unavailable", "Unknown permission profile", "is unavailable:", "Permission selection requires"}

// codexSetMode switches the running Codex to an app permission mode, with
// its /permissions command (agents.CodexProfileFor), leaving its Plan
// collaboration mode first for any other mode. It returns once Codex's
// rollout (or, before its first turn, its screen) confirms the change:
// a command typed meanwhile would be lost.
func (l *live) codexSetMode(mode string) error {
	if !validModes[mode] {
		return fmt.Errorf("unknown permission mode %q", mode)
	}
	id, label := agents.CodexProfileFor(mode)
	if err := l.waitReady(); err != nil {
		return err
	}
	l.mu.Lock()
	if l.codexModeWant != "" {
		// Two switches at once would each press Shift+Tab, or type over
		// the other's command.
		l.mu.Unlock()
		return errors.New("다른 설정 변경이 진행 중입니다")
	}
	l.codexModeWant = mode
	st, cur, screen := l.codex, l.mode, l.term.String()
	fresh := l.transcript != "" && l.codexFresh(st)
	known := fresh && (st.PermissionProfile != "" || st.SandboxType != "")
	l.mu.Unlock()
	defer func() {
		l.mu.Lock()
		l.codexModeWant = ""
		l.mu.Unlock()
	}()
	planCollab := fresh && st.Collab == "plan" || agents.CodexPlanMode(screen)
	// Already there: Codex would write no settings to confirm it.
	same := false
	if known {
		same = agents.CodexModeMatches(st, mode)
	} else {
		curID, _ := agents.CodexProfileFor(cur)
		same = curID == id
	}
	if same && (!planCollab || mode == "plan") {
		l.codexModeSet(mode)
		return nil
	}
	if planCollab && mode != "plan" {
		l.mu.Lock()
		waiting := len(l.pending) > 0
		l.mu.Unlock()
		if waiting {
			// Shift+Tab would go to the menu on the screen.
			return errWaitingAnswer
		}
		if err := l.codexLeavePlan(); err != nil {
			return err
		}
		l.mu.Lock()
		st, screen = l.codex, l.term.String()
		known = l.transcript != "" && l.codexFresh(st) && (st.PermissionProfile != "" || st.SandboxType != "")
		l.mu.Unlock()
		if same || known && agents.CodexModeMatches(st, mode) {
			l.codexModeSet(mode)
			return nil
		}
	}
	profile := agents.CodexProfileID(id)
	ok := func(st agents.CodexState) bool {
		return st.PermissionProfile == profile && agents.CodexModeMatches(st, mode)
	}
	requested := "Permission selection requested: " + label
	onScreen := func(now string) bool {
		_, ok := agents.CodexNewLine(screen, now, func(s string) bool { return strings.Contains(s, requested) })
		return ok
	}
	accepted, told := false, false
	watch := func(now string) error {
		if line, ok := agents.CodexNewLine(screen, now, func(s string) bool {
			for _, r := range codexRefusals {
				if strings.Contains(s, r) {
					return true
				}
			}
			return false
		}); ok {
			return fmt.Errorf("Codex가 권한을 바꾸지 않았습니다: %s", line)
		}
		if mode == "bypassPermissions" && !accepted && strings.Contains(now, "Enable full access?") {
			// Codex asks before full access; a digit picks its option.
			accepted = true
			if err := l.ttyIO().Write([]byte("1")); err != nil {
				return err
			}
		}
		if !told && onScreen(now) {
			told = true
			log.Printf("session %s: codex: %s", l.id, requested)
		}
		return nil
	}
	err := l.codexDriveWatch("/permissions "+id, ok, onScreen, watch, codexModeTimeout)
	if err != nil {
		if errors.Is(err, errCodexUnconfirmed) {
			l.mu.Lock()
			asking := strings.Contains(l.term.String(), "Enable full access?") && claude.ParseMenu(l.term.String()) != nil
			l.mu.Unlock()
			if asking {
				_ = l.ttyIO().Key("esc")
			}
		}
		return err
	}
	l.codexModeSet(mode)
	return nil
}

// codexLeavePlan turns Codex's Plan collaboration mode off: Shift+Tab
// goes between it and Default.
func (l *live) codexLeavePlan() error {
	l.mu.Lock()
	before := l.codex.SettingsSeq
	l.mu.Unlock()
	if err := l.ttyIO().Key("shift-tab"); err != nil {
		return err
	}
	deadline := time.NewTimer(5 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	for {
		l.mu.Lock()
		st := l.codex
		wake := l.codexWakeLocked()
		screen := l.term.String()
		byRollout := l.transcript != "" && st.Collab != "" && l.codexFresh(st)
		l.mu.Unlock()
		if byRollout && st.SettingsSeq > before && st.Collab != "plan" || !byRollout && !agents.CodexPlanMode(screen) {
			return nil
		}
		select {
		case <-wake:
		case <-tick.C:
		case <-deadline.C:
			return errors.New("Codex의 Plan 모드를 끄지 못했습니다. 터미널을 확인하세요")
		case <-l.procDone():
			return ErrStopped
		}
	}
}

// codexModeSet shows Codex in mode, and keeps it for its next start.
func (l *live) codexModeSet(mode string) {
	l.mu.Lock()
	l.mode = mode
	l.mu.Unlock()
	l.modeChanged(mode)
	l.broadcast()
}

// codexSetModeAnswering is codexSetMode for the app: switched to skipping
// permissions while an approval waits, that one is answered yes first
// (as menu.go answers those to come), for Codex to take the command.
func (l *live) codexSetModeAnswering(mode string) error {
	if mode == "bypassPermissions" {
		// An approval asked by its hook, not drawn yet.
		l.answerToolRequests()
		l.mu.Lock()
		menu := l.screenMenuLocked()
		l.mu.Unlock()
		if menu != nil && approvalMenu(menu) {
			if err := l.chooseMenu(menu.Options[0].Number, ""); err != nil {
				return err
			}
			// Its request goes once the menu is gone (checkMenu).
			for end := time.Now().Add(3 * time.Second); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
				l.mu.Lock()
				waiting := len(l.pending) > 0 || l.screenMenuLocked() != nil
				l.mu.Unlock()
				if !waiting {
					break
				}
			}
		}
	}
	return l.codexSetMode(mode)
}
