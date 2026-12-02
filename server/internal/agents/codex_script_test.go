package agents

import (
	"encoding/json"
	"strings"
	"testing"

	"remotecl/server/internal/proto"
)

// parseAll feeds rollout lines to a parser.
func parseAll(p *CodexParser, lines ...string) []proto.Event {
	var evs []proto.Event
	for _, l := range lines {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	return evs
}

// rec builds a rollout line of type typ with payload.
func rec(typ string, payload any) string {
	b, _ := json.Marshal(map[string]any{"timestamp": "2026-12-01T21:53:55Z", "type": typ, "payload": payload})
	return string(b)
}

func execCall(id, script string) string {
	return rec("response_item", map[string]any{"type": "custom_tool_call", "status": "completed", "call_id": id, "name": "exec", "input": script})
}

func fnCall(id, name, args string) string {
	return rec("response_item", map[string]any{"type": "function_call", "status": "completed", "call_id": id, "name": name, "arguments": args})
}

func nsCall(id, ns, name, args string) string {
	return rec("response_item", map[string]any{"type": "function_call", "status": "completed", "call_id": id, "namespace": ns, "name": name, "arguments": args})
}

// scriptOut is an exec's output: its status line, then each part.
func scriptOut(id, status string, parts ...string) string {
	content := []map[string]string{{"type": "input_text", "text": status + "\nWall time 1.0 seconds\nOutput:\n"}}
	for _, s := range parts {
		content = append(content, map[string]string{"type": "input_text", "text": s})
	}
	return rec("response_item", map[string]any{"type": "custom_tool_call_output", "call_id": id, "output": content})
}

func fnOut(id string, output any) string {
	return rec("response_item", map[string]any{"type": "function_call_output", "call_id": id, "output": output})
}

func commandItem(id, pid, cmd, out string, exit int) string {
	return rec("event_msg", map[string]any{"type": "item_completed", "thread_id": "t", "turn_id": "u", "item": map[string]any{
		"type": "CommandExecution", "id": id, "process_id": pid, "command": []string{"/usr/bin/zsh", "-lc", cmd},
		"cwd": "file:///w", "parsed_cmd": []any{}, "source": "unified_exec_startup", "status": "completed",
		"aggregated_output": out, "exit_code": exit}})
}

func userMsg(texts ...string) string {
	var content []map[string]string
	for _, t := range texts {
		content = append(content, map[string]string{"type": "input_text", "text": t})
	}
	return rec("response_item", map[string]any{"type": "message", "role": "user", "content": content})
}

const paginated = `{"timestamp":"2026-12-01T21:53:52Z","type":"session_meta","payload":{"id":"t","history_mode":"paginated"}}`

// A command left running in a unified exec session, as a real Codex 0.172
// turn ran it: the exec_command yields with its session, a write_stdin
// script polls it (and is itself left in a cell), a wait gets the rest,
// and the command's item tells it ended. The command shows once, the
// polls as BashOutput naming it, its end as a background task's.
func TestCodexSessionPoll(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		execCall("c1", "text(await tools.exec_command({cmd:\"sleep 40; echo slept\",yield_time_ms:1000}))\n"),
		scriptOut("c1", "Script completed", `{"chunk_id":"cf23f7","wall_time_seconds":1.000727468,"session_id":22876,"original_token_count":0,"output":""}`),
		execCall("c2", "text(await tools.write_stdin({session_id:22876,chars:\"\",yield_time_ms:45000}))\n"),
		rec("response_item", map[string]any{"type": "custom_tool_call_output", "call_id": "c2", "output": "Script running with cell ID 2\nWall time 31.0 seconds\nOutput:\n"}),
		fnCall("c3", "wait", `{"cell_id":"2"}`),
		commandItem("exec-17db", "22876", "sleep 40; echo slept", "slept\n", 0),
		fnOut("c3", []map[string]string{{"type": "input_text", "text": "Script completed\nWall time 4.8 seconds\nOutput:\n"}, {"type": "input_text", "text": `{"chunk_id":"ba9369","wall_time_seconds":37.126723912,"exit_code":0,"original_token_count":2,"output":"slept\n"}`}}),
	)
	got := fmtRows(evs)
	want := strings.Join([]string{
		`tool_use Bash {"command":"sleep 40; echo slept"}`,
		`tool_result {"codexSession":"22876"} | (백그라운드에서 계속 실행 중 · 세션 22876)`,
		`tool_use BashOutput {"command":"sleep 40; echo slept","bash_id":"session 22876"}`,
		"tool_result | Script running with cell ID 2\nWall time 31.0 seconds\nOutput:\n",
		`tool_use BashOutput {"command":"sleep 40; echo slept","bash_id":"cell 2"}`,
		`task {"taskId":"session 22876","status":"completed","output":"slept\n"} | 백그라운드 명령이 끝났습니다: sleep 40; echo slept`,
		"tool_result | slept\n",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	tasks, out := CodexTasks(evs)
	if len(tasks) != 1 || tasks[0].ID != "session 22876" || tasks[0].Running || tasks[0].Status != "completed" ||
		tasks[0].Command != "sleep 40; echo slept" || tasks[0].ToolUseID != "c1" || out["session 22876"] != "slept\n" {
		t.Fatalf("tasks %+v %q", tasks, out)
	}
	running, _ := CodexTasks(evs[:2])
	if len(running) != 1 || !running[0].Running {
		t.Fatalf("running %+v", running)
	}
}

// write_stdin typing into a command: BashInput, its keys shown as keys;
// a poll that sees the command exit ends its task.
func TestCodexStdinInput(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		execCall("c1", "text(await tools.exec_command({cmd:\"npm init\",yield_time_ms:500}))\n"),
		scriptOut("c1", "Script completed", `{"wall_time_seconds":0.5,"session_id":7,"output":"package name: (w) "}`),
		execCall("c2", "text(await tools.write_stdin({session_id:7,chars:\"demo\\n\"}))\n"),
		scriptOut("c2", "Script completed", `{"wall_time_seconds":0.25,"session_id":7,"output":"version: (1.0.0) "}`),
		execCall("c3", "text(await tools.write_stdin({session_id:7,chars:\"\\u0003\"}))\n"),
		scriptOut("c3", "Script completed", `{"wall_time_seconds":0.25,"exit_code":130,"output":"^C\n"}`),
	)
	got := fmtRows(evs)
	for _, w := range []string{
		`tool_use BashInput {"input":"demo⏎","command":"npm init","bash_id":"session 7"}`,
		`tool_result {"codexSession":"7"} | version: (1.0.0) ` + "\n(백그라운드에서 계속 실행 중 · 세션 7)",
		`tool_use BashInput {"input":"^C","command":"npm init","bash_id":"session 7"}`,
		`tool_result {"codexSession":"7"} | ^C` + "\n !",
		`task {"taskId":"session 7","status":"failed"} | 백그라운드 명령이 실패했습니다 (exit 130): npm init !`,
	} {
		if !strings.Contains(got, w) {
			t.Fatalf("missing %q in\n%s", w, got)
		}
	}
	tasks, out := CodexTasks(evs)
	if len(tasks) != 1 || tasks[0].Running || tasks[0].Status != "failed" || out["session 7"] != "package name: (w) \nversion: (1.0.0) \n^C\n" {
		t.Fatalf("tasks %+v %q", tasks, out)
	}
}

// A real Codex 0.172 script polling two sessions and running two commands
// at once (Promise.allSettled): a row each. The command whose item came
// is hidden behind the item's row; the rest take their parts of the
// output, in order; one left running starts its session.
func TestCodexScriptSeveralCalls(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		execCall("c0", "text(await tools.exec_command({cmd:\"bun dev\",yield_time_ms:1000}))\n"),
		scriptOut("c0", "Script completed", `{"wall_time_seconds":1.0,"session_id":25793,"output":"ready\n"}`),
		execCall("c1", "await Promise.allSettled([tools.write_stdin({session_id:25793,chars:\"\",yield_time_ms:1000}),tools.write_stdin({session_id:40732,chars:\"\",yield_time_ms:1000}),tools.exec_command({cmd:\"EXPO_NO_TELEMETRY=1 CI=1 bun run lint\",yield_time_ms:1000,max_output_tokens:1500}),tools.exec_command({cmd:\"git status --short\",yield_time_ms:1000})]).then(r=>r.forEach(x=>text(x)))\n"),
		commandItem("exec-9039", "61000", "git status --short", " M README.md\n", 0),
		scriptOut("c1", "Script completed",
			`{"status":"fulfilled","value":{"chunk_id":"5d7fde","wall_time_seconds":0.000009829,"exit_code":0,"original_token_count":0,"output":""}}`,
			`{"status":"fulfilled","value":{"chunk_id":"e74277","wall_time_seconds":0.000008897,"exit_code":0,"original_token_count":3,"output":"bun-v1.3.13\n"}}`,
			`{"status":"fulfilled","value":{"chunk_id":"699547","wall_time_seconds":1.001017638,"session_id":31478,"original_token_count":3,"output":"$ expo lint\n"}}`,
			`{"status":"fulfilled","value":{"chunk_id":"1a610d","wall_time_seconds":0.1,"exit_code":0,"output":" M README.md\n"}}`),
	)
	got := fmtRows(evs)
	want := strings.Join([]string{
		`tool_use Bash {"command":"bun dev"}`,
		`tool_result {"codexSession":"25793"} | ready` + "\n(백그라운드에서 계속 실행 중 · 세션 25793)",
		`tool_use BashOutput {"command":"bun dev","bash_id":"session 25793"}`,
		`tool_use BashOutput {"bash_id":"session 40732"}`,
		`tool_use Bash {"command":"EXPO_NO_TELEMETRY=1 CI=1 bun run lint"}`,
		`tool_use Bash {"command":"git status --short"}`,
		`tool_result {"codexItems":1}`,
		`tool_use Bash {"command":"git status --short"}`,
		"tool_result |  M README.md\n",
		`tool_result {"codexSession":"25793"}`,
		`task {"taskId":"session 25793","status":"completed"} | 백그라운드 명령이 끝났습니다: bun dev`,
		"tool_result | bun-v1.3.13\n",
		`tool_result {"codexSession":"31478"} | $ expo lint` + "\n(백그라운드에서 계속 실행 중 · 세션 31478)",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if evs[2].ToolUseID != "c1#0" || evs[5].ToolUseID != "c1#3" || evs[6].ToolUseID != "c1#3" {
		t.Fatalf("ids %s %s %s", evs[2].ToolUseID, evs[5].ToolUseID, evs[6].ToolUseID)
	}
	// No result for the script's own id: it has no row.
	for _, e := range evs {
		if e.ToolUseID == "c1" {
			t.Fatalf("a row for the script: %s", row(e))
		}
	}
	tasks, _ := CodexTasks(evs)
	if len(tasks) != 2 || tasks[0].ID != "session 25793" || tasks[0].Running || tasks[1].ID != "session 31478" || !tasks[1].Running ||
		tasks[1].Command != "EXPO_NO_TELEMETRY=1 CI=1 bun run lint" || tasks[1].ToolUseID != "c1#2" {
		t.Fatalf("tasks %+v", tasks)
	}
}

// A script calling several tools left running (a cell): the first row
// waiting takes the yield (its cell's task) and, like the others, its
// part of the output of the wait that ends the script; one rejected
// fails alone.
func TestCodexScriptSeveralCallsCell(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		execCall("c1", "await Promise.allSettled([tools.exec_command({cmd:\"make\",yield_time_ms:30000}),tools.exec_command({cmd:\"make test\",yield_time_ms:30000})]).then(r=>r.forEach(x=>text(x)))\n"),
		rec("response_item", map[string]any{"type": "custom_tool_call_output", "call_id": "c1", "output": "Script running with cell ID g9:11\nWall time 31.0 seconds\nOutput:\n"}),
		fnCall("c2", "wait", `{"cell_id":"g9:11","yield_time_ms":1000}`),
		fnOut("c2", []map[string]string{{"type": "input_text", "text": "Script completed\nWall time 3 seconds\nOutput:\n"},
			{"type": "input_text", "text": `{"status":"fulfilled","value":{"wall_time_seconds":2,"exit_code":0,"output":"built\n"}}`},
			{"type": "input_text", "text": `{"status":"rejected","reason":"Error: denied"}`}}),
	)
	got := fmtRows(evs)
	want := strings.Join([]string{
		`tool_use Bash {"command":"make"}`,
		`tool_use Bash {"command":"make test"}`,
		"tool_result | Script running with cell ID g9:11\nWall time 31.0 seconds\nOutput:\n",
		`tool_use BashOutput {"command":"make · make test","bash_id":"cell g9:11"}`,
		"tool_result | built\n",
		"tool_result | Error: denied !",
		"tool_result | built\nError: denied !",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	tasks, _ := CodexTasks(evs)
	if len(tasks) != 1 || tasks[0].ID != "cell g9:11" || tasks[0].Command != "make" || tasks[0].Running {
		t.Fatalf("tasks %+v", tasks)
	}
}

// A script left running whose commands' items come after the yield (as
// in a real Codex 0.172 turn): the row that took the yield is hidden
// behind its item's row like the others, not shown twice; a poll of a
// session never takes the yield, which would show the script's status
// as what the session printed.
func TestCodexScriptCellItems(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		execCall("c0", "text(await tools.exec_command({cmd:\"bun install\",yield_time_ms:1000}))\n"),
		scriptOut("c0", "Script completed", `{"wall_time_seconds":1.0,"session_id":65965,"output":"bun\n"}`),
		execCall("c1", "await Promise.allSettled([tools.write_stdin({session_id:65965,chars:\"\",yield_time_ms:1000}),tools.exec_command({cmd:\"rg x\"}),tools.exec_command({cmd:\"gh auth status\"})])\n"),
		rec("response_item", map[string]any{"type": "custom_tool_call_output", "call_id": "c1", "output": "Script running with cell ID g9:11\nWall time 31.0 seconds\nOutput:\n"}),
		commandItem("exec-a", "11", "rg x", "found\n", 0),
		commandItem("exec-b", "12", "gh auth status", "ok\n", 0),
		fnCall("c2", "wait", `{"cell_id":"g9:11","yield_time_ms":1000}`),
		fnOut("c2", []map[string]string{{"type": "input_text", "text": "Script completed\nWall time 3 seconds\nOutput:\n"},
			{"type": "input_text", "text": `{"status":"fulfilled","value":{"wall_time_seconds":0,"exit_code":0,"output":"done\n"}}`},
			{"type": "input_text", "text": `{"status":"fulfilled","value":{"wall_time_seconds":2,"exit_code":0,"output":"found\n"}}`},
			{"type": "input_text", "text": `{"status":"fulfilled","value":{"wall_time_seconds":2,"exit_code":0,"output":"ok\n"}}`}}),
	)
	got := fmtRows(evs)
	want := strings.Join([]string{
		`tool_use Bash {"command":"bun install"}`,
		`tool_result {"codexSession":"65965"} | bun` + "\n(백그라운드에서 계속 실행 중 · 세션 65965)",
		`tool_use BashOutput {"command":"bun install","bash_id":"session 65965"}`,
		`tool_use Bash {"command":"rg x"}`,
		`tool_use Bash {"command":"gh auth status"}`,
		"tool_result | Script running with cell ID g9:11\nWall time 31.0 seconds\nOutput:\n",
		`tool_result {"codexItems":1}`,
		`tool_use Bash {"command":"rg x"}`,
		"tool_result | found\n",
		`tool_result {"codexItems":1}`,
		`tool_use Bash {"command":"gh auth status"}`,
		"tool_result | ok\n",
		`tool_use BashOutput {"command":"rg x · gh auth status","bash_id":"cell g9:11"}`,
		`tool_result {"codexSession":"65965"} | done` + "\n",
		`task {"taskId":"session 65965","status":"completed"} | 백그라운드 명령이 끝났습니다: bun install`,
		"tool_result | done\nfound\nok",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if evs[5].ToolUseID != "c1#1" || evs[6].ToolUseID != "c1#1" || evs[13].ToolUseID != "c1#0" {
		t.Fatalf("ids %s %s %s", evs[5].ToolUseID, evs[6].ToolUseID, evs[13].ToolUseID)
	}
	tasks, _ := CodexTasks(evs)
	if len(tasks) != 2 || tasks[0].ID != "session 65965" || tasks[0].Running || tasks[1].ID != "cell g9:11" || tasks[1].Running || tasks[1].Command != "rg x" {
		t.Fatalf("tasks %+v", tasks)
	}
}

// web.run's commands, in real records' shapes: searches and lookups as
// WebSearch, a page opened, a link followed, text found as WebFetch;
// the opened page's item as WebFetch too.
func TestCodexWebRun(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		execCall("w1", "text(await tools.web__run({search_query:[{q:\"site:developer.android.com emulator KVM\"},{\"q\":\"site:pve.proxmox.com nested virtualization\"}],response_length:\"short\"}))\n"),
		execCall("w2", "text(await tools.web__run({open:[{ref_id:\"https://github.com/LaurieWired/iOS_Reverse_Engineering\"}]}))\n"),
		rec("event_msg", map[string]any{"type": "item_completed", "item": map[string]any{"type": "Extension", "kind": "web.search", "id": "exec-3c82",
			"query": "https://github.com/LaurieWired/iOS_Reverse_Engineering", "action": map[string]any{"type": "openPage", "url": "https://github.com/LaurieWired/iOS_Reverse_Engineering"},
			"results": []map[string]string{{"type": "text_result", "title": "LaurieWired/iOS_Reverse_Engineering", "url": "https://github.com/LaurieWired/iOS_Reverse_Engineering"}}}}),
		scriptOut("w2", "Script completed", "LaurieWired/iOS_Reverse_Engineering\nTotal lines: 222"),
		execCall("w3", "const r=await tools.web__run({click:[{ref_id:\"turn0view0\",id:70}],response_length:\"short\"});text(r)\n"),
		execCall("w4", "text(await tools.web__run({find:[{ref_id:\"turn0fetch3\",pattern:\"Annie Case\"}]}))"),
		execCall("w5", "text(await tools.web__run({weather:[{location:\"Korea, Seoul\"}],finance:[{ticker:\"AMD\",type:\"equity\",market:\"USA\"}]}))"),
	)
	got := fmtRows(evs)
	for _, w := range []string{
		`tool_use WebSearch {"query":"site:developer.android.com emulator KVM; site:pve.proxmox.com nested virtualization"}`,
		`tool_use WebFetch {"url":"https://github.com/LaurieWired/iOS_Reverse_Engineering"}` + "\n" +
			`tool_use WebFetch {"url":"https://github.com/LaurieWired/iOS_Reverse_Engineering"}` + "\n" +
			"tool_result | LaurieWired/iOS_Reverse_Engineering — https://github.com/LaurieWired/iOS_Reverse_Engineering\n" +
			`tool_result {"codexItems":1} | LaurieWired/iOS_Reverse_Engineering` + "\nTotal lines: 222",
		`tool_use WebFetch {"url":"turn0view0","prompt":"링크 70 열기"}`,
		`tool_use WebFetch {"url":"turn0fetch3","prompt":"찾기: Annie Case"}`,
		`tool_use WebSearch {"query":"날씨: Korea, Seoul; 시세: AMD"}`,
	} {
		if !strings.Contains(got, w) {
			t.Fatalf("missing %q in\n%s", w, got)
		}
	}
}

// The rest of the tools an exec script calls (the exec tool's
// description in a real 0.172 rollout lists them), each as the app's.
func TestCodexScriptTools(t *testing.T) {
	cases := []struct{ script, want string }{
		{"text(await tools.mcp__halyard__share_port({port:46405,label:\"test server\"}));\n", `tool_use mcp__halyard__share_port {"label":"test server","port":46405}`},
		{"text(ALL_TOOLS.filter(x=>x.name.includes(\"share_port\")));", `tool_use ToolSearch {"query":"share_port"}`},
		{"text(ALL_TOOLS.map(x=>x.name))", `tool_use ToolSearch {}`},
		{"const r = await tools.view_image({path:\"/w/shot.png\"}); image(r.image_url)", `tool_use Read {"file_path":"/w/shot.png"}`},
		{"// @exec: {\"yield_time_ms\": 120000}\nconst r = await tools.image_gen__imagegen({prompt:\"a red boat\",transparent_background:false}); generatedImage(r)", `tool_use ImageGeneration {"prompt":"a red boat"}`},
		{"text(await tools.list_mcp_resources({server:\"docs\"}))", `tool_use ListMcpResourcesTool {"server":"docs"}`},
		{"text(await tools.list_mcp_resource_templates({}))", `tool_use ListMcpResourcesTool {"templates":true}`},
		{"text(await tools.read_mcp_resource({server:\"docs\",uri:\"docs://readme\"}))", `tool_use ReadMcpResourceTool {"server":"docs","uri":"docs://readme"}`},
		{"text(await tools.tool_search({query:\"calendar\"}))", `tool_use ToolSearch {"query":"calendar"}`},
		{"text(await tools.create_goal({objective:\"ship v2\"}))", `tool_use create_goal {"objective":"ship v2"}`},
		{"text(await tools.update_goal({status:\"complete\"}))", `tool_use update_goal {"status":"complete"}`},
		{"text(await tools.get_goal({}))", `tool_use get_goal {}`},
		{"text(await tools.get_goal())", `tool_use get_goal {}`},
		{"text(await tools.clock__curr_time({}))", `tool_use clock__curr_time {}`},
		{"text(await tools.write_stdin({session_id:sid,chars:\"\"}))", `tool_use BashOutput {}`},
		{"text(await tools.update_plan({plan:[{step:\"Ship\",status:\"pending\"}]}))", `tool_use TodoWrite {"todos":[{"activeForm":"Ship","content":"Ship","status":"pending"}]}`},
		{"text(await tools.some_new_tool(\"hello\"))", `tool_use some_new_tool {"input":"hello"}`},
		// A command quoting "tools.x(" is one call.
		{"text(await tools.exec_command({cmd:\"grep -n 'tools.write_stdin(' a.js\"}))", `tool_use Bash {"command":"grep -n 'tools.write_stdin(' a.js"}`},
		// One that is not a literal: what the pattern finds, else the script.
		{"for (const c of cmds) text(await tools.exec_command({cmd: c}))", `tool_use exec {"input":"for (const c of cmds) text(await tools.exec_command({cmd: c}))"}`},
		// Nothing in it a tool.
		{"text(1+1)", `tool_use exec {"input":"text(1+1)"}`},
	}
	for _, c := range cases {
		var p CodexParser
		got := fmtRows(parseAll(&p, paginated, execCall("x", c.script)))
		if got != c.want {
			t.Errorf("%s\n got %s\nwant %s", c.script, got, c.want)
		}
	}
}

// An MCP call in a script: its row, then hidden behind its item's.
func TestCodexScriptMcpItem(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		execCall("m1", "text(await tools.mcp__halyard__share_port({port:46405,label:\"test server\"}));\n"),
		rec("event_msg", map[string]any{"type": "item_completed", "item": map[string]any{"type": "McpToolCall", "id": "mcp-1", "server": "halyard", "tool": "share_port",
			"arguments": map[string]any{"port": 46405, "label": "test server"}, "status": "completed", "result": map[string]any{"content": []map[string]string{{"type": "text", "text": "shared"}}}}}),
		scriptOut("m1", "Script completed", `{"content":[{"type":"text","text":"shared"}]}`),
	)
	want := strings.Join([]string{
		`tool_use mcp__halyard__share_port {"label":"test server","port":46405}`,
		`tool_use mcp__halyard__share_port {"label":"test server","port":46405}`,
		"tool_result | shared",
		`tool_result {"codexItems":1} | {"content":[{"type":"text","text":"shared"}]}`,
	}, "\n")
	if got := fmtRows(evs); got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
}

// Tools Codex calls outside scripts: Plan mode's questions, the async
// ones, a message to the user (its words, as a reply's), a namespace's
// tools (a name holding its namespace already, as codex-rs's models test
// has it, taken whole), multi_agent_v1's.
func TestCodexFunctionTools(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		fnCall("q1", "request_user_input", `{"questions":[{"id":"db","header":"Database","question":"Which database?","options":[{"label":"Postgres (Recommended)","description":"Fits the stack."},{"label":"SQLite","description":"Simplest."}]}]}`),
		fnOut("q1", `{"answers":{"db":{"answers":["Postgres (Recommended)"]}}}`),
		fnCall("q2", "request_user_input_async", `{"questions":[{"title":"Keep the old API?","options":["Yes","No"]}]}`),
		fnCall("s1", "send_message_to_user_async", `{"message":"**Blocked:** the build needs a token."}`),
		fnOut("s1", "Message sent."),
		nsCall("z1", "clock", "sleep", `{"duration_ms":90000}`),
		nsCall("z2", "clock", "sleep", `{"duration_ms":1500}`),
		nsCall("d1", "mcp__docs", "search", `{"q":"x"}`),
		nsCall("d2", "mcp__docs__", "fetch", `{"id":"1"}`),
		nsCall("d3", "mcp__codex_apps__gmail", "mcp__codex_apps__gmail_get_recent_emails", `{"top_k":5}`),
		nsCall("a1", "multi_agent_v1", "send_input", `{"id":"agent-7","message":"go on"}`),
		nsCall("a2", "multi_agent_v1", "close_agent", `{"id":"agent-7"}`),
	)
	want := strings.Join([]string{
		`tool_use AskUserQuestion {"questions":[{"question":"Which database?","header":"Database","options":[{"label":"Postgres (Recommended)","description":"Fits the stack."},{"label":"SQLite","description":"Simplest."}],"multiSelect":false}]}`,
		`tool_result | {"answers":{"db":{"answers":["Postgres (Recommended)"]}}}`,
		`tool_use AskUserQuestion {"questions":[{"question":"Keep the old API?","options":[{"label":"Yes"},{"label":"No"}],"multiSelect":false}]}`,
		"assistant_text | **Blocked:** the build needs a token.",
		`tool_use Sleep {"duration":"1분 30초"}`,
		`tool_use Sleep {"duration":"1.5초"}`,
		`tool_use mcp__docs__search {"q":"x"}`,
		`tool_use mcp__docs__fetch {"id":"1"}`,
		`tool_use mcp__codex_apps__gmail_get_recent_emails {"top_k":5}`,
		`tool_use AgentMessage {"message":"go on","to":"agent-7"}`,
		`tool_use AgentStop {"to":"agent-7"}`,
	}, "\n")
	if got := fmtRows(evs); got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
}

// Unified exec outside code mode (and before 0.172) answers in text.
func TestCodexSessionText(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		fnCall("e1", "exec_command", `{"cmd":"npm run dev","yield_time_ms":1000}`),
		fnOut("e1", "Chunk ID: 1a2b\nWall time: 1.0 seconds\nProcess running with session ID 123\nOriginal token count: 3\nOutput:\nready\n"),
		fnCall("e2", "write_stdin", `{"session_id":123,"chars":"q"}`),
		fnOut("e2", "Chunk ID: 3c4d\nWall time: 0.3 seconds\nProcess exited with code 0\nOriginal token count: 1\nOutput:\nbye\n"),
	)
	want := strings.Join([]string{
		`tool_use Bash {"command":"npm run dev"}`,
		`tool_result {"codexSession":"123"} | ready` + "\n(백그라운드에서 계속 실행 중 · 세션 123)",
		`tool_use BashInput {"input":"q","command":"npm run dev","bash_id":"session 123"}`,
		`tool_result {"codexSession":"123"} | bye` + "\n",
		`task {"taskId":"session 123","status":"completed"} | 백그라운드 명령이 끝났습니다: npm run dev`,
	}, "\n")
	if got := fmtRows(evs); got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
}

