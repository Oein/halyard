package claude

import (
	"os"
	"strings"
	"testing"
)

func screenFile(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// The screens are a real Claude Code 2.1 session replayed at three
// moments: early in a reply, after it filled the screen, and done.
func TestParseStreaming(t *testing.T) {
	s, ok := ParseStreaming(screenFile(t, "stream-4.6.screen"), 80)
	if !ok || s.Cut {
		t.Fatalf("early: %+v %v", s, ok)
	}
	want := "1. The bowline makes a fixed loop that won't slip or jam.\n" +
		"2. Sailors call the bowline the \"king of knots.\"\n" +
		"3. A bowline can be untied easily even after heavy loading.\n" +
		"4."
	if s.Text != want {
		t.Fatalf("early text:\n%s", s.Text)
	}

	s, ok = ParseStreaming(screenFile(t, "stream-9.4.screen"), 80)
	if !ok || !s.Cut {
		t.Fatalf("scrolled: %+v %v", s, ok)
	}
	if !strings.HasPrefix(s.Text, "8. The round turn") || !strings.HasSuffix(s.Text, "\n23.") {
		t.Fatalf("scrolled text:\n%s", s.Text)
	}
	// A wrapped line comes back as one.
	if !strings.Contains(s.Text, "15. The trucker's hitch gives you mechanical advantage when you tension a line.\n") {
		t.Fatalf("not unwrapped:\n%s", s.Text)
	}

	// Done, the spinner line below it changes nothing.
	s, ok = ParseStreaming(screenFile(t, "stream-13.77.screen"), 80)
	if !ok || !strings.HasSuffix(s.Text, "rather than many knots poorly.") {
		t.Fatalf("done: %+v %v", s, ok)
	}
}

func TestParseStreamingSkips(t *testing.T) {
	box := "\n                                    ◐ medium · /effort\n" +
		"────────────────────────────────────────\n❯ \n────────────────────────────────────────\n"
	for name, screen := range map[string]string{
		"tool call":   "● Bash(go test ./...)\n  ⎿  Running…\n" + box,
		"mcp call":    "● publix - deploy_project (MCP)(project: \"x\")\n" + box,
		"bare call":   "● Read(main.go)\n" + box,
		"thinking":    "● Earlier reply.\n\n✻ Thinking…\n" + box,
		"user prompt": "❯ hello\n" + box,
		"no box":      "● Some text\n",
	} {
		if s, ok := ParseStreaming(screen, 40); ok && name != "thinking" {
			t.Errorf("%s: read %+v", name, s)
		}
	}
	// Thinking below a reply: the spinner is skipped, the reply before it
	// is what is on screen (and the transcript has it by then).
	s, ok := ParseStreaming("● Earlier reply.\n\n✻ Thinking…\n"+box, 40)
	if !ok || s.Text != "Earlier reply." {
		t.Errorf("thinking: %+v %v", s, ok)
	}
	// macOS draws the bullet as "⏺".
	if s, ok := ParseStreaming("⏺ From a Mac.\n"+box, 40); !ok || s.Text != "From a Mac." {
		t.Errorf("mac: %+v %v", s, ok)
	}
	// A reply starting with a word and a parenthesis is still a reply.
	if s, ok := ParseStreaming("● Done (mostly): the tests pass.\n"+box, 40); !ok || s.Text != "Done (mostly): the tests pass." {
		t.Errorf("prose: %+v %v", s, ok)
	}
}

func TestParseStreamingWide(t *testing.T) {
	// 20 columns: Hangul takes two each, so "가나다라마 바사아자차" (21 wide
	// with its indent) wrapped before "카타".
	box := "────────────────────\n❯ \n"
	s, ok := ParseStreaming("● 가나다라마 바사아자차\n  카타\n\n  새 문단\n"+box, 24)
	if !ok || s.Text != "가나다라마 바사아자차 카타\n\n새 문단" {
		t.Fatalf("%q %v", s.Text, ok)
	}
}

func TestSettledIn(t *testing.T) {
	md := "Here is **the plan**:\n\n1. Read `main.go`\n2. Fix the bug\n\nThat's all, done here."
	shown := Streaming{Text: "Here is the plan:\n\n1. Read main.go\n2. Fix the bug\n\nThat's all, done here."}
	if !SettledIn(shown, md) {
		t.Fatal("the drawn reply is the transcript's")
	}
	if !SettledIn(Streaming{Text: "2. Fix the bug\n\nThat's all, done here.", Cut: true}, md) {
		t.Fatal("its end matches")
	}
	if SettledIn(Streaming{Text: "Now I will run the tests."}, md) {
		t.Fatal("a new reply is not the old one")
	}
	if SettledIn(Streaming{Text: "Here is the plan:"}, "") {
		t.Fatal("nothing settled yet")
	}
}

// A table Claude Code drew (cells wrapped over lines), as wide as the
// screen: its lines stay apart, not unwrapped into each other.
func TestParseStreamingTable(t *testing.T) {
	screen := screenFile(t, "stream-table.screen")
	var width int
	for _, l := range strings.Split(screen, "\n") {
		if strings.Contains(l, "┌") {
			width = displayWidth(l)
		}
	}
	s, ok := ParseStreaming(screen, width)
	if !ok {
		t.Fatal("no reply")
	}
	lines := strings.Split(s.Text, "\n")
	if !strings.HasPrefix(lines[0], "┌") || !strings.HasPrefix(lines[1], "│ Language") || !strings.HasPrefix(lines[2], "│          │              │  management") {
		t.Fatalf("table:\n%s", s.Text)
	}
	if !strings.Contains(s.Text, "└") || !strings.HasSuffix(s.Text, "ecosystem.") {
		t.Fatalf("table:\n%s", s.Text)
	}
}

func TestStreamingFeedbackSurvey(t *testing.T) {
	const screen = "  How is Claude doing this session? (optional)\n  1: Bad   2: Fine   3: Good   0: Dismiss\n\n────────────\n❯ "
	for _, prefix := range []string{"", "● "} {
		if s, ok := ParseStreaming(prefix+screen, 80); ok {
			t.Fatalf("survey parsed as reply: %+v", s)
		}
	}
}
