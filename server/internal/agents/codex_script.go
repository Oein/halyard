package agents

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"remotecl/server/internal/proto"
)

// Codex's exec tool runs a JavaScript script that calls Codex's tools
// (await tools.exec_command({cmd: "ls"}), tools.write_stdin(…),
// tools.web__run(…), tools.mcp__server__tool(…)); outside code mode the
// same tools are function calls of their own. sailboat shows each call as the
// app's tool that fits it (codex-rs 0.172, the exec tool's description):
//
//	exec_command, shell, shell_command, local_shell   Bash
//	write_stdin with chars, without (a poll)         BashInput, BashOutput
//	wait (on a script left running: a cell)          BashOutput
//	apply_patch                                      Write, ApplyPatch (a row a file)
//	update_plan                                      TodoWrite
//	view_image                                       Read (the app shows the picture)
//	web__run: search_query, image_query, …           WebSearch
//	web__run: open, click, find, screenshot          WebFetch
//	image_gen__imagegen                              ImageGeneration
//	list_mcp_resources, list_mcp_resource_templates  ListMcpResourcesTool
//	read_mcp_resource                                ReadMcpResourceTool
//	mcp__server__tool                                itself, its arguments
//	tool_search, a script reading ALL_TOOLS          ToolSearch
//	request_user_input, request_user_input_async     AskUserQuestion
//	send_message_to_user_async                       the reply's text
//	clock__sleep                                     Sleep
//	spawn_agent, wait_agent, send_input, …           Agent, AgentWait, … (codex_agents.go)
//	get_goal, create_goal, update_goal, the rest     themselves, their arguments
//
// A script calling several tools shows a row for each (its id the call's
// with "#n"); one whose calls cannot all be read shows its first.

// codexScriptCall is one tools.NAME(arg) call in an exec script: its
// argument as JSON (nil when it is no literal), and str when it is a
// string (apply_patch's patch).
type codexScriptCall struct {
	name   string
	args   json.RawMessage
	str    string
	hasStr bool
}

// jsToolRef finds the tool calls in a script: tools.name( or tools["name"](.
var jsToolRef = regexp.MustCompile(`\btools\s*(?:\.\s*([A-Za-z_$][A-Za-z0-9_$]*)|\[\s*(?:"([^"]+)"|'([^']+)')\s*\])\s*\(`)

// scriptCalls lists a script's tool calls in the order they are written;
// what a call's argument quotes ("tools.x(" in a command) is no call.
func scriptCalls(src string) []codexScriptCall {
	var out []codexScriptCall
	end := 0
	for _, m := range jsToolRef.FindAllStringSubmatchIndex(src, -1) {
		if m[0] < end {
			continue
		}
		name := ""
		for g := 1; g <= 3; g++ {
			if m[2*g] >= 0 {
				name = src[m[2*g]:m[2*g+1]]
				break
			}
		}
		c := codexScriptCall{name: name}
		rest := src[m[1]:]
		if v, n, ok := jsLiteralLoose(rest); ok {
			c.args = v
			end = m[1] + n
			var s string
			if json.Unmarshal(v, &s) == nil {
				c.str, c.hasStr = s, true
			}
		} else if strings.HasPrefix(strings.TrimLeft(rest, " \t\r\n"), ")") {
			c.args = json.RawMessage("{}")
		}
		out = append(out, c)
	}
	return out
}

// jsAllTools is a script looking through its tools: ALL_TOOLS.filter(x =>
// x.name.includes("plan")).
var jsAllTools = regexp.MustCompile("ALL_TOOLS[\\s\\S]*?\\.(?:includes|startsWith|endsWith|match|test)\\(\\s*(\"(?:[^\"\\\\]|\\\\.)*\"|'(?:[^'\\\\]|\\\\.)*'|`(?:[^`\\\\]|\\\\.)*`)")

// codexToolSearch is a script reading ALL_TOOLS as a ToolSearch for what
// it looks for; ok false for other scripts.
func codexToolSearch(src string) (json.RawMessage, bool) {
	if !strings.Contains(src, "ALL_TOOLS") {
		return nil, false
	}
	if m := jsAllTools.FindStringSubmatch(src); m != nil {
		if q, ok := jsString(m[1]); ok && q != "" {
			return rawJSON(map[string]string{"query": q}), true
		}
	}
	return json.RawMessage("{}"), true
}