// A script that failed shows its error, as an error.
func TestCodexScriptFailed(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		execCall("f1", "text(await tools.view_image({path:\"/w/missing.png\"}))"),
		scriptOut("f1", "Script failed", "Script error:\nError: unable to locate image at `/w/missing.png`"),
	)
	if got := fmtRows(evs); got != `tool_use Read {"file_path":"/w/missing.png"}`+"\ntool_result | Script error:\nError: unable to locate image at `/w/missing.png` !" {
		t.Fatalf("got\n%s", got)
	}
}

// Every wrapper Codex puts in the user's place is its context, never the
// user's words (codex-rs 0.172's contextual user fragments); a skill shows
// as the Skill it loads, a hook's prompt as a note; memory citations are
// cut from replies.
func TestCodexContextTags(t *testing.T) {
	hidden := []string{
		"<environment_context>\n  <cwd>/w</cwd>\n  <shell>zsh</shell>\n</environment_context>",
		"# AGENTS.md instructions for /w\n\n<INSTRUCTIONS>\nbe brief\n</INSTRUCTIONS>",
		"<user_instructions>\nbe brief\n</user_instructions>",
		"<skills_instructions>\n## Skills\n</skills_instructions>",
		"<turn_aborted>\nThe user interrupted the previous turn on purpose.\n</turn_aborted>",
		"<user_shell_command>\n<command>ls</command>\n<result>a</result>\n</user_shell_command>",
		"<subagent_notification>\n{\"agent_path\":\"/root/a\",\"status\":\"completed\"}\n</subagent_notification>",
		"<codex_internal_context source=\"daemon_recovery\">\nContinue.\n</codex_internal_context>",
		"<goal_context>\nKeep going.\n</goal_context>",
		"<agent_message_board_notification>\nnew message\n</agent_message_board_notification>",
		"<recommended_plugins>\n- figma\n</recommended_plugins>",
		"<external_jira_ticket>\nPROJ-12: fix login\n</external_jira_ticket>",
		"<realtime_delegation>\nhi\n</realtime_delegation>",
		"Warning: apply_patch was requested via exec_command. Use the apply_patch tool instead of exec_command.",
		"Warning: The maximum number of unified exec processes you can keep open is 64 and you currently have 64 processes open.",
		"Warning: Your account was flagged for potentially high-risk cyber activity and this request was routed to gpt-5.2.",
	}
	var lines []string
	for _, h := range hidden {
		lines = append(lines, userMsg(h))
	}
	lines = append(lines,
		userMsg("<skill>\n<name>pdf-tools</name>\n<path>/root/.codex/skills/pdf-tools/SKILL.md</path>\n---\nname: pdf-tools\n---\nUse pdftk.\n</skill>"),
		userMsg(`<hook_prompt hook_run_id="run-1">Tests still fail: fix &lt;main.go&gt; first.</hook_prompt>`),
		// Typed by the user: not context, though it starts like some.
		userMsg("<external_ticket> is what I call it, and"),
		userMsg("<skill> tags confuse me"),
		rec("response_item", map[string]any{"type": "message", "id": "m1", "role": "assistant", "content": []map[string]string{{"type": "output_text", "text": "Done, as noted before.<oai-mem-citation>\n<citation_entries>\nMEMORY.md:1-2|note=[x]\n</citation_entries>\n</oai-mem-citation>"}}}),
		rec("response_item", map[string]any{"type": "message", "id": "m2", "role": "assistant", "content": []map[string]string{{"type": "output_text", "text": "<oai-mem-citation>x</oai-mem-citation>"}}}),
	)
	var p CodexParser
	got := fmtRows(parseAll(&p, lines...))
	want := strings.Join([]string{
		`tool_use Skill {"skill":"pdf-tools","path":"/root/.codex/skills/pdf-tools/SKILL.md"}`,
		"tool_result",
		"task | 훅이 이어서 요청했습니다: Tests still fail: fix <main.go> first.",
		"user | <external_ticket> is what I call it, and",
		"user | <skill> tags confuse me",
		"assistant_text | Done, as noted before.",
	}, "\n")
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
}

