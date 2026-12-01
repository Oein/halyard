package claude

import (
	"regexp"
	"strings"
)

// interruptedLine is what Claude Code prints under a turn cut short by Esc.
const interruptedLine = "Interrupted · What should Claude do instead?"

// InterruptedAtPrompt reports whether the screen shows a turn just cut
// short by Esc: the "Interrupted" line is the last thing above the prompt
// box. Once a new turn starts, its prompt and progress come between them.
//
// Esc before any reply leaves no trace in the transcript; Claude Code only
// prints this line and puts the prompt back in the input box.
func InterruptedAtPrompt(screen string) bool {
	lines := strings.Split(screen, "\n")
	box := -1
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.HasPrefix(strings.TrimSpace(lines[i]), "❯") {
			box = i
			break
		}
	}
	// Above the box: its top rule, then what the conversation shows last.
	for i, seen := box-1, 0; i >= 0 && seen < 8; i-- {
		t := strings.TrimSpace(lines[i])
		if t == "" || (seen == 0 && strings.HasPrefix(t, "─")) {
			continue
		}
		seen++
		if strings.Contains(t, interruptedLine) {
			return true
		}
		for _, mark := range []string{"⎿", "●", "✻", "❯", "─", "✶", "✳", "✢", "·", "*"} {
			if strings.HasPrefix(t, mark) {
				return false
			}
		}
	}
	return false
}

// PromptShown: Claude Code's input box is on screen (its "❯" line), so it
// is not in another view (a menu, the transcript, a dialog).
func PromptShown(screen string) bool {
	for _, line := range strings.Split(screen, "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "❯") {
			return true
		}
	}
	return false
}

// spinnerLine is Claude Code's line for a turn under way: a spinner glyph
// and a verb going on ("✻ Cogitating… (12s · esc to interrupt)"); a done
// turn's reads "✻ Cogitated for 2m 3s", with no "…".
var spinnerLine = regexp.MustCompile(`^[✻✶✳✢✽·*⏺]\s+\S+…`)

// TurnShown: a turn's spinner line is on screen, even cut short by a
// narrow terminal before its "esc to interrupt".
func TurnShown(screen string) bool {
	for _, line := range strings.Split(screen, "\n") {
		if spinnerLine.MatchString(strings.TrimSpace(line)) {
			return true
		}
	}
	return false
}
