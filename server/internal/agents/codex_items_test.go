package agents

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

func readItems(t *testing.T, name string) ([]proto.Event, *CodexParser) {
	t.Helper()
	p := &CodexParser{}
	evs, err := claude.ReadAllWith("testdata/codex/"+name, p)
	if err != nil {
		t.Fatal(err)
	}
	return evs, p
}

// row is an event as a line: its kind, tool and what it says.
func row(e proto.Event) string {
	s := e.Kind
	if e.ToolName != "" {
		s += " " + e.ToolName
	}
	if len(e.Input) > 0 {
		s += " " + string(e.Input)
	}
	if e.Text != "" {
		s += " | " + e.Text
	}
	if e.IsError {
		s += " !"
	}
	return s
}

func inputOf(e proto.Event) map[string]any {
	var m map[string]any
	_ = json.Unmarshal(e.Input, &m)
	return m
}

// A real Codex 0.172 turn (code mode, paginated): a command whose item
// matches its exec's, one patch of three files, a script running two
// commands, and one left running in a cell until it ends.
func TestCodexItemsRun(t *testing.T) {
	evs, p := readItems(t, "items-run.jsonl")
	var tools []proto.Event
	results := map[string]proto.Event{}
	for _, e := range evs {
		switch e.Kind {
		case proto.KindToolUse:
			tools = append(tools, e)
		case proto.KindToolResult:
			results[e.ToolUseID] = e
		}
	}
	// The single command: its exec row only (the item matched).
	if tools[0].ToolName != "Bash" || inputOf(tools[0])["command"] != "cat a.txt m.txt && ls old.txt" || results[tools[0].ToolUseID].Input != nil {
		t.Fatalf("first command: %s / %s", row(tools[0]), row(results[tools[0].ToolUseID]))
	}
	if n := strings.Count(fmtRows(evs), "cat a.txt m.txt"); n != 1 {
		t.Fatalf("the matched command shows %d times", n)
	}
	// The patch: a row for each file from its call, each hidden behind
	// its item's (the item's diff has its context).
	for i := 1; i <= 3; i++ {
		if r := results[tools[i].ToolUseID]; string(r.Input) != `{"codexItems":1}` || !strings.HasSuffix(tools[i].ToolUseID, fmt.Sprintf("#%d", i-1)) {
			t.Fatalf("patch row %d: %s / %s", i, row(tools[i]), row(r))
		}
	}
	if tools[1].ToolName != "ApplyPatch" || inputOf(tools[1])["file_path"] != "a.txt" || tools[3].ToolName != "ApplyPatch" || inputOf(tools[3])["delete"] != true {
		t.Fatalf("patch rows: %s %s", row(tools[1]), row(tools[3]))
	}
	a, m, del := inputOf(tools[4]), inputOf(tools[5]), inputOf(tools[6])
	if tools[4].ToolName != "ApplyPatch" || a["file_path"] != "/w/a.txt" || a["diff"] != "@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n" || a["move_path"] != nil {
		t.Fatalf("a.txt: %s", row(tools[4]))
	}
	if m["file_path"] != "/w/m.txt" || m["move_path"] != "/w/n.txt" {
		t.Fatalf("m.txt: %s", row(tools[5]))
	}
	if tools[6].ToolName != "ApplyPatch" || del["delete"] != true || del["content"] != "gone\nbye\n" {
		t.Fatalf("old.txt: %s", row(tools[6]))
	}
	if r := results[tools[4].ToolUseID]; r.IsError || r.Text != "" || !strings.HasSuffix(tools[4].ToolUseID, "#0") {
		t.Fatalf("file result: %s %s", tools[4].ToolUseID, row(r))
	}
	if st := p.State(); st.LinesAdded != 2 || st.LinesRemoved != 4 {
		t.Fatalf("lines +%d -%d", st.LinesAdded, st.LinesRemoved)
	}
	// Two commands in one script: a row each from the script, each hidden
	// behind its item's as it ends (second first: they ran at once).
	if inputOf(tools[7])["command"] != "echo first" || inputOf(tools[8])["command"] != "echo second" ||
		string(results[tools[7].ToolUseID].Input) != `{"codexItems":1}` || string(results[tools[8].ToolUseID].Input) != `{"codexItems":1}` {
		t.Fatalf("two-command exec: %s / %s", row(tools[7]), row(tools[8]))
	}
	if inputOf(tools[9])["command"] != "echo second" || results[tools[9].ToolUseID].Text != "second\n" || inputOf(tools[10])["command"] != "echo first" {
		t.Fatalf("items: %s %s", row(tools[9]), row(tools[10]))
	}
	// The cell: running, its command ended (a task note), the wait.
	var note proto.Event
	for _, e := range evs {
		if e.Kind == proto.KindTask {
			note = e
		}
	}
	var n proto.TaskNote
	_ = json.Unmarshal(note.Input, &n)
	if note.Text != "백그라운드 작업이 끝났습니다: sleep 8; echo slept" || n.TaskID != "cell 4" || n.Status != "completed" || n.Output != "slept\n" || note.ToolUseID != tools[11].ToolUseID {
		t.Fatalf("cell note: %s", row(note))
	}
	tasks, out := CodexTasks(evs)
	if len(tasks) != 1 || tasks[0].Running || tasks[0].Status != "completed" || out["cell 4"] != "slept\n" || tasks[0].Summary != "slept" {
		t.Fatalf("tasks %+v %q", tasks, out)
	}
}