func TestJSLiteralLoose(t *testing.T) {
	for src, want := range map[string]string{
		`{session_id: sid, chars: "", yield_time_ms: 1000})`: `{"chars":"","session_id":null,"yield_time_ms":1000}`,
		`{cmd: ["a", b.c(1, "x,y")], n: 2}`:                  `{"cmd":["a",null],"n":2}`,
		`{plan, explanation: 'x'}`:                           `{"explanation":"x","plan":null}`,
		`{a: f({b: "}"}), c: 1}`:                             `{"a":null,"c":1}`,
	} {
		got, _, ok := jsLiteralLoose(src)
		if !ok || string(got) != want {
			t.Errorf("%s: %s %v, want %s", src, got, ok, want)
		}
	}
	if _, _, ok := jsLiteral(`{session_id: sid}`); ok {
		t.Error("strict read a variable")
	}
}

func TestVisibleCharsAndDuration(t *testing.T) {
	if got := visibleChars("y\n\t\x03\x1b[A"); got != "y⏎⇥^CEsc [A" {
		t.Errorf("visible %q", got)
	}
	for ms, want := range map[float64]string{250: "250밀리초", 1000: "1초", 1500: "1.5초", 60000: "1분", 125000: "2분 5초"} {
		if got := durationKo(ms); got != want {
			t.Errorf("%v: %q want %q", ms, got, want)
		}
	}
}

