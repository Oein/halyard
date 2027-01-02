package claude

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"html"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"remotecl/server/internal/proto"
)

// Limits that keep a single event small enough for a phone to render.
const (
	maxResultText = 32 << 10 // tool_result text
	maxInputStr   = 16 << 10 // any one string inside a tool_use input
)

// ProjectsRoot is where Claude Code keeps transcripts.
func ProjectsRoot() string {
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		return filepath.Join(d, "projects")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".claude", "projects")
}

var nonAlnum = regexp.MustCompile(`[^A-Za-z0-9]`)

// ProjectKey is the directory name Claude Code uses for a working
// directory: every character other than a letter or digit becomes '-'.
func ProjectKey(cwd string) string { return nonAlnum.ReplaceAllString(cwd, "-") }

// TranscriptPath is where Claude Code writes session id's transcript when
// it runs in cwd.
func TranscriptPath(cwd, id string) string {
	return filepath.Join(ProjectsRoot(), ProjectKey(cwd), id+".jsonl")
}

// FindTranscript is where session id's transcript is. Claude Code keeps it
// under the folder the session began in, which may not be cwd any more;
// when it is not under cwd, any project folder holding it will do (the
// most recently written, if several). With none, it is TranscriptPath.
func FindTranscript(cwd, id string) string {
	path := TranscriptPath(cwd, id)
	if _, err := os.Stat(path); err == nil || id == "" {
		return path
	}
	matches, _ := filepath.Glob(filepath.Join(ProjectsRoot(), "*", id+".jsonl"))
	var newest time.Time
	for _, m := range matches {
		if fi, err := os.Stat(m); err == nil && fi.ModTime().After(newest) {
			path, newest = m, fi.ModTime()
		}
	}
	return path
}

// TranscriptCwd is the folder a transcript's session began in, read from
// its first line that has one.
func TranscriptCwd(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	r := bufio.NewReaderSize(f, 1<<20)
	for range 200 {
		line, err := r.ReadBytes('\n')
		var v struct {
			Cwd string `json:"cwd"`
		}
		if json.Unmarshal(line, &v) == nil && v.Cwd != "" {
			return v.Cwd
		}
		if err != nil {
			return ""
		}
	}
	return ""
}

// Parser turns transcript lines into timeline events. It keeps the little
// state needed to number events and drop repeated titles.
type Parser struct {
	seq       int64
	lastTitle string
	queue     []queued // Claude Code's input queue, oldest first
	// nearest maps every entry seen to itself if it gave events, else to
	// the nearest entry before it that did ("" at the start).
	nearest map[string]string
}

// queued is a message waiting in Claude Code's input queue. Only what the
// user typed is shown; task notifications queue up too.
type queued struct {
	text  string
	shown bool
}

// line is the subset of a transcript entry the parser reads.
type line struct {
	UUID          string          `json:"uuid"`
	ParentUUID    string          `json:"parentUuid"`
	LogicalParent string          `json:"logicalParentUuid"` // across a compaction
	Type          string          `json:"type"`
	Subtype       string          `json:"subtype"`
	IsSidechain   bool            `json:"isSidechain"`
	IsMeta        bool            `json:"isMeta"`
	IsSummary     bool            `json:"isCompactSummary"`
	Timestamp     time.Time       `json:"timestamp"`
	AITitle       string          `json:"aiTitle"`
	Summary       string          `json:"summary"`
	Content       json.RawMessage `json:"content"`
	Message       json.RawMessage `json:"message"`
	Operation     string          `json:"operation"`
	Attachment    *attachment     `json:"attachment"`
	ToolUseResult json.RawMessage `json:"toolUseResult"` // a tool_result line's structured result
}

type attachment struct {
	Type        string          `json:"type"`
	Prompt      json.RawMessage `json:"prompt"`
	CommandMode string          `json:"commandMode"`
	Origin      *struct {
		Kind string `json:"kind"`
	} `json:"origin"`
	// goal_status
	Condition  string `json:"condition"`
	Met        bool   `json:"met"`
	Failed     bool   `json:"failed"`
	Sentinel   bool   `json:"sentinel"` // set (not met) or cleared (met) by the user
	Reason     string `json:"reason"`
	Iterations int    `json:"iterations"`
	DurationMs int64  `json:"durationMs"`
}

type message struct {
	ID      string          `json:"id"`
	Role    string          `json:"role"`
	Content json.RawMessage `json:"content"`
}