// codexMapped is a tool call as the app shows it: its tool and input,
// the kind of item that stands for it once it ran ("" for none), and for
// a shell command its text, for write_stdin the session it reaches.
type codexMapped struct {
	tool    string
	in      json.RawMessage
	key     string
	cmd     string
	session string
}

// Item kinds a call's row waits for (codexSub.key).
const (
	keyBash  = "bash\x00"
	keyFile  = "file"
	keyWeb   = "web"
	keyImage = "image"
	keyGen   = "imagegen"
	keyTool  = "tool\x00"
)

// toolKey is the key of a tool by its name (an MCP or dynamic tool's), in
// the form exec scripts write it: what is no identifier becomes "_".
func toolKey(name string) string {
	b := []byte(name)
	for i, c := range b {
		if !(c == '_' || c == '$' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
			b[i] = '_'
		}
	}
	return keyTool + string(b)
}

// mapTool maps one of Codex's tools, by name and arguments (JSON, or a
// string for a freeform tool), onto the app's.
func (p *CodexParser) mapTool(name string, args json.RawMessage, str string, hasStr bool) codexMapped {
	name = strings.TrimPrefix(name, "functions.")
	obj := map[string]any{}
	if len(args) > 0 {
		_ = json.Unmarshal(args, &obj)
	}
	s := func(k string) string {
		if v, ok := obj[k].(string); ok {
			return v
		}
		return ""
	}
	switch name {
	case "exec_command", "shell", "shell_command", "local_shell", "container.exec":
		tool, in := codexTool(name, string(argsOrEmpty(args)))
		var c struct {
			Command string `json:"command"`
		}
		_ = json.Unmarshal(in, &c)
		if tool != "Bash" {
			// No command written out: the caller looks further.
			return codexMapped{tool: "Bash", in: rawJSON(map[string]string{"command": ""})}
		}
		return codexMapped{tool: tool, in: in, key: keyBash + c.Command, cmd: c.Command}
	case "write_stdin":
		session := ""
		if v, ok := obj["session_id"]; ok && v != nil {
			session = strings.TrimSpace(toString(v))
		}
		in := newOrdered()
		chars := s("chars")
		if chars != "" {
			in.add("input", visibleChars(chars))
		}
		if c := p.sessionCmd[session]; c != "" {
			in.add("command", c)
		}
		if session != "" {
			in.add("bash_id", "session "+session)
		}
		tool := "BashOutput"
		if chars != "" {
			tool = "BashInput"
		}
		return codexMapped{tool: tool, in: in.json(), session: session}
	case "update_plan":
		if plan, ok := codexPlan(string(args)); ok {
			return codexMapped{tool: "TodoWrite", in: plan}
		}
	case "view_image":
		return codexMapped{tool: "Read", in: rawJSON(map[string]string{"file_path": filePath(s("path"))}), key: keyImage}
	case "web__run", "web.run", "web_search", "web__search":
		tool, in := codexWeb(obj)
		return codexMapped{tool: tool, in: in, key: keyWeb}
	case "image_gen__imagegen", "image_gen.imagegen", "imagegen", "image_generation":
		return codexMapped{tool: "ImageGeneration", in: rawJSON(map[string]string{"prompt": s("prompt")}), key: keyGen}
	case "list_mcp_resources", "list_mcp_resource_templates":
		in := newOrdered()
		if v := s("server"); v != "" {
			in.add("server", v)
		}
		if name == "list_mcp_resource_templates" {
			in.add("templates", true)
		}
		return codexMapped{tool: "ListMcpResourcesTool", in: in.json()}
	case "read_mcp_resource":
		in := newOrdered()
		in.add("server", s("server"))
		in.add("uri", s("uri"))
		return codexMapped{tool: "ReadMcpResourceTool", in: in.json()}
	case "tool_search":
		in := newOrdered()
		in.add("query", s("query"))
		return codexMapped{tool: "ToolSearch", in: in.json()}
	case "request_user_input", "request_user_input_async":
		if in, ok := codexQuestions(args); ok {
			return codexMapped{tool: "AskUserQuestion", in: in}
		}
	case "send_message_to_user_async":
		return codexMapped{tool: "SendUserMessage", in: rawJSON(map[string]string{"message": s("message")})}
	case "clock__sleep", "clock.sleep", "sleep":
		if ms, ok := obj["duration_ms"].(float64); ok {
			return codexMapped{tool: "Sleep", in: rawJSON(map[string]string{"duration": durationKo(ms)})}
		}
	}
	if tool, in, ok := codexCollabTool(strings.TrimPrefix(strings.TrimPrefix(name, "collaboration__"), "multi_agent_v1__"), string(args)); ok {
		return codexMapped{tool: tool, in: in}
	}
	in := argsOrEmpty(args)
	if hasStr {
		in = rawJSON(map[string]string{"input": str})
	}
	return codexMapped{tool: name, in: in, key: toolKey(name)}
}

