package agents

import (
	"bytes"
	"encoding/json"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"remotecl/server/internal/proto"
)

// Codex's subagents ("collaboration" tools): the parent calls spawn_agent
// (its task name, and a message Codex keeps encrypted), Codex answers with
// the agent's path ("/root/counter") and records its activity
// (SubAgentActivity: started, interacted, interrupted, completed); the
// agent runs in a thread of its own (its own rollout), and its answer
// comes back to the parent as an agent_message:
//
//	Message Type: FINAL_ANSWER
//	Task name: /root
//	Sender: /root/counter
//	Payload:
//	`wc -l a.txt` reported 1 line.
//
// The app shows a spawn as Claude Code's Agent calls are shown: running
// until the agent's answer comes, which is its result.

// CodexAgent is one of a thread's subagents, as its rollout tells it.
type CodexAgent struct {
	ThreadID string
	Path     string // "/root/counter"
	CallID   string // the spawn_agent call
	Model    string
	Effort   string
	Status   string // running, completed, interrupted
	// StartedAt and EndedAt are when it was spawned and when it ended.
	StartedAt, EndedAt time.Time
}

const (
	CodexAgentRunning     = "running"
	CodexAgentCompleted   = "completed"
	CodexAgentInterrupted = "interrupted"
)

// codexEncrypted is a message Codex keeps encrypted (Fernet: "gAAAA…").
var codexEncrypted = regexp.MustCompile(`^gAAAA[A-Za-z0-9_=-]+$`)

// codexCollabTool maps Codex's collaboration tools to the app's names and
// inputs. Plaintext messages are kept; encrypted bodies are omitted.
func codexCollabTool(name, args string) (string, json.RawMessage, bool) {
	var a struct {
		TaskName string `json:"task_name"`
		Message  string `json:"message"`
		Target   string `json:"target"`
		ID       string `json:"id"` // multi_agent_v1's
	}
	_ = json.Unmarshal([]byte(args), &a)
	if a.Target == "" {
		a.Target = a.ID
	}
	enc := func(v any) json.RawMessage {
		b, _ := json.Marshal(v)
		return b
	}
	switch name {
	case "spawn_agent":
		prompt := a.Message
		if codexEncrypted.MatchString(strings.TrimSpace(prompt)) {
			prompt = ""
		}
		return "Agent", enc(map[string]string{"description": a.TaskName, "subagent_type": "codex", "prompt": prompt}), true
	case "wait_agent":
		return "AgentWait", json.RawMessage(`{}`), true
	case "list_agents":
		return "AgentList", json.RawMessage(`{}`), true
	case "send_message", "followup_task", "send_input", "resume_agent":
		to := a.Target
		if to == "" {
			to = a.TaskName
		}
		in := map[string]any{"to": to}
		if codexEncrypted.MatchString(strings.TrimSpace(a.Message)) {
			in["encrypted"] = true
		} else if strings.TrimSpace(a.Message) != "" {
			in["message"] = a.Message
		}
		return "AgentMessage", enc(in), true
	case "interrupt_agent", "close_agent":
		return "AgentStop", enc(map[string]string{"to": a.Target}), true
	}
	return "", nil, false
}

// codexIsCollab tells a collaboration tool by its name and namespace.
func codexIsCollab(raw []byte, name string) bool {
	switch name {
	case "spawn_agent", "wait_agent", "list_agents", "send_message", "followup_task", "interrupt_agent",
		"send_input", "close_agent", "resume_agent": // multi_agent_v1's
	default:
		return false
	}
	var l struct {
		Payload struct {
			Namespace string `json:"namespace"`
		} `json:"payload"`
	}
	_ = json.Unmarshal(raw, &l)
	return l.Payload.Namespace == "" || l.Payload.Namespace == "collaboration" || l.Payload.Namespace == "multi_agent_v1"
}

// codexAgentMessage reads an agent_message's text: its type
// ("FINAL_ANSWER", "NEW_TASK", …) and payload.
func codexAgentMessage(text string) (kind, payload string) {
	for _, ln := range strings.Split(text, "\n") {
		if v, ok := strings.CutPrefix(ln, "Message Type:"); ok {
			kind = strings.TrimSpace(v)
			break
		}
	}
	if _, after, ok := strings.Cut(text, "Payload:\n"); ok {
		payload = strings.TrimSpace(after)
	} else if _, after, ok := strings.Cut(text, "Payload:"); ok {
		payload = strings.TrimSpace(after)
	}
	return kind, payload
}