type block struct {
	Type      string          `json:"type"`
	Text      string          `json:"text"`
	Thinking  string          `json:"thinking"`
	ID        string          `json:"id"`
	Name      string          `json:"name"`
	Input     json.RawMessage `json:"input"`
	ToolUseID string          `json:"tool_use_id"`
	Content   json.RawMessage `json:"content"`
	IsError   bool            `json:"is_error"`
}

var (
	commandName   = regexp.MustCompile(`(?s)<command-name>(.*?)</command-name>`)
	commandArgs   = regexp.MustCompile(`(?s)<command-args>(.*?)</command-args>`)
	commandStdout = regexp.MustCompile(`(?s)<local-command-stdout>(.*?)</local-command-stdout>`)
	// /effort's answer: "Ultracode on (this session only): …", "Ultracode off. …".
	ultracodeSaid = regexp.MustCompile(`^Ultracode (on|off)\b`)
	bashInput     = regexp.MustCompile(`(?s)^\s*<bash-input>(.*?)</bash-input>`)
	bashStdout    = regexp.MustCompile(`(?s)<bash-stdout>(.*?)</bash-stdout>`)
	bashStderr    = regexp.MustCompile(`(?s)<bash-stderr>(.*?)</bash-stderr>`)
	taskNote      = regexp.MustCompile(`(?s)^\s*<task-notification>(.*?)</task-notification>`)
	taskSummary   = regexp.MustCompile(`(?s)<summary>(.*?)</summary>`)
	taskStatus    = regexp.MustCompile(`(?s)<status>(.*?)</status>`)
	taskID        = regexp.MustCompile(`(?s)<task-id>(.*?)</task-id>`)
	taskToolUse   = regexp.MustCompile(`(?s)<tool-use-id>(.*?)</tool-use-id>`)
	taskOutput    = regexp.MustCompile(`(?s)<output-file>(.*?)</output-file>`)
	taskEvent     = regexp.MustCompile(`(?s)<event>(.*?)</event>`)
	ansi          = regexp.MustCompile(`\x1b\[[0-9;?]*[ -/]*[@-~]`)
)

// link records l in the chain of entries and returns the nearest entry
// before it that gave events: "" at the start of the conversation, "?"
// when its parent is not in this transcript.
func (p *Parser) link(l line) string {
	if l.UUID == "" {
		return ""
	}
	if p.nearest == nil {
		p.nearest = map[string]string{}
	}
	up := l.ParentUUID
	if up == "" {
		up = l.LogicalParent
	}
	parent := ""
	if up != "" {
		var ok bool
		if parent, ok = p.nearest[up]; !ok {
			parent = "?"
		}
	}
	p.nearest[l.UUID] = parent // until it turns out to give events
	return parent
}

