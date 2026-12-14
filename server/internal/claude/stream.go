package claude

import (
	"strings"
	"unicode"
)

// Claude Code writes a reply to its transcript only once the reply is
// complete, but its terminal UI draws the text as it streams in. The
// reply being written is the last "●" block above the prompt box:
//
//	● 1. The bowline makes a fixed loop.
//	  2. Sailors call the bowline the "king of knots."
//	  3.
//	                                         ◐ medium · /effort
//	──────────────────────────────────────────────────────────────
//	❯
//
// Its first line starts with "● ", the rest are indented two columns,
// and long lines are wrapped to the terminal's width.

// Streaming is a reply being drawn on the screen.
type Streaming struct {
	Text string
	// Cut is set when the reply's start has scrolled off the screen:
	// Text is only its end.
	Cut bool
}

// ParseStreaming finds the reply on screen; ok is false when the last
// thing drawn is not one (a tool call, thinking, a prompt).
func ParseStreaming(screen string, cols int) (s Streaming, ok bool) {
	lines := strings.Split(screen, "\n")
	for i := range lines {
		lines[i] = strings.TrimRight(lines[i], " ")
	}
	// The prompt box: a rule, then a line starting with "❯".
	box := -1
	for i := len(lines) - 1; i > 0; i-- {
		if strings.HasPrefix(lines[i], "❯") && boxRule(lines[i-1]) {
			box = i - 1
			break
		}
	}
	if box < 0 {
		return s, false
	}
	// Above it: blank lines, the right-aligned effort line, the spinner.
	end := box
	for end > 0 {
		l := lines[end-1]
		if l == "" || strings.HasPrefix(l, "          ") || isSpinner(l) {
			end--
			continue
		}
		break
	}
	// Older sessions can still draw the optional survey above the prompt.
	if end >= 2 && strings.HasSuffix(lines[end-2], "How is Claude doing this session? (optional)") &&
		strings.Join(strings.Fields(lines[end-1]), " ") == "1: Bad 2: Fine 3: Good 0: Dismiss" {
		return s, false
	}
	// The block runs up to its "● " line, or off the top of the screen.
	start := -1
	for i := end - 1; i >= 0; i-- {
		l := lines[i]
		if bullet(l) {
			start = i
			break
		}
		if l != "" && !strings.HasPrefix(l, "  ") {
			return s, false // a prompt, thinking, a spinner: not a reply
		}
	}
	if start < 0 {
		s.Cut = true
		start = 0
		for start < end && lines[start] == "" {
			start++
		}
	}
	block := lines[start:end]
	if len(block) == 0 {
		return s, false
	}
	first := block[0]
	if !s.Cut {
		first = strings.TrimPrefix(strings.TrimPrefix(first, "● "), "⏺ ")
		if isToolCall(first) {
			return s, false
		}
	}
	for _, l := range block {
		if strings.HasPrefix(strings.TrimSpace(l), "⎿") {
			return s, false // a tool's result under it
		}
	}
	// Undo the indent and the wrapping.
	var out []string
	prevWidth := 0
	for i, l := range block {
		width := displayWidth(l)
		var text string
		if i == 0 && !s.Cut {
			text = first
		} else {
			text = strings.TrimPrefix(l, "  ")
		}
		// A table's lines are its own, not wrapped ones, even when as wide
		// as the screen.
		if i > 0 && len(out) > 0 && text != "" && out[len(out)-1] != "" && !drawn(text) && !drawn(out[len(out)-1]) {
			next := strings.TrimLeft(text, " ")
			word := next
			if j := strings.IndexByte(next, ' '); j >= 0 {
				word = next[:j]
			}
			switch {
			case prevWidth >= cols:
				// Cut mid-word at the edge.
				out[len(out)-1] += next
				prevWidth = width
				continue
			case prevWidth+1+displayWidth(word) > cols:
				// The word did not fit on the line before.
				out[len(out)-1] += " " + next
				prevWidth = width
				continue
			}
		}
		out = append(out, text)
		prevWidth = width
	}
	s.Text = strings.TrimSpace(strings.Join(out, "\n"))
	return s, s.Text != ""
}

// isToolCall tells a tool call's header ("Bash(ls)", "Read(main.go)",
// "server - tool (MCP)(…)") from a reply: tool names are one capitalized
// word followed by "(".
func isToolCall(first string) bool {
	i := strings.IndexByte(first, '(')
	if i <= 0 {
		return false
	}
	if strings.Contains(first, " (MCP)(") {
		return true
	}
	name := first[:i]
	return !strings.Contains(name, " ") && unicode.IsUpper([]rune(name)[0])
}

// bullet starts a block: "●" on Linux, "⏺" on macOS.
func bullet(l string) bool {
	return strings.HasPrefix(l, "● ") || strings.HasPrefix(l, "⏺ ")
}

// boxRule is the prompt box's top edge, a line of "─".
func boxRule(l string) bool {
	t := strings.TrimSpace(l)
	return len([]rune(t)) >= 10 && strings.Trim(t, "─") == ""
}

// The spinner while Claude works ("✽ Orchestrating… (12s · ↓ 647
// tokens)") and the line it leaves after ("✻ Cooked for 12s").
func isSpinner(l string) bool {
	r := []rune(l)
	if len(r) < 3 || r[1] != ' ' {
		return false
	}
	return strings.ContainsRune("✻✽✶✢✳·*", r[0])
}

// displayWidth counts wide characters (Hangul, CJK, emoji) as two
// columns, as the terminal lays them out.
func displayWidth(s string) int {
	w := 0
	for _, r := range s {
		w++
		if wide(r) {
			w++
		}
	}
	return w
}

func wide(r rune) bool {
	switch {
	case r >= 0x1100 && r <= 0x115F,
		r >= 0x2E80 && r <= 0xA4CF,
		r >= 0xAC00 && r <= 0xD7A3,
		r >= 0xF900 && r <= 0xFAFF,
		r >= 0xFE30 && r <= 0xFE4F,
		r >= 0xFF00 && r <= 0xFF60,
		r >= 0xFFE0 && r <= 0xFFE6,
		r >= 0x1F300 && r <= 0x1F64F,
		r >= 0x1F900 && r <= 0x1F9FF,
		r >= 0x20000 && r <= 0x3FFFD:
		return true
	}
	return false
}

// SettledIn reports whether a reply read off the screen is the one the
// transcript already has: its start or its end matches, ignoring what the
// terminal draws differently (markdown marks, spacing, punctuation).
func SettledIn(s Streaming, transcript string) bool {
	screen, done := letters(s.Text), letters(transcript)
	if screen == "" || done == "" {
		return false
	}
	const n = 40
	if !s.Cut {
		head := screen[:min(len(screen), n)]
		if strings.HasPrefix(done, head) {
			return true
		}
	}
	tail := screen[max(0, len(screen)-n):]
	return strings.HasSuffix(done, tail)
}

// letters keeps only letters and digits, lower-cased.
func letters(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(s) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// drawn tells a line of a table Claude Code drew in boxes, or a rule
// between the records of one it drew as records.
func drawn(l string) bool {
	t := strings.TrimLeft(l, " ")
	return strings.HasPrefix(t, "┌") || strings.HasPrefix(t, "├") || strings.HasPrefix(t, "└") ||
		strings.HasPrefix(t, "│") || strings.HasPrefix(t, "────")
}