// under tells whether agent path p is below path parent.
func under(p, parent string) bool { return parent != "" && strings.HasPrefix(p, parent+"/") }

func firstOf(s string) string {
	s, _, _ = strings.Cut(strings.TrimSpace(s), "\n")
	return s
}

// parseAgentMessage turns an agent_message into events: for this thread
// from its parent, the task it was given (a user message); from one of
// its subagents, the result of the call that spawned it (FINAL_ANSWER) or
// a note.
func (p *CodexParser) parseAgentMessage(raw []byte, emit func(proto.Event)) {
	var l struct {
		Payload struct {
			Author    string         `json:"author"`
			Recipient string         `json:"recipient"`
			Content   []codexContent `json:"content"`
		} `json:"payload"`
	}
	if json.Unmarshal(raw, &l) != nil {
		return
	}
	pl := l.Payload
	self := p.self
	if self == "" {
		self = "/root"
	}
	kind, payload := codexAgentMessage(joinText(pl.Content))
	encrypted := codexEncrypted.MatchString(payload)
	if encrypted {
		payload = ""
	}
	encrypted = encrypted || payload == "" && slices.ContainsFunc(pl.Content, func(c codexContent) bool {
		return c.Type == "encrypted_content"
	})
	toSelf := pl.Recipient == self && !under(pl.Author, self)
	if !toSelf {
		// Codex counts every agent message as a turn of its own for a
		// rollback (context_manager's is_user_turn_boundary), not only
		// the user's prompts.
		p.users = append(p.users, codexTurn{parent: p.e.last})
	}
	switch {
	case toSelf:
		// The task this thread was given, or more of it.
		text := payload
		if text == "" {
			text = "작업: " + self
		}
		p.emitUser(text, 0, emit)
	case kind == "FINAL_ANSWER" && p.agentCall[pl.Author] != "" && p.open[p.agentCall[pl.Author]]:
		call := p.agentCall[pl.Author]
		delete(p.open, call)
		emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: call, Text: payload})
	default:
		b, _ := json.Marshal(proto.TaskNote{TaskID: pl.Author, AgentMessage: &proto.AgentMessageNote{
			From: pl.Author, To: pl.Recipient, Message: payload, Encrypted: encrypted,
		}})
		emit(proto.Event{Kind: proto.KindTask, Text: pl.Author + ": " + firstOf(payload), Input: b})
	}
}

// parseSubAgentActivity keeps a subagent's activity: the item of an
// item_completed (item true), or a legacy sub_agent_activity event.
func (p *CodexParser) parseSubAgentActivity(raw []byte, item bool, at time.Time, emit func(proto.Event)) {
	type activity struct {
		Type          string  `json:"type"`
		ID            string  `json:"id"`
		EventID       string  `json:"event_id"`
		Kind          string  `json:"kind"`
		AgentThreadID string  `json:"agent_thread_id"`
		AgentPath     string  `json:"agent_path"`
		Model         *string `json:"model"`
		Effort        *string `json:"reasoning_effort"`
	}
	var a activity
	if item {
		var l struct {
			Payload struct {
				Item activity `json:"item"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil || l.Payload.Item.Type != "SubAgentActivity" {
			return
		}
		a = l.Payload.Item
	} else {
		var l struct {
			Payload activity `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil {
			return
		}
		a = l.Payload
		a.ID = a.EventID
	}
	if a.AgentThreadID == "" {
		return
	}
	call := p.agentCall[a.AgentPath]
	if call == "" && a.Kind == "started" {
		call = a.ID // the spawn_agent call's id
	}
	if a.Kind == "interrupted" && call != "" && p.open[call] {
		delete(p.open, call)
		emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: call, Text: "중단됨", IsError: true})
	}
	p.update(func(s *CodexState) {
		i := -1
		for j := range s.Agents {
			if s.Agents[j].ThreadID == a.AgentThreadID {
				i = j
			}
		}
		if i < 0 {
			s.Agents = append(s.Agents, CodexAgent{ThreadID: a.AgentThreadID, Path: a.AgentPath, StartedAt: at, Status: CodexAgentRunning})
			i = len(s.Agents) - 1
		}
		g := &s.Agents[i]
		if g.CallID == "" {
			g.CallID = call
		}
		if g.Path == "" {
			g.Path = a.AgentPath
		}
		if a.Model != nil && *a.Model != "" {
			g.Model = *a.Model
		}
		if a.Effort != nil && *a.Effort != "" {
			g.Effort = *a.Effort
		}
		switch a.Kind {
		case "started", "interacted":
			g.Status, g.EndedAt = CodexAgentRunning, time.Time{}
		case "completed":
			g.Status, g.EndedAt = CodexAgentCompleted, at
		case "interrupted":
			g.Status, g.EndedAt = CodexAgentInterrupted, at
		}
	})
}