// visibleChars shows what write_stdin types, its keys as keys: ⏎ for
// Enter, ^C for Ctrl-C.
func visibleChars(s string) string {
	var b strings.Builder
	s = strings.ReplaceAll(s, "\r\n", "\n")
	for _, r := range s {
		switch {
		case r == '\n' || r == '\r':
			b.WriteString("⏎")
		case r == '\t':
			b.WriteString("⇥")
		case r == 0x1b:
			b.WriteString("Esc ")
		case r == 0x7f:
			b.WriteString("⌫")
		case r < 0x20:
			b.WriteString("^" + string(rune(r+'@')))
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

// durationKo says a length of time, in milliseconds, as "1분 30초".
func durationKo(ms float64) string {
	switch {
	case ms < 1000:
		return strconv.FormatFloat(ms, 'f', -1, 64) + "밀리초"
	case ms < 60000:
		return strconv.FormatFloat(float64(int(ms/100))/10, 'f', -1, 64) + "초"
	}
	sec := int(ms / 1000)
	out := strconv.Itoa(sec/60) + "분"
	if sec%60 != 0 {
		out += " " + strconv.Itoa(sec%60) + "초"
	}
	return out
}

// codexWeb maps web.run's commands: searches as WebSearch, pages opened
// as WebFetch, lookups (weather, finance, …) as the search they are.
func codexWeb(a map[string]any) (string, json.RawMessage) {
	list := func(k string) []map[string]any {
		var out []map[string]any
		if xs, ok := a[k].([]any); ok {
			for _, x := range xs {
				if m, ok := x.(map[string]any); ok {
					out = append(out, m)
				}
			}
		}
		return out
	}
	str := func(m map[string]any, k string) string {
		if v, ok := m[k]; ok && v != nil {
			return strings.TrimSpace(toString(v))
		}
		return ""
	}
	var queries, lookups, pages, asks []string
	for _, k := range []string{"search_query", "image_query", "literature_search_query"} {
		for _, q := range list(k) {
			if v := str(q, "q"); v != "" {
				queries = append(queries, v)
			}
		}
	}
	for _, x := range list("weather") {
		lookups = append(lookups, "날씨: "+str(x, "location"))
	}
	for _, x := range list("finance") {
		lookups = append(lookups, "시세: "+str(x, "ticker"))
	}
	for _, x := range list("sports") {
		lookups = append(lookups, strings.TrimSpace("스포츠: "+str(x, "league")+" "+str(x, "team")+" "+str(x, "fn")))
	}
	for _, x := range list("time") {
		lookups = append(lookups, "시각: UTC"+str(x, "utc_offset"))
	}
	for _, x := range list("open") {
		pages = append(pages, str(x, "ref_id"))
	}
	for _, x := range list("click") {
		pages = append(pages, str(x, "ref_id"))
		asks = append(asks, "링크 "+str(x, "id")+" 열기")
	}
	for _, x := range list("find") {
		pages = append(pages, str(x, "ref_id"))
		asks = append(asks, "찾기: "+str(x, "pattern"))
	}
	for _, x := range list("screenshot") {
		pages = append(pages, str(x, "ref_id"))
		asks = append(asks, "스크린샷: "+str(x, "pageno")+"쪽")
	}
	if len(queries) == 0 && len(lookups) == 0 && len(pages) > 0 {
		in := newOrdered()
		in.add("url", strings.Join(dedupe(pages), ", "))
		if len(asks) > 0 {
			in.add("prompt", strings.Join(asks, "; "))
		}
		return "WebFetch", in.json()
	}
	return "WebSearch", rawJSON(map[string]string{"query": strings.Join(append(append(queries, lookups...), dedupe(pages)...), "; ")})
}

func dedupe(xs []string) []string {
	var out []string
	seen := map[string]bool{}
	for _, x := range xs {
		if x != "" && !seen[x] {
			seen[x] = true
			out = append(out, x)
		}
	}
	return out
}

// codexQuestions maps request_user_input's questions ({header, id,
// question, options: [{label, description}]}) and the async one's
// ({title, options: ["…"]}) onto AskUserQuestion's.
func codexQuestions(args json.RawMessage) (json.RawMessage, bool) {
	var in struct {
		Questions []struct {
			Header   string          `json:"header"`
			Question string          `json:"question"`
			Title    string          `json:"title"`
			Options  json.RawMessage `json:"options"`
		} `json:"questions"`
	}
	if json.Unmarshal(args, &in) != nil || len(in.Questions) == 0 {
		return nil, false
	}
	type option struct {
		Label       string `json:"label"`
		Description string `json:"description,omitempty"`
	}
	type question struct {
		Question    string   `json:"question"`
		Header      string   `json:"header,omitempty"`
		Options     []option `json:"options"`
		MultiSelect bool     `json:"multiSelect"`
	}
	out := make([]question, 0, len(in.Questions))
	for _, q := range in.Questions {
		item := question{Question: q.Question, Header: q.Header, Options: []option{}}
		if item.Question == "" {
			item.Question = q.Title
		}
		var labels []string
		var opts []option
		if json.Unmarshal(q.Options, &labels) == nil {
			for _, l := range labels {
				item.Options = append(item.Options, option{Label: l})
			}
		} else if json.Unmarshal(q.Options, &opts) == nil {
			item.Options = append(item.Options, opts...)
		}
		out = append(out, item)
	}
	return rawJSON(map[string]any{"questions": out}), true
}

// ordered is a JSON object that keeps its keys' order: the app reads a
// tool's summary off the first text in its input.
type ordered struct{ b []byte }

func newOrdered() *ordered { return &ordered{b: []byte("{")} }

func (o *ordered) add(k string, v any) {
	if len(o.b) > 1 {
		o.b = append(o.b, ',')
	}
	key, _ := json.Marshal(k)
	val, _ := json.Marshal(v)
	o.b = append(append(append(o.b, key...), ':'), val...)
}

func (o *ordered) json() json.RawMessage { return append(o.b, '}') }

// codexSub is one row of a script calling several tools (or of a patch's
// files): its id, the script's call it is (which part of the output is
// its), the item kind that stands for it, and what a result needs.
type codexSub struct {
	id      string
	call    int
	tool    string
	key     string
	path    string
	cmd     string
	session string
	file    *PatchFile
	done    bool
}

// codexMulti is a call shown as several rows, waiting for their results.
type codexMulti struct {
	callID string
	calls  int
	subs   []*codexSub
}

// multiCall shows a script calling several tools as a row for each, and
// a patch as a row for each of its files; false for a call shown as one
// row.
func (p *CodexParser) multiCall(callID, name, input string, calls []codexScriptCall, emit func(proto.Event)) bool {
	switch name {
	case "exec":
	case "apply_patch":
		patch := patchText(name, input)
		calls = []codexScriptCall{{name: "apply_patch", str: patch, hasStr: true}}
	default:
		return false
	}
	if len(calls) == 0 {
		return false
	}
	// Every call must be read, or the rows would not say what ran: else
	// the first stands for the script, as one row.
	readable := func(c codexScriptCall) bool {
		switch c.name {
		case "apply_patch":
			return len(ParsePatch(c.str)) > 0
		case "exec_command":
			var a struct {
				Cmd string `json:"cmd"`
			}
			return json.Unmarshal(c.args, &a) == nil && a.Cmd != ""
		}
		return c.args != nil
	}
	if len(calls) > 1 {
		for _, c := range calls {
			if !readable(c) {
				calls = calls[:1]
				break
			}
		}
	}
	if len(calls) == 1 && (calls[0].name != "apply_patch" || !readable(calls[0])) {
		return false
	}
	m := &codexMulti{callID: callID, calls: len(calls)}
	add := func(k int, tool string, in json.RawMessage, sub codexSub) {
		sub.id, sub.call, sub.tool = fmt.Sprintf("%s#%d", callID, len(m.subs)), k, tool
		// A patch called outside a script has items of the call's id,
		// its files' ids these: its rows stand for them.
		p.seen(sub.id)
		m.subs = append(m.subs, &sub)
		emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: sub.id, ToolName: tool, Input: in})
	}
	for k, c := range calls {
		if c.name == "apply_patch" {
			for _, f := range ParsePatch(c.str) {
				tool, in := f.tool()
				add(k, tool, in, codexSub{key: keyFile, path: f.Path, file: &f})
			}
			continue
		}
		mt := p.mapTool(c.name, c.args, c.str, c.hasStr)
		add(k, mt.tool, mt.in, codexSub{key: mt.key, cmd: mt.cmd, session: mt.session})
	}
	p.multis = append(p.multis, m)
	p.exec = &codexExec{callID: callID, multi: m}
	return true
}

func (p *CodexParser) multiFor(callID string) *codexMulti {
	for _, m := range p.multis {
		if m.callID == callID {
			return m
		}
	}
	return nil
}

func (p *CodexParser) dropMulti(m *codexMulti) {
	for i, x := range p.multis {
		if x == m {
			p.multis = append(p.multis[:i], p.multis[i+1:]...)
			return
		}
	}
}

// samePath tells a file's path in a patch (perhaps relative) and in its
// item (absolute) apart from another's.
func samePath(patch, item string) bool {
	return patch == item || strings.HasSuffix(item, "/"+strings.TrimPrefix(patch, "./"))
}

// hideSub hides the row waiting for an item of key (and path) that came:
// the item's own row stands for it.
func (p *CodexParser) hideSub(key, path string, emit func(proto.Event)) bool {
	for _, m := range p.multis {
		for _, s := range m.subs {
			if s.done || s.key != key || path != "" && !samePath(s.path, path) {
				continue
			}
			s.done = true
			emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: s.id, Input: rawJSON(map[string]int{"codexItems": 1})})
			return true
		}
	}
	return false
}

