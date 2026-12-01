package agents

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// Codex 0.172 writes what a turn did as items too (event_msg
// item_completed, codex-rs/protocol/src/items.rs): a command with its
// output, a patch's files, an MCP call, a web search. In code mode one
// exec script can run several of them, written after the script's call
// and before its output; rcld shows each as a tool of its own, and the
// exec's row only when it says more than its items do.

// codexExec is the tool call waiting for its output: the command its row
// shows ("" for none), the items written for it, and whether its own
// command came back as an item (its row stands for that one).
type codexExec struct {
	callID  string
	shown   string
	items   int
	matched bool
}

// codexCellRec is a script Codex left running in the background (an exec
// cell): the call that started it, the command it shows and its output
// so far.
type codexCellRec struct {
	callID  string
	command string
	output  string
}

// codexItem is an item_completed's item: the fields of all the kinds
// rcld reads (each kind sets its own).
type codexItem struct {
	Type string `json:"type"`
	ID   string `json:"id"`
	Kind string `json:"kind"` // an Extension's

	// CommandExecution
	Command          []string `json:"command"`
	Source           string   `json:"source"`
	Status           string   `json:"status"`
	AggregatedOutput *string  `json:"aggregated_output"`
	ExitCode         *int     `json:"exit_code"`

	// FileChange
	Changes map[string]codexFileChange `json:"changes"`
	Stdout  string                     `json:"stdout"`
	Stderr  string                     `json:"stderr"`

	// McpToolCall (camelCase) and DynamicToolCall
	Server       string          `json:"server"`
	Tool         string          `json:"tool"`
	Namespace    string          `json:"namespace"`
	Arguments    json.RawMessage `json:"arguments"`
	Result       json.RawMessage `json:"result"`
	Error        json.RawMessage `json:"error"`
	ContentItems []codexContent  `json:"content_items"`
	Success      *bool           `json:"success"`

	// WebSearch and Extension web.search
	Query   string            `json:"query"`
	Action  codexSearchAction `json:"action"`
	Results []codexSearchHit  `json:"results"`

	// ImageView, ImageGeneration
	Path          string `json:"path"`
	RevisedPrompt string `json:"revised_prompt"`
	SavedPath     string `json:"saved_path"`

	// EnteredReviewMode, ExitedReviewMode
	Hint   string             `json:"user_facing_hint"`
	Review *codexReviewOutput `json:"review_output"`
}

type codexFileChange struct {
	Type        string  `json:"type"` // add, delete, update
	Content     string  `json:"content"`
	UnifiedDiff string  `json:"unified_diff"`
	MovePath    *string `json:"move_path"`
}

type codexSearchAction struct {
	Type    string   `json:"type"`
	Query   *string  `json:"query"`
	Queries []string `json:"queries"`
	URL     string   `json:"url"`
}

// query is what was searched for: the queries, or the one query, or the
// page opened.
func (a codexSearchAction) query(fallback string) string {
	if len(a.Queries) > 0 {
		return strings.Join(a.Queries, "; ")
	}
	if a.Query != nil && *a.Query != "" {
		return *a.Query
	}
	if fallback != "" {
		return fallback
	}
	return a.URL
}

type codexSearchHit struct {
	Title string `json:"title"`
	URL   string `json:"url"`
}

type codexReviewOutput struct {
	Findings []struct {
		Title    string `json:"title"`
		Body     string `json:"body"`
		Priority int    `json:"priority"`
		Location struct {
			Path  string `json:"absolute_file_path"`
			Range struct {
				Start int `json:"start"`
				End   int `json:"end"`
			} `json:"line_range"`
		} `json:"code_location"`
	} `json:"findings"`
	Correctness string `json:"overall_correctness"`
	Explanation string `json:"overall_explanation"`
}

func rawJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}

// itemCommand is the command an item ran: the script of ["zsh", "-lc",
// script], else its words.
func itemCommand(parts []string) string {
	if len(parts) == 3 && (parts[1] == "-lc" || parts[1] == "-c") {
		return parts[2]
	}
	return strings.Join(parts, " ")
}

