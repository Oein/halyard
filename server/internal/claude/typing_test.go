package claude

import (
	"strings"
	"testing"
	"unicode/utf8"
)

func TestTypingPieces(t *testing.T) {
	join := func(ps []string) string { return strings.Join(ps, "") }
	for _, text := range []string{
		"hello",
		"line one\nline two\n\nAttached file: /tmp/x.png",
		strings.Repeat("단어 ", 300) + "\n" + strings.Repeat("word ", 100),
	} {
		ps := typingPieces(text)
		if join(ps) != text {
			t.Fatalf("pieces of %q lost text", text[:10])
		}
		for _, p := range ps {
			if len(p) > 200 || !utf8.ValidString(p) {
				t.Fatalf("piece of %d bytes, valid %v", len(p), utf8.ValidString(p))
			}
			if strings.Count(p, "\n") > 1 || (strings.Contains(p, "\n") && !strings.HasSuffix(p, "\n")) {
				t.Fatalf("a piece crosses a line: %q", p)
			}
		}
	}
	// Mode keys go in as text; tabs as spaces.
	if ps := typingPieces("#1 priority"); ps[0] != "\x1b[200~#\x1b[201~" || join(ps[1:]) != "1 priority" {
		t.Fatalf("%q", ps)
	}
	if ps := typingPieces("a\tb"); join(ps) != "a    b" {
		t.Fatalf("%q", ps)
	}
}
