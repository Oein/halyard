package session

import (
	"errors"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// The conversation shown is the branch Claude Code is on (see
// claude.Active); rewinding from the app drives Claude Code's own rewind
// screens.

// activeLocked is the conversation without the branches rewound away,
// worked out again only when the events or the rewind point changed.
func (l *live) activeLocked() []proto.Event {
	if l.activeLen != len(l.events) || l.activeLeaf != l.leaf || l.active == nil {
		l.active, _ = claude.Active(l.events, l.leaf)
		l.activeLen, l.activeLeaf = len(l.events), l.leaf
	}
	return l.active
}

// viewLocked names the conversation shown: the transcript's id, and how
// much of it was rewound away, so a client refetches when that grows.
func (l *live) viewLocked() string {
	id := l.claudeID
	if l.agent.ID != "" && l.agent.ID != agents.Claude {
		// Another agent's file: a new one (Codex's rewind) is another
		// conversation to fetch.
		id = transcriptID(l.transcript)
	}
	hidden := len(l.events) - len(l.activeLocked())
	if hidden == 0 {
		return id
	}
	return id + "#" + strconv.Itoa(hidden)
}

// transcriptID names an agent's transcript file for the apps: Codex's
// rollout by its name, agy's by its conversation's folder (its files are
// all named alike).
func transcriptID(path string) string {
	if path == "" {
		return ""
	}
	if filepath.Base(path) == "transcript_full.jsonl" {
		// …/brain/<conversation>/.system_generated/logs/transcript_full.jsonl
		return filepath.Base(filepath.Dir(filepath.Dir(filepath.Dir(path))))
	}
	return filepath.Base(path)
}

var errBusy = errors.New("작업이 끝나거나 중지한 뒤 되돌릴 수 있습니다")

// rewind takes the conversation (or the code, or both: one of the
// claude.Restore choices) back to before the prompt with uuid target, and
// returns that prompt's text, which Claude Code puts back in its input.
func (l *live) rewind(target, restore string) (string, error) {
	select {
	case <-l.ready:
	default:
		return "", errors.New("claude is still starting")
	}
	l.mu.Lock()
	if l.state != proto.StateIdle || l.rewinding {
		l.mu.Unlock()
		return "", errBusy
	}
	var prompt proto.Event
	same := 0 // later prompts drawn the same way, nearer the list's end
	for _, e := range l.activeLocked() {
		if e.Kind != proto.KindUser || e.Sidechain {
			continue
		}
		if e.UUID == target {
			prompt = e
			same = 0
		} else if prompt.UUID != "" && claude.SameStart(firstLine(prompt.Text, 1<<20), e.Text) {
			same++
		}
	}
	n := 0
	for _, e := range l.activeLocked() {
		if e.Kind == proto.KindUser {
			n++
		}
	}
	if prompt.UUID == "" {
		l.mu.Unlock()
		return "", errors.New("that message is not in the conversation")
	}
	l.rewinding = true
	l.mu.Unlock()
	defer func() {
		l.mu.Lock()
		l.rewinding = false
		l.mu.Unlock()
	}()

	screen := func() string { return l.term.String() }
	waitFor := func(d time.Duration, ok func(string) bool) bool {
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
			if ok(screen()) {
				return true
			}
		}
		return false
	}
	cancel := func(err error) (string, error) {
		_ = l.proc.Key("esc")
		time.Sleep(200 * time.Millisecond)
		if _, ok := claude.RewindSelected(screen()); ok {
			_ = l.proc.Key("esc")
		}
		return "", err
	}

	_ = l.proc.Key("esc")
	time.Sleep(150 * time.Millisecond)
	_ = l.proc.Key("esc")
	last := ""
	if !waitFor(3*time.Second, func(s string) bool {
		var ok bool
		last, ok = claude.RewindSelected(s)
		return ok
	}) {
		return cancel(errors.New("Claude Code did not show its rewind list"))
	}
	// Up from "(current)" until the cursor is on the prompt; each step
	// waits for the list to be drawn again.
	found := false
	for i := 0; i <= n+2 && !found; i++ {
		_ = l.proc.Key("up")
		var sel string
		waitFor(time.Second, func(s string) bool {
			sel, _ = claude.RewindSelected(s)
			return sel != last
		})
		if sel == last {
			break // the top of the list
		}
		last = sel
		if claude.SameStart(sel, prompt.Text) {
			if same == 0 {
				found = true
			} else {
				same--
			}
		}
	}
	if !found {
		return cancel(errors.New("could not find that message in Claude Code's rewind list"))
	}
	_ = l.proc.Key("enter")
	var quoted string
	var options []string
	cur := -1
	if !waitFor(3*time.Second, func(s string) bool {
		var ok bool
		quoted, options, cur, ok = claude.RewindConfirm(s)
		return ok
	}) || !claude.SameStart(quoted, prompt.Text) {
		return cancel(errors.New("Claude Code did not confirm the rewind"))
	}
	choice := -1
	for _, want := range restoreChoices(restore) {
		for i, o := range options {
			if o == want {
				choice = i
				break
			}
		}
		if choice >= 0 {
			break
		}
	}
	if choice < 0 {
		if restore == claude.RestoreCode {
			return cancel(errors.New("there are no code changes to restore after that message"))
		}
		return cancel(fmt.Errorf("Claude Code offered %q", options))
	}
	for cur < choice {
		_ = l.proc.Key("down")
		cur++
		time.Sleep(80 * time.Millisecond)
	}
	for cur > choice {
		_ = l.proc.Key("up")
		cur--
		time.Sleep(80 * time.Millisecond)
	}
	if !waitFor(time.Second, func(s string) bool { _, _, c, ok := claude.RewindConfirm(s); return ok && c == choice }) {
		return cancel(errors.New("could not choose how to rewind"))
	}
	_ = l.proc.Key("enter")
	if !waitFor(10*time.Second, func(s string) bool { _, _, _, ok := claude.RewindConfirm(s); return !ok }) {
		return cancel(errors.New("Claude Code did not finish rewinding"))
	}
	conversation := options[choice] != claude.RestoreCode
	if conversation {
		// The prompt is back in Claude Code's input box; the app gets it
		// instead, so it is not sent again by accident.
		time.Sleep(300 * time.Millisecond)
		if inputHasText(screen()) {
			_ = l.proc.Key("ctrl-c")
		}
		l.mu.Lock()
		l.leaf = prompt.Parent
		if l.leaf == "" || l.leaf == "?" {
			l.leaf = claude.BeforeStart
		}
		l.mu.Unlock()
		l.broadcastNow()
	}
	return prompt.Text, nil
}