// pending is the rows still waiting for their results.
func (m *codexMulti) pending() []*codexSub {
	var out []*codexSub
	for _, s := range m.subs {
		if !s.done {
			out = append(out, s)
		}
	}
	return out
}

// yieldTaker is the row a script left running shows the yield on: the
// first waiting that is no poll of a session (a poll's row says what its
// session printed, and starts no task), else the first waiting.
func (m *codexMulti) yieldTaker() *codexSub {
	pending := m.pending()
	for _, s := range pending {
		if s.tool != "BashOutput" && s.tool != "BashInput" {
			return s
		}
	}
	if len(pending) > 0 {
		return pending[0]
	}
	return nil
}

// finish gives the rows waiting their results from the script's output:
// a part each when it printed one per call (text(r) after each, or
// Promise.allSettled's results), else all of it to the first; a patch's
// files all its output.
func (p *CodexParser) finish(m *codexMulti, o codexOut, emit func(proto.Event)) {
	pending := m.pending()
	for i, s := range pending {
		s.done = true
		var r codexOut
		switch {
		case m.calls == 1:
			r = o // a patch's files: the output is each one's
		case len(o.parts) == m.calls:
			r = readPiece(o.parts[s.call], o.failed)
		case i == 0:
			r = o
		}
		ev := proto.Event{Kind: proto.KindToolResult, ToolUseID: s.id, Text: r.text, IsError: r.isErr}
		var after []proto.Event
		if r.run != nil {
			after = p.applyRun(&ev, s.id, s.cmd, s.session, r.run)
		}
		emit(ev)
		for _, a := range after {
			emit(a)
		}
		if s.file != nil && !r.isErr && p.historyMode != "paginated" {
			p.countLines([]PatchFile{*s.file})
		}
	}
	p.dropMulti(m)
}

