package agents

import (
	"encoding/json"
	"strings"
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

// Codex's exec scripts: the command whatever its quotes, and one left
// running in the background (a cell) a task until a wait completes it.
func TestCodexExecAndCells(t *testing.T) {
	var p CodexParser
	var evs []proto.Event
	for _, l := range []string{
		`{"timestamp":"2026-12-01T13:30:00Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"text(await tools.exec_command({cmd:` + "`" + `gradle assembleDebug\nls build` + "`" + `}))\n","call_id":"c1"}}`,
		`{"timestamp":"2026-12-01T13:30:01Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"Script running with cell ID 6\nWall time 0.1 seconds\nOutput:\n"}}`,
		`{"timestamp":"2026-12-01T13:31:00Z","type":"response_item","payload":{"type":"function_call","name":"wait","arguments":"{\"cell_id\":\"6\"}","call_id":"c2"}}`,
		`{"timestamp":"2026-12-01T13:31:30Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c2","output":[{"type":"input_text","text":"Script completed\nWall time 30 seconds\nOutput:\n"},{"type":"input_text","text":"{\"exit_code\":0,\"output\":\"BUILD SUCCESSFUL\"}"}]}}`,
	} {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	var in struct{ Command string }
	if evs[0].ToolName != "Bash" || json.Unmarshal(evs[0].Input, &in) != nil || in.Command != "gradle assembleDebug\nls build" {
		t.Fatalf("exec: %+v", evs[0])
	}
	running := CodexTasks(evs[:2])
	if len(running) != 1 || !running[0].Running || running[0].ID != "cell 6" || running[0].Command != "gradle assembleDebug\nls build" {
		t.Fatalf("running: %+v", running)
	}
	done := CodexTasks(evs)
	if len(done) != 1 || done[0].Running || done[0].Status != "completed" || done[0].EndedAt.IsZero() {
		t.Fatalf("done: %+v", done)
	}
}

// Frames of a real Codex 0.172 turn, as rcld's terminal draws them.
func TestCodexStreaming(t *testing.T) {
	frame := func(body ...string) string {
		head := []string{
			"  >_ OpenAI Codex (v0.172.0)",
			"     /tmp/work",
			"",
			"› Write twelve short numbered lines about the sea. No tools.",
			"",
			"⚠ Heads up, you have less than 25% of your weekly limit left. Run /status for a breakdown.",
			"",
		}
		tail := []string{
			"",
			"                                                                           ⚠ weekly limit: 21% left · /status",
			"",
			"› Ask Codex to do anything",
			"",
			"  GPT-6.2-Sol default · /tmp/work",
			"  ← for agents · ? for shortcuts",
		}
		return strings.Join(append(append(head, body...), tail...), "\n")
	}
	if s, ok := CodexStreaming(frame("• Working (0s • esc to interrupt)")); ok {
		t.Fatalf("the Working line read as a reply: %q", s)
	}
	s, ok := CodexStreaming(frame("• 1. The sea wakes before dawn.", "  2. A gull skims the foam."))
	if !ok || s != "1. The sea wakes before dawn.\n2. A gull skims the foam." {
		t.Fatalf("streaming: %q %v", s, ok)
	}
	s, ok = CodexStreaming(frame("• 1. The sea wakes before dawn.", "  2. A gull skims the foam.", "  Worked for 6s • 15:30"))
	if !ok || strings.Contains(s, "Worked for") {
		t.Fatalf("done: %q", s)
	}
	if _, ok := CodexStreaming(frame("• Ran ls -la", "  └ total 0")); ok {
		t.Fatal("a tool's cell read as a reply")
	}
}
