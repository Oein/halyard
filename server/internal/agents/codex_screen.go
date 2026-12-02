package agents

import (
	"regexp"
	"strings"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/vt10x"
)

// CodexThreadConflict reports the recovery screen shown when another app
// owns the conversation. Terminal wrapping may split either sentence.
func CodexThreadConflict(screen string) bool {
	text := strings.Join(strings.Fields(screen), " ")
	return strings.Contains(text, "This conversation is open in another app") &&
		strings.Contains(text, "Close it there and press R to continue here. r retry f fork")
}

// codexComposer is the row of Codex's input box ("› …", the last such row
// on the screen), or -1. A menu draws its cursor the same way ("› 1."):
// with one on screen there is no box to read.
func codexComposer(lines []string) int {
	screen := strings.Join(lines, "\n")
	if CodexThreadConflict(screen) || claude.ParseMenu(screen) != nil {
		return -1
	}
	for y := len(lines) - 1; y >= 0; y-- {
		l := strings.TrimRight(lines[y], " ")
		if strings.HasPrefix(l, "› ") || l == "›" {
			return y
		}
	}
	return -1
}

// CodexComposerText is what is typed in Codex's input box, or "" when it
// is empty: blank, or its placeholder ("Ask Codex to do anything"), drawn
// dim. The terminal must be fed through claude.DimMarker.
func CodexComposerText(term vt10x.Terminal) string {
	lines := strings.Split(term.String(), "\n")
	y := codexComposer(lines)
	if y < 0 {
		return ""
	}
	cols, _ := term.Size()
	var b strings.Builder
	typed := false
	for x := 2; x < cols; x++ {
		g := term.Cell(x, y)
		if g.WideTail() {
			continue // the right half of the character before
		}
		if g.Char == ' ' || g.Char == 0 || g.Char == '\u00a0' {
			b.WriteRune(' ')
			continue
		}
		if g.Mode&claude.AttrDim == 0 {
			typed = true
		}
		b.WriteRune(g.Char)
	}
	if !typed {
		return ""
	}
	return strings.TrimSpace(b.String())
}

// codexFooter is the line under Codex's input box naming the model and
// its effort: "GPT-6.2-Sol high · /path · …" ("default" for the model's
// own effort).
var codexFooter = regexp.MustCompile(`^\s+(\S.*?) (default|none|minimal|low|medium|high|xhigh|max|ultra)(?: · |\s*$)`)

// CodexFooter reads the model's display name and effort off the line
// under Codex's input box; effort is "" for the model's default. ok is
// false when it is not on the screen.
func CodexFooter(screen string) (name, effort string, ok bool) {
	lines := strings.Split(screen, "\n")
	y := codexComposer(lines)
	if y < 0 {
		return "", "", false
	}
	for _, l := range lines[y+1:] {
		if m := codexFooter.FindStringSubmatch(l); m != nil {
			if m[2] == "default" {
				m[2] = ""
			}
			return m[1], m[2], true
		}
	}
	return "", "", false
}

// CodexModelByName finds a model in Codex's cache by its display name, as
// its footer shows it, or its slug.
func CodexModelByName(name string) (CodexModel, bool) {
	for _, m := range CodexModels() {
		if strings.EqualFold(m.DisplayName, name) || strings.EqualFold(m.Slug, name) {
			return m, true
		}
	}
	return CodexModel{}, false
}

// CodexPlanMode: Codex's footer says its Plan collaboration mode is on
// ("Plan mode (shift+tab to cycle)").
func CodexPlanMode(screen string) bool {
	lines := strings.Split(screen, "\n")
	y := codexComposer(lines)
	if y < 0 {
		return false
	}
	for _, l := range lines[y+1:] {
		if strings.Contains(l, "Plan mode (") {
			return true
		}
	}
	return false
}

// codexLastHistory is the last line of Codex's history on the screen: the
// last one above its input box (or bottom view) that starts at the left
// edge ("• …", "■ …").
func codexLastHistory(lines []string) string {
	end := codexComposer(lines)
	if end < 0 {
		end = len(lines)
	}
	for y := end - 1; y >= 0; y-- {
		l := strings.TrimRight(lines[y], " ")
		if l != "" && !strings.HasPrefix(l, " ") {
			return l
		}
	}
	return ""
}

// CodexNewLine is a line matching match that Codex printed since the
// screen showed before: one more such line on the screen than then, or
// one that has become the last line of its history. Its marker ("• ",
// "■ ") is cut off.
func CodexNewLine(before, now string, match func(string) bool) (string, bool) {
	count := func(lines []string) (n int, last string) {
		for _, l := range lines {
			if match(l) {
				n, last = n+1, l
			}
		}
		return n, last
	}
	bl, nl := strings.Split(before, "\n"), strings.Split(now, "\n")
	nb, _ := count(bl)
	nn, last := count(nl)
	switch h := codexLastHistory(nl); {
	case nn > nb:
	case match(h) && h != codexLastHistory(bl):
		last = h
	default:
		return "", false
	}
	last = strings.TrimSpace(last)
	for _, m := range []string{"• ", "■ ", "⚠ "} {
		last = strings.TrimPrefix(last, m)
	}
	return last, true
}

