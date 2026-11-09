package claude

import (
	"strings"
	"testing"

	"remotecl/server/internal/proto"
)

func prompts(evs []proto.Event) string {
	var out []string
	for _, e := range evs {
		switch e.Kind {
		case proto.KindUser, proto.KindAssistantText:
			out = append(out, e.Text)
		}
	}
	return strings.Join(out, " / ")
}

// testdata/rewind.jsonl is Claude Code 2.1.319: three prompts, a rewind
// to the second (which had changed a file), and a new prompt typed onto
// the text the rewind put back in the input box.
func TestActiveAfterRewind(t *testing.T) {
	evs, err := ReadAll("testdata/rewind.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	all := prompts(evs)
	if !strings.Contains(all, "three") {
		t.Fatalf("the transcript keeps the rewound turns: %s", all)
	}
	active, branches := Active(evs, "")
	got := prompts(active)
	want := "Reply with just the word: one / one / Change file.txt to contain v2, then reply with just: twoReply with just the word: four / four"
	if got != want || branches != 1 {
		t.Fatalf("active (%d branches):\n%s", branches, got)
	}
	// The tool call of the rewound turn went with it; the new one stays.
	writes := 0
	for _, e := range active {
		if e.Kind == proto.KindToolUse {
			writes++
		}
	}
	if writes != 1 {
		t.Fatalf("%d tool calls", writes)
	}
}

func TestActiveRewoundBeforeNextMessage(t *testing.T) {
	evs, _ := ReadAll("testdata/rewind.jsonl")
	// Before "four": rewound to the second prompt, nothing new written yet.
	var upto []proto.Event
	var second proto.Event
	for _, e := range evs {
		if strings.HasPrefix(e.Text, "Change file.txt to contain v2, then reply with just: twoReply") {
			break
		}
		if e.Kind == proto.KindUser && strings.HasPrefix(e.Text, "Change file.txt") && second.UUID == "" {
			second = e
		}
		upto = append(upto, e)
	}
	if got := prompts(upto); !strings.HasSuffix(got, "three / three") {
		t.Fatalf("setup: %s", got)
	}
	active, _ := Active(upto, second.Parent)
	if got := prompts(active); got != "Reply with just the word: one / one" {
		t.Fatalf("rewound: %s", got)
	}
	// To the very first message: nothing is left.
	first := upto[0]
	for _, e := range upto {
		if e.Kind == proto.KindUser {
			first = e
			break
		}
	}
	if first.Parent != "" && first.Parent != "?" {
		active, _ = Active(upto, first.Parent)
	} else {
		active, _ = Active(upto, BeforeStart)
	}
	if got := prompts(active); got != "" {
		t.Fatalf("rewound to the start: %s", got)
	}
}

func TestActiveLeavesUnknownChainsAlone(t *testing.T) {
	evs := []proto.Event{
		{Seq: 1, Kind: proto.KindUser, Text: "a", UUID: "1", Parent: "?"},
		{Seq: 2, Kind: proto.KindAssistantText, Text: "b", UUID: "2", Parent: "1"},
		{Seq: 3, Kind: proto.KindUser, Text: "old", UUID: "3", Parent: "x"}, // parent never seen
		{Seq: 4, Kind: proto.KindTitle, Text: "t"},
		{Seq: 5, Kind: proto.KindUser, Text: "c", UUID: "5", Parent: "2"},
	}
	active, branches := Active(evs, "")
	if len(active) != 5 || branches != 0 {
		t.Fatalf("%d events, %d branches", len(active), branches)
	}
}