// parseItem reads an item_completed's item into events.
func (p *CodexParser) parseItem(raw []byte, at time.Time, out *[]proto.Event) {
	var l struct {
		Payload struct {
			Item codexItem `json:"item"`
		} `json:"payload"`
	}
	if json.Unmarshal(raw, &l) != nil {
		return
	}
	it := l.Payload.Item
	emit := func(ev proto.Event) { p.e.emit(out, ev, "", at) }
	// pair tells a tool and its result, counted for the call it ran in.
	pair := func(id, name string, in json.RawMessage, text string, isErr bool) {
		if p.seen(id) {
			// A call of its own (an MCP or dynamic tool, view_image, a
			// hosted search outside code mode) has the item's id: its
			// row, from the call and its output, stands for it.
			return
		}
		emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: id, ToolName: name, Input: in})
		emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: id, Text: text, IsError: isErr})
		if p.exec != nil {
			p.exec.items++
		}
	}
	switch it.Type {
	case "CommandExecution":
		p.commandItem(it, emit, pair)
	case "FileChange":
		paths := make([]string, 0, len(it.Changes))
		for path := range it.Changes {
			paths = append(paths, path)
		}
		sort.Strings(paths)
		ok := it.Status == "" || it.Status == "completed"
		text := ""
		if !ok {
			text = it.Stderr
			if it.Status == "declined" && text == "" {
				text = "거부됨"
			}
		}
		var files []PatchFile
		for _, path := range paths {
			c := it.Changes[path]
			f := PatchFile{Path: path, Kind: c.Type, Content: c.Content, Diff: c.UnifiedDiff}
			if c.MovePath != nil {
				f.MovePath = *c.MovePath
			}
			files = append(files, f)
		}
		for i, f := range files {
			name, in := f.tool()
			pair(fmt.Sprintf("%s#%d", it.ID, i), name, in, text, !ok)
		}
		if ok {
			p.countLines(files)
		}
	case "McpToolCall":
		text, isErr := mcpResult(it.Result), false
		if e := errorMessage(it.Error); e != "" {
			text, isErr = e, true
		}
		if it.Status == "failed" {
			isErr = true
		}
		pair(it.ID, "mcp__"+it.Server+"__"+it.Tool, argsOrEmpty(it.Arguments), text, isErr)
	case "DynamicToolCall":
		name := it.Tool
		if it.Namespace != "" {
			name = it.Namespace + "__" + it.Tool
		}
		text := joinText(it.ContentItems)
		if e := errorMessage(it.Error); e != "" && text == "" {
			text = e
		}
		pair(it.ID, name, argsOrEmpty(it.Arguments), text, it.Success != nil && !*it.Success)
	case "Extension", "WebSearch":
		if it.Type == "Extension" && it.Kind != "web.search" {
			return
		}
		q := it.Action.query(it.Query)
		if q == "" && len(it.Results) > 0 {
			q = it.Results[0].URL // an "other" action: what it looked at
		}
		pair(it.ID, "WebSearch", rawJSON(map[string]string{"query": q}), searchHits(it.Results), false)
	case "ImageView":
		pair(it.ID, "Read", rawJSON(map[string]string{"file_path": filePath(it.Path)}), "", false)
	case "ImageGeneration":
		pair(it.ID, "ImageGeneration", rawJSON(map[string]string{"prompt": it.RevisedPrompt, "path": it.SavedPath}), "", it.Status == "failed")
	case "EnteredReviewMode":
		emit(proto.Event{Kind: proto.KindTask, Text: "리뷰 시작: " + it.Hint})
	case "ExitedReviewMode":
		if r := it.Review; r != nil {
			emit(proto.Event{Kind: proto.KindAssistantText, Text: r.markdown(), MsgID: it.ID})
			p.reviewed = true
		}
	case "ContextCompaction":
		if p.compacted {
			// The summary written just before stands for it.
			p.compacted = false
			return
		}
		emit(proto.Event{Kind: proto.KindCompact})
	}
	// AgentMessage, UserMessage, Reasoning (the response_items say them),
	// Plan (the reply holds it), HookPrompt, CollabAgentToolCall,
	// FunctionCallOutput: nothing.
}

