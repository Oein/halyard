package agents

import (
	"bufio"
	"encoding/json"
	"fmt"
	"html"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// Codex, Antigravity and pi (pi.go) keep their conversations as JSONL files, which
// sailboat reads into the same events as Claude Code's transcripts, for the
// app's chat. The formats follow Orca's readers of them.

// HasTranscript tells the agents whose conversations sailboat can read.
func HasTranscript(id string) bool { return id == "codex" || id == "antigravity" || id == Pi }

// NewParser returns a reader of agent id's transcript lines, or nil.
func NewParser(id string) interface{ Parse([]byte) []proto.Event } {
	switch id {
	case "codex":
		return &CodexParser{}
	case "antigravity":
		return &AntigravityParser{}
	case Pi:
		return &PiParser{}
	}
	return nil
}

// TranscriptPath is where agent id keeps conversation session, or "".
func TranscriptPath(id, session string) string {
	if session == "" {
		return ""
	}
	switch id {
	case Pi:
		return piTranscript(session)
	case "codex":
		// The thread's newest file: a rewind goes on in a segment of its
		// own (codex_meta.go).
		if m := codexThreadFiles(session); len(m) > 0 {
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
			// The thread the user began: not a subagent's (in the same
			// folder, with an id of its own), nor a rewind's segment.
			m, ok := ReadCodexMeta(p)
			if ok && m.ID != "" && !m.Subagent && m.HistoryBase == nil && m.Originator != ConvertedOriginator && filepath.Clean(m.Cwd) == filepath.Clean(cwd) {
				return m.ID, p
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
	// The thread's state (codex_state.go), and whether it changed since
	// TakeChanged was last called.
	state   CodexState
	changed bool
	// MinOrdinal skips the lines before it: a subagent's rollout starts
	// with a copy of its parent's history (CodexMeta.HistoryStart).
	MinOrdinal int64
	// self is the thread's agent path (a subagent's, "" for the root),
	// from its first session_meta.
	self     string
	metaSeen bool
	// users are the prompts told, for a rollback (codex_agents.go).
	users []codexTurn
	// spawns are the spawn_agent calls, open those whose agent has not
	// answered yet, agentCall each agent's call by its path.
	spawns    map[string]bool
	open      map[string]bool
	agentCall map[string]string
	// historyMode is the rollout's session_meta.history_mode: in a
	// "paginated" one Codex writes every item (codex_items.go), patches
	// among them; in others sailboat reads patches from their calls.
	historyMode string
	// exec is the tool call waiting for its output, callIDs the calls
	// seen, cmds the command each shell call shows, stdin the session
	// each write_stdin reaches, silent the calls whose output is not shown.
	exec    *codexExec
	callIDs map[string]bool
	cmds    map[string]string
	stdin   map[string]string
	silent  map[string]bool
	// cells are the scripts left running in the background, by cell id;
	// waits the cell each wait call waits on.
	cells map[string]*codexCellRec
	waits map[string]string
	// multis are the calls shown as several rows (a script's tool calls,
	// a patch's files) still waiting for results (codex_script.go).
	multis []*codexMulti
	// sessions are the commands left running in unified exec sessions,
	// by session id; sessionCmd every session's command, ended those that
	// ended.
	sessions   map[string]*codexSession
	sessionCmd map[string]string
	ended      map[string]bool
	// compacted: a compaction's summary was told, which its
	// ContextCompaction item would only repeat.
	compacted bool
	// reviewed: a review's findings were told (ExitedReviewMode), which
	// the assistant message after it says again.
	reviewed bool
}

// codexGoal is the thread's goal as the parser last told it: its
// objective and the GoalStatus it was given.
type codexGoal struct {
	objective string
	status    string
	reason    string
}

type codexContent struct {
	Type     string `json:"type"`
	Text     string `json:"text"`
	ImageURL string `json:"image_url"`
}

// withoutImageLabels drops the labels Codex puts around a picture the
// user attached ("<image name=[Image #1] path=…>" … "</image>",
// codex-rs/protocol/src/models.rs).
func withoutImageLabels(cs []codexContent) []codexContent {
	if images(cs) == 0 {
		return cs
	}
	out := make([]codexContent, 0, len(cs))
	for _, c := range cs {
		t := c.Text
		if c.Type == "input_text" && (t == "<image>" || t == "</image>" || strings.HasPrefix(t, "<image name=") && strings.HasSuffix(t, ">")) {
			continue
		}
		out = append(out, c)
	}
	return out
}

// images counts the pictures among a message's parts.
func images(cs []codexContent) int {
	n := 0
	for _, c := range cs {
		if c.Type == "input_image" {
			n++
		}
	}
	return n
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

// codexContextMarkers are the context Codex sends as user messages (the
// environment, AGENTS.md, a skill, a hook's prompt…), by how each starts
// and, when it says, ends: CONTEXTUAL_USER_FRAGMENT_MATCHERS in codex-rs
// 0.172 (core/src/context/contextual_user_message.rs), and older ones.
var codexContextMarkers = []struct{ start, end string }{
	{"<environment_context>", ""},
	{"<user_instructions>", ""},
	{"# AGENTS.md instructions", ""},
	{"<skills_instructions>", ""},
	{"<permissions instructions>", ""},
	{"<turn_aborted>", ""},
	{"<user_shell_command>", ""},
	// A review's findings, handed back to the model (its
	// ExitedReviewMode item shows them).
	{"<user_action>", ""},
	// Codex's hidden context: the goal's steering ("goal"), the user's
	// goal changes ("user_goal", read by codexUserGoal), a restart's
	// continuation ("daemon_recovery") and the like.
	{"<codex_internal_context", ""},
	{"<goal_context>", ""},
	{"<subagent_notification>", ""},
	{"<realtime_delegation>", ""},
	{"<agent_message_board_notification>", ""},
	{"<recommended_plugins>", ""},
	// A skill the user picked ($name): shown as the Skill it loads.
	{"<skill>", "</skill>"},
	// A hook's prompt: shown as a note (codexHookPrompt).
	{"<hook_prompt", "</hook_prompt>"},
	// Warnings older Codex put in the user's place.
	{"Warning: apply_patch was requested via ", ""},
	{"Warning: Your account was flagged for potentially high-risk cyber activity", ""},
	{"Warning: The maximum number of unified exec processes you can keep open is", ""},
}

// codexExternalContext is a hook's additional context
// (<external_KEY>…</external_KEY>).
var codexExternalContext = regexp.MustCompile(`(?s)^<external_([^>\s]+)>.*</external_([^>\s]+)>$`)

// codexContext tells the context Codex sends as user messages from what
// the user typed.
func codexContext(text string) bool {
	t := strings.TrimSpace(text)
	for _, m := range codexContextMarkers {
		if strings.HasPrefix(t, m.start) && (m.end == "" || strings.HasSuffix(t, m.end)) {
			return true
		}
	}
	if m := codexExternalContext.FindStringSubmatch(t); m != nil && m[1] == m[2] {
		return true
	}
	return false
}

// A skill's instructions (<skill>\n<name>…</name>\n<path>…</path>…) and a
// hook's prompt (<hook_prompt hook_run_id="…">text</hook_prompt>).
var (
	codexSkillName  = regexp.MustCompile(`<name>([^<]*)</name>`)
	codexSkillPath  = regexp.MustCompile(`<path>([^<]*)</path>`)
	codexHookPrompt = regexp.MustCompile(`(?s)^<hook_prompt\b[^>]*>(.*)</hook_prompt>$`)
)

// codexContextShown tells what of a context message the app shows: the
// skill it loads (as Claude Code's Skill tool), a hook's prompt (a note).
func (p *CodexParser) codexContextShown(cs []codexContent, emit func(proto.Event)) {
	for _, c := range cs {
		t := strings.TrimSpace(c.Text)
		switch {
		case strings.HasPrefix(t, "<skill>") && strings.HasSuffix(t, "</skill>"):
			in := newOrdered()
			if m := codexSkillName.FindStringSubmatch(t); m != nil {
				in.add("skill", html.UnescapeString(strings.TrimSpace(m[1])))
			}
			if m := codexSkillPath.FindStringSubmatch(t); m != nil {
				in.add("path", html.UnescapeString(strings.TrimSpace(m[1])))
			}
			id := fmt.Sprintf("skill%d", p.e.seq+1)
			emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: id, ToolName: "Skill", Input: in.json()})
			emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: id})
		default:
			if m := codexHookPrompt.FindStringSubmatch(t); m != nil {
				if text := strings.TrimSpace(html.UnescapeString(m[1])); text != "" {
					emit(proto.Event{Kind: proto.KindTask, Text: "훅이 이어서 요청했습니다: " + text})
				}
			}
		}
	}
}

// codexCitation is a memory citation Codex hides in its reply
// (<oai-mem-citation>…</oai-mem-citation>, utils/stream-parser).
var codexCitation = regexp.MustCompile(`(?s)<oai-mem-citation>.*?</oai-mem-citation>`)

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

// codexStateLine picks out, cheaply, the lines that may be state records.
var codexStateLine = regexp.MustCompile(`"(turn_context|thread_settings_applied|token_count|task_started|task_complete|turn_aborted)"`)

func (p *CodexParser) Parse(raw []byte) []proto.Event {
	if p.readSelf(raw) {
		return nil
	}
	if p.MinOrdinal > 0 {
		if n, ok := lineOrdinal(raw); ok && n < p.MinOrdinal {
			return nil
		}
	}
	// The thread's state first: its records do not fit the struct below
	// (turn_context's summary is a string).
	var head struct {
		Type      string    `json:"type"`
		Timestamp time.Time `json:"timestamp"`
		Payload   struct {
			Type string `json:"type"`
		} `json:"payload"`
	}
	if codexStateLine.Match(raw) && json.Unmarshal(raw, &head) == nil {
		switch pt := head.Payload.Type; {
		case head.Type == "turn_context":
			p.parseState(head.Type, raw, head.Timestamp)
			return nil
		case head.Type == "event_msg" && (pt == "thread_settings_applied" || pt == "token_count" || pt == "task_started" || pt == "task_complete"):
			p.parseState(pt, raw, head.Timestamp)
			return nil
		case head.Type == "event_msg" && pt == "turn_aborted":
			// Its end, then what the timeline shows of it (below).
			p.parseState(pt, raw, head.Timestamp)
		}
	}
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
			Namespace string          `json:"namespace"`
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
			content := pl.Content
			if pl.Role == "user" {
				content = withoutImageLabels(content)
			}
			text := joinText(content)
			switch {
			case pl.Role == "user" && text == "" && images(pl.Content) > 0:
				p.emitUser("", images(pl.Content), emit)
			case text == "":
			case pl.Role == "user" && codexContextAny(pl.Content):
				if g, ok := p.codexUserGoal(pl.Content, pl.Meta.Kinds); ok {
					p.emitGoal(g, emit)
				}
				p.codexContextShown(pl.Content, func(ev proto.Event) { p.e.emit(&out, ev, "", l.Timestamp) })
			case pl.Role == "user":
				p.emitUser(text, images(pl.Content), emit)
			case pl.Role == "assistant" && p.reviewed:
				// The review's findings as text, which its ExitedReviewMode
				// item told just before.
				p.reviewed = false
			case pl.Role == "assistant":
				// Plan mode's plan comes in tags; memory citations are
				// hidden.
				text = codexProposedPlan.ReplaceAllString(text, "$1")
				if strings.Contains(text, "<oai-mem-citation>") {
					text = strings.TrimSpace(codexCitation.ReplaceAllString(text, ""))
				}
				if text != "" {
					emit(proto.Event{Kind: proto.KindAssistantText, Text: text, MsgID: pl.ID})
				}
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
			if ns := strings.TrimRight(pl.Namespace, "_"); ns != "" && ns != "functions" && !codexIsCollab(raw, name) &&
				!strings.HasPrefix(name, ns+"_") {
				// A namespace's tool, as exec scripts name it (codex-rs
				// joins them so): mcp__docs__search, clock__sleep,
				// web__run; a name holding its namespace already
				// (mcp__codex_apps__gmail_get_recent_emails) is whole.
				name = ns + "__" + strings.TrimLeft(name, "_")
			}
			if pl.Type == "function_call" && codexIsCollab(raw, name) {
				tool, in, _ := codexCollabTool(name, input)
				if tool == "Agent" {
					p.noteSpawn(pl.CallID)
				}
				emit(proto.Event{Kind: proto.KindToolUse, ToolUseID: pl.CallID, ToolName: tool, Input: in})
				break
			}
			p.call(pl.CallID, name, input, emit)
		case "web_search_call":
			// Older rollouts' hosted search: no results are kept.
			id := pl.ID
			if id == "" {
				id = pl.CallID
			}
			if id == "" {
				id = fmt.Sprintf("ws%d", p.e.seq+1)
			}
			if p.seen(id) {
				break // its WebSearch item, written just before, told it
			}
			var ws struct {
				Payload struct {
					Action codexSearchAction `json:"action"`
				} `json:"payload"`
			}
			_ = json.Unmarshal(raw, &ws)
			tool, in := ws.Payload.Action.tool("", nil)
			p.e.emit(&out, proto.Event{Kind: proto.KindToolUse, ToolUseID: id, ToolName: tool, Input: in}, "", l.Timestamp)
			p.e.emit(&out, proto.Event{Kind: proto.KindToolResult, ToolUseID: id}, "", l.Timestamp)
		case "function_call_output", "custom_tool_call_output":
			if p.spawns[pl.CallID] {
				// The agent started: its call runs until it answers.
				if path := spawned(pl.Output); path != "" {
					p.agentCall[path] = pl.CallID
					break
				}
			}
			delete(p.open, pl.CallID)
			p.seen("")
			p.output(pl.CallID, readCodexOutput(pl.Output), &out, l.Timestamp)
		case "agent_message":
			p.parseAgentMessage(raw, emit)
		}
	case "compacted":
		// What compaction kept; its replacement_history (the whole
		// conversation, again) is not read.
		var c struct {
			Payload struct {
				Message            string          `json:"message"`
				ReplacementHistory json.RawMessage `json:"replacement_history"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &c) == nil && strings.TrimSpace(c.Payload.Message) != "" {
			p.e.emit(&out, proto.Event{Kind: proto.KindCompact}, "", l.Timestamp)
			p.e.emit(&out, proto.Event{Kind: proto.KindSummary, Text: c.Payload.Message}, "", l.Timestamp)
			p.compacted = true
		}
	case "event_msg":
		switch pl.Type {
		case "item_completed":
			p.parseItem(raw, l.Timestamp, &out)
			p.parseSubAgentActivity(raw, true, l.Timestamp, emit)
		case "sub_agent_activity":
			p.parseSubAgentActivity(raw, false, l.Timestamp, emit)
		case "thread_rolled_back":
			var rb struct {
				Payload struct {
					NumTurns int `json:"num_turns"`
				} `json:"payload"`
			}
			if json.Unmarshal(raw, &rb) == nil {
				p.rollBack(rb.Payload.NumTurns)
			}
		case "turn_aborted":
			switch pl.Reason {
			case "budget_limited":
				emit(proto.Event{Kind: proto.KindTask, Text: "토큰 예산에 도달해 멈췄습니다"})
			case "replaced", "review_ended":
			default:
				emit(proto.Event{Kind: proto.KindInterrupted, Text: "Interrupted"})
			}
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
var codexCell = regexp.MustCompile(`^Script running with cell ID (\S+)`)

// CodexTasks lists what Codex left running in the background, as the app
// lists Claude Code's background shells: its scripts (exec cells),
// running from the exec that yielded, done when its command's item tells
// it ended (a KindTask, codex_items.go) or a wait on the cell completes;
// and its commands left running in unified exec sessions, from the call
// whose result says so ({"codexSession": id}) to the note of their end.
// Each task's output, by its id, is the note's, else what the yield, the
// waits and the polls printed.
func CodexTasks(events []proto.Event) ([]proto.TaskInfo, map[string]string) {
	uses := map[string]proto.Event{}
	var tasks []proto.TaskInfo
	byID := map[string]int{}
	printed := map[string]string{}
	final := map[string]string{}
	end := func(i int, at time.Time, failed bool) {
		if !tasks[i].Running {
			return
		}
		tasks[i].Running = false
		tasks[i].EndedAt = at
		tasks[i].Status = "completed"
		if failed {
			tasks[i].Status = "failed"
		}
	}
	start := func(id string, use proto.Event, at time.Time) {
		var in struct {
			Command string `json:"command"`
		}
		_ = json.Unmarshal(use.Input, &in)
		byID[id] = len(tasks)
		tasks = append(tasks, proto.TaskInfo{
			ID: id, Kind: "shell", Command: in.Command, ToolUseID: use.ToolUseID,
			Running: true, StartedAt: at,
		})
	}
	for _, e := range events {
		switch e.Kind {
		case proto.KindToolUse:
			uses[e.ToolUseID] = e
		case proto.KindTask:
			var n proto.TaskNote
			if json.Unmarshal(e.Input, &n) != nil {
				continue
			}
			if !strings.HasPrefix(n.TaskID, "cell ") && !strings.HasPrefix(n.TaskID, "session ") {
				continue
			}
			if i, seen := byID[n.TaskID]; seen {
				end(i, e.Time, n.Status == "failed")
				if n.Output != "" {
					final[tasks[i].ID] = n.Output
				}
			}
		case proto.KindToolResult:
			use, ok := uses[e.ToolUseID]
			if !ok {
				continue
			}
			var res struct {
				Session string `json:"codexSession"`
			}
			_ = json.Unmarshal(e.Input, &res)
			var in struct {
				BashID string `json:"bash_id"`
			}
			_ = json.Unmarshal(use.Input, &in)
			poll := use.ToolName == "BashOutput" || use.ToolName == "BashInput"
			waited := ""
			if poll && strings.HasPrefix(in.BashID, "cell ") {
				waited = in.BashID
			}
			running := codexCell.FindStringSubmatch(e.Text)
			switch {
			case running != nil && waited != "":
				if i, seen := byID[waited]; seen {
					printed[tasks[i].ID] += cellOutput(e.Text)
				}
				continue // still running
			case running != nil && poll:
				continue // a poll left waiting: its session's, not a task
			case running != nil:
				id := "cell " + running[1]
				if i, seen := byID[id]; seen {
					tasks[i].Running = true
					continue
				}
				start(id, use, e.Time)
				printed[id] = cellOutput(e.Text)
				continue
			case waited != "":
				if i, seen := byID[waited]; seen {
					if res.Session == "" {
						printed[waited] += cellOutput(e.Text)
					}
					end(i, e.Time, e.IsError)
				}
			}
			if res.Session != "" {
				id := "session " + res.Session
				if _, seen := byID[id]; !seen {
					start(id, use, e.Time)
				}
				printed[id] += strings.TrimSuffix(e.Text, runningNote(res.Session))
			}
		}
	}
	out := map[string]string{}
	for i := range tasks {
		id := tasks[i].ID
		text := printed[id]
		if f, ok := final[id]; ok {
			text = f
		}
		out[id] = text
		tasks[i].Summary = lastLine(text)
	}
	return tasks, out
}

// lastLine is s's last line that is not blank.
func lastLine(s string) string {
	lines := strings.Split(s, "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		if t := strings.TrimSpace(lines[i]); t != "" {
			return t
		}
	}
	return ""
}

// codexToolCell: the first words of Codex's cells for tools and its
// status, which are not its reply.
var codexToolCell = regexp.MustCompile(`^(Ran|Running|Explored|Exploring|Edited|Editing|Added|Deleted|Read|Reading|Search|Searched|Searching|Updated Plan|Waited|Waiting|Called|Calling|Working|Worked|Interrupted|Applied|Proposed)\b`)

// CodexStreaming reads the reply Codex is writing off its screen: the
// last "• " cell above its input box ("› …" at the bottom), its lines
// after the first indented by two. ok is false when the last thing drawn
// is not a reply (a tool's cell, the "Working" line, a prompt). Codex
// writes a reply to its rollout only once it is whole.
// codexPendingHead starts the block Codex shows above its input box for
// the messages typed during a turn: it hands them over after the turn's
// next tool call (Esc interrupts and sends them at once).
const codexPendingHead = "Messages to be submitted after next tool call"

// CodexPending lists the messages Codex holds for its turn's next tool
// call, off its screen: each "↳ " line starts one, lines indented under it
// continue it.
func CodexPending(screen string) []string {
	lines := strings.Split(screen, "\n")
	box := -1
	for i := len(lines) - 1; i >= 0; i-- {
		if t := strings.TrimRight(lines[i], " "); strings.HasPrefix(t, "› ") || t == "›" {
			box = i
			break
		}
	}
	head := -1
	for i := box - 1; i >= 0 && i >= box-40; i-- {
		if strings.HasPrefix(strings.TrimSpace(strings.TrimPrefix(lines[i], "•")), codexPendingHead) {
			head = i
			break
		}
	}
	if head < 0 {
		return nil
	}
	var out []string
	for _, l := range lines[head+1 : box] {
		t := strings.TrimSpace(l)
		switch {
		case strings.HasPrefix(t, "↳"):
			out = append(out, strings.TrimSpace(strings.TrimPrefix(t, "↳")))
		case t == "" || len(out) == 0:
			if t == "" && len(out) > 0 {
				return out // the block ends at a blank line
			}
		default:
			out[len(out)-1] += "\n" + t
		}
	}
	return out
}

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
	// line, then to the line that starts it. The messages typed during the
	// turn, waiting for its next tool call, sit in a block of their own
	// right above the box: passed over, they are not the reply.
	end := box - 1
	for i := end; i >= 0; i-- {
		if strings.HasPrefix(lines[i], "› ") {
			break
		}
		if i+1 < box && codexQueueHeader(lines[i]) && strings.HasPrefix(lines[i+1], "  ↳ ") {
			end = i - 1
		}
	}
	var start int
	var first string
	for {
		for end >= 0 {
			t := strings.TrimSpace(lines[end])
			if t == "" || strings.HasPrefix(t, "⚠") || strings.HasPrefix(t, "Worked for") || strings.Contains(t, "esc to interrupt") {
				end--
				continue
			}
			break
		}
		start = end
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
		first = strings.TrimPrefix(lines[start], "• ")
		// The status line ("Compacting context (5s • esc to interrupt) ·
		// 2 background terminals running · …") wraps on a narrow screen:
		// its second line got past the check above, but it is no reply.
		if !strings.HasPrefix(first, codexPendingHead) && !strings.Contains(first, "esc to interrupt") {
			break
		}
		end = start - 1
	}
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