// codexRun is what a unified exec call (exec_command, write_stdin) told
// of its process: its output, its session while it runs, its exit code
// once it ended.
type codexRun struct {
	Output  string
	Session string
	Exit    *int
}

// Unified exec's output as text (outside code mode, before 0.172).
var (
	codexRunSession = regexp.MustCompile(`(?m)^Process running with session ID (\d+)`)
	codexRunExit    = regexp.MustCompile(`(?m)^Process exited with code (-?\d+)`)
)

// parseRun reads a unified exec result: the JSON code mode gets
// ({"output", "session_id"|"exit_code", "wall_time_seconds"}, perhaps in
// Promise.allSettled's {"status", "value"}), or the text before it.
func parseRun(text string) (codexRun, bool, bool) {
	t := strings.TrimSpace(text)
	if strings.HasPrefix(t, "{") {
		var r struct {
			Output  *string         `json:"output"`
			Session json.RawMessage `json:"session_id"`
			Exit    *int            `json:"exit_code"`
			Wall    *float64        `json:"wall_time_seconds"`
			Status  string          `json:"status"`
			Value   json.RawMessage `json:"value"`
			Reason  json.RawMessage `json:"reason"`
		}
		if json.Unmarshal([]byte(t), &r) != nil {
			return codexRun{}, false, false
		}
		switch {
		case r.Status == "fulfilled" && len(r.Value) > 0:
			return parseRun(string(r.Value))
		case r.Status == "rejected":
			return codexRun{Output: errorMessage(r.Reason)}, true, true
		case r.Output != nil && (len(r.Session) > 0 || r.Exit != nil || r.Wall != nil):
			run := codexRun{Output: *r.Output, Exit: r.Exit}
			if s := strings.Trim(string(r.Session), `" `); s != "" && s != "null" {
				run.Session = s
			}
			return run, false, true
		}
		return codexRun{}, false, false
	}
	m, e := codexRunSession.FindStringSubmatch(t), codexRunExit.FindStringSubmatch(t)
	if m == nil && e == nil {
		return codexRun{}, false, false
	}
	_, out, _ := strings.Cut(text, "\nOutput:\n")
	run := codexRun{Output: out}
	if m != nil {
		run.Session = m[1]
	}
	if e != nil {
		n, _ := strconv.Atoi(e[1])
		run.Exit = &n
	}
	return run, false, true
}

