package claude

import (
	"strings"
	"testing"
)

func TestScreenModeFooter(t *testing.T) {
	rule := strings.Repeat("─", 40)
	screen := func(footer ...string) string {
		return strings.Join(append([]string{"● done", "", rule, "❯ ", rule}, footer...), "\n")
	}
	for _, c := range []struct {
		screen string
		mode   string
		ok     bool
	}{
		{screen("  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents"), "bypassPermissions", true},
		{screen("  ⏵⏵ accept edits on (shift+tab to cycle)"), "acceptEdits", true},
		{screen("  ⏸ plan mode on (shift+tab to cycle)"), "plan", true},
		{screen("  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"), "auto", true},
		// Back to the default: the footer names no mode.
		{screen("  ? for shortcuts                                    ◐ medium · /effort"), "default", true},
		{screen("  esc to interrupt"), "default", true},
		{screen(), "", false},
		// A menu over the box: no telling.
		{"Select model\n❯ 1. Opus\n  2. Sonnet\n", "", false},
	} {
		mode, ok := ScreenMode(c.screen)
		if mode != c.mode || ok != c.ok {
			t.Errorf("%q: %q %v, want %q %v", c.screen[len(c.screen)-30:], mode, ok, c.mode, c.ok)
		}
	}
}