// commandItem reads a CommandExecution.
func (p *CodexParser) commandItem(it codexItem, emit func(proto.Event), pair func(string, string, json.RawMessage, string, bool)) {
	cmd := itemCommand(it.Command)
	output := ""
	if it.AggregatedOutput != nil {
		output = *it.AggregatedOutput
	}
	failed := it.Status != "completed" || it.ExitCode != nil && *it.ExitCode != 0
	if it.Source == "user_shell" {
		// The user's "!" command.
		emit(proto.Event{Kind: proto.KindShell, Text: cmd})
		text := output
		if it.ExitCode != nil && *it.ExitCode != 0 {
			text += fmt.Sprintf("\n(exit %d)", *it.ExitCode)
		}
		emit(proto.Event{Kind: proto.KindShellOutput, Text: text, IsError: failed})
		return
	}
	for id, c := range p.cells {
		if c.command == "" || c.command != cmd {
			continue
		}
		// The background script's command ended.
		if output == "" {
			output = c.output
		}
		status, text := "completed", "백그라운드 작업이 끝났습니다: "+cmd
		if failed {
			status, text = "failed", "백그라운드 작업이 실패했습니다: "+cmd
		}
		emit(proto.Event{Kind: proto.KindTask, Text: text, ToolUseID: c.callID, IsError: failed,
			Input: rawJSON(proto.TaskNote{TaskID: "cell " + id, Status: status, Output: tail(output, 16<<10)})})
		delete(p.cells, id)
		return
	}
	if p.callIDs[it.ID] {
		return // the call's own row (a function call's item has its id)
	}
	if e := p.exec; e != nil && e.items == 0 && !e.matched && e.shown != "" && cmd == e.shown {
		e.matched = true // the exec's row stands for it
		return
	}
	text := output
	if it.Status == "declined" && text == "" {
		text = "거부됨"
	}
	pair(it.ID, "Bash", rawJSON(map[string]string{"command": cmd}), text, failed)
}

// tail is the last n bytes of s, from a line's start when it cuts.
func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	s = s[len(s)-n:]
	if i := strings.IndexByte(s, '\n'); i >= 0 && i < len(s)-1 {
		s = s[i+1:]
	}
	return strings.ToValidUTF8(s, "")
}

// filePath is the path of a file:// URI (Codex's PathUri), or p itself.
func filePath(p string) string {
	rest, ok := strings.CutPrefix(p, "file://")
	if !ok {
		return p
	}
	if u, err := url.PathUnescape(rest); err == nil {
		return u
	}
	return rest
}

func argsOrEmpty(raw json.RawMessage) json.RawMessage {
	if len(raw) == 0 || string(raw) == "null" {
		return json.RawMessage("{}")
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil {
		return rawJSON(map[string]json.RawMessage{"arguments": raw})
	}
	return raw
}

// errorMessage reads an error: a string, or {"message"}.
func errorMessage(raw json.RawMessage) string {
	if len(raw) == 0 || string(raw) == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	var e struct {
		Message string `json:"message"`
	}
	if json.Unmarshal(raw, &e) == nil && e.Message != "" {
		return e.Message
	}
	return string(raw)
}

// mcpResult is an MCP call's text, else its structured content.
func mcpResult(raw json.RawMessage) string {
	var r struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		Structured json.RawMessage `json:"structuredContent"`
	}
	if len(raw) == 0 || json.Unmarshal(raw, &r) != nil {
		return ""
	}
	var b []string
	for _, c := range r.Content {
		if c.Type == "text" && c.Text != "" {
			b = append(b, c.Text)
		}
	}
	if len(b) > 0 {
		return strings.Join(b, "\n")
	}
	if len(r.Structured) > 0 && string(r.Structured) != "null" {
		return string(r.Structured)
	}
	return ""
}

func searchHits(hits []codexSearchHit) string {
	var b []string
	for _, h := range hits {
		if len(b) == 10 {
			break
		}
		if h.Title == "" && h.URL == "" {
			continue
		}
		b = append(b, h.Title+" — "+h.URL)
	}
	return strings.Join(b, "\n")
}