// codexOut is a tool's output as sailboat reads it: what it shows, whether it
// failed, a script's printed parts after its status line, and the one
// unified exec result it holds.
type codexOut struct {
	text  string
	isErr bool
	parts []string
	run   *codexRun
	// failed: the script itself failed (its status line), whatever its
	// parts say.
	failed bool
}

// readPiece reads one part of an output.
func readPiece(s string, isErr bool) codexOut {
	if run, failed, ok := parseRun(s); ok {
		return codexOut{text: run.Output, isErr: isErr || failed || run.Exit != nil && *run.Exit != 0, run: &run}
	}
	var r struct {
		Output   string `json:"output"`
		Metadata struct {
			ExitCode *int `json:"exit_code"`
		} `json:"metadata"`
	}
	if json.Unmarshal([]byte(s), &r) == nil && r.Metadata.ExitCode != nil {
		return codexOut{text: r.Output, isErr: isErr || *r.Metadata.ExitCode != 0}
	}
	return codexOut{text: s, isErr: isErr}
}

// readCodexOutput reads a tool's output: a string, or parts of text. A
// script's starts with its status ("Script completed\nWall time …\n
// Output:\n", "Script failed", "Script running with cell ID 3"), which is
// left out but for a script left running (its cell is read off it).
func readCodexOutput(raw json.RawMessage) codexOut {
	var texts []string
	var s string
	if json.Unmarshal(raw, &s) == nil {
		texts = []string{s}
	} else {
		var parts []codexContent
		if json.Unmarshal(raw, &parts) != nil {
			return codexOut{text: string(raw)}
		}
		for _, c := range parts {
			if c.Text != "" {
				texts = append(texts, c.Text)
			}
		}
	}
	if len(texts) == 0 {
		return codexOut{}
	}
	if status, ok := strings.CutPrefix(texts[0], "Script "); ok {
		line, _, _ := strings.Cut(status, "\n")
		var pieces []string
		if first := cellOutput(texts[0]); first != "" {
			pieces = append(pieces, first)
		}
		pieces = append(pieces, texts[1:]...)
		if strings.HasPrefix(line, "running with cell ID") {
			return codexOut{text: strings.Join(texts, "\n"), parts: pieces}
		}
		o := codexOut{isErr: line != "completed", parts: pieces, failed: line != "completed"}
		if len(pieces) == 1 {
			r := readPiece(pieces[0], o.isErr)
			r.parts, r.failed = pieces, o.failed
			return r
		}
		var outs []string
		allRuns := len(pieces) > 0
		for _, piece := range pieces {
			r := readPiece(piece, false)
			if r.run == nil {
				allRuns = false
			}
			if r.isErr {
				o.isErr = true
			}
			if r.text != "" {
				outs = append(outs, strings.TrimRight(r.text, "\n"))
			}
		}
		if allRuns {
			o.text = strings.Join(outs, "\n")
		} else {
			o.text = strings.Join(pieces, "\n")
		}
		return o
	}
	if len(texts) > 1 {
		// The last part may be the command's JSON.
		if r := readPiece(texts[len(texts)-1], false); r.run != nil {
			return r
		}
		return codexOut{text: strings.Join(texts, "\n")}
	}
	return readPiece(texts[0], false)
}