// Parse converts one transcript line. Lines it does not understand yield
// nothing: the format is Claude Code's private one and grows new entry
// types often.
func (p *Parser) Parse(raw []byte) []proto.Event {
	var l line
	if err := json.Unmarshal(raw, &l); err != nil {
		return nil
	}
	var out []proto.Event
	parent := p.link(l)
	emit := func(e proto.Event) {
		p.seq++
		e.Seq = p.seq
		e.Time = l.Timestamp
		e.Sidechain = l.IsSidechain
		e.UUID, e.Parent = l.UUID, parent
		out = append(out, e)
	}
	defer func() {
		if l.UUID != "" && len(out) > 0 {
			p.nearest[l.UUID] = l.UUID
		}
	}()
	switch l.Type {
	case "ai-title", "summary":
		t := l.AITitle
		if t == "" {
			t = l.Summary
		}
		if t != "" && t != p.lastTitle {
			p.lastTitle = t
			emit(proto.Event{Kind: proto.KindTitle, Text: t})
		}
	case "system":
		switch l.Subtype {
		case "compact_boundary":
			emit(proto.Event{Kind: proto.KindCompact})
		case "local_command":
			// A slash command, or its output.
			var text string
			if json.Unmarshal(l.Content, &text) == nil {
				l.IsMeta = false
				p.parseUserText(l, text, 0, emit)
			}
		}
	case "queue-operation":
		p.parseQueue(l, emit)
	case "attachment":
		// A queued message Claude took in the middle of a turn.
		a := l.Attachment
		if a != nil && a.Type == "queued_command" && a.CommandMode == "prompt" && (a.Origin == nil || a.Origin.Kind == "human") {
			p.parseUser(l, message{Content: a.Prompt}, emit)
		}
		// Claude Code's notice that a background task ended, delivered in
		// the middle of a turn instead of as a user line.
		if a != nil && a.Type == "queued_command" && a.CommandMode == "task-notification" {
			p.parseUser(l, message{Content: a.Prompt}, emit)
		}
		if a != nil && a.Type == "goal_status" && a.Condition != "" {
			emit(goalEvent(a))
		}
		// Ultracode turned on (by /effort ultracode on, or the keyword's
		// standing opt-in) and off: Claude Code notes each in the transcript.
		if a != nil && (a.Type == "ultra_effort_enter" || a.Type == "ultra_effort_exit") {
			on := "off"
			if a.Type == "ultra_effort_enter" {
				on = "on"
			}
			emit(proto.Event{Kind: proto.KindUltracode, Text: on})
		}
	case "user":
		var m message
		if json.Unmarshal(l.Message, &m) != nil {
			return nil
		}
		p.parseUser(l, m, emit)
	case "assistant":
		var m message
		if json.Unmarshal(l.Message, &m) != nil {
			return nil
		}
		var blocks []block
		if json.Unmarshal(m.Content, &blocks) != nil {
			return nil
		}
		for _, b := range blocks {
			switch b.Type {
			case "text":
				if strings.TrimSpace(b.Text) != "" {
					emit(proto.Event{Kind: proto.KindAssistantText, MsgID: m.ID, Text: b.Text})
				}
			case "thinking":
				// Thinking is often redacted to an empty string with only a
				// signature; there is nothing to show then.
				if strings.TrimSpace(b.Thinking) != "" {
					emit(proto.Event{Kind: proto.KindThinking, MsgID: m.ID, Text: b.Thinking})
				}
			case "tool_use":
				in, trunc := truncateInput(b.Input)
				emit(proto.Event{Kind: proto.KindToolUse, MsgID: m.ID, ToolUseID: b.ID, ToolName: b.Name, Input: in, Truncated: trunc})
			}
		}
	}
	return out
}

func goalEvent(a *attachment) proto.Event {
	g := proto.GoalStatus{Reason: a.Reason, Iterations: a.Iterations, DurationMs: a.DurationMs}
	switch {
	case a.Sentinel && a.Met:
		g.Status = proto.GoalCleared
	case a.Sentinel:
		g.Status = proto.GoalSet
	case a.Failed:
		g.Status = proto.GoalFailed
	case a.Met:
		g.Status = proto.GoalMet
	default:
		g.Status = proto.GoalChecked
	}
	in, _ := json.Marshal(g)
	return proto.Event{Kind: proto.KindGoal, Text: a.Condition, Input: in}
}

func (p *Parser) parseUser(l line, m message, emit func(proto.Event)) {
	// A plain string is something the user typed, or a slash command and
	// its output, which Claude Code records as tagged pseudo-messages.
	var s string
	if json.Unmarshal(m.Content, &s) == nil {
		p.parseUserText(l, s, 0, emit)
		return
	}
	var blocks []block
	if json.Unmarshal(m.Content, &blocks) != nil {
		return
	}
	var texts []string
	images := 0
	for _, b := range blocks {
		switch b.Type {
		case "text":
			texts = append(texts, b.Text)
		case "image":
			images++
		case "tool_result":
			text, isErr := resultText(b.Content)
			trunc := false
			if len(text) > maxResultText {
				text, trunc = cut(text, maxResultText), true
			}
			emit(proto.Event{Kind: proto.KindToolResult, ToolUseID: b.ToolUseID, Text: text, Input: backgrounded(l.ToolUseResult), IsError: b.IsError || isErr, Truncated: trunc})
		}
	}
	if len(texts) > 0 || images > 0 {
		p.parseUserText(l, strings.Join(texts, "\n"), images, emit)
	}
}

// bgTask is a tool_result's Input when its command went to the background.
type bgTask struct {
	ID         string `json:"backgroundTaskId"`
	OutputFile string `json:"backgroundOutputPath,omitempty"`
}

// backgrounded reads that from a toolUseResult, whatever the result's text
// says: Claude Code words the move differently for each reason, and a long
// output is cut before the notice at its end.
func backgrounded(result json.RawMessage) json.RawMessage {
	var t bgTask
	if json.Unmarshal(result, &t) != nil || t.ID == "" {
		return nil
	}
	b, _ := json.Marshal(t)
	return b
}

