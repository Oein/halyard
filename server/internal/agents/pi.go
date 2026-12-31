package agents

import (
	"context"
	"encoding/json"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Pi (@mariozechner/pi-coding-agent) keeps a conversation as a JSONL file
// whose entries form a tree (docs/session-format.md in its package).

// Pi is pi's id in the catalog.
const Pi = "pi"

// PiTool gives a pi tool call the name and input Claude Code's same tool
// has, which the apps know how to show. Others stay as they are.
func PiTool(name string, input json.RawMessage) (string, json.RawMessage) {
	var in map[string]any
	if json.Unmarshal(input, &in) != nil || in == nil {
		return name, input
	}
	rename := func(from, to string) {
		if v, ok := in[from]; ok {
			delete(in, from)
			in[to] = v
		}
	}
	switch name {
	case "bash":
		name = "Bash"
	case "read", "write":
		name = strings.ToUpper(name[:1]) + name[1:]
		rename("path", "file_path")
	case "edit":
		rename("path", "file_path")
		edits, _ := in["edits"].([]any)
		if len(edits) == 0 {
			// The single replacement of older pi.
			edits = []any{map[string]any{"oldText": in["oldText"], "newText": in["newText"]}}
		}
		delete(in, "oldText")
		delete(in, "newText")
		var out []any
		for _, e := range edits {
			m, _ := e.(map[string]any)
			out = append(out, map[string]any{"old_string": m["oldText"], "new_string": m["newText"]})
		}
		if len(out) == 1 {
			name = "Edit"
			delete(in, "edits")
			for k, v := range out[0].(map[string]any) {
				in[k] = v
			}
		} else {
			name = "MultiEdit"
			in["edits"] = out
		}
	case "grep":
		name = "Grep"
	case "find":
		name = "Glob"
	default:
		return name, input
	}
	b, err := json.Marshal(in)
	if err != nil {
		return name, input
	}
	return name, b
}

// PiParser reads pi's session files.
type PiParser struct {
	seq int64
	// last is, by entry id, the UUID of the last event in the entry's chain:
	// what its children's events follow (claude.Active drops the branches
	// left behind by /tree).
	last map[string]string
}

type piContent struct {
	Type      string          `json:"type"`
	Text      string          `json:"text"`
	Thinking  string          `json:"thinking"`
	ID        string          `json:"id"`
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

// piContents reads a message's content: a string or a list of parts.
func piContents(raw json.RawMessage) []piContent {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []piContent{{Type: "text", Text: s}}
	}
	var c []piContent
	_ = json.Unmarshal(raw, &c)
	return c
}

func piText(cs []piContent) (text string, images int) {
	var parts []string
	for _, c := range cs {
		switch c.Type {
		case "text":
			parts = append(parts, c.Text)
		case "image":
			images++
		}
	}
	return strings.Join(parts, "\n"), images
}

func (p *PiParser) Parse(raw []byte) []proto.Event {
	var l struct {
		Type       string          `json:"type"`
		ID         string          `json:"id"`
		ParentID   string          `json:"parentId"`
		Timestamp  time.Time       `json:"timestamp"`
		Name       string          `json:"name"`    // session_info
		Summary    string          `json:"summary"` // compaction, branch_summary
		Content    json.RawMessage `json:"content"` // custom_message
		Display    bool            `json:"display"`
		CustomType string          `json:"customType"`
		Message    struct {
			Role         string          `json:"role"`
			Content      json.RawMessage `json:"content"`
			StopReason   string          `json:"stopReason"`
			ErrorMessage string          `json:"errorMessage"`
			ToolCallID   string          `json:"toolCallId"`
			IsError      bool            `json:"isError"`
			Command      string          `json:"command"`
			Output       string          `json:"output"`
			ExitCode     *int            `json:"exitCode"`
		} `json:"message"`
	}
	if json.Unmarshal(raw, &l) != nil || l.ID == "" || l.Type == "session" {
		return nil
	}
	if p.last == nil {
		p.last = map[string]string{}
	}
	prev := p.last[l.ParentID]
	var out []proto.Event
	emit := func(ev proto.Event) {
		p.seq++
		ev.Seq, ev.Time = p.seq, l.Timestamp
		ev.UUID, ev.Parent = l.ID, prev
		if n := len(out); n > 0 {
			ev.UUID = l.ID + "." + strconv.Itoa(n)
		}
		prev = ev.UUID
		out = append(out, ev)
	}
	m := l.Message
	switch {
	case l.Type == "session_info":
		if l.Name != "" {
			emit(proto.Event{Kind: proto.KindTitle, Text: l.Name})
		}
	case l.Type == "compaction":
		emit(proto.Event{Kind: proto.KindCompact})
		if l.Summary != "" {
			emit(proto.Event{Kind: proto.KindSummary, Text: l.Summary})
		}
	case l.Type == "branch_summary":
		emit(proto.Event{Kind: proto.KindSummary, Text: l.Summary})
	case l.Type == "custom_message" && l.Display:
		if text, _ := piText(piContents(l.Content)); text != "" {
			emit(proto.Event{Kind: proto.KindCommandOutput, Text: text})
		}
	case l.Type == "custom" && l.CustomType == "sailboat-rewind":
		// Shows nothing: it makes where the app rewound to the newest
		// entry, which claude.Active takes for where the conversation is.
		if prev == "" {
			prev = claude.BeforeStart
		}
		emit(proto.Event{Kind: proto.KindUnqueued})
	case l.Type != "message":
	case m.Role == "user":
		if text, images := piText(piContents(m.Content)); text != "" || images > 0 {
			emit(proto.Event{Kind: proto.KindUser, Text: text, Images: images})
		}
	case m.Role == "assistant":
		for _, c := range piContents(m.Content) {
			switch {
			case c.Type == "text" && strings.TrimSpace(c.Text) != "":
				emit(proto.Event{Kind: proto.KindAssistantText, Text: c.Text, MsgID: l.ID})
			case c.Type == "thinking" && strings.TrimSpace(c.Thinking) != "":
				emit(proto.Event{Kind: proto.KindThinking, Text: c.Thinking, MsgID: l.ID})
			case c.Type == "toolCall":
				name, input := PiTool(c.Name, c.Arguments)
				input, trunc := claude.ClipInput(input)
				emit(proto.Event{Kind: proto.KindToolUse, MsgID: l.ID, ToolUseID: c.ID, ToolName: name, Input: input, Truncated: trunc})
			}
		}
		switch m.StopReason {
		case "aborted":
			emit(proto.Event{Kind: proto.KindInterrupted, Text: "[Request interrupted by user]"})
		case "error":
			emit(proto.Event{Kind: proto.KindAssistantText, Text: "⚠️ " + m.ErrorMessage, MsgID: l.ID})
		}
	case m.Role == "toolResult":
		text, images := piText(piContents(m.Content))
		if images > 0 {
			text = strings.TrimPrefix(text+"\n[image]", "\n")
		}
		text, trunc := claude.ClipResult(text)
		emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: m.ToolCallID, Text: text, IsError: m.IsError, Truncated: trunc})
	case m.Role == "bashExecution":
		emit(proto.Event{Kind: proto.KindShell, Text: m.Command})
		text, trunc := claude.ClipResult(m.Output)
		emit(proto.Event{Kind: proto.KindShellOutput, Text: text, Truncated: trunc, IsError: m.ExitCode != nil && *m.ExitCode != 0})
	}
	// An entry that shows nothing passes its parent's chain on.
	p.last[l.ID] = prev
	return out
}

