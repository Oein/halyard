package claude

import "strings"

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
