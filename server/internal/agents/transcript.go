package agents

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// Codex and Antigravity keep their conversations as JSONL files, which
// rcld reads into the same events as Claude Code's transcripts, for the
// app's chat. The formats follow Orca's readers of them.

// HasTranscript tells the agents whose conversations rcld can read.
func HasTranscript(id string) bool { return id == "codex" || id == "antigravity" }

// NewParser returns a reader of agent id's transcript lines, or nil.
func NewParser(id string) interface{ Parse([]byte) []proto.Event } {
	switch id {
	case "codex":
		return &CodexParser{}
	case "antigravity":
		return &AntigravityParser{}
	}
	return nil
}

// TranscriptPath is where agent id keeps conversation session, or "".
func TranscriptPath(id, session string) string {
	if session == "" {
		return ""
	}
	switch id {
	case "codex":
		m, _ := filepath.Glob(filepath.Join(homeDir("CODEX_HOME", ".codex"), "sessions", "*", "*", "*", "rollout-*-"+session+".jsonl"))
		if len(m) > 0 {
			return m[len(m)-1]
		}
	case "antigravity":
		p := filepath.Join(homeDir("GEMINI_HOME", ".gemini"), "antigravity-cli", "brain", session, ".system_generated", "logs", "transcript_full.jsonl")
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	return ""
}

// FindNew looks for the conversation agent id began in cwd since then
// (the session id it gives itself is not known before): its id and
// transcript, or "" while there is none yet.
func FindNew(id, cwd string, since time.Time) (session, path string) {
	switch id {
	case "codex":
		root := filepath.Join(homeDir("CODEX_HOME", ".codex"), "sessions")
		var cands []string
		for _, day := range []time.Time{since, time.Now()} {
			m, _ := filepath.Glob(filepath.Join(root, day.Format("2006"), day.Format("01"), day.Format("02"), "rollout-*.jsonl"))
			cands = append(cands, m...)
		}
		sort.Strings(cands)
		for i := len(cands) - 1; i >= 0; i-- {
			p := cands[i]
			fi, err := os.Stat(p)
			if err != nil || fi.ModTime().Before(since) {
				continue
			}
			if sid, scwd := codexMeta(p); sid != "" && filepath.Clean(scwd) == filepath.Clean(cwd) {
				return sid, p
			}
		}
	case "antigravity":
		dirs, _ := filepath.Glob(filepath.Join(homeDir("GEMINI_HOME", ".gemini"), "antigravity-cli", "brain", "*"))
		best, bestTime := "", time.Time{}
		for _, d := range dirs {
			p := filepath.Join(d, ".system_generated", "logs", "transcript_full.jsonl")
			fi, err := os.Stat(p)
			if err != nil || fi.ModTime().Before(since) {
				continue
			}
			// Only a conversation the user began (not a subagent's).
			if !agyUserStarted(p) {
				continue
			}
			if fi.ModTime().After(bestTime) {
				best, bestTime = d, fi.ModTime()
			}
		}
		if best != "" {
			return filepath.Base(best), filepath.Join(best, ".system_generated", "logs", "transcript_full.jsonl")
		}
	}
	return "", ""
}

func firstLine(path string) []byte {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	r := bufio.NewReaderSize(f, 1<<20)
	ln, _ := r.ReadBytes('\n')
	return ln
}

func codexMeta(path string) (id, cwd string) {
	var l struct {
		Type    string `json:"type"`
		Payload struct {
			ID        string `json:"id"`
			SessionID string `json:"session_id"`
			Cwd       string `json:"cwd"`
		} `json:"payload"`
	}
	if json.Unmarshal(firstLine(path), &l) != nil || l.Type != "session_meta" {
		return "", ""
	}
	id = l.Payload.ID
	if id == "" {
		id = l.Payload.SessionID
	}
	return id, l.Payload.Cwd
}

func agyUserStarted(path string) bool {
	var l struct {
		Source string `json:"source"`
		Type   string `json:"type"`
	}
	return json.Unmarshal(firstLine(path), &l) == nil && strings.HasPrefix(l.Source, "USER") && (l.Type == "USER_INPUT" || l.Type == "REQUEST")
}

// emitter numbers events and chains them, as claude.Parser does.
type emitter struct {
	seq  int64
	last string
}

func (e *emitter) emit(out *[]proto.Event, ev proto.Event, uuid string, t time.Time) {
	e.seq++
	ev.Seq = e.seq
	ev.Time = t
	if uuid == "" {
		uuid = "e" + strconv.FormatInt(e.seq, 10)
	}
	ev.UUID, ev.Parent = uuid, e.last
	e.last = uuid
	*out = append(*out, ev)
}

// CodexParser reads Codex's rollout files.
type CodexParser struct {
	e    emitter
	goal codexGoal
}

// codexGoal is the thread's goal as the parser last told it: its
// objective and the GoalStatus it was given.
type codexGoal struct {
	objective string
	status    string
	reason    string
}

type codexContent struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

func joinText(cs []codexContent) string {
	var b []string
	for _, c := range cs {
		if c.Text != "" {
			b = append(b, c.Text)
		}
	}
	return strings.Join(b, "\n")
}

// codexContext tells the context Codex sends as user messages (the
// environment, AGENTS.md) from what the user typed.
func codexContext(text string) bool {
	t := strings.TrimSpace(text)
	for _, p := range []string{"<environment_context>", "<user_instructions>", "<skills_instructions>", "<permissions instructions>", "# AGENTS.md instructions", "<turn_aborted>", "<user_shell_command>",
		// Codex's hidden context: the goal's steering ("goal"), the
		// user's goal changes ("user_goal", read by codexUserGoal), a
		// restart's continuation ("daemon_recovery") and the like.
		"<codex_internal_context", "<goal_context>", "<subagent_notification>", "<realtime_delegation>"} {
		if strings.HasPrefix(t, p) {
			return true
		}
	}
	return false
}

// codexContextAny tells a user message holding any of Codex's context:
// Codex leaves the whole message out of the conversation then
// (is_contextual_user_message_content), whatever else it holds.
func codexContextAny(cs []codexContent) bool {
	for _, c := range cs {
		if c.Text != "" && codexContext(c.Text) {
			return true
		}
	}
	return false
}

// Codex's exec tool runs a script calling exec_command({cmd: …}), the
// command in double quotes, backticks or single quotes.
var execCmd = regexp.MustCompile("exec_command\\(\\{\\s*cmd\\s*:\\s*(\"(?:[^\"\\\\]|\\\\.)*\"|`(?:[^`\\\\]|\\\\.)*`|'(?:[^'\\\\]|\\\\.)*')")

// codexTool maps a Codex tool call to the app's tool names: a shell
// command shows as Bash does.
func codexTool(name string, input string) (string, json.RawMessage) {
	command := func(c string) (string, json.RawMessage) {
		b, _ := json.Marshal(map[string]string{"command": c})
		return "Bash", b
	}
	if m := execCmd.FindStringSubmatch(input); m != nil {
		if c, ok := jsString(m[1]); ok {
			return command(c)
		}
	}
	var args map[string]any
	if json.Unmarshal([]byte(input), &args) == nil {
		switch name {
		case "shell", "exec_command", "shell_command", "local_shell":
			switch c := args["command"].(type) {
			case string:
				return command(c)
			case []any:
				parts := make([]string, 0, len(c))
				for _, x := range c {
					parts = append(parts, toString(x))
				}
				// ["bash", "-lc", "ls"]: the script is what was run.
				if len(parts) == 3 && (parts[1] == "-lc" || parts[1] == "-c") {
					return command(parts[2])
				}
				return command(strings.Join(parts, " "))
			}
			if c, ok := args["cmd"].(string); ok {
				return command(c)
			}
		}
		return name, json.RawMessage(input)
	}
	if name == "apply_patch" {
		b, _ := json.Marshal(map[string]string{"patch": input})
		return "apply_patch", b
	}
	b, _ := json.Marshal(map[string]string{"input": input})
	return name, b
}

func toString(v any) string {
	if s, ok := v.(string); ok {
		return s
	}
	b, _ := json.Marshal(v)
	return string(b)
}

// codexOutput reads a tool's output: a string, or parts of text, the
// last of which may be exec's JSON ({"exit_code", "output"}).
func codexOutput(raw json.RawMessage) (string, bool) {
	var s string
	if json.Unmarshal(raw, &s) != nil {
		var parts []codexContent
		if json.Unmarshal(raw, &parts) != nil {
			return string(raw), false
		}
		s = joinText(parts)
		for i := len(parts) - 1; i >= 0; i-- {
			var r struct {
				ExitCode *int   `json:"exit_code"`
				Output   string `json:"output"`
			}
			if json.Unmarshal([]byte(parts[i].Text), &r) == nil && r.ExitCode != nil {
				return r.Output, *r.ExitCode != 0
			}
		}
	}
	var r struct {
		Output   string `json:"output"`
		Metadata struct {
			ExitCode *int `json:"exit_code"`
		} `json:"metadata"`
	}
	if json.Unmarshal([]byte(s), &r) == nil && r.Metadata.ExitCode != nil {
		return r.Output, *r.Metadata.ExitCode != 0
	}
	return s, false
}

func (p *CodexParser) Parse(raw []byte) []proto.Event {
	var l struct {
		Type      string    `json:"type"`
		Timestamp time.Time `json:"timestamp"`
		Payload   struct {
			Type      string          `json:"type"`
			ID        string          `json:"id"`
			Role      string          `json:"role"`
			Content   []codexContent  `json:"content"`
			Summary   []codexContent  `json:"summary"`
			Name      string          `json:"name"`
			Arguments string          `json:"arguments"`
			Input     string          `json:"input"`
			CallID    string          `json:"call_id"`
			Output    json.RawMessage `json:"output"`
			Action    struct {
				Command []string `json:"command"`
			} `json:"action"`
			Reason string      `json:"reason"`
			Goal   *codexTGoal `json:"goal"`
			// What Codex's harness says each content entry is ("user.text",
			// "user.goal", "environments.environment_context", …).
			Meta struct {
				Kinds []string `json:"content_item_kinds"`
			} `json:"internal_chat_message_metadata_passthrough"`
		} `json:"payload"`
	}
	if json.Unmarshal(raw, &l) != nil {
		return nil
	}
	var out []proto.Event
	pl := l.Payload
	emit := func(ev proto.Event) { p.e.emit(&out, ev, pl.ID, l.Timestamp) }
	switch l.Type {
	case "response_item":
		switch pl.Type {
		case "message":
			text := joinText(pl.Content)
			switch {
			case text == "":
			case pl.Role == "user" && codexContextAny(pl.Content):
				if g, ok := p.codexUserGoal(pl.Content, pl.Meta.Kinds); ok {
					p.emitGoal(g, emit)
				}
			case pl.Role == "user":
				emit(proto.Event{Kind: proto.KindUser, Text: text})
			case pl.Role == "assistant":
				emit(proto.Event{Kind: proto.KindAssistantText, Text: text, MsgID: pl.ID})
			}
		case "reasoning":
			if t := joinText(pl.Summary); t != "" {
				emit(proto.Event{Kind: proto.KindThinking, Text: t, MsgID: pl.ID})
			}
		case "function_call", "custom_tool_call", "local_shell_call":
			input := pl.Arguments
			if pl.Type == "custom_tool_call" {
				input = pl.Input
			}
			name := pl.Name
			if pl.Type == "local_shell_call" {
				b, _ := json.Marshal(map[string]any{"command": pl.Action.Command})
				name, input = "local_shell", string(b)
			}
			tool, in := codexTool(name, input)
			emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: pl.CallID, ToolName: tool, Input: in})
		case "function_call_output", "custom_tool_call_output":
			text, isErr := codexOutput(pl.Output)
			emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: pl.CallID, Text: text, IsError: isErr})
		}
	case "event_msg":
		switch pl.Type {
		case "turn_aborted":
			emit(proto.Event{Kind: proto.KindInterrupted, Text: "Interrupted"})
		case "thread_goal_updated":
			// The goal as it now is, whoever changed it: the user, the
			// agent (create_goal, update_goal) or Codex (budget, usage).
			// It is written again as its usage is counted.
			if g := pl.Goal; g != nil && g.Objective != "" {
				status, reason := codexGoalStatus(g.Status)
				p.emitGoal(proto.Event{Kind: proto.KindGoal, Text: g.Objective, Input: goalInput(proto.GoalStatus{
					Status: status, Reason: reason, DurationMs: g.TimeUsedSeconds * 1000,
				})}, emit)
			}
		}
	}
	return out
}