// A patch outside a script (its items have the call's id): its rows from
// the call stand, each with the call's output; the lines count once.
func TestCodexPatchCallItems(t *testing.T) {
	var p CodexParser
	evs := parseAll(&p,
		paginated,
		rec("response_item", map[string]any{"type": "custom_tool_call", "status": "completed", "call_id": "call_p", "name": "apply_patch",
			"input": "*** Begin Patch\n*** Add File: c.txt\n+see\n*** Update File: a.txt\n@@\n-two\n+TWO\n*** End Patch"}),
		rec("event_msg", map[string]any{"type": "item_completed", "item": map[string]any{"type": "FileChange", "id": "call_p", "status": "completed",
			"changes": map[string]any{"/w/c.txt": map[string]any{"type": "add", "content": "see\n"}, "/w/a.txt": map[string]any{"type": "update", "unified_diff": "@@ -1 +1 @@\n-two\n+TWO\n"}}}}),
		rec("response_item", map[string]any{"type": "custom_tool_call_output", "call_id": "call_p", "output": "Success. Updated the following files:\nA c.txt\nM a.txt\n"}),
	)
	want := strings.Join([]string{
		`tool_use Write {"content":"see\n","file_path":"c.txt"}`,
		`tool_use ApplyPatch {"diff":"@@\n-two\n+TWO\n","file_path":"a.txt"}`,
		"tool_result | Success. Updated the following files:\nA c.txt\nM a.txt\n",
		"tool_result | Success. Updated the following files:\nA c.txt\nM a.txt\n",
	}, "\n")
	if got := fmtRows(evs); got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if st := p.State(); st.LinesAdded != 2 || st.LinesRemoved != 1 {
		t.Fatalf("lines +%d -%d", st.LinesAdded, st.LinesRemoved)
	}
}