func (p *Parser) parseQueue(l line, emit func(proto.Event)) {
	var text string
	_ = json.Unmarshal(l.Content, &text)
	switch l.Operation {
	case "enqueue":
		shown := strings.TrimSpace(text) != "" && !strings.HasPrefix(text, "<")
		p.queue = append(p.queue, queued{text, shown})
		if shown {
			emit(proto.Event{Kind: proto.KindQueued, Text: text})
		}
	case "popAll":
		// Every queued message back in the input (Esc, or the up arrow).
		for _, q := range p.queue {
			if q.shown {
				emit(proto.Event{Kind: proto.KindUnqueued, Text: q.text, Input: proto.PoppedAll})
			}
		}
		p.queue = nil
	case "dequeue", "remove":
		i := 0
		if l.Operation == "remove" {
			i = slices.IndexFunc(p.queue, func(q queued) bool { return q.text == text })
		}
		if i < 0 || i >= len(p.queue) {
			return
		}
		q := p.queue[i]
		p.queue = slices.Delete(p.queue, i, i+1)
		if q.shown {
			emit(proto.Event{Kind: proto.KindUnqueued, Text: q.text})
		}
	}
}

// absorbQueued takes out of the queue what a prompt carries: Claude Code
// can send queued messages along with the next prompt, recording neither
// a dequeue nor a remove, and they stayed "queued" in the app for good.
func (p *Parser) absorbQueued(prompt string, emit func(proto.Event)) {
	for i := 0; i < len(p.queue); {
		q := p.queue[i]
		t := strings.TrimSpace(q.text)
		if t != "" && strings.Contains(prompt, t) {
			p.queue = slices.Delete(p.queue, i, i+1)
			if q.shown {
				emit(proto.Event{Kind: proto.KindUnqueued, Text: q.text})
			}
			continue
		}
		i++
	}
}

func (p *Parser) parseUserText(l line, s string, images int, emit func(proto.Event)) {
	switch {
	case strings.HasPrefix(s, "[Request interrupted"):
		emit(proto.Event{Kind: proto.KindInterrupted, Text: strings.Trim(s, "[]")})
	case commandName.MatchString(s):
		name := strings.TrimSpace(commandName.FindStringSubmatch(s)[1])
		if a := commandArgs.FindStringSubmatch(s); a != nil && strings.TrimSpace(a[1]) != "" {
			name += " " + strings.TrimSpace(a[1])
		}
		emit(proto.Event{Kind: proto.KindCommand, Text: name})
	case commandStdout.MatchString(s):
		out := strings.TrimSpace(ansi.ReplaceAllString(commandStdout.FindStringSubmatch(s)[1], ""))
		if out != "" {
			emit(proto.Event{Kind: proto.KindCommandOutput, Text: cut(out, maxResultText)})
		}
		// /effort ultracode on|off says so at once; the transcript's
		// ultra_effort_enter/exit only comes with the next turn.
		if m := ultracodeSaid.FindStringSubmatch(out); m != nil {
			emit(proto.Event{Kind: proto.KindUltracode, Text: strings.ToLower(m[1])})
		}
	case taskNote.MatchString(s):
		// Claude Code telling Claude that a background command, monitor or
		// agent finished, or that a monitor saw an event; shown as a note
		// rather than as something the user said.
		body := taskNote.FindStringSubmatch(s)[1]
		tag := func(re *regexp.Regexp) string {
			if m := re.FindStringSubmatch(body); m != nil {
				return strings.TrimSpace(html.UnescapeString(m[1]))
			}
			return ""
		}
		n := proto.TaskNote{TaskID: tag(taskID), Status: tag(taskStatus), Event: tag(taskEvent), OutputFile: tag(taskOutput)}
		text := tag(taskSummary)
		if text == "" {
			text = "백그라운드 작업 " + n.Status
		}
		if n.Event != "" {
			text += " · " + firstLine(n.Event, 200)
		}
		in, _ := json.Marshal(n)
		emit(proto.Event{Kind: proto.KindTask, Text: text, ToolUseID: tag(taskToolUse), Input: in, IsError: n.Status == "failed" || n.Status == "killed"})
	case l.IsSummary:
		emit(proto.Event{Kind: proto.KindSummary, Text: s})
	case bashInput.MatchString(s):
		emit(proto.Event{Kind: proto.KindShell, Text: strings.TrimSpace(bashInput.FindStringSubmatch(s)[1])})
	case bashStdout.MatchString(s) || bashStderr.MatchString(s):
		// Claude Code escapes the output as HTML.
		tag := func(re *regexp.Regexp) string {
			if m := re.FindStringSubmatch(s); m != nil {
				return strings.TrimSpace(ansi.ReplaceAllString(html.UnescapeString(m[1]), ""))
			}
			return ""
		}
		out, errOut := tag(bashStdout), tag(bashStderr)
		text := strings.TrimSpace(out + "\n" + errOut)
		emit(proto.Event{Kind: proto.KindShellOutput, Text: cut(text, maxResultText)})
	case l.IsMeta:
		// Context Claude Code injects for the model, not something the
		// user said.
	case strings.HasPrefix(s, "<local-command-caveat>"), strings.HasPrefix(s, "<system-reminder>"):
	default:
		if strings.TrimSpace(s) != "" || images > 0 {
			emit(proto.Event{Kind: proto.KindUser, Text: s, Images: images})
			p.absorbQueued(s, emit)
		}
	}
}