// codexTGoal is a thread_goal_updated event's goal (Codex's ThreadGoal).
type codexTGoal struct {
	Objective       string `json:"objective"`
	Status          string `json:"status"`
	TimeUsedSeconds int64  `json:"timeUsedSeconds"`
}

func goalInput(g proto.GoalStatus) json.RawMessage {
	b, _ := json.Marshal(g)
	return b
}

// codexGoalStatus maps a Codex goal status (active, paused, blocked,
// usageLimited, budgetLimited, complete) onto a GoalStatus, with why.
func codexGoalStatus(s string) (status, reason string) {
	switch strings.ToLower(strings.ReplaceAll(s, "_", "")) {
	case "active", "":
		return proto.GoalSet, ""
	case "complete", "completed", "achieved":
		return proto.GoalMet, ""
	case "blocked":
		return proto.GoalFailed, "막혀서 더 나아갈 수 없습니다"
	case "paused":
		return proto.GoalPaused, ""
	case "budgetlimited":
		return proto.GoalPaused, "토큰 예산을 다 썼습니다"
	case "usagelimited":
		return proto.GoalPaused, "사용 한도에 다다랐습니다"
	}
	return proto.GoalPaused, s
}

// emitGoal tells a goal event unless it says what the last one did: the
// same goal comes both from the user's message and from Codex's event,
// and again each time its usage is counted.
func (p *CodexParser) emitGoal(ev proto.Event, emit func(proto.Event)) {
	var in proto.GoalStatus
	_ = json.Unmarshal(ev.Input, &in)
	g := codexGoal{objective: ev.Text, status: in.Status, reason: in.Reason}
	if in.Status == proto.GoalCleared {
		if p.goal.objective == "" || p.goal.status == proto.GoalCleared {
			return
		}
		ev.Text, g.objective = p.goal.objective, p.goal.objective
	}
	if g == p.goal {
		return
	}
	p.goal = g
	emit(ev)
}

