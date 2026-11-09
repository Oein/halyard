package claude

import (
	"regexp"
	"strings"
)

// Claude Code's rewind (Esc Esc) is two screens. First the prompts to go
// back to, newest last, the cursor on "(current)":
//
//	Rewind
//	Restore the code and/or conversation to the point before…
//	  ↑ 1 more
//	  Reply with just the word: two…
//	  No code changes
//	❯ (current)
//	Enter to continue · Esc to cancel
//
// then, for the prompt chosen, how to go back:
//
//	Confirm you want to restore to the point before you sent this message:
//	│ Reply with just the word: two
//	…
//	❯ 1. Restore code and conversation
//	  2. Restore conversation
//	  3. Restore code
//	  4. Summarize from here
//
// Without code changes there is no "code" choice.

const (
	RestoreBoth         = "Restore code and conversation"
	RestoreConversation = "Restore conversation"
	RestoreCode         = "Restore code"
)

// RewindSelected is the prompt the rewind list's cursor is on, as drawn
// (its first line, cut with "…"); ok is false when the list is not shown.
func RewindSelected(screen string) (text string, ok bool) {
	lines := strings.Split(screen, "\n")
	in := false
	for _, l := range lines {
		t := strings.TrimSpace(l)
		switch {
		case strings.HasPrefix(t, "Restore the code and/or conversation to the point before"):
			in = true
		case !in:
		case strings.HasPrefix(t, "Enter to continue"):
			return "", false
		case strings.HasPrefix(t, "❯ "):
			return strings.TrimSpace(strings.TrimPrefix(t, "❯ ")), true
		}
	}
	return "", false
}

var confirmOption = regexp.MustCompile(`^(❯\s+)?(\d+)\.\s+(.+)$`)

// RewindConfirm is the second screen: the message quoted, the choices and
// the one the cursor is on; ok is false when it is not shown.
func RewindConfirm(screen string) (quoted string, options []string, selected int, ok bool) {
	in := false
	selected = -1
	for _, l := range strings.Split(screen, "\n") {
		t := strings.TrimSpace(l)
		if strings.HasPrefix(t, "Confirm you want to restore") {
			in = true
			continue
		}
		if !in {
			continue
		}
		if q, isQuote := strings.CutPrefix(t, "│"); isQuote && quoted == "" {
			quoted = strings.TrimSpace(q)
			continue
		}
		if m := confirmOption.FindStringSubmatch(t); m != nil {
			if m[1] != "" {
				selected = len(options)
			}
			options = append(options, strings.TrimSpace(m[3]))
		}
	}
	return quoted, options, selected, in && len(options) > 0
}

// SameStart reports whether a prompt as the rewind screens draw it (one
// line, maybe cut with "…") is the start of text.
func SameStart(drawn, text string) bool {
	drawn = strings.TrimSpace(drawn)
	cut := strings.HasSuffix(drawn, "…")
	d := strings.Join(strings.Fields(strings.TrimSuffix(drawn, "…")), " ")
	first, _, _ := strings.Cut(strings.TrimSpace(text), "\n")
	f := strings.Join(strings.Fields(first), " ")
	if d == "" {
		return false
	}
	if cut {
		return strings.HasPrefix(f, d)
	}
	return f == d
}