func fmtRows(evs []proto.Event) string {
	var b []string
	for _, e := range evs {
		b = append(b, row(e))
	}
	return strings.Join(b, "\n")
}

// Real records of another kind each: an added file, a command matched by
// its item, Plan mode's plan, a compaction, the user's "!" command, a
// script in a "g4:1" cell, and a web search.
func TestCodexItemsMixed(t *testing.T) {
	evs, p := readItems(t, "items-mixed.jsonl")
	got := fmtRows(evs)
	for _, want := range []string{
		`tool_use Write {"content":"bye\n","file_path":"/w/b.txt"}`,
		// The patch's row from its call, hidden behind its item's.
		"tool_use Write {\"content\":\"bye\\n\",\"file_path\":\"b.txt\"}\ntool_result {\"codexItems\":1}\ntool_use Write",
		"compact",
		"shell | echo hi-there",
		"shell_output | hi-there\n",
		`task {"taskId":"cell g4:1","status":"completed"} | 백그라운드 작업이 끝났습니다: sleep 12`,
		`tool_use WebSearch {"query":"site:developer.android.com studio emulator acceleration virtual machine KVM Android Emulator; site:android-x86.org Android x86 download release 9.0 r2; site:pve.proxmox.com nested virtualization host CPU Proxmox KVM"}`,
		"tool_result | Releases | Android-x86 — https://www.android-x86.org/releases\nReleases | Android-x86 — https://www.android-x86.org/releases.html\n",
	} {
		if !strings.Contains(got, want) {
			t.Fatalf("missing %q in\n%s", want, got)
		}
	}
	if strings.Count(got, "cat b.txt") != 1 {
		t.Fatalf("cat b.txt shown more than once:\n%s", got)
	}
	for _, e := range evs {
		if e.Kind == proto.KindUser && strings.Contains(e.Text, "user_shell_command") {
			t.Fatal("the shell's context shown as the user's")
		}
		if e.Kind == proto.KindAssistantText && strings.HasPrefix(e.Text, "### Add `c.txt`") {
			if strings.Contains(e.Text, "proposed_plan") || !strings.HasSuffix(e.Text, "`see\\n`.") {
				t.Fatalf("plan %q", e.Text)
			}
		}
	}
	if !strings.Contains(got, "assistant_text | ### Add `c.txt`") {
		t.Fatalf("no plan:\n%s", got)
	}
	if st := p.State(); st.LinesAdded != 1 || st.LinesRemoved != 0 {
		t.Fatalf("lines +%d -%d", st.LinesAdded, st.LinesRemoved)
	}
	tasks, out := CodexTasks(evs)
	if len(tasks) != 1 || tasks[0].ID != "cell g4:1" || tasks[0].Running || tasks[0].Status != "completed" || tasks[0].Command != "sleep 12" {
		t.Fatalf("tasks %+v", tasks)
	}
	if _, ok := out["cell g4:1"]; !ok {
		t.Fatalf("output %q", out)
	}
}