// Codex records the user's goal changes (/goal) as hidden context:
//
//	<codex_internal_context source="user_goal">
//	User set the goal: "the objective, as JSON"
//	User set goal status: "active".
//	</codex_internal_context>
//
// either line alone, an objective over 700 bytes as "User set the goal:
// [objective omitted; exceeds the evidence limit].", or "User cleared the
// goal.".
var (
	codexGoalSet        = regexp.MustCompile(`(?m)^User set the goal: (.*)$`)
	codexGoalStatusLine = regexp.MustCompile(`(?m)^User set goal status: (".*")\.$`)
	codexGoalClear      = regexp.MustCompile(`(?m)^User cleared the goal\.$`)
)

// codexUserGoal reads a user_goal message into a goal event; ok is false
// for other context, and for what tells nothing to show (an objective
// left out: Codex's thread_goal_updated has it).
//
// Like Codex (UserGoalUpdate::message_text), it is the message's only
// entry, and when the harness classified it, it says "user.goal": text the
// user typed in that form is no goal.
func (p *CodexParser) codexUserGoal(cs []codexContent, kinds []string) (proto.Event, bool) {
	if len(cs) != 1 {
		return proto.Event{}, false
	}
	if len(kinds) > 0 && (len(kinds) != 1 || kinds[0] != "user.goal" && kinds[0] != "user.goal.omitted") {
		return proto.Event{}, false
	}
	t := strings.TrimSpace(cs[0].Text)
	if !strings.HasPrefix(t, `<codex_internal_context source="user_goal">`) {
		return proto.Event{}, false
	}
	if codexGoalClear.MatchString(t) {
		return proto.Event{Kind: proto.KindGoal, Input: goalInput(proto.GoalStatus{Status: proto.GoalCleared})}, true
	}
	objective, codex := "", ""
	if m := codexGoalSet.FindStringSubmatch(t); m != nil {
		// Codex writes the JSON string bare; a closing period is let be.
		if json.Unmarshal([]byte(strings.TrimSuffix(m[1], ".")), &objective) != nil || objective == "" {
			return proto.Event{}, false // omitted
		}
	}
	if m := codexGoalStatusLine.FindStringSubmatch(t); m != nil {
		_ = json.Unmarshal([]byte(m[1]), &codex)
	}
	var status, reason string
	switch {
	case codex != "":
		status, reason = codexGoalStatus(codex)
	case objective == "":
		return proto.Event{}, false
	case p.goal.objective != "" && p.goal.status != proto.GoalCleared && p.goal.status != proto.GoalMet:
		// A new wording of the goal keeps its status.
		status, reason = p.goal.status, p.goal.reason
	default:
		status = proto.GoalSet // a new goal starts active
	}
	if objective == "" {
		if p.goal.objective == "" || p.goal.status == proto.GoalCleared {
			return proto.Event{}, false // a status for a goal not known
		}
		objective = p.goal.objective
	}
	return proto.Event{Kind: proto.KindGoal, Text: objective, Input: goalInput(proto.GoalStatus{Status: status, Reason: reason})}, true
}

