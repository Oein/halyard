package claude

import "testing"

func TestInterruptedAtPrompt(t *testing.T) {
	rule := "────────────────────────────────────────"
	cases := []struct {
		name   string
		screen string
		want   bool
	}{
		{"esc before a reply, prompt put back", "❯ Write an essay about knots.\n\n  ⎿  Interrupted · What should Claude do instead?\n" +
			"                tmux focus-events off\n" + rule + "\n❯ Write an essay about knots.\n" + rule + "\n  ⏸ manual mode on\n", true},
		{"esc during a reply", "● # Knots\n\n  Some text\n  ⎿  Interrupted · What should Claude do instead?\n\n" + rule + "\n❯ \n" + rule + "\n", true},
		{"a new turn after it", "  ⎿  Interrupted · What should Claude do instead?\n\n❯ try again\n\n✻ Kerfuffling…\n\n" + rule + "\n❯ \n" + rule + "\n", false},
		{"a reply after it", "  ⎿  Interrupted · What should Claude do instead?\n❯ again\n● Done.\n" + rule + "\n❯ \n" + rule + "\n", false},
		{"working", "❯ hi\n\n✻ Kerfuffling…\n  ⎿  Tip: Run claude --continue\n" + rule + "\n❯ \n" + rule + "\n", false},
		{"no box", "  ⎿  Interrupted · What should Claude do instead?\n", false},
	}
	for _, c := range cases {
		if got := InterruptedAtPrompt(c.screen); got != c.want {
			t.Errorf("%s: got %v", c.name, got)
		}
	}
}

func TestPromptShown(t *testing.T) {
	if !PromptShown("✻ done\n────\n❯ hello\n────") || PromptShown("Loading…\nTip: something") {
		t.Fatal("prompt box")
	}
}