func (r *codexReviewOutput) markdown() string {
	var b strings.Builder
	b.WriteString("**리뷰 결과**")
	if r.Explanation != "" {
		b.WriteString(" — " + r.Explanation)
	}
	for _, f := range r.Findings {
		fmt.Fprintf(&b, "\n- [P%d] **%s** `%s:%d`", f.Priority, f.Title, f.Location.Path, f.Location.Range.Start)
		if f.Body != "" {
			b.WriteString("\n  " + strings.ReplaceAll(f.Body, "\n", "\n  "))
		}
	}
	return b.String()
}

// PatchFile is one file a patch changes: added with Content, deleted
// (Content what it held, when known), or updated with Diff's hunks and
// perhaps moved to MovePath.
type PatchFile struct {
	Path     string
	Kind     string // add, update, delete
	MovePath string
	Diff     string
	Content  string
}

// tool is the app's tool for the change: Write for a new file, ApplyPatch
// for the others.
func (f PatchFile) tool() (string, json.RawMessage) {
	switch f.Kind {
	case "add":
		return "Write", rawJSON(map[string]string{"file_path": f.Path, "content": f.Content})
	case "delete":
		return "ApplyPatch", rawJSON(map[string]any{"file_path": f.Path, "delete": true, "content": f.Content})
	}
	in := map[string]string{"file_path": f.Path, "diff": f.Diff}
	if f.MovePath != "" {
		in["move_path"] = f.MovePath
	}
	return "ApplyPatch", rawJSON(in)
}

// lines counts what the change adds and removes.
func (f PatchFile) lines() (added, removed int) {
	switch f.Kind {
	case "add":
		return countLines(f.Content), 0
	case "delete":
		return 0, countLines(f.Content)
	}
	for _, l := range strings.Split(f.Diff, "\n") {
		switch {
		case strings.HasPrefix(l, "+++"), strings.HasPrefix(l, "---"):
		case strings.HasPrefix(l, "+"):
			added++
		case strings.HasPrefix(l, "-"):
			removed++
		}
	}
	return added, removed
}

func countLines(s string) int {
	if s == "" {
		return 0
	}
	return strings.Count(strings.TrimSuffix(s, "\n"), "\n") + 1
}

// countLines adds files' lines to the thread's state.
func (p *CodexParser) countLines(files []PatchFile) {
	add, del := 0, 0
	for _, f := range files {
		a, d := f.lines()
		add += a
		del += d
	}
	if add == 0 && del == 0 {
		return
	}
	p.update(func(s *CodexState) {
		s.LinesAdded += add
		s.LinesRemoved += del
	})
}

// ParsePatch reads Codex's patch format:
//
//	*** Begin Patch
//	*** Add File: p        then its lines, each after "+"
//	*** Delete File: p
//	*** Update File: p     then perhaps "*** Move to: q", then hunks:
//	@@ …                   and lines after " ", "+" or "-"
//	*** End Patch
func ParsePatch(text string) []PatchFile {
	var files []PatchFile
	var cur *PatchFile
	var body []string
	flush := func() {
		if cur == nil {
			return
		}
		switch cur.Kind {
		case "add":
			if len(body) > 0 {
				cur.Content = strings.Join(body, "\n") + "\n"
			}
		case "update":
			if len(body) > 0 {
				cur.Diff = strings.Join(body, "\n") + "\n"
			}
		}
		files = append(files, *cur)
		cur, body = nil, nil
	}
	for _, l := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		switch {
		case strings.HasPrefix(l, "*** Begin Patch"):
		case strings.HasPrefix(l, "*** End Patch"), strings.HasPrefix(l, "*** End of File"):
			if strings.HasPrefix(l, "*** End Patch") {
				flush()
			}
		case strings.HasPrefix(l, "*** Add File: "):
			flush()
			cur = &PatchFile{Path: strings.TrimSpace(strings.TrimPrefix(l, "*** Add File: ")), Kind: "add"}
		case strings.HasPrefix(l, "*** Delete File: "):
			flush()
			cur = &PatchFile{Path: strings.TrimSpace(strings.TrimPrefix(l, "*** Delete File: ")), Kind: "delete"}
		case strings.HasPrefix(l, "*** Update File: "):
			flush()
			cur = &PatchFile{Path: strings.TrimSpace(strings.TrimPrefix(l, "*** Update File: ")), Kind: "update"}
		case cur == nil:
		case cur.Kind == "update" && strings.HasPrefix(l, "*** Move to: "):
			cur.MovePath = strings.TrimSpace(strings.TrimPrefix(l, "*** Move to: "))
		case cur.Kind == "add":
			if s, ok := strings.CutPrefix(l, "+"); ok {
				body = append(body, s)
			}
		case cur.Kind == "update":
			if strings.HasPrefix(l, "@@") || strings.HasPrefix(l, " ") || strings.HasPrefix(l, "+") || strings.HasPrefix(l, "-") {
				body = append(body, l)
			} else if l == "" {
				body = append(body, " ") // a blank context line
			}
		}
	}
	flush()
	// A trailing blank line of the text is no context.
	for i := range files {
		files[i].Diff = strings.TrimSuffix(files[i].Diff, " \n")
	}
	return files
}

