package claude

import (
	"os"
	"strings"
	"testing"

	"remotecl/server/internal/vt10x"
)

func TestParseMenuModelPicker(t *testing.T) {
	// Recorded from claude 2.1.316 after typing /model.
	raw, err := os.ReadFile("testdata/model-picker.raw")
	if err != nil {
		t.Fatal(err)
	}
	term := vt10x.New(vt10x.WithSize(120, 40))
	_, _ = term.Write(raw)
	m := ParseMenu(term.String())
	if m == nil {
		t.Fatalf("no menu in\n%s", term.String())
	}
	if m.Title != "Select model" || m.Selected != 2 || len(m.Options) != 10 || m.More != "… +3 models" {
		t.Fatalf("%+v", m)
	}
	if o := m.Options[0]; o.Number != 1 || o.Label != "Default (recommended)" || o.Description != "Opus 5.5 · Best for everyday, complex tasks" {
		t.Fatalf("option 1 = %+v", o)
	}
	if m.Options[9].Label != "Opus 4.8" {
		t.Fatalf("option 10 = %+v", m.Options[9])
	}
}

func TestParseMenuScreens(t *testing.T) {
	setup := `
● 네, 설치됐습니다.

✻ Worked for 4s · done 9:59 AM
────────────────────────────────────────

  You already have auto-mode entries — add to them, or start fresh?

  ❯ 1. Add to them (keeps your existing entries)
  ↓ 2. Start fresh (replaces the environment section)

  Enter to continue · Esc to cancel
`
	m := ParseMenu(setup)
	if m == nil || m.Title != "You already have auto-mode entries — add to them, or start fresh?" || m.Selected != 1 ||
		len(m.Options) != 2 || m.Options[1].Label != "Start fresh (replaces the environment section)" {
		t.Fatalf("%+v", m)
	}

	// A permission prompt no hook answered (recorded from claude 2.1.316).
	perm := `
● Running 1 shell command…
  ⎿  $ for i in 1 2 3; do echo tick $i; done
────────────────────────────────────────
 Bash command
 Print three ticks
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
 for i in 1 2 3; do echo tick $i; done
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
 A variable in this command can't be checked before it runs
 Do you want to proceed?
 ❯ 1. Yes
   2. Yes, and switch to auto mode · auto mode handles these prompts for you
   3. No
 Esc to cancel · Tab to amend
`
	m = ParseMenu(perm)
	if m == nil || m.Title != "A variable in this command can't be checked before it runs" || m.Body != "Do you want to proceed?" || len(m.Options) != 3 || m.Selected != 1 {
		t.Fatalf("%+v", m)
	}

	// A numbered list in Claude's answer, with the usual prompt below.
	chat := `
● Steps:
  1. Build it
  2. Ship it

╭──────────────────────────╮
│ >                        │
╰──────────────────────────╯
  ? for shortcuts
`
	if m := ParseMenu(chat); m != nil {
		t.Fatalf("not a menu: %+v", m)
	}
}

func TestParseMenuExitPlan(t *testing.T) {
	// ExitPlanMode's approval, recorded from claude 2.1.316.
	b, err := os.ReadFile("testdata/exit-plan.screen")
	if err != nil {
		t.Fatal(err)
	}
	m := ParseMenu(string(b))
	if m == nil || m.Kind != "plan" || len(m.Options) != 3 || m.Selected != 1 ||
		m.Title != "Claude has written up a plan and is ready to execute. Would you like to proceed?" {
		t.Fatalf("%+v", m)
	}
	if m.Options[1].Label != "Yes, manually approve edits" || m.Options[0].Input || !m.Options[2].Input {
		t.Fatalf("options %+v", m.Options)
	}
}

// Codex's approval, as it draws it: lowercase key help, "›" for the cursor.
func TestParseCodexApproval(t *testing.T) {
	screen := strings.Join([]string{
		"  Environment: local",
		"",
		"  Reason: GitHub에서 Oein/slyder-android 저장소가 이미 있는지 확인하도록 허용할까요?",
		"",
		"  $ gh repo view Oein/slyder-android --json nameWithOwner,visibility,defaultBranchRef",
		"",
		"",
		"› 1. Yes, proceed (y)",
		"  2. Yes, and don't ask again for commands that start with `gh repo view` (p)",
		"  3. No, and tell Codex what to do differently (esc)",
		"",
		"  Press enter to confirm or esc to cancel",
	}, "\n")
	m := ParseMenu(screen)
	if m == nil {
		t.Fatal("not read as a menu")
	}
	if len(m.Options) != 3 || m.Selected != 1 || !strings.HasPrefix(m.Options[0].Label, "Yes, proceed") {
		t.Fatalf("menu %+v", m)
	}
}
