package claude

import (
	"strings"
)

// AccountMenu is the Kind of the two dialogs Claude Code shows when a
// conversation is resumed on another account than it was started on: what
// to do about it, then whether to share its history with that account.
// Their options carry no numbers; they are counted from 1 here.
const AccountMenu = "account"

const (
	otherAccountTitle = "This session belongs to another account"
	copyAccountTitle  = "Copy this session to "
	copyAccountBody   = "Continuing this conversation in a new account shares its history, including the files that Claude read, with that account."
)

// ParseAccountMenu finds one of those dialogs on a terminal screen, its
// texts in Korean where they are the known ones.
func ParseAccountMenu(screen string) *Menu {
	// Paragraphs: the title, what it says, the options, the key help.
	var paras [][]string
	blank := true
	for _, l := range strings.Split(screen, "\n") {
		l = strings.TrimRight(l, " ")
		if t := strings.TrimSpace(l); t == "" || isRule(t) {
			blank = true
			continue
		}
		if blank {
			paras = append(paras, nil)
			blank = false
		}
		paras[len(paras)-1] = append(paras[len(paras)-1], l)
	}
	n := len(paras)
	if n < 4 {
		return nil
	}
	footer := joined(paras[n-1])
	if !strings.HasPrefix(footer, "enter to confirm") || !strings.Contains(footer, "esc to ") {
		return nil
	}
	title := -1
	for i := n - 3; i >= 0 && i >= n-6; i-- {
		if t := joined(paras[i]); t == otherAccountTitle || strings.HasPrefix(t, copyAccountTitle) {
			title = i
			break
		}
	}
	if title < 0 {
		return nil
	}
	m := &Menu{Kind: AccountMenu, Title: joined(paras[title]), Footer: footer}
	lines := paras[n-2]
	// The labels start at one column, the cursor two before it. A label
	// wrapped on a narrow terminal goes on at that same column, so the
	// options are told by how they begin.
	for _, l := range lines {
		t := strings.TrimSpace(l)
		label, selected := strings.CutPrefix(t, "❯")
		label = strings.TrimSpace(label)
		if !selected && !accountOption(label) && len(m.Options) > 0 {
			m.Options[len(m.Options)-1].Label += " " + label
			continue
		}
		m.Options = append(m.Options, MenuOption{Number: len(m.Options) + 1, Label: label})
		if selected {
			m.Selected = len(m.Options)
		}
	}
	if len(m.Options) < 2 || m.Selected == 0 {
		return nil // still being drawn
	}
	var body []string
	for _, p := range paras[title+1 : n-2] {
		body = append(body, joined(p))
	}
	m.Body = strings.Join(body, " ")
	m.translateAccount()
	return m
}

func accountOption(label string) bool {
	for _, p := range []string{"Exit Claude Code", "Change login", "Copy to ", "Continue", "Go Back"} {
		// "continue", lowercase, is the end of a wrapped "Copy to …".
		if strings.HasPrefix(label, p) {
			return true
		}
	}
	return false
}

func (m *Menu) translateAccount() {
	if m.Title == otherAccountTitle {
		m.Title = "이 대화는 다른 계정으로 시작했습니다"
		if _, email, ok := strings.Cut(m.Body, "Logged in as "); ok {
			m.Body = "지금 로그인한 계정은 " + strings.TrimSpace(email) + "입니다. 이어서 하려면 대화를 이 계정으로 복사해야 합니다."
		}
	} else if to, ok := strings.CutSuffix(strings.TrimPrefix(m.Title, copyAccountTitle), "?"); ok {
		m.Title = "이 대화를 " + to + " 계정으로 복사할까요?"
		if m.Body == copyAccountBody {
			m.Body = "계속하면 Claude가 읽은 파일을 포함한 대화 기록이 새 계정과 공유됩니다."
		}
	}
	for i, o := range m.Options {
		switch o.Label {
		case "Exit Claude Code":
			m.Options[i].Label = "Claude Code 종료"
		case "Change login":
			m.Options[i].Label = "로그인 변경 (터미널에서 진행)"
		case "Continue":
			m.Options[i].Label = "계속"
		case "Go Back":
			m.Options[i].Label = "뒤로"
		default:
			if to, ok := strings.CutPrefix(o.Label, "Copy to "); ok {
				if to, ok = strings.CutSuffix(to, " and continue"); ok {
					m.Options[i].Label = to + " 계정으로 복사해서 계속"
				}
			}
		}
	}
}

func joined(lines []string) string {
	return strings.Join(strings.Fields(strings.Join(lines, " ")), " ")
}