// piLevels are the thinking levels of a reasoning model pi does not tell
// more about ("xhigh" only some take).
var piLevels = []string{"off", "minimal", "low", "medium", "high"}

// piModels is what a running pi last told of its models, else what
// "pi --list-models" printed.
var piModels struct {
	sync.Mutex
	list    []proto.ModelChoice
	at      time.Time
	loading bool
}

const piModelsTTL = 5 * time.Minute

// SetPiModels keeps the models a running pi told.
func SetPiModels(list []proto.ModelChoice) {
	piModels.Lock()
	defer piModels.Unlock()
	piModels.list, piModels.at = list, time.Now()
}

// PiModels are the models pi can use. It does not wait for pi: a list gone
// stale is asked for again in the background (LoadPiModels waits).
func PiModels() []proto.ModelChoice {
	piModels.Lock()
	defer piModels.Unlock()
	if time.Since(piModels.at) > piModelsTTL && !piModels.loading {
		piModels.loading = true
		go LoadPiModels()
	}
	return piModels.list
}

// LoadPiModels asks pi for its models.
func LoadPiModels() {
	var list []proto.ModelChoice
	ok := false
	if a, found := Find(Pi); found && a.Path() != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		// pi prints the table on stderr.
		out, err := exec.CommandContext(ctx, a.Path(), "--list-models").CombinedOutput()
		if ok = err == nil; ok {
			list = parsePiModels(string(out))
		}
	}
	piModels.Lock()
	defer piModels.Unlock()
	piModels.loading, piModels.at = false, time.Now()
	if ok {
		piModels.list = list
	}
}