// AntigravityParser reads agy's transcript_full.jsonl: the user's
// requests and the model's replies (tool steps are left out, as Orca
// does).
type AntigravityParser struct{ e emitter }

var userRequest = regexp.MustCompile(`(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>`)

func (p *AntigravityParser) Parse(raw []byte) []proto.Event {
	var l struct {
		Step      int       `json:"step_index"`
		Source    string    `json:"source"`
		Type      string    `json:"type"`
		Content   string    `json:"content"`
		CreatedAt time.Time `json:"created_at"`
	}
	if json.Unmarshal(raw, &l) != nil {
		return nil
	}
	var out []proto.Event
	id := "s" + strconv.Itoa(l.Step)
	switch {
	case strings.HasPrefix(l.Source, "USER") && (l.Type == "USER_INPUT" || l.Type == "REQUEST"):
		text := l.Content
		if m := userRequest.FindStringSubmatch(text); m != nil {
			text = m[1]
		}
		if strings.TrimSpace(text) != "" {
			p.e.emit(&out, proto.Event{Kind: proto.KindUser, Text: text}, id, l.CreatedAt)
		}
	case l.Source == "MODEL" && l.Type == "PLANNER_RESPONSE" && strings.TrimSpace(l.Content) != "":
		p.e.emit(&out, proto.Event{Kind: proto.KindAssistantText, Text: l.Content, MsgID: id}, id, l.CreatedAt)
	}
	return out
}