// The rest of the item kinds, and records sailboat maps without a real run
// to copy (update_plan is not offered here): built from Codex 0.172's
// protocol.
func TestCodexItemsSynth(t *testing.T) {
	evs, _ := readItems(t, "items-synth.jsonl")
	got := fmtRows(evs)
	want := strings.Join([]string{
		"user | what is in this picture?",
		`tool_use Read {"file_path":"/w/shot.png"}`,
		"tool_result",
		`tool_use mcp__docs__search {"q":"flutter"}`,
		"tool_result | found 3",
		`tool_use mcp__docs__fetch {"id":7}`,
		"tool_result | not found !",
		`tool_use app__lookup {"key":"a"}`,
		"tool_result | value a",
		`tool_use ping {}`,
		"tool_result | down !",
		`tool_use WebSearch {"query":"codex rollout format"}`,
		"tool_result",
		`tool_use ImageGeneration {"path":"/w/boat.png","prompt":"a red boat"}`,
		"tool_result",
		`tool_use TodoWrite {"explanation":"two steps","todos":[{"activeForm":"Write c.txt","content":"Write c.txt","status":"completed"},{"activeForm":"Check c.txt","content":"Check c.txt","status":"in_progress"}]}`,
		"tool_result | Plan updated",
		"task | 리뷰 시작: current changes",
		"assistant_text | **리뷰 결과** — One bug.\n- [P1] **Off by one** `/w/a.go:12`\n  The loop skips the last line.",
		"compact",
		"summary | The user asked for c.txt; it was written.",
		"task | 토큰 예산에 도달해 멈췄습니다",
		`tool_use TodoWrite {"todos":[{"activeForm":"Ship","content":"Ship","status":"pending"}]}`,
		`tool_use TodoWrite {"todos":[{"activeForm":"Ship","content":"Ship","status":"pending"}]}`,
		"interrupted | Interrupted",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if evs[0].Images != 2 {
		t.Fatalf("images %d", evs[0].Images)
	}
	if strings.Contains(got, "never shown") {
		t.Fatal("replacement_history shown")
	}
}

// Rollouts without FileChange items: a patch's files from its call, each
// with the call's output.
func TestCodexLegacyPatch(t *testing.T) {
	evs, p := readItems(t, "items-legacy.jsonl")
	got := fmtRows(evs)
	want := strings.Join([]string{
		`tool_use Write {"content":"hello\nworld\n","file_path":"new.txt"}`,
		`tool_use ApplyPatch {"diff":"@@ fn main\n one\n-two\n+TWO\n@@\n-four\n+FOUR\n+five\n","file_path":"a.txt","move_path":"b.txt"}`,
		`tool_use ApplyPatch {"content":"","delete":true,"file_path":"old.txt"}`,
		"tool_result | Success. Updated the following files:\nA new.txt\nM b.txt\nD old.txt\n",
		"tool_result | Success. Updated the following files:\nA new.txt\nM b.txt\nD old.txt\n",
		"tool_result | Success. Updated the following files:\nA new.txt\nM b.txt\nD old.txt\n",
		`tool_use Write {"content":"see\n","file_path":"c.txt"}`,
		// What the script printed, without Codex's status line.
		"tool_result | {}",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if evs[0].ToolUseID != "call_p1#0" || evs[5].ToolUseID != "call_p1#2" || evs[6].ToolUseID != "call_p2#0" {
		t.Fatalf("ids %s %s %s", evs[0].ToolUseID, evs[5].ToolUseID, evs[6].ToolUseID)
	}
	// new.txt +2, a.txt +3 -2, c.txt +1.
	if st := p.State(); st.LinesAdded != 6 || st.LinesRemoved != 2 {
		t.Fatalf("lines +%d -%d", st.LinesAdded, st.LinesRemoved)
	}
}

func TestParsePatch(t *testing.T) {
	files := ParsePatch("*** Begin Patch\n" +
		"*** Add File: docs/new.md\n+# Title\n+\n+body\n" +
		"*** Update File: src/a.go\n*** Move to: src/b.go\n@@ func a()\n x := 1\n-y := 2\n+y := 3\n@@ func c()\n-old\n+new\n+more\n*** End of File\n" +
		"*** Delete File: gone.txt\n" +
		"*** Update File: plain.txt\n@@\n-a\n+b\n" +
		"*** End Patch\n")
	if len(files) != 4 {
		t.Fatalf("%d files: %+v", len(files), files)
	}
	if f := files[0]; f.Kind != "add" || f.Path != "docs/new.md" || f.Content != "# Title\n\nbody\n" {
		t.Fatalf("add %+v", f)
	}
	if f := files[1]; f.Kind != "update" || f.Path != "src/a.go" || f.MovePath != "src/b.go" ||
		f.Diff != "@@ func a()\n x := 1\n-y := 2\n+y := 3\n@@ func c()\n-old\n+new\n+more\n" {
		t.Fatalf("update %+v", f)
	}
	if a, d := files[1].lines(); a != 3 || d != 2 {
		t.Fatalf("update lines +%d -%d", a, d)
	}
	if f := files[2]; f.Kind != "delete" || f.Path != "gone.txt" {
		t.Fatalf("delete %+v", f)
	}
	if f := files[3]; f.Kind != "update" || f.MovePath != "" || f.Diff != "@@\n-a\n+b\n" {
		t.Fatalf("plain %+v", f)
	}
	if len(ParsePatch("not a patch")) != 0 {
		t.Fatal("text that is no patch read as one")
	}
}

// Codex 0.172's cells are named "g4:1": the yield, a wait, then the
// command's item ends the task with its output.
func TestCodexCellsNewFormat(t *testing.T) {
	var p CodexParser
	var evs []proto.Event
	for _, l := range []string{
		`{"timestamp":"2026-12-01T16:48:30Z","type":"session_meta","payload":{"id":"t","history_mode":"paginated"}}`,
		`{"timestamp":"2026-12-01T16:48:31Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"text(await tools.exec_command({cmd:\"make build\",yield_time_ms:1000}))\n","call_id":"c1"}}`,
		`{"timestamp":"2026-12-01T16:48:32Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"Script running with cell ID g4:1\nWall time 1.0 seconds\nOutput:\nstep 1\n"}}`,
		`{"timestamp":"2026-12-01T16:48:40Z","type":"response_item","payload":{"type":"function_call","name":"wait","arguments":"{\"cell_id\":\"g4:1\"}","call_id":"c2"}}`,
		`{"timestamp":"2026-12-01T16:48:45Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c2","output":"Script running with cell ID g4:1\nWall time 5.0 seconds\nOutput:\nstep 2\n"}}`,
		`{"timestamp":"2026-12-01T16:48:50Z","type":"response_item","payload":{"type":"function_call","name":"wait","arguments":"{\"cell_id\":\"g4:1\"}","call_id":"c3"}}`,
	} {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	running, out := CodexTasks(evs)
	if len(running) != 1 || !running[0].Running || running[0].ID != "cell g4:1" || running[0].Command != "make build" || out["cell g4:1"] != "step 1\nstep 2\n" || running[0].Summary != "step 2" {
		t.Fatalf("running %+v %q", running, out)
	}
	evs = append(evs, p.Parse([]byte(`{"timestamp":"2026-12-01T16:48:55Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"CommandExecution","id":"exec-1","command":["/usr/bin/zsh","-lc","make build"],"cwd":"file:///w","parsed_cmd":[],"source":"unified_exec_startup","status":"completed","aggregated_output":"step 1\nstep 2\nstep 3\n","exit_code":0}}}`))...)
	done, out := CodexTasks(evs)
	if len(done) != 1 || done[0].Running || done[0].Status != "completed" || done[0].EndedAt.IsZero() || out["cell g4:1"] != "step 1\nstep 2\nstep 3\n" || done[0].Summary != "step 3" {
		t.Fatalf("done %+v %q", done, out)
	}
	// The wait's own result does not show the command again (its row
	// names the cell's command, as BashOutput its shell's).
	var rows []string
	for _, r := range strings.Split(fmtRows(evs), "\n") {
		if !strings.HasPrefix(r, "tool_use BashOutput ") {
			rows = append(rows, r)
		}
	}
	if strings.Count(strings.Join(rows, "\n"), "make build") != 2 { // the exec's row, the note
		t.Fatalf("rows:\n%s", fmtRows(evs))
	}
	if !strings.Contains(fmtRows(evs), `tool_use BashOutput {"command":"make build","bash_id":"cell g4:1"}`) {
		t.Fatalf("wait:\n%s", fmtRows(evs))
	}
}

// Records Codex writes twice over, from 0.172's source: an item of a
// call made outside code mode has the call's id; a hosted search is an
// item, then its web_search_call; a review's findings come as hidden
// context, the item, then the reply. And the labels around a picture.
func TestCodexItemsNotTwice(t *testing.T) {
	var p CodexParser
	var evs []proto.Event
	for _, l := range []string{
		`{"timestamp":"2026-12-01T20:00:00Z","type":"session_meta","payload":{"id":"t","history_mode":"paginated"}}`,
		`{"timestamp":"2026-12-01T20:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1] path=\"/tmp/a.png\">"},{"type":"input_image","image_url":"data:image/png;base64,AA=="},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"[Image #1] what is it?"}]}}`,
		`{"timestamp":"2026-12-01T20:00:02Z","type":"response_item","payload":{"type":"function_call","name":"mcp__docs__search","arguments":"{\"q\":\"x\"}","call_id":"call_m"}}`,
		`{"timestamp":"2026-12-01T20:00:03Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"McpToolCall","id":"call_m","server":"docs","tool":"search","arguments":{"q":"x"},"status":"completed","result":{"content":[{"type":"text","text":"found"}]}}}}`,
		`{"timestamp":"2026-12-01T20:00:04Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call_m","output":"found"}}`,
		`{"timestamp":"2026-12-01T20:00:05Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"WebSearch","id":"ws_2","query":"go generics","action":{"type":"search","query":"go generics"}}}}`,
		`{"timestamp":"2026-12-01T20:00:06Z","type":"response_item","payload":{"type":"web_search_call","id":"ws_2","status":"completed","action":{"type":"search","query":"go generics"}}}`,
		`{"timestamp":"2026-12-01T20:00:07Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<user_action>\n  <context>User initiated a review task.</context>\n  <action>review</action>\n  <results>\n  Fine.\n  </results>\n</user_action>\n"}]}}`,
		`{"timestamp":"2026-12-01T20:00:08Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"ExitedReviewMode","id":"rv","review_output":{"findings":[],"overall_correctness":"patch is correct","overall_explanation":"Fine."}}}}`,
		`{"timestamp":"2026-12-01T20:00:09Z","type":"response_item","payload":{"type":"message","id":"msg_r","role":"assistant","content":[{"type":"output_text","text":"Fine."}]}}`,
		`{"timestamp":"2026-12-01T20:00:10Z","type":"response_item","payload":{"type":"message","id":"msg_n","role":"assistant","content":[{"type":"output_text","text":"next"}]}}`,
	} {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	got := fmtRows(evs)
	want := strings.Join([]string{
		"user | [Image #1] what is it?",
		`tool_use mcp__docs__search {"q":"x"}`,
		"tool_result | found",
		`tool_use WebSearch {"query":"go generics"}`,
		"tool_result",
		"assistant_text | **리뷰 결과** — Fine.",
		"assistant_text | next",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if evs[0].Images != 1 {
		t.Fatalf("images %d", evs[0].Images)
	}
}

// A cell ended by its wait, or one whose own command came back before it
// yielded, takes no later run of that command for its end.
func TestCodexCellsEnded(t *testing.T) {
	var p CodexParser
	var evs []proto.Event
	item := func(id, cmd string) string {
		return `{"timestamp":"2026-12-01T16:49:00Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"CommandExecution","id":"` + id + `","command":["/usr/bin/zsh","-lc","` + cmd + `"],"cwd":"file:///w","parsed_cmd":[],"source":"unified_exec_startup","status":"completed","aggregated_output":"ok\n","exit_code":0}}}`
	}
	for _, l := range []string{
		`{"timestamp":"2026-12-01T16:48:30Z","type":"session_meta","payload":{"id":"t","history_mode":"paginated"}}`,
		// Ended by its wait, its command's item never written.
		`{"timestamp":"2026-12-01T16:48:31Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"text(await tools.exec_command({cmd:\"make\"}))\n","call_id":"c1"}}`,
		`{"timestamp":"2026-12-01T16:48:32Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"Script running with cell ID 1\nWall time 1.0 seconds\nOutput:\n"}}`,
		`{"timestamp":"2026-12-01T16:48:33Z","type":"response_item","payload":{"type":"function_call","name":"wait","arguments":"{\"cell_id\":\"1\"}","call_id":"c2"}}`,
		`{"timestamp":"2026-12-01T16:48:34Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c2","output":"Script completed\nWall time 2.0 seconds\nOutput:\ndone\n"}}`,
		// Its first command back before the script yielded.
		`{"timestamp":"2026-12-01T16:48:35Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"await tools.exec_command({cmd:\"git status\"}); text(await tools.exec_command({cmd:\"sleep 30\"}))\n","call_id":"c3"}}`,
		item("e1", "git status"),
		`{"timestamp":"2026-12-01T16:48:37Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c3","output":"Script running with cell ID 2\nWall time 1.0 seconds\nOutput:\n"}}`,
		// Later runs of both commands, outside any script.
		item("e2", "make"),
		item("e3", "git status"),
	} {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	got := fmtRows(evs)
	if strings.Contains(got, "task ") {
		t.Fatalf("a later run taken for a cell's end:\n%s", got)
	}
	for _, want := range []string{`tool_use Bash {"command":"make"}` + "\ntool_result | ok", `tool_use Bash {"command":"git status"}` + "\ntool_result | ok"} {
		if !strings.Contains(got, want) {
			t.Fatalf("missing %q in\n%s", want, got)
		}
	}
}
