package claude

import "testing"

func TestModes(t *testing.T) {
	var m modes
	m.scan([]byte("hi\x1b[?1049h\x1b[?1000;1006hx\x1b[?25l\x1b[?2004h\x1b[?2004lz\x1b[?100"))
	if got, want := string(m.sequence()), "\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h"; got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	m.scan([]byte("\x1b[?1049l\x1b[?25h"))
	if got, want := string(m.sequence()), "\x1b[?1000h\x1b[?1006h"; got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	var none modes
	if s := none.sequence(); len(s) != 0 {
		t.Fatalf("fresh %q", s)
	}
}
