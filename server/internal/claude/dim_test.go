package claude

import (
	"strings"
	"testing"

	"remotecl/server/internal/vt10x"
)

func screenWith(chunks ...string) vt10x.Terminal {
	t := vt10x.New(vt10x.WithSize(60, 8))
	var d DimMarker
	for _, c := range chunks {
		_, _ = t.Write(d.Rewrite([]byte(c)))
	}
	return t
}

const rule = "────────────────────────────────────────"

func TestSuggestion(t *testing.T) {
	// As Claude Code draws it: the box, a dim suggestion in it.
	s := screenWith("● done\r\n" + rule + "\r\n❯ \x1b[2mnow write the full script\x1b[22m\r\n" + rule + "\r\n")
	if got := Suggestion(s); got != "now write the full script" {
		t.Fatalf("%q", got)
	}
	// The escape cut between two chunks of output.
	s = screenWith("● done\r\n"+rule+"\r\n❯ \x1b[", "2mrun the tests\x1b[0m\r\n"+rule+"\r\n")
	if got := Suggestion(s); got != "run the tests" {
		t.Fatalf("split: %q", got)
	}
	// Typed text is not a suggestion.
	if got := Suggestion(screenWith(rule + "\r\n❯ ab\r\n" + rule + "\r\n")); got != "" {
		t.Fatalf("typed: %q", got)
	}
	// Nor are Claude Code's standing hints.
	if got := Suggestion(screenWith(rule + "\r\n❯ \x1b[2mTry \"edit <filepath> to...\"\x1b[22m\r\n" + rule + "\r\n")); got != "" {
		t.Fatalf("hint: %q", got)
	}
	// A truecolor "2" is a color, not dim.
	if got := Suggestion(screenWith(rule + "\r\n❯ \x1b[38;2;2;2;2mred\x1b[39m\r\n" + rule + "\r\n")); got != "" {
		t.Fatalf("color: %q", got)
	}
	// No box, no suggestion.
	if got := Suggestion(screenWith("plain text\r\n")); got != "" {
		t.Fatalf("no box: %q", got)
	}
}

func TestRewriteSGR(t *testing.T) {
	for in, want := range map[string]string{
		"2":            "5",
		"22":           "22;25",
		"1;2;3":        "1;5;3",
		"38;5;2":       "38;5;2",
		"38;2;2;2;2;2": "38;2;2;2;2;5",
		"":             "",
	} {
		if got := rewriteSGR(in); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
}

// The screen may be read while the box is being drawn, its lower rule not
// there yet and the prompt on the last line.
func TestSuggestionUnfinishedBox(t *testing.T) {
	term := vt10x.New(vt10x.WithSize(40, 10))
	_, _ = term.Write([]byte(strings.Repeat("\r\n", 8) + strings.Repeat("─", 40) + "\r\n❯ "))
	if got := Suggestion(term); got != "" {
		t.Fatalf("got %q", got)
	}
}
