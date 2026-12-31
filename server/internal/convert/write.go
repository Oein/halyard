package convert

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
)

// File is a session file written for a target agent.
type File struct {
	// ID is the agent's id for the conversation, to resume it by.
	ID   string
	Path string
}

// Targets are the agents Write can write for.
func Targets(agent string) bool {
	return agent == agents.Claude || agent == "codex" || agent == agents.Pi
}

// Options say where the converted conversation is to be resumed.
type Options struct {
	Cwd   string
	Title string
	// ID is the session id to use for Claude Code; the others get their own.
	ID  string
	Now time.Time
}

// Write writes c as a new session file of agent target, where that agent
// looks for its own.
func Write(target string, c Conversation, o Options) (File, error) {
	if o.Now.IsZero() {
		o.Now = time.Now()
	}
	switch target {
	case agents.Claude:
		return writeClaude(c, o)
	case "codex":
		return writeCodex(c, o)
	case agents.Pi:
		return writePi(c, o)
	}
	return File{}, fmt.Errorf("%s(으)로는 대화를 변환할 수 없습니다", target)
}

// lines gathers a JSONL file.
type lines struct {
	buf bytes.Buffer
	err error
}

func (l *lines) add(v any) {
	b, err := json.Marshal(v)
	if err != nil {
		l.err = err
		return
	}
	l.buf.Write(b)
	l.buf.WriteByte('\n')
}

// save writes the lines to a new file: never over an existing one.
func (l *lines) save(path string) error {
	if l.err != nil {
		return l.err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(l.buf.Bytes())
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(path)
	}
	return err
}

func stamp(t, fallback time.Time) string {
	if t.IsZero() {
		t = fallback
	}
	return t.UTC().Format("2006-01-02T15:04:05.000Z")
}

func callID(prefix string) string { return prefix + strings.ReplaceAll(uuid.NewString(), "-", "")[:24] }

// input reads a call's input as an object.
func input(c call) map[string]any {
	var in map[string]any
	_ = json.Unmarshal(c.input, &in)
	return in
}

// pick keeps the keys of in that are listed, and tells whether the required
// ones are all there as strings.
func pick(in map[string]any, required []string, optional ...string) (map[string]any, bool) {
	out := map[string]any{}
	for _, k := range required {
		v, ok := in[k].(string)
		if !ok {
			return nil, false
		}
		out[k] = v
	}
	for _, k := range optional {
		if v, ok := in[k]; ok && v != nil {
			out[k] = v
		}
	}
	return out, true
}

func native(c call, name string, args map[string]any) (call, bool) {
	b, err := json.Marshal(args)
	if err != nil {
		return call{}, false
	}
	c.name, c.input = name, b
	return c, true
}

// claudeTool maps a call to Claude Code's tools. Event names are already
// Claude Code's where the source's parser knows the tool.
func claudeTool(c call) (call, bool) {
	in := input(c)
	var args map[string]any
	var ok bool
	switch c.name {
	case "Bash":
		args, ok = pick(in, []string{"command"}, "description")
	case "Read":
		args, ok = pick(in, []string{"file_path"}, "offset", "limit")
	case "Write":
		args, ok = pick(in, []string{"file_path", "content"})
	case "Edit":
		args, ok = pick(in, []string{"file_path", "old_string", "new_string"}, "replace_all")
	case "Grep":
		args, ok = pick(in, []string{"pattern"}, "path", "glob")
	case "Glob":
		args, ok = pick(in, []string{"pattern"}, "path")
	}
	if !ok {
		return call{}, false
	}
	c.id = callID("toolu_")
	return native(c, c.name, args)
}

// claudeModel marks entries no model of Claude's wrote: Claude Code does not
// take the model to resume with from them.
const claudeModel = "<synthetic>"

func writeClaude(c Conversation, o Options) (File, error) {
	id := o.ID
	if id == "" {
		id = uuid.NewString()
	}
	var l lines
	var parent any
	add := func(typ string, at time.Time, message any) {
		u := uuid.NewString()
		l.add(map[string]any{
			"parentUuid": parent, "isSidechain": false, "type": typ, "uuid": u, "timestamp": stamp(at, o.Now),
			"userType": "external", "entrypoint": "cli", "cwd": o.Cwd, "sessionId": id, "version": "2.1.0",
			"message": message,
		})
		parent = u
	}
	for _, t := range c.turns(claudeTool, false) {
		if t.parts == nil {
			add("user", t.at, map[string]any{"role": "user", "content": t.user})
			continue
		}
		var content, results []any
		stop := "end_turn"
		for _, p := range t.parts {
			if p.kind != kindTool {
				content = append(content, map[string]any{"type": "text", "text": p.text})
				continue
			}
			stop = "tool_use"
			content = append(content, map[string]any{"type": "tool_use", "id": p.call.id, "name": p.call.name, "input": p.call.input})
			results = append(results, map[string]any{"type": "tool_result", "tool_use_id": p.call.id, "content": p.call.result, "is_error": p.call.isError})
		}
		add("assistant", t.at, map[string]any{
			"id": callID("msg_"), "type": "message", "role": "assistant", "model": claudeModel, "content": content,
			"stop_reason": stop, "stop_sequence": nil, "usage": map[string]any{"input_tokens": 0, "output_tokens": 0},
		})
		if results != nil {
			add("user", t.at, map[string]any{"role": "user", "content": results})
		}
	}
	if o.Title != "" {
		l.add(map[string]any{"type": "ai-title", "aiTitle": o.Title, "sessionId": id})
	}
	path := claude.TranscriptPath(o.Cwd, id)
	return File{ID: id, Path: path}, l.save(path)
}

