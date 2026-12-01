package claude

import (
	"regexp"
	"strconv"
	"strings"
)

// Menu is a numbered choice Claude Code shows only in its terminal UI:
// /model, a slash command asking how to go on, a permission prompt no hook
// answered, and the like.
type Menu struct {
	Title string `json:"title"`
	// Body is the text between the title and the options.
	Body    string       `json:"body,omitempty"`
	Options []MenuOption `json:"options"`
	// Selected is the number of the option the cursor is on, 0 if none.
	Selected int `json:"selected,omitempty"`
	// More notes options scrolled out of view ("… +3 models").
	More string `json:"more,omitempty"`
	// Footer is the menu's key help ("Enter to continue · Esc to cancel").
	Footer string `json:"footer,omitempty"`
	// Kind is "plan" for the approval of a plan Claude wrote in plan mode.
	Kind string `json:"kind,omitempty"`
}

type MenuOption struct {
	Number      int    `json:"number"`
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
	// Input marks an option that takes text typed in its place ("Tell
	// Claude what to change").
	Input bool `json:"input,omitempty"`
}

var (
	// "❯ 2.  Opus 5.5 ✔   For complex work", "↓ 10. Opus 4.8", "  3. Fable"
	menuOption = regexp.MustCompile(`^\s*([❯›>↑↓]?)\s*(\d{1,2})\.\s+(\S.*?)\s*$`)
	// Label and description are set apart by a run of spaces.
	menuColumns = regexp.MustCompile(`\s{2,}`)
	menuMore    = regexp.MustCompile(`^\s*…\s*\+\d+`)
)

// ParseMenu finds a menu on a terminal screen: a footer line with "Esc
// to" (the key help every Claude Code menu shows), numbered options above
// it, and the title above those. It returns nil when there is none.
func ParseMenu(screen string) *Menu {
	lines := strings.Split(strings.TrimRight(screen, " \n"), "\n")
	// Menus are drawn at the bottom, their key help last.
	footer := -1
	for i := len(lines) - 1; i >= 0 && i >= len(lines)-4; i-- {
		l := lines[i]
		// ExitPlanMode's approval shows "ctrl+g to edit in Vim · <plan file>".
		// Codex writes its key help lowercase: "Press enter to confirm or esc to cancel".
		lc := strings.ToLower(l)
		if strings.Contains(lc, "esc to cancel") || strings.Contains(l, "ctrl+g to edit") || strings.Contains(lc, "esc to ") && (strings.Contains(lc, "enter to ") || strings.Contains(l, "to select") || strings.Contains(l, "to navigate")) {
			footer = i
			break
		}
	}
	if footer < 0 {
		return nil
	}
	m := &Menu{Footer: strings.TrimSpace(lines[footer])}
	top := -1
	var opts []MenuOption
	for i := footer - 1; i >= 0; i-- {
		l := lines[i]
		if g := menuOption.FindStringSubmatch(l); g != nil {
			n, _ := strconv.Atoi(g[2])
			label, desc, _ := strings.Cut(menuColumns.ReplaceAllString(g[3], "\x00"), "\x00")
			opts = append([]MenuOption{{Number: n, Label: strings.TrimSpace(label), Description: strings.ReplaceAll(desc, "\x00", " ")}}, opts...)
			if g[1] == "❯" || g[1] == "›" || g[1] == ">" {
				m.Selected = n
			}
			top = i
			continue
		}
		if menuMore.MatchString(l) && top < 0 {
			m.More = strings.TrimSpace(l)
			continue
		}
		if top >= 0 && strings.TrimSpace(l) == "" {
			break // the blank line above the options
		}
		if top >= 0 {
			// A description wrapped onto its own line.
			if strings.HasPrefix(l, strings.Repeat(" ", indent(lines[top])+3)) && len(opts) > 0 {
				opts[0].Description = strings.TrimSpace(opts[0].Description + " " + strings.TrimSpace(l))
				continue
			}
			break
		}
		// Lines between the options and the footer (an effort slider,
		// "… +3 more") are not part of the choice, but a menu has its
		// options close above the key help.
		if footer-i > 6 {
			return nil
		}
	}
	if len(opts) < 2 {
		return nil
	}
	// Numbers must count up by one, or this is not a menu.
	for i := 1; i < len(opts); i++ {
		if opts[i].Number != opts[i-1].Number+1 {
			return nil
		}
	}
	// The title block: non-blank lines above the options, up to a blank
	// line or a rule.
	var block []string
	for i := top - 1; i >= 0; i-- {
		t := strings.TrimSpace(lines[i])
		if t == "" {
			if len(block) > 0 {
				break
			}
			continue
		}
		if isRule(t) {
			break
		}
		block = append([]string{t}, block...)
	}
	if len(block) == 0 {
		return nil
	}
	m.Title = block[0]
	m.Body = strings.Join(block[1:], " ")
	for i, o := range opts {
		if strings.HasPrefix(o.Label, "Tell Claude ") {
			opts[i].Input = true
		}
	}
	m.Options = opts
	if strings.Contains(m.Footer, "/plans/") || strings.Contains(m.Title, "written up a plan") {
		m.Kind = "plan"
	}
	return m
}

func indent(s string) int { return len(s) - len(strings.TrimLeft(s, " ")) }

// isRule reports whether a line is a border: it starts with a run of box
// drawing characters (some carry a label, like "▔▔▔ ◐ medium · /effort ▔").
func isRule(s string) bool {
	n := 0
	for _, r := range s {
		if !strings.ContainsRune("─━═▔▁╌┄│╭╮╰╯┌┐└┘", r) {
			break
		}
		n++
	}
	return n >= 3
}