// codexSession is a command still running in a unified exec session: the
// call that started it and what it runs.
type codexSession struct {
	useID   string
	command string
}

// runningNote ends the output of a call whose command runs on.
func runningNote(session string) string {
	return "(백그라운드에서 계속 실행 중 · 세션 " + session + ")"
}

// withNote adds a note on a line of its own.
func withNote(text, note string) string {
	if text == "" {
		return note
	}
	return strings.TrimRight(text, "\n") + "\n" + note
}

// applyRun reads what a unified exec result says of its session into its
// result: a command left running starts one (a background task, like
// Claude Code's), write_stdin's tells of the one it reached, which ends
// with an exit code. It returns the note of a session that ended, to tell
// after the result.
func (p *CodexParser) applyRun(ev *proto.Event, useID, cmd, session string, run *codexRun) []proto.Event {
	in := map[string]any{}
	if len(ev.Input) > 0 {
		_ = json.Unmarshal(ev.Input, &in)
	}
	var after []proto.Event
	switch {
	case session != "" && run.Exit != nil:
		if p.sessions[session] == nil {
			return nil // ended before (its item), or never seen run
		}
		in["codexSession"] = session
		if n, ok := p.endSession(session, run.Exit, ""); ok {
			after = append(after, n)
		}
	case session != "":
		if p.ended[session] {
			return nil
		}
		if p.sessions[session] == nil {
			// Started before what was read: it runs from this poll.
			p.sessions[session] = &codexSession{useID: useID, command: p.sessionCmd[session]}
		}
		in["codexSession"] = session
		ev.Text = withNote(ev.Text, runningNote(session))
	case run.Session != "" && run.Exit == nil && !p.ended[run.Session]:
		if cmd != "" {
			p.sessions[run.Session] = &codexSession{useID: useID, command: cmd}
			p.sessionCmd[run.Session] = cmd
		}
		in["codexSession"] = run.Session
		ev.Text = withNote(ev.Text, runningNote(run.Session))
	default:
		return nil
	}
	ev.Input = rawJSON(in)
	return after
}

// endSession ends a session: the note telling it, ok false when it was
// not running (told already, or never seen start).
func (p *CodexParser) endSession(id string, exit *int, output string) (proto.Event, bool) {
	s := p.sessions[id]
	delete(p.sessions, id)
	p.ended[id] = true
	if s == nil {
		return proto.Event{}, false
	}
	failed := exit != nil && *exit != 0
	status, text := "completed", "백그라운드 명령이 끝났습니다: "+s.command
	if failed {
		status, text = "failed", fmt.Sprintf("백그라운드 명령이 실패했습니다 (exit %d): %s", *exit, s.command)
	}
	return proto.Event{Kind: proto.KindTask, Text: text, ToolUseID: s.useID, IsError: failed,
		Input: rawJSON(proto.TaskNote{TaskID: "session " + id, Status: status, Output: tail(output, 16<<10)})}, true
}