// CodexQueuedInputs reads Codex's native queue preview above its composer.
// ok is false when another screen covers the composer.
func CodexQueuedInputs(screen string) (messages []string, ok bool) {
	lines := strings.Split(screen, "\n")
	composer := codexComposer(lines)
	if composer < 0 || CodexBrowsing(screen) {
		return nil, false
	}
	inQueue := false
	var current []string
	flush := func() {
		if len(current) != 0 {
			messages = append(messages, strings.TrimRight(strings.Join(current, "\n"), "\n"))
			current = nil
		}
	}
	for _, line := range lines[:composer] {
		text := strings.TrimSpace(line)
		switch {
		case strings.HasPrefix(line, "› "):
			messages = nil
			current, inQueue = nil, false
		case codexQueueHeader(line):
			flush()
			inQueue = true
		case inQueue && strings.HasPrefix(line, "  ↳ "):
			flush()
			current = []string{strings.TrimSpace(strings.TrimPrefix(line, "  ↳ "))}
		case inQueue && len(current) > 0 && (text == "" ||
			strings.HasPrefix(line, "    ") && !strings.HasSuffix(text, " edit last queued message")):
			current = append(current, text)
		default:
			flush()
			inQueue = false
		}
	}
	flush()
	return messages, true
}

func codexQueueHeader(line string) bool {
	text := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(line), "•"))
	return text == "Queued follow-up inputs" || text == "Queued messages" ||
		strings.HasPrefix(text, "Queued messages (") || text == "Messages to be submitted at end of turn"
}

// CodexBrowsing: Codex's transcript browser (Esc Esc) is open, its footer
// "Browsing transcript · ↑↓/jk scroll · ←→/hl prompts · ^t details · ↵
// rewind · esc back" (shorter on a narrow screen: "Browsing · …").
func CodexBrowsing(screen string) bool {
	for _, l := range strings.Split(screen, "\n") {
		t := strings.TrimSpace(l)
		if t == "Browsing" || strings.HasPrefix(t, "Browsing transcript") || strings.HasPrefix(t, "Browsing ·") {
			return true
		}
	}
	return false
}

// CodexBacktrackSelected is the prompt Codex's transcript browser has
// chosen to rewind to (its first line, as drawn): the "› …" row drawn in
// reverse video. ok is false when the browser is not open, or no prompt is
// chosen.
//
// Codex starts on the last prompt; ← goes to the one before.
func CodexBacktrackSelected(term vt10x.Terminal) (string, bool) {
	text, _, ok := CodexBacktrackSelection(term)
	return text, ok
}

// CodexBacktrackSelection is CodexBacktrackSelected with the row the
// prompt is drawn on, which tells a move between prompts drawn alike.
func CodexBacktrackSelection(term vt10x.Terminal) (text string, row int, ok bool) {
	screen := term.String()
	if !CodexBrowsing(screen) {
		return "", -1, false
	}
	lines := strings.Split(screen, "\n")
	cols, _ := term.Size()
	for y, l := range lines {
		if !strings.HasPrefix(l, "› ") || cols <= 2 {
			continue
		}
		// The prompt's text, past the marker and its space.
		x := 2
		for x < cols && term.Cell(x, y).Char == ' ' {
			x++
		}
		if x < cols && term.Cell(x, y).Reverse() {
			return strings.TrimSpace(strings.TrimPrefix(strings.TrimRight(l, " "), "› ")), y, true
		}
	}
	return "", -1, false
}

// CodexSameStart tells whether a prompt as Codex draws it (its first
// line, wrapped to the screen) is the start of text.
func CodexSameStart(drawn, text string) bool {
	d := strings.Join(strings.Fields(drawn), " ")
	first, _, _ := strings.Cut(strings.TrimSpace(text), "\n")
	return d != "" && strings.HasPrefix(strings.Join(strings.Fields(first), " "), d)
}

// CodexErrorLine is the error Codex shows last on its screen, "" for
// none: its history cell for an error is a line marked "■ " ("■ The
// 'x' model is not supported when using Codex with a ChatGPT account."),
// as is the note an interrupted turn ends with, which is no error.
func CodexErrorLine(screen string) string {
	lines := strings.Split(screen, "\n")
	for y := len(lines) - 1; y >= 0; y-- {
		l := strings.TrimSpace(lines[y])
		rest, ok := strings.CutPrefix(l, "■ ")
		if !ok || strings.HasPrefix(rest, "Conversation interrupted") {
			continue
		}
		return strings.TrimSpace(rest)
	}
	return ""
}