// parsePiModels reads the table "pi --list-models" prints: provider, model,
// context, max-out, thinking, images.
func parsePiModels(out string) []proto.ModelChoice {
	var list []proto.ModelChoice
	header := false
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		switch {
		case len(f) != 6:
		case f[0] == "provider" && f[1] == "model":
			header = true
		case header:
			m := proto.ModelChoice{ID: f[0] + "/" + f[1], Name: f[1], Description: f[0]}
			if f[4] == "yes" {
				m.Efforts = piLevels
			}
			list = append(list, m)
		}
	}
	return list
}

// piBuiltins are pi's own slash commands (dist/core/slash-commands.js);
// getCommands does not list them.
var piBuiltins = []proto.SlashCommand{
	{Name: "compact", Description: "Compact the session context", Hint: "[instructions]", IdleOnly: true},
	{Name: "new", Description: "Start a new session", IdleOnly: true},
	{Name: "name", Description: "Set the session's name", Hint: "<name>"},
	{Name: "model", Description: "Switch model", Hint: "[provider/id]", Terminal: true},
	{Name: "resume", Description: "Resume a different session", Terminal: true, IdleOnly: true},
	{Name: "tree", Description: "Navigate the session tree", Terminal: true, IdleOnly: true},
	{Name: "fork", Description: "Fork from a previous message", Terminal: true, IdleOnly: true},
	{Name: "clone", Description: "Duplicate the session here", IdleOnly: true},
	{Name: "session", Description: "Show session info and stats", Terminal: true},
	{Name: "settings", Description: "Open settings", Terminal: true},
	{Name: "scoped-models", Description: "Pick the models Ctrl+P cycles", Terminal: true},
	{Name: "login", Description: "Sign in to a provider", Terminal: true},
	{Name: "logout", Description: "Sign out of a provider", Terminal: true},
	{Name: "export", Description: "Export the session", Hint: "[path]", Terminal: true},
	{Name: "import", Description: "Resume a session from a JSONL file", Hint: "<path>", Terminal: true, IdleOnly: true},
	{Name: "share", Description: "Share the session as a secret gist", Terminal: true},
	{Name: "reload", Description: "Reload extensions, skills and prompts", IdleOnly: true},
	{Name: "hotkeys", Description: "Show keyboard shortcuts", Terminal: true},
	{Name: "changelog", Description: "Show the changelog", Terminal: true},
	{Name: "quit", Description: "Quit pi"},
}

// PiCommands are a pi session's slash commands: its own, then those a
// running pi told (its prompts, skills and extensions'), or, not running,
// the prompt templates on disk.
func PiCommands(cwd string, told []proto.SlashCommand) []proto.SlashCommand {
	out := append([]proto.SlashCommand{}, piBuiltins...)
	if told != nil {
		return append(out, told...)
	}
	root := homeDir("PI_CODING_AGENT_DIR", filepath.Join(".pi", "agent"))
	for _, d := range []struct{ dir, source string }{{filepath.Join(cwd, ".pi", "prompts"), "project"}, {filepath.Join(root, "prompts"), "user"}} {
		files, _ := filepath.Glob(filepath.Join(d.dir, "*.md"))
		for _, f := range files {
			out = append(out, proto.SlashCommand{Name: strings.TrimSuffix(filepath.Base(f), ".md"), Source: d.source})
		}
	}
	return out
}

// piTranscript is the file of pi's session id, or "".
func piTranscript(id string) string {
	if strings.ContainsAny(id, `*?[\/`) {
		return ""
	}
	root := homeDir("PI_CODING_AGENT_DIR", filepath.Join(".pi", "agent"))
	m, _ := filepath.Glob(filepath.Join(root, "sessions", "*", "*_"+id+".jsonl"))
	if len(m) == 0 {
		return ""
	}
	return m[len(m)-1]
}
