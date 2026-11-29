package vt10x

import (
	"strings"
	"testing"
)

// Wide characters take two cells, as the programs drawing count them: a
// cursor moved past them lands where they meant, with no gap or overlap.
func TestWideCharacters(t *testing.T) {
	term := New(WithSize(10, 3))
	_, _ = term.Write([]byte("가나\x1b[5G다\r\n"))
	if got := strings.Split(term.String(), "\n")[0]; got != "가나다    " {
		t.Fatalf("%q", got)
	}
	// Redrawn in place, as a TUI does: no leftovers.
	_, _ = term.Write([]byte("\x1b[1;1H나가\x1b[1;5H라"))
	if got := strings.Split(term.String(), "\n")[0]; got != "나가라    " {
		t.Fatalf("redrawn %q", got)
	}
	// One that does not fit in the last column goes on the next line.
	term = New(WithSize(5, 3))
	_, _ = term.Write([]byte("abcd한"))
	lines := strings.Split(term.String(), "\n")
	if lines[0] != "abcd " || !strings.HasPrefix(lines[1], "한") {
		t.Fatalf("%q", lines)
	}
}