// codexTool maps a call to Codex's one tool every model of it knows.
func codexTool(c call) (call, bool) {
	if c.name != "Bash" {
		return call{}, false
	}
	cmd, ok := input(c)["command"].(string)
	if !ok {
		return call{}, false
	}
	c.id = callID("call_")
	return native(c, "exec_command", map[string]any{"cmd": cmd})
}

func agentHome(env string, def ...string) (string, error) {
	if d := os.Getenv(env); d != "" {
		return d, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(append([]string{home}, def...)...), nil
}

var codexProviderLine = regexp.MustCompile(`^model_provider\s*=\s*["']([^"']+)["']`)

// codexProvider is the model provider Codex's config picks. A thread has to
// name one that is configured to be resumed.
func codexProvider(home string) string {
	b, _ := os.ReadFile(filepath.Join(home, "config.toml"))
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "[") {
			break // the top level ends at the first table
		}
		if m := codexProviderLine.FindStringSubmatch(line); m != nil {
			return m[1]
		}
	}
	return "openai"
}

// writeCodex writes a rollout in Codex's "legacy" history mode: the
// response items are what the model is sent, the events what Codex's own
// screen shows of them.
func writeCodex(c Conversation, o Options) (File, error) {
	home, err := agentHome("CODEX_HOME", ".codex")
	if err != nil {
		return File{}, err
	}
	u, err := uuid.NewV7()
	if err != nil {
		return File{}, err
	}
	id := u.String()
	var l lines
	ordinal := 0
	add := func(typ string, at time.Time, payload map[string]any) {
		l.add(map[string]any{"timestamp": stamp(at, o.Now), "ordinal": ordinal, "type": typ, "payload": payload})
		ordinal++
	}
	add("session_meta", o.Now, map[string]any{
		"id": id, "session_id": id, "timestamp": stamp(o.Now, o.Now), "cwd": o.Cwd,
		"originator": agents.ConvertedOriginator, "cli_version": "0.179.0", "source": "cli", "thread_source": "user",
		"model_provider": codexProvider(home),
	})
	message := func(at time.Time, role, typ, text string) {
		add("response_item", at, map[string]any{"type": "message", "role": role, "content": []any{map[string]any{"type": typ, "text": text}}})
	}
	turn := ""
	var last time.Time
	complete := func() {
		if turn != "" {
			add("event_msg", last, map[string]any{"type": "task_complete", "turn_id": turn})
			turn = ""
		}
	}
	for _, t := range c.turns(codexTool, false) {
		last = t.at
		if t.parts == nil {
			complete()
			turn = uuid.NewString()
			add("event_msg", t.at, map[string]any{"type": "task_started", "turn_id": turn})
			message(t.at, "user", "input_text", t.user)
			add("event_msg", t.at, map[string]any{"type": "user_message", "message": t.user, "images": []any{}})
			continue
		}
		var outputs []*call
		for _, p := range t.parts {
			if p.kind != kindTool {
				message(t.at, "assistant", "output_text", p.text)
				add("event_msg", t.at, map[string]any{"type": "agent_message", "message": p.text})
				continue
			}
			add("response_item", t.at, map[string]any{"type": "function_call", "name": p.call.name, "arguments": string(p.call.input), "call_id": p.call.id})
			outputs = append(outputs, p.call)
		}
		for _, c := range outputs {
			out := c.result
			if c.isError {
				out = "Error:\n" + out
			}
			add("response_item", t.at, map[string]any{"type": "function_call_output", "call_id": c.id, "output": out})
		}
	}
	complete()
	local := o.Now.Local()
	path := filepath.Join(home, "sessions", local.Format("2006"), local.Format("01"), local.Format("02"),
		"rollout-"+local.Format("2006-01-02T15-04-05")+"-"+id+".jsonl")
	return File{ID: id, Path: path}, l.save(path)
}

