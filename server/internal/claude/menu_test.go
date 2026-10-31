package claude

import (
	"os"
	"testing"

	"github.com/hinshun/vt10x"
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
