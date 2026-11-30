package claude

import (
	"strings"
)

// ScreenMode reads the permission mode off Claude Code's screen: the line
// under its prompt box names it ("⏵⏵ accept edits on (shift+tab to
// cycle)"), and names none in the default mode ("? for shortcuts"). ok is
// false while the prompt box is not on screen (a dialog, a menu), when
// the screen says nothing either way.
func ScreenMode(screen string) (mode string, ok bool) {
	lines := strings.Split(screen, "\n")
	// The prompt box: a rule, a "❯" line (and its continuations), a rule.
	top := -1
	for i := len(lines) - 1; i > 0; i-- {
		if strings.HasPrefix(strings.TrimSpace(lines[i]), "❯") && boxRule(lines[i-1]) {
			top = i - 1
			break
		}
	}
	if top < 0 {
		return "", false
	}
	bottom := -1
	for i := top + 2; i < len(lines); i++ {
		if boxRule(lines[i]) {
			bottom = i
			break
		}
	}
	if bottom < 0 {
		return "", false
	}
	var footer strings.Builder
	for _, l := range lines[bottom+1:] {
		footer.WriteString(l)
	}
	f := whitespace.ReplaceAllString(strings.ToLower(footer.String()), "")
	best, at := "", -1
	for marker, m := range modeMarkers {
		if i := strings.Index(f, strings.ToLower(marker)); i >= 0 && (at < 0 || i < at) {
			best, at = m, i
		}
	}
	if best != "" {
		return best, true
	}
	if strings.TrimSpace(footer.String()) == "" {
		// Nothing under the box yet (still drawing): no telling.
		return "", false
	}
	return "default", true
}