// resultText flattens a tool_result's content, which is either a string or
// a list of text and image blocks.
func resultText(raw json.RawMessage) (string, bool) {
	if len(raw) == 0 {
		return "", false
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s, false
	}
	var blocks []block
	if json.Unmarshal(raw, &blocks) != nil {
		return string(raw), false
	}
	var parts []string
	for _, b := range blocks {
		switch b.Type {
		case "text":
			parts = append(parts, b.Text)
		case "image":
			parts = append(parts, "[image]")
		}
	}
	return strings.Join(parts, "\n"), false
}

// truncateInput shortens long strings inside a tool input (a Write's file
// content, say) while keeping its shape, so clients can still render it.
func truncateInput(raw json.RawMessage) (json.RawMessage, bool) {
	if len(raw) <= maxInputStr {
		return raw, false
	}
	var v any
	if json.Unmarshal(raw, &v) != nil {
		return raw, false
	}
	trunc := false
	var walk func(any) any
	walk = func(v any) any {
		switch t := v.(type) {
		case string:
			if len(t) > maxInputStr {
				trunc = true
				return cut(t, maxInputStr) + "\n… (truncated)"
			}
		case map[string]any:
			for k, x := range t {
				t[k] = walk(x)
			}
		case []any:
			for i, x := range t {
				t[i] = walk(x)
			}
		}
		return v
	}
	v = walk(v)
	b, _ := json.Marshal(v)
	return b, trunc
}

// cut shortens s to at most n bytes without splitting a UTF-8 sequence.
func cut(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

// LineParser turns transcript lines into events, numbering them from 1;
// a fresh one for each read of a file.
type LineParser interface {
	Parse(raw []byte) []proto.Event
}

// ReadAll parses a whole transcript file.
func ReadAll(path string) ([]proto.Event, error) { return ReadAllWith(path, &Parser{}) }

// ReadAllWith parses a whole transcript file with p (another agent's
// format).
func ReadAllWith(path string, p LineParser) ([]proto.Event, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return ReadEvents(f, p)
}

// ReadEvents parses JSONL without copying each line out of the read buffer.
func ReadEvents(src io.Reader, p LineParser) ([]proto.Event, error) {
	var out []proto.Event
	r := bufio.NewReaderSize(src, 1<<20)
	for {
		ln, err := r.ReadSlice('\n')
		if errors.Is(err, bufio.ErrBufferFull) {
			long := append([]byte(nil), ln...)
			for errors.Is(err, bufio.ErrBufferFull) {
				ln, err = r.ReadSlice('\n')
				long = append(long, ln...)
			}
			ln = long
		}
		if len(bytes.TrimSpace(ln)) > 0 && (err == nil || errors.Is(err, io.EOF)) {
			out = append(out, p.Parse(ln)...)
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return out, nil
			}
			return out, err
		}
	}
}

// Tail follows a transcript, calling fn with the events of each complete
// line, until ctx ends. It waits for the file to appear, and starts from
// the beginning so event numbering matches ReadAll.
func Tail(ctx context.Context, path string, fn func([]proto.Event)) error {
	return TailWith(ctx, path, &Parser{}, fn)
}

// TailWith follows a transcript as Tail does, parsing it with p. When p
// has TakeChanged, fn is also called, with no events, after lines that
// changed only the state p keeps.
func TailWith(ctx context.Context, path string, p LineParser, fn func([]proto.Event)) error {
	return TailWithPrefix(ctx, nil, path, p, fn)
}

