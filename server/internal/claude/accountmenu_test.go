package claude

import (
	"os"
	"strings"
	"testing"

	"remotecl/server/internal/vt10x"
)

func TestParseAccountMenu(t *testing.T) {
	// Recorded from claude 2.1.353 resuming another account's conversation.
	raw, err := os.ReadFile("testdata/other-account.raw")
	if err != nil {
		t.Fatal(err)
	}
	term := vt10x.New(vt10x.WithSize(80, 30))
	_, _ = term.Write(raw)
	m := ParseAccountMenu(term.String())
	if m == nil {
		t.Fatalf("no menu in\n%s", term.String())
	}
	if m.Kind != AccountMenu || m.Selected != 1 || len(m.Options) != 3 || !strings.Contains(m.Body, "kim.parks@example.test입니다") ||
		m.Options[2].Number != 3 || m.Options[2].Label != "kim.parks@example.test 계정으로 복사해서 계속" {
		t.Fatalf("%+v", m)
	}

	// A phone's width wraps the options and the title.
	m = ParseAccountMenu(`
● General reply

▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  This session belongs to another account

  Started as    another account
  Logged in as  kim.park@example.test

    Exit Claude Code
    Change login
  ❯ Copy to kim.park@example.test and
    continue


  enter to confirm · esc to exit
`)
	if m == nil || m.Selected != 3 || len(m.Options) != 3 || m.Options[2].Label != "kim.park@example.test 계정으로 복사해서 계속" {
		t.Fatalf("%+v", m)
	}
	m = ParseAccountMenu(`
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  Copy this session to
  kim.park@example.test?

  Continuing this conversation in a new
  account shares its history, including
  the files that Claude read, with that
  account.

    Continue
  ❯ Go Back


  enter to confirm · esc to cancel
`)
	if m == nil || m.Selected != 2 || len(m.Options) != 2 || m.Title != "이 대화를 kim.park@example.test 계정으로 복사할까요?" ||
		!strings.Contains(m.Body, "공유됩니다") || m.Options[0].Label != "계속" {
		t.Fatalf("%+v", m)
	}

	// The trust dialog looks alike, and is answered its own way; a reply
	// quoting the title is no dialog.
	for _, s := range []string{
		"  Trust this folder?\n\n  /tmp/x\n\n  ❯ No, exit\n    Yes, I trust this folder\n\n  enter to confirm · esc to cancel\n",
		"● This session belongs to another account\n\n  as it says.\n\n────────\n❯ \n────────\n  ⏵⏵ auto mode on\n",
	} {
		if m := ParseAccountMenu(s); m != nil {
			t.Fatalf("%+v in\n%s", m, s)
		}
	}
}