// piTool maps a call to pi's tools: the reverse of agents.PiTool.
func piTool(c call) (call, bool) {
	in := input(c)
	rename := func(args map[string]any) map[string]any {
		if v, ok := args["file_path"]; ok {
			delete(args, "file_path")
			args["path"] = v
		}
		return args
	}
	var name string
	var args map[string]any
	var ok bool
	switch c.name {
	case "Bash":
		name = "bash"
		args, ok = pick(in, []string{"command"})
	case "Read":
		name = "read"
		args, ok = pick(in, []string{"file_path"}, "offset", "limit")
	case "Write":
		name = "write"
		args, ok = pick(in, []string{"file_path", "content"})
	case "Edit", "MultiEdit":
		name = "edit"
		edits := []any{in}
		if c.name == "MultiEdit" {
			edits, _ = in["edits"].([]any)
		}
		var out []any
		for _, e := range edits {
			m, _ := e.(map[string]any)
			before, a := m["old_string"].(string)
			after, b := m["new_string"].(string)
			if !a || !b || m["replace_all"] == true {
				return call{}, false
			}
			out = append(out, map[string]any{"oldText": before, "newText": after})
		}
		path, has := in["file_path"].(string)
		args, ok = map[string]any{"path": path, "edits": out}, has && len(out) > 0
	case "Grep":
		name = "grep"
		args, ok = pick(in, []string{"pattern"}, "path", "glob")
	case "Glob":
		name = "find"
		args, ok = pick(in, []string{"pattern"}, "path")
	}
	if !ok {
		return call{}, false
	}
	c.id = callID("call_")
	return native(c, name, rename(args))
}

// piDefaultModel is the model pi starts new conversations with, when its
// settings name one.
func piDefaultModel(home string) (provider, model string) {
	var s struct {
		Provider string `json:"defaultProvider"`
		Model    string `json:"defaultModel"`
	}
	b, err := os.ReadFile(filepath.Join(home, "settings.json"))
	if err != nil || json.Unmarshal(b, &s) != nil {
		return "", ""
	}
	return s.Provider, s.Model
}

func writePi(c Conversation, o Options) (File, error) {
	home, err := agentHome("PI_CODING_AGENT_DIR", ".pi", "agent")
	if err != nil {
		return File{}, err
	}
	u, err := uuid.NewV7()
	if err != nil {
		return File{}, err
	}
	id := u.String()
	var l lines
	l.add(map[string]any{"type": "session", "version": 3, "id": id, "timestamp": stamp(o.Now, o.Now), "cwd": o.Cwd})
	var parent any
	add := func(typ string, at time.Time, entry map[string]any) {
		eid := strings.ReplaceAll(uuid.NewString(), "-", "")[:8]
		entry["type"], entry["id"], entry["parentId"], entry["timestamp"] = typ, eid, parent, stamp(at, o.Now)
		l.add(entry)
		parent = eid
	}
	message := func(at time.Time, m map[string]any) {
		if at.IsZero() {
			at = o.Now
		}
		m["timestamp"] = at.UnixMilli()
		add("message", at, map[string]any{"message": m})
	}
	text := func(s string) []any { return []any{map[string]any{"type": "text", "text": s}} }
	zero := map[string]any{"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0}
	for _, t := range c.turns(piTool, true) {
		if t.parts == nil {
			message(t.at, map[string]any{"role": "user", "content": text(t.user)})
			continue
		}
		var content []any
		var calls []*call
		stop := "stop"
		for _, p := range t.parts {
			switch p.kind {
			case kindThinking:
				content = append(content, map[string]any{"type": "thinking", "thinking": p.text})
			case kindText:
				content = append(content, map[string]any{"type": "text", "text": p.text})
			case kindTool:
				stop = "toolUse"
				calls = append(calls, p.call)
				content = append(content, map[string]any{"type": "toolCall", "id": p.call.id, "name": p.call.name, "arguments": p.call.input})
			}
		}
		message(t.at, map[string]any{
			"role": "assistant", "content": content, "api": "converted", "provider": "converted", "model": "converted",
			"usage":      map[string]any{"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 0, "cost": zero},
			"stopReason": stop,
		})
		for _, c := range calls {
			message(t.at, map[string]any{"role": "toolResult", "toolCallId": c.id, "toolName": c.name, "content": text(c.result), "isError": c.isError})
		}
	}
	// pi resumes on the model of the last reply, which is none of its own
	// here: the default one is named after it, so that pi takes that.
	if provider, model := piDefaultModel(home); provider != "" && model != "" {
		add("model_change", o.Now, map[string]any{"provider": provider, "modelId": model})
	}
	if o.Title != "" {
		add("session_info", o.Now, map[string]any{"name": o.Title})
	}
	dir := "--" + strings.NewReplacer("/", "-", `\`, "-", ":", "-").Replace(strings.TrimLeft(o.Cwd, `/\`)) + "--"
	name := strings.NewReplacer(":", "-", ".", "-").Replace(stamp(o.Now, o.Now)) + "_" + id + ".jsonl"
	path := filepath.Join(home, "sessions", dir, name)
	return File{ID: id, Path: path}, l.save(path)
}