// jsString reads a JavaScript string literal in "", ” or “ (a template
// without substitutions), as Codex's exec scripts write commands.
func jsString(lit string) (string, bool) {
	if len(lit) < 2 {
		return "", false
	}
	q, body := lit[0], lit[1:len(lit)-1]
	if q == '"' {
		s, err := strconv.Unquote(lit)
		return s, err == nil
	}
	var b strings.Builder
	for i := 0; i < len(body); i++ {
		c := body[i]
		if c != '\\' || i+1 == len(body) {
			b.WriteByte(c)
			continue
		}
		i++
		switch body[i] {
		case 'n':
			b.WriteByte('\n')
		case 't':
			b.WriteByte('\t')
		default:
			b.WriteByte(body[i]) // \` \' \\ \$ and the rest: the character
		}
	}
	return b.String(), true
}

// Codex runs a long script in the background: exec answers "Script
// running with cell ID 6" and a later wait on that cell gets the rest.
var codexCell = regexp.MustCompile(`^Script running with cell ID (\d+)`)

// CodexTasks lists the scripts Codex left running in the background (its
// exec cells), as the app lists Claude Code's background shells: running
// from the exec that yielded, done when a wait on the cell completes.
func CodexTasks(events []proto.Event) []proto.TaskInfo {
	uses := map[string]proto.Event{}
	var tasks []proto.TaskInfo
	byCell := map[string]int{}
	for _, e := range events {
		switch e.Kind {
		case proto.KindToolUse:
			uses[e.ToolUseID] = e
		case proto.KindToolResult:
			use, ok := uses[e.ToolUseID]
			if !ok {
				continue
			}
			if m := codexCell.FindStringSubmatch(e.Text); m != nil {
				if use.ToolName == "wait" {
					continue // still running
				}
				var in struct {
					Command string `json:"command"`
				}
				_ = json.Unmarshal(use.Input, &in)
				if i, seen := byCell[m[1]]; seen {
					tasks[i].Running = true
					continue
				}
				byCell[m[1]] = len(tasks)
				tasks = append(tasks, proto.TaskInfo{
					ID: "cell " + m[1], Kind: "shell", Command: in.Command, ToolUseID: use.ToolUseID,
					Running: true, StartedAt: e.Time,
				})
				continue
			}
			if use.ToolName != "wait" {
				continue
			}
			var in struct {
				Cell any `json:"cell_id"`
			}
			_ = json.Unmarshal(use.Input, &in)
			cell := strings.TrimSpace(fmt.Sprint(in.Cell))
			if i, ok := byCell[cell]; ok && tasks[i].Running {
				tasks[i].Running = false
				tasks[i].EndedAt = e.Time
				tasks[i].Status = "completed"
				if e.IsError {
					tasks[i].Status = "failed"
				}
			}
		}
	}
	return tasks
}