// restoreChoices are the rewind screen's choices for what to restore,
// in order of preference: with no code changes there is only the
// conversation to restore.
func restoreChoices(restore string) []string {
	switch restore {
	case claude.RestoreCode:
		return []string{claude.RestoreCode}
	case claude.RestoreConversation:
		return []string{claude.RestoreConversation}
	default:
		return []string{claude.RestoreBoth, claude.RestoreConversation}
	}
}

// inputHasText reports whether Claude Code's prompt box has text in it.
func inputHasText(screen string) bool {
	lines := strings.Split(screen, "\n")
	for i := len(lines) - 1; i > 0; i-- {
		t := strings.TrimRight(lines[i], " ")
		if strings.HasPrefix(t, "❯") && strings.HasPrefix(strings.TrimSpace(lines[i-1]), "─") {
			return strings.TrimSpace(strings.TrimPrefix(t, "❯")) != ""
		}
	}
	return false
}

// Rewind takes a running session back to before one of its prompts.
func (m *Manager) Rewind(id, uuid, restore string) (string, error) {
	l := m.get(id)
	if l == nil {
		return "", ErrStopped
	}
	switch l.agent.ID {
	case "", agents.Claude:
	case "codex":
		return l.codexRewind(uuid, restore)
	case agents.Pi:
		return l.piRewind(uuid, restore)
	default:
		return "", errors.New("이 에이전트는 되감기를 지원하지 않습니다")
	}
	return l.rewind(uuid, restore)
}