// spawned reads spawn_agent's output ({"task_name": "/root/counter"}):
// the agent's path, or "" when it did not start.
func spawned(raw json.RawMessage) string {
	var s string
	if json.Unmarshal(raw, &s) != nil {
		return ""
	}
	var out struct {
		TaskName string `json:"task_name"`
	}
	if json.Unmarshal([]byte(s), &out) != nil {
		return ""
	}
	return out.TaskName
}

// emitUser tells a user prompt, kept for a rollback (thread_rolled_back
// drops the last turns; agent messages count as turns too).
func (p *CodexParser) emitUser(text string, images int, emit func(proto.Event)) {
	p.users = append(p.users, codexTurn{parent: p.e.last})
	emit(proto.Event{Kind: proto.KindUser, Text: text, Images: images})
}

type codexTurn struct{ parent string }

// rollBack drops the last n turns: the next event follows what came before
// them, which leaves them on a branch rewound away (claude.Active). More
// turns than there are drops them all, as Codex does.
func (p *CodexParser) rollBack(n int) {
	if n <= 0 || len(p.users) == 0 {
		return
	}
	n = min(n, len(p.users))
	p.e.last = p.users[len(p.users)-n].parent
	p.users = p.users[:len(p.users)-n]
}

// readSelf learns this thread's agent path from its session_meta (its
// first): a subagent's, "" for the root.
func (p *CodexParser) readSelf(raw []byte) bool {
	head := raw
	if len(head) > 256 {
		head = head[:256]
	}
	if !bytes.Contains(head, []byte(`"type":"session_meta"`)) {
		return false
	}
	if !p.metaSeen {
		p.metaSeen = true
		var l struct {
			Payload struct {
				AgentPath   string `json:"agent_path"`
				HistoryMode string `json:"history_mode"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &l) == nil {
			p.self = l.Payload.AgentPath
			p.historyMode = l.Payload.HistoryMode
		}
	}
	return true
}

// CodexChildCache follows a session's subagents' own rollouts, reading
// each from where it was last read. Not safe for concurrent use.
type CodexChildCache struct {
	seen map[string]*codexChild
}

type codexChild struct {
	path     string
	meta     CodexMeta
	off      int64
	mod      time.Time
	partial  []byte
	p        *CodexParser
	tools    int
	activity string
	first    time.Time
}

// Info describes subagent a, from its rollout as far as it is written.
func (c *CodexChildCache) Info(a CodexAgent) proto.AgentInfo {
	if c.seen == nil {
		c.seen = map[string]*codexChild{}
	}
	ch := c.seen[a.ThreadID]
	if ch == nil {
		ch = &codexChild{}
		c.seen[a.ThreadID] = ch
	}
	if ch.path == "" {
		if p := TranscriptPath("codex", a.ThreadID); p != "" {
			if m, ok := ReadCodexMeta(p); ok {
				ch.path, ch.meta = p, m
				ch.p = &CodexParser{MinOrdinal: m.HistoryStart}
			}
		}
	}
	if ch.path != "" {
		ch.read()
	}
	if ch.p != nil {
		// What its own rollout tells is newer than what it was spawned with.
		if m := ch.p.state.Model; m != "" {
			a.Model = m
		}
	}
	return codexAgentInfo(a, ch.meta, ch.mod, ch.tools, ch.activity, ch.first)
}

// read parses what was written to the child's rollout since last time.
func (ch *codexChild) read() {
	fi, err := os.Stat(ch.path)
	if err != nil || fi.Size() == ch.off && fi.ModTime().Equal(ch.mod) {
		return
	}
	ch.mod = fi.ModTime()
	if fi.Size() < ch.off {
		return // not a file that grows: left as read
	}
	f, err := os.Open(ch.path)
	if err != nil {
		return
	}
	defer f.Close()
	buf := make([]byte, fi.Size()-ch.off)
	n, _ := f.ReadAt(buf, ch.off)
	ch.off += int64(n)
	data := append(ch.partial, buf[:n]...)
	for {
		i := bytes.IndexByte(data, '\n')
		if i < 0 {
			break
		}
		if ln := data[:i]; len(bytes.TrimSpace(ln)) > 0 {
			ch.add(ch.p.Parse(ln))
		}
		data = data[i+1:]
	}
	ch.partial = append([]byte(nil), data...)
}

func (ch *codexChild) add(evs []proto.Event) {
	for _, e := range evs {
		if ch.first.IsZero() && !e.Time.IsZero() {
			ch.first = e.Time
		}
		switch e.Kind {
		case proto.KindToolUse:
			ch.tools++
			ch.activity = codexActivity(e)
		case proto.KindToolResult:
			if bytes.Contains(e.Input, []byte(`"codexItems"`)) {
				ch.tools-- // a script's row, hidden behind its items' rows
			}
		case proto.KindAssistantText:
			if t := strings.TrimSpace(e.Text); t != "" {
				ch.activity = runes(firstOf(t), 80)
			}
		}
	}
}

// codexActivity names a tool call by its main argument: "Bash wc -l a.txt".
func codexActivity(e proto.Event) string {
	var in map[string]any
	_ = json.Unmarshal(e.Input, &in)
	for _, k := range []string{"command", "description", "to", "path", "file_path"} {
		if s, ok := in[k].(string); ok && s != "" {
			return e.ToolName + " " + runes(firstOf(s), 100)
		}
	}
	return e.ToolName
}

func runes(s string, n int) string {
	if utf8.RuneCountInString(s) <= n {
		return s
	}
	return string([]rune(s)[:n]) + "…"
}

// codexAgentInfo is a subagent as the app lists it.
func codexAgentInfo(a CodexAgent, m CodexMeta, mod time.Time, tools int, activity string, first time.Time) proto.AgentInfo {
	path := a.Path
	if path == "" {
		path = m.AgentPath
	}
	typ := m.Nickname
	if typ == "" {
		typ = "subagent"
	}
	started := a.StartedAt
	if started.IsZero() {
		started = first
	}
	return proto.AgentInfo{
		ID: a.ThreadID, Type: typ, Description: strings.TrimPrefix(path, "/root/"), Model: a.Model, ToolUseID: a.CallID,
		Running: a.Status == CodexAgentRunning, StartedAt: started, UpdatedAt: mod,
		Activity: activity, Tools: tools,
	}
}

// CodexChild reads subagent id's rollout (its own history, without the
// parent's copy before it): its info, as known from the rollout alone
// (a, the parent's record of it, when known), and its events, parsed by
// read (ReadCodexChild, or a cache before it).
func CodexChild(id string, a *CodexAgent, read func(path string, m CodexMeta) ([]proto.Event, error)) (proto.AgentInfo, []proto.Event, CodexMeta, error) {
	path := TranscriptPath("codex", id)
	if path == "" {
		return proto.AgentInfo{}, nil, CodexMeta{}, os.ErrNotExist
	}
	m, ok := ReadCodexMeta(path)
	if !ok || !m.Subagent {
		return proto.AgentInfo{}, nil, m, os.ErrNotExist
	}
	evs, err := read(path, m)
	ch := &codexChild{}
	ch.add(evs)
	var mod time.Time
	if fi, err := os.Stat(path); err == nil {
		mod = fi.ModTime()
	}
	agent := CodexAgent{ThreadID: id, Path: m.AgentPath}
	if a != nil {
		agent = *a
	}
	if s := codexModelOf(path, m); s != "" {
		agent.Model = s
	}
	return codexAgentInfo(agent, m, mod, ch.tools, ch.activity, ch.first), evs, m, err
}

// codexModelOf is the model the subagent's rollout at path last ran on,
// from its settings' records alone.
func codexModelOf(path string, m CodexMeta) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	p := &CodexParser{MinOrdinal: m.HistoryStart}
	for _, ln := range bytes.Split(b, []byte("\n")) {
		if bytes.Contains(ln, []byte(`"turn_context"`)) || bytes.Contains(ln, []byte(`"thread_settings_applied"`)) {
			p.Parse(ln)
		}
	}
	return p.state.Model
}

// ReadCodexChild parses the subagent's rollout at path, whose meta is m.
func ReadCodexChild(path string, m CodexMeta) ([]proto.Event, error) {
	return ReadCodexWith(path, &CodexParser{MinOrdinal: m.HistoryStart})
}

// noteSpawn keeps a spawn_agent call, open until its agent answers.
func (p *CodexParser) noteSpawn(call string) {
	if p.spawns == nil {
		p.spawns, p.open, p.agentCall = map[string]bool{}, map[string]bool{}, map[string]string{}
	}
	p.spawns[call], p.open[call] = true, true
}