// TailWithPrefix is TailWith with prefix's lines read first, as if path
// began with them (one call of fn for them all): the history a Codex
// rewind's segment goes on from.
func TailWithPrefix(ctx context.Context, prefix []byte, path string, p LineParser, fn func([]proto.Event)) error {
	return tailTranscript(ctx, prefix, path, p, nil, fn)
}

// TailWithReplay publishes the existing history together, then follows
// lines appended while the process is running.
func TailWithReplay(ctx context.Context, prefix []byte, path string, p LineParser, replay, fn func([]proto.Event)) error {
	return tailTranscript(ctx, prefix, path, p, replay, fn)
}

func tailTranscript(ctx context.Context, prefix []byte, path string, p LineParser, replay, fn func([]proto.Event)) error {
	var history []proto.Event
	if len(prefix) > 0 {
		var evs []proto.Event
		for _, ln := range bytes.Split(prefix, []byte("\n")) {
			if len(bytes.TrimSpace(ln)) > 0 {
				evs = append(evs, p.Parse(ln)...)
			}
		}
		changed := false
		if sp, ok := p.(interface{ TakeChanged() bool }); ok {
			changed = sp.TakeChanged()
		}
		if replay != nil {
			history = evs
		} else if len(evs) > 0 || changed {
			fn(evs)
		}
	}
	var f *os.File
	waited := false
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for f == nil {
		var err error
		f, err = os.Open(path)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if f != nil {
			break
		}
		waited = true
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
		}
	}
	defer f.Close()
	var remaining int64
	if replay != nil && !waited {
		if info, err := f.Stat(); err == nil {
			remaining = info.Size()
		}
	}
	if replay != nil && remaining == 0 && len(prefix) > 0 {
		replay(history)
		history = nil
	}
	var partial []byte
	buf := make([]byte, 256<<10)
	for {
		if ctx.Err() != nil {
			return nil
		}
		replaying := remaining > 0
		chunk := buf
		if replaying && remaining < int64(len(buf)) {
			chunk = buf[:remaining]
		}
		n, err := f.Read(chunk)
		if n > 0 {
			partial = append(partial, buf[:n]...)
			var evs []proto.Event
			for {
				i := bytes.IndexByte(partial, '\n')
				if i < 0 {
					break
				}
				if ln := partial[:i]; len(bytes.TrimSpace(ln)) > 0 {
					evs = append(evs, p.Parse(ln)...)
				}
				partial = partial[i+1:]
			}
			if len(partial) == 0 {
				partial = nil
			}
			// A parser that keeps state aside (Codex's settings, its
			// context) has fn called for a change of it alone too.
			changed := false
			if sp, ok := p.(interface{ TakeChanged() bool }); ok {
				changed = sp.TakeChanged()
			}
			if replaying {
				history = append(history, evs...)
				remaining -= int64(n)
				if remaining == 0 {
					replay(history)
					history = nil
				}
			} else if len(evs) > 0 || changed {
				fn(evs)
			}
			continue
		}
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		if replaying {
			replay(history)
			history, remaining = nil, 0
		}
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
		}
	}
}

// Summary is what session.history shows for a transcript.
type Summary struct {
	ID          string
	Title       string
	FirstPrompt string
	ModTime     time.Time
	Size        int64
}

// Summarize lists the transcripts Claude Code has for cwd, newest first.
func Summarize(cwd string) ([]Summary, error) {
	dir := filepath.Join(ProjectsRoot(), ProjectKey(cwd))
	ents, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []Summary
	for _, e := range ents {
		name := e.Name()
		if e.IsDir() || !strings.HasSuffix(name, ".jsonl") {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		s := Summary{ID: strings.TrimSuffix(name, ".jsonl"), ModTime: info.ModTime(), Size: info.Size()}
		s.Title, s.FirstPrompt = peek(filepath.Join(dir, name))
		if s.Title == "" && s.FirstPrompt == "" {
			continue // nothing was ever said in it
		}
		out = append(out, s)
	}
	sortSummaries(out)
	return out, nil
}

// peek reads the newest title and the first prompt of a transcript.
func peek(path string) (title, first string) {
	evs, err := ReadAll(path)
	if err != nil {
		return "", ""
	}
	for _, e := range evs {
		switch e.Kind {
		case proto.KindTitle:
			title = e.Text
		case proto.KindUser:
			if first == "" {
				first = cut(e.Text, 200)
			}
		}
	}
	return title, first
}

func sortSummaries(s []Summary) {
	sort.Slice(s, func(i, j int) bool { return s[i].ModTime.After(s[j].ModTime) })
}