// Exec scripts call tools.apply_patch("…") and tools.update_plan({…}).
var (
	jsApplyPatch = regexp.MustCompile("tools\\.apply_patch\\(\\s*(\"(?:[^\"\\\\]|\\\\.)*\"|`(?:[^`\\\\]|\\\\.)*`|'(?:[^'\\\\]|\\\\.)*')")
	jsUpdatePlan = regexp.MustCompile(`tools\.update_plan\(`)
)

// patchText is the patch a call applies: apply_patch's input, or what an
// exec script hands tools.apply_patch; "" for none.
func patchText(name, input string) string {
	switch name {
	case "apply_patch":
		var args map[string]any
		if json.Unmarshal([]byte(input), &args) == nil {
			for _, k := range []string{"input", "patch"} {
				if s, ok := args[k].(string); ok {
					return s
				}
			}
			return ""
		}
		return input
	case "exec":
		if execCmd.MatchString(input) {
			return ""
		}
		if m := jsApplyPatch.FindStringSubmatch(input); m != nil {
			if s, ok := jsString(m[1]); ok {
				return s
			}
		}
	}
	return ""
}

// codexPlan maps update_plan's arguments onto TodoWrite's input.
func codexPlan(args string) (json.RawMessage, bool) {
	var in struct {
		Explanation string `json:"explanation"`
		Plan        []struct {
			Step   string `json:"step"`
			Status string `json:"status"`
		} `json:"plan"`
	}
	if json.Unmarshal([]byte(args), &in) != nil || in.Plan == nil {
		return nil, false
	}
	todos := make([]map[string]string, 0, len(in.Plan))
	for _, s := range in.Plan {
		todos = append(todos, map[string]string{"content": s.Step, "activeForm": s.Step, "status": s.Status})
	}
	out := map[string]any{"todos": todos}
	if in.Explanation != "" {
		out["explanation"] = in.Explanation
	}
	return rawJSON(out), true
}

// cellOutput is what a script printed: the text after its header
// ("Script completed\nWall time …\nOutput:\n").
func cellOutput(s string) string {
	if !strings.HasPrefix(s, "Script ") {
		return s
	}
	if _, after, ok := strings.Cut(s, "Output:\n"); ok {
		return strings.TrimPrefix(after, "\n")
	}
	return ""
}

// codexProposedPlan is Plan mode's plan, which Codex wraps in tags.
var codexProposedPlan = regexp.MustCompile(`(?s)<proposed_plan>\s*(.*?)\s*</proposed_plan>`)

// seen marks a call's (or an item's) id as told, and tells whether it
// was already.
func (p *CodexParser) seen(id string) bool {
	if p.callIDs == nil {
		p.callIDs, p.cmds = map[string]bool{}, map[string]string{}
		p.cells, p.waits, p.patches = map[string]*codexCellRec{}, map[string]string{}, map[string][]PatchFile{}
	}
	if id == "" {
		return false
	}
	was := p.callIDs[id]
	p.callIDs[id] = true
	return was
}

