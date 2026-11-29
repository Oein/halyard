package agents

import (
	"encoding/json"
	"testing"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// A real Codex rollout (trimmed): the prompt, a word before the tools, two
// shell commands with their output, and the answer.
func TestCodexTranscript(t *testing.T) {
	evs, err := claude.ReadAllWith("testdata/codex-rollout.jsonl", &CodexParser{})
	if err != nil {
		t.Fatal(err)
	}
	var kinds []string
	for _, e := range evs {
		kinds = append(kinds, e.Kind)
	}
	want := []string{"user", "assistant_text", "tool_use", "tool_result", "tool_use", "tool_result", "assistant_text", "interrupted"}
	if len(kinds) != len(want) {
		t.Fatalf("kinds %v", kinds)
	}
	for i := range want {
		if kinds[i] != want[i] {
			t.Fatalf("kinds %v", kinds)
		}
	}
	if evs[0].Text != "Run the shell command 'ls -la' here. Then change a.txt so it contains 'hello'. Then reply 'done'." {
		t.Fatalf("prompt %q", evs[0].Text)
	}
	var in struct{ Command string }
	_ = json.Unmarshal(evs[2].Input, &in)
	if evs[2].ToolName != "Bash" || in.Command != "ls -la" || evs[3].ToolUseID != evs[2].ToolUseID {
		t.Fatalf("tool %+v %q", evs[2], in.Command)
	}
	if evs[3].IsError || len(evs[3].Text) == 0 || evs[3].Text[:7] != "total 4" {
		t.Fatalf("result %+v", evs[3])
	}
	if evs[6].Text != "done" || evs[7].Seq != 8 || evs[1].Parent != evs[0].UUID {
		t.Fatalf("end %+v", evs[6:])
	}
	if proto.KindUser != evs[0].Kind {
		t.Fatal()
	}
}

func TestAntigravityTranscript(t *testing.T) {
	evs, err := claude.ReadAllWith("testdata/agy-transcript.jsonl", &AntigravityParser{})
	if err != nil {
		t.Fatal(err)
	}
	if len(evs) != 2 || evs[0].Text != "Reply with just the word pong." || evs[1].Kind != proto.KindAssistantText || evs[1].Text != "pong" {
		t.Fatalf("%+v", evs)
	}
}
