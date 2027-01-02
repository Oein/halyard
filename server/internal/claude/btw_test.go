package claude

import "testing"

// Footers as Claude Code 2.1.358 draws them.
func TestReadBtwPanel(t *testing.T) {
	for screen, want := range map[string]BtwPanel{
		"▔▔▔▔\n  /btw hi\n    ✽ Answering…\n  esc to close":          BtwOverlay,
		"▔▔▔▔\n  /btw hi\n  c to copy · f to fork ·\n  esc to close": BtwOverlayAnswered,
		"❯ \n  ⏵⏵ auto mode on":                                      BtwNone,
		"✻ Thinking… (esc to interrupt)":                             BtwNone,
		"│ ✶ Answering…\n│   esc to stop · ctrl+x x to close":        BtwAnswering,
		"│ ● 4\n│   esc to go back · ctrl+x x to close":              BtwAnswered,
		"│   esc to go back · ctrl+x c/f/s to copy/fork/send":        BtwAnswered,
		"│ ✘ No answer.\n│   esc to go back · ctrl+x x to close":     BtwNoAnswer,
		"│ ● 4\n│   ctrl+x tab to type here · /btw to hide":          BtwUnfocused,
	} {
		if got := ReadBtwPanel(screen); got != want {
			t.Errorf("ReadBtwPanel(%q) = %d, want %d", screen, got, want)
		}
	}
}