// call tells a tool call (not a subagent's): a plan as TodoWrite, a
// patch outside the items as its files, anything else as codexTool maps
// it. It is the call waiting for its output from then on.
func (p *CodexParser) call(callID, name, input string, emit func(proto.Event)) {
	p.seen(callID)
	if name == "update_plan" {
		if in, ok := codexPlan(input); ok {
			emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: callID, ToolName: "TodoWrite", Input: in})
			return
		}
	}
	if p.historyMode != "paginated" {
		// No FileChange items: the patch's files from its text.
		if files := ParsePatch(patchText(name, input)); len(files) > 0 {
			p.patches[callID] = files
			for i, f := range files {
				tool, in := f.tool()
				emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: fmt.Sprintf("%s#%d", callID, i), ToolName: tool, Input: in})
			}
			return
		}
	}
	tool, in := codexTool(name, input)
	if name == "exec" && tool == "exec" {
		// Its argument, a JavaScript object (keys bare as often as not).
		if loc := jsUpdatePlan.FindStringIndex(input); loc != nil {
			if args, _, ok := jsLiteral(input[loc[1]:]); ok {
				if plan, ok := codexPlan(string(args)); ok {
					tool, in = "TodoWrite", plan
				}
			}
		}
	}
	emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: callID, ToolName: tool, Input: in})
	if name == "wait" {
		// A wait's items are its cell's: no row of its own stands for them.
		var w struct {
			Cell any `json:"cell_id"`
		}
		if json.Unmarshal([]byte(input), &w) == nil && w.Cell != nil {
			p.waits[callID] = strings.TrimSpace(fmt.Sprint(w.Cell))
		}
		return
	}
	shown := ""
	if tool == "Bash" {
		var c struct {
			Command string `json:"command"`
		}
		_ = json.Unmarshal(in, &c)
		shown = c.Command
		p.cmds[callID] = shown
	}
	p.exec = &codexExec{callID: callID, shown: shown}
}

// output tells a call's output: a patch's on each of its files, a script
// left running a background cell, a wait's more of its cell's output;
// an exec whose items stand for it says how many there are
// ({"codexItems": n}), for the app to show them instead.
func (p *CodexParser) output(callID, text string, isErr bool, out *[]proto.Event, at time.Time) {
	emit := func(ev proto.Event) { p.e.emit(out, ev, "", at) }
	if files, ok := p.patches[callID]; ok {
		delete(p.patches, callID)
		for i := range files {
			emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: fmt.Sprintf("%s#%d", callID, i), Text: text, IsError: isErr})
		}
		if !isErr {
			p.countLines(files)
		}
		if p.exec != nil && p.exec.callID == callID {
			p.exec = nil
		}
		return
	}
	ev := proto.Event{Kind: proto.KindToolResult, ToolUseID: callID, Text: text, IsError: isErr}
	command := p.cmds[callID]
	if e := p.exec; e != nil && e.callID == callID {
		if e.items > 0 && !e.matched {
			ev.Input = rawJSON(map[string]int{"codexItems": e.items})
		}
		if e.matched {
			command = "" // its command ended already: what runs on is another
		}
		p.exec = nil
	}
	if m := codexCell.FindStringSubmatch(text); m != nil {
		if cell, ok := p.waits[callID]; ok {
			if c := p.cells[cell]; c != nil {
				c.output += cellOutput(text)
			}
		} else if p.cells != nil {
			p.cells[m[1]] = &codexCellRec{callID: callID, command: command, output: cellOutput(text)}
		}
	} else if cell, ok := p.waits[callID]; ok {
		// The script ended: its command's item, if it had one, came
		// before. A later run of the same command is a new one.
		delete(p.cells, cell)
	}
	delete(p.waits, callID)
	delete(p.cmds, callID)
	emit(ev)
}

// CodexConfigHas tells whether Codex's config.toml sets key.
func CodexConfigHas(key string) bool {
	b, err := os.ReadFile(filepath.Join(homeDir("CODEX_HOME", ".codex"), "config.toml"))
	return err == nil && strings.Contains(string(b), key)
}
