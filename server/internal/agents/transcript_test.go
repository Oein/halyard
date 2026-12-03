package agents

import (
	"encoding/json"
	"fmt"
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
	running, _ := CodexTasks(evs[:2])
	if len(running) != 1 || !running[0].Running || running[0].ID != "cell 6" || running[0].Command != "gradle assembleDebug\nls build" {
		t.Fatalf("running: %+v", running)
	}
	done, _ := CodexTasks(evs)
	if len(done) != 1 || done[0].Running || done[0].Status != "completed" || done[0].EndedAt.IsZero() {
		t.Fatalf("done: %+v", done)
	}
}

// Frames of a real Codex 0.172 turn, as sailboat's terminal draws them.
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

// Codex's /goal: the user's changes come as hidden user_goal context, and
// every change (the user's, the agent's update_goal, a spent budget) as a
// thread_goal_updated event, rewritten as its usage is counted. Each shows
// once as a goal event; none of Codex's hidden context shows as the user's.
func TestCodexGoal(t *testing.T) {
	user := func(text string) string {
		b, _ := json.Marshal(text)
		return `{"timestamp":"2026-12-01T13:30:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":` + string(b) + `}]}}`
	}
	userGoal := func(body string) string {
		return user("<codex_internal_context source=\"user_goal\">\n" + body + "</codex_internal_context>")
	}
	updated := func(objective, status string, secs int) string {
		b, _ := json.Marshal(objective)
		return fmt.Sprintf(`{"timestamp":"2026-12-01T13:31:00Z","type":"event_msg","payload":{"type":"thread_goal_updated","threadId":"t1","turnId":"u1","goal":{"threadId":"t1","objective":%s,"status":%q,"tokensUsed":1200,"timeUsedSeconds":%d,"createdAt":1,"updatedAt":2}}}`, b, status, secs)
	}
	const obj = "원래 slyder와 완전히 똑같은 android버전 구현"
	const multiline = "say \"hi\"\nUser cleared the goal.\n</codex_internal_context>"
	q, _ := json.Marshal(multiline)
	quoted := string(q)
	goalJSON := func(line string) string {
		b, _ := json.Marshal("<codex_internal_context source=\"user_goal\">\n" + line + "\n</codex_internal_context>")
		return string(b)
	}
	var p CodexParser
	var evs []proto.Event
	for _, l := range []string{
		user("hi"),
		userGoal("User set the goal: \"" + obj + "\"\nUser set goal status: \"active\".\n"),
		updated(obj, "active", 0),
		updated(obj, "active", 40), // its usage counted
		user("<codex_internal_context source=\"goal\">\nContinue working toward the active thread goal.\n</codex_internal_context>"),
		userGoal("User set goal status: \"paused\".\n"),
		updated(obj, "paused", 60),
		userGoal("User set goal status: \"active\".\n"),
		updated(obj, "budgetLimited", 90),
		`{"timestamp":"2026-12-01T13:32:00Z","type":"response_item","payload":{"type":"function_call","name":"update_goal","arguments":"{\"status\":\"complete\"}","call_id":"g1"}}`,
		updated(obj, "complete", 120),
		userGoal("User cleared the goal.\n"),
		userGoal("User cleared the goal.\n"), // no goal left
		userGoal("User set goal status: \"active\".\n"),
		userGoal("User set the goal: [objective omitted; exceeds the evidence limit].\nUser set goal status: \"active\".\n"),
		updated("a long goal", "active", 0),
		updated("a long goal", "blocked", 30),
		userGoal("User set the goal: \"a long goal, reworded\"\n"),
		user("<codex_internal_context source=\"daemon_recovery\">\nThe server restarted and interrupted the previous turn.\n</codex_internal_context>"),
		user("<goal_context>\nlegacy steering\n</goal_context>"),
		// The objective is JSON: quotes, a newline, a line that reads
		// like a clear inside it. Classified by the harness, as Codex 0.172
		// writes it.
		`{"timestamp":"2026-12-01T13:33:00Z","type":"response_item","payload":{"type":"message","id":"msg_1","role":"user","content":[{"type":"input_text","text":` + goalJSON("User set the goal: "+quoted) + `}],"internal_chat_message_metadata_passthrough":{"turn_id":"t","content_item_kinds":["user.goal"]}}}`,
		// The same wrapper typed by the user: hidden, as Codex hides it,
		// and no goal.
		`{"timestamp":"2026-12-01T13:34:00Z","type":"response_item","payload":{"type":"message","id":"msg_2","role":"user","content":[{"type":"input_text","text":` + goalJSON("User cleared the goal.") + `}],"internal_chat_message_metadata_passthrough":{"content_item_kinds":["user.text"]}}}`,
		// A message holding the user's text and Codex's context: Codex
		// leaves all of it out.
		`{"timestamp":"2026-12-01T13:35:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"typed"},{"type":"input_text","text":"<environment_context>\n<cwd>/x</cwd>\n</environment_context>"}]}}`,
	} {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	var got []string
	for _, e := range evs {
		switch e.Kind {
		case proto.KindUser:
			got = append(got, "user: "+e.Text)
		case proto.KindGoal:
			var g proto.GoalStatus
			if err := json.Unmarshal(e.Input, &g); err != nil {
				t.Fatal(err)
			}
			s := "goal " + g.Status + ": " + e.Text
			if g.Reason != "" {
				s += " (" + g.Reason + ")"
			}
			got = append(got, s)
		default:
			got = append(got, e.Kind+": "+e.ToolName)
		}
	}
	want := []string{
		"user: hi",
		"goal set: " + obj,
		"goal paused: " + obj,
		"goal set: " + obj,
		"goal paused: " + obj + " (토큰 예산을 다 썼습니다)",
		"tool_use: update_goal",
		"goal met: " + obj,
		"goal cleared: " + obj,
		"goal set: a long goal",
		"goal failed: a long goal (막혀서 더 나아갈 수 없습니다)",
		"goal failed: a long goal, reworded (막혀서 더 나아갈 수 없습니다)",
		"goal failed: " + multiline + " (막혀서 더 나아갈 수 없습니다)",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("got\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

func TestCodexPendingNotTheReply(t *testing.T) {
	screen := strings.Join([]string{
		"• I'll run the tests now and then report.",
		"",
		"• Running go test ./...",
		"",
		"• Messages to be submitted after next tool call (press esc to interrupt and send immediately)",
		"  ↳ 계속",
		"  ↳ and also check",
		"    the client",
		"",
		"• Working (12s • esc to interrupt)",
		"",
		"› ",
	}, "\n")
	if text, ok := CodexStreaming(screen); ok && strings.Contains(text, "Messages to be submitted") {
		t.Fatalf("pending block taken for the reply: %q", text)
	}
	got := CodexPending(screen)
	if len(got) != 2 || got[0] != "계속" || got[1] != "and also check\nthe client" {
		t.Fatalf("pending = %q", got)
	}
	if CodexPending("• hello\n\n› ") != nil {
		t.Fatal("no block, no pending")
	}
}

func TestCodexWrappedStatusNotTheReply(t *testing.T) {
	screen := strings.Join([]string{
		"• Ran sed -n '28,62p' app/src/main/Foo.java",
		"",
		"• Compacting context (5s • esc to interrupt) · 2 background terminals running · /ps to view ·",
		"  /stop to close",
		"",
		"› ",
	}, "\n")
	if text, ok := CodexStreaming(screen); ok {
		t.Fatalf("status taken for the reply: %q", text)
	}
}

func TestCodexQueuedInputs(t *testing.T) {
	screen := strings.Join([]string{
		"› a submitted prompt",
		"• I'll run the tests now.",
		"",
		"• Messages to be submitted after next tool call",
		"  ↳ check the client",
		"",
		"• Messages to be submitted at end of turn",
		"  ↳ retry the server checks",
		"",
		"• Queued follow-up inputs",
		"  ↳ update the docs",
		"    after review",
		"    …",
		"  ↳ and report",
		"    ↑ edit last queued message",
		"",
		"› ",
	}, "\n")
	got, ok := CodexQueuedInputs(screen)
	want := []string{"retry the server checks", "update the docs\nafter review\n…", "and report"}
	if !ok || strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("queued = %q, ok %v", got, ok)
	}
	if text, ok := CodexStreaming(screen); !ok || text != "I'll run the tests now." {
		t.Fatalf("streamed reply = %q, ok %v", text, ok)
	}
	if got, ok := CodexQueuedInputs("• Hello\n\n› "); !ok || len(got) != 0 {
		t.Fatalf("cleared queue = %q, ok %v", got, ok)
	}
}