// codexToolCell: the first words of Codex's cells for tools and its
// status, which are not its reply.
var codexToolCell = regexp.MustCompile(`^(Ran|Running|Explored|Exploring|Edited|Editing|Added|Deleted|Read|Reading|Search|Searched|Searching|Updated Plan|Waited|Waiting|Called|Calling|Working|Worked|Interrupted|Applied|Proposed)\b`)

// CodexStreaming reads the reply Codex is writing off its screen: the
// last "• " cell above its input box ("› …" at the bottom), its lines
// after the first indented by two. ok is false when the last thing drawn
// is not a reply (a tool's cell, the "Working" line, a prompt). Codex
// writes a reply to its rollout only once it is whole.
func CodexStreaming(screen string) (string, bool) {
	lines := strings.Split(screen, "\n")
	for i := range lines {
		lines[i] = strings.TrimRight(lines[i], " ")
	}
	box := -1
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.HasPrefix(lines[i], "› ") || lines[i] == "›" {
			box = i
			break
		}
	}
	if box < 0 {
		return "", false
	}
	// Up from the box: past blank and status lines to the cell's last
	// line, then to the line that starts it.
	end := box - 1
	for end >= 0 {
		t := strings.TrimSpace(lines[end])
		if t == "" || strings.HasPrefix(t, "⚠") || strings.HasPrefix(t, "Worked for") || strings.Contains(t, "esc to interrupt") {
			end--
			continue
		}
		break
	}
	start := end
	for start >= 0 && !strings.HasPrefix(lines[start], "• ") {
		l := lines[start]
		if l != "" && !strings.HasPrefix(l, "  ") {
			return "", false // a prompt, a banner: no cell
		}
		start--
	}
	if start < 0 {
		return "", false
	}
	first := strings.TrimPrefix(lines[start], "• ")
	if codexToolCell.MatchString(first) {
		return "", false
	}
	out := []string{first}
	for _, l := range lines[start+1 : end+1] {
		out = append(out, strings.TrimPrefix(l, "  "))
	}
	text := strings.TrimSpace(strings.Join(out, "\n"))
	return text, text != ""
}
