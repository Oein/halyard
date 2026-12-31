// Package convert turns a conversation one coding agent had into one another
// agent can resume: it reads the events sailboat's transcript parsers give
// (the active branch only, see claude.Active) and writes the target's own
// session file. The source is never touched.
//
// What is carried: what the user and the assistant said, the assistant's
// thinking (without its signatures), and tool calls with their results. A
// call the target has the same tool for stays a tool call; any other is
// written out as text, so that the file holds nothing the target rejects.
package convert

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// ErrEmpty: there is nothing said to carry over.
var ErrEmpty = errors.New("변환할 대화가 없습니다")

type kind int

const (
	kindUser kind = iota
	kindText
	kindThinking
	kindTool
)

type item struct {
	kind kind
	text string
	call *call
	at   time.Time
}

type call struct {
	id, name string
	input    json.RawMessage
	result   string
	isError  bool
	done     bool
}

// Conversation is a conversation in no agent's format.
type Conversation struct{ items []item }

// Read builds a conversation from a session's events, oldest first.
func Read(events []proto.Event) (Conversation, error) {
	var items []item
	calls := map[string]*call{}
	compacted := false
	// shell is the "!" command whose output may follow, as an index into
	// items plus one.
	shell := 0
	user := func(text string, at time.Time) {
		items = append(items, item{kind: kindUser, text: text, at: at})
	}
	for _, e := range events {
		if e.Sidechain {
			continue
		}
		switch e.Kind {
		case proto.KindUser:
			text := e.Text
			if e.Images > 0 {
				text = strings.TrimSpace(fmt.Sprintf("%s\n[첨부 이미지 %d개는 옮기지 못했습니다]", text, e.Images))
			}
			if text != "" {
				user(text, e.Time)
			}
		case proto.KindCommand:
			user(e.Text, e.Time)
		case proto.KindShell:
			user("[사용자가 실행한 셸 명령]\n$ "+e.Text, e.Time)
			shell = len(items)
		case proto.KindShellOutput:
			if shell > 0 && e.Text != "" {
				items[shell-1].text += "\n" + e.Text
			}
			shell = 0
		case proto.KindAssistantText:
			if strings.TrimSpace(e.Text) != "" {
				items = append(items, item{kind: kindText, text: e.Text, at: e.Time})
			}
		case proto.KindThinking:
			if t := unwrapThinking(e.Text); t != "" {
				items = append(items, item{kind: kindThinking, text: t, at: e.Time})
			}
		case proto.KindToolUse:
			c := &call{id: e.ToolUseID, name: e.ToolName, input: e.Input}
			calls[c.id] = c
			items = append(items, item{kind: kindTool, call: c, at: e.Time})
		case proto.KindToolResult:
			if c := calls[e.ToolUseID]; c != nil {
				c.result, c.isError, c.done = e.Text, e.IsError, true
			}
		case proto.KindCompact:
			compacted = true
		case proto.KindSummary:
			// After a compaction the agent knows the earlier conversation
			// only by its summary: so does the converted one.
			if compacted {
				items, calls, shell, compacted = nil, map[string]*call{}, 0, false
			}
			if e.Text != "" {
				user("[이전 대화 요약]\n"+e.Text, e.Time)
			}
		}
	}
	if len(items) == 0 {
		return Conversation{}, ErrEmpty
	}
	clipResults(items)
	return Conversation{items}, nil
}

// Results past this much text in all are cut down, oldest first: the whole
// conversation is sent to the model again when the target resumes it.
const (
	resultBudget  = 400 << 10
	clippedResult = 2 << 10
)

func clipResults(items []item) {
	total := 0
	for _, it := range items {
		if it.call != nil {
			total += len(it.call.result)
		}
	}
	for _, it := range items {
		if total <= resultBudget {
			return
		}
		if c := it.call; c != nil && len(c.result) > clippedResult {
			cut := strings.ToValidUTF8(c.result[:clippedResult], "") + "\n… (변환하며 줄였습니다)"
			total -= len(c.result) - len(cut)
			c.result = cut
		}
	}
}

const thinkingOpen, thinkingClose = "<thinking>", "</thinking>"

// unwrapThinking is thinking without the tags a conversion wraps it in.
func unwrapThinking(s string) string {
	s = strings.TrimSpace(s)
	for strings.HasPrefix(s, thinkingOpen) && strings.HasSuffix(s, thinkingClose) && len(s) >= len(thinkingOpen)+len(thinkingClose) {
		s = strings.TrimSpace(s[len(thinkingOpen) : len(s)-len(thinkingClose)])
	}
	return s
}

func wrapThinking(s string) string { return thinkingOpen + "\n" + s + "\n" + thinkingClose }

// part is one piece of an assistant message.
type part struct {
	kind kind // kindText, kindThinking or kindTool
	text string
	call *call // a native call: name and input are the target's
}

// turn is a user message, or an assistant message with the results of the
// calls it made.
type turn struct {
	user  string
	parts []part // nil for a user turn
	at    time.Time
}

// stopped closes a conversation the source left in the middle of a turn: the
// next thing each target expects is a new prompt.
const stopped = "(대화가 여기서 중단되었습니다)"

// turns lays the conversation out for a target. native gives the target's
// call for one of the source's, if it has the tool. keepThinking tells
// that the target stores thinking as such; otherwise it becomes text.
func (c Conversation) turns(native func(call) (call, bool), keepThinking bool) []turn {
	var out []turn
	var cur *turn
	called := false // cur holds a tool call: only more calls may join it
	flush := func() {
		if cur != nil {
			out = append(out, *cur)
			cur, called = nil, false
		}
	}
	add := func(p part, at time.Time) {
		if called && p.kind != kindTool {
			flush()
		}
		if cur == nil {
			cur = &turn{at: at}
		}
		cur.parts = append(cur.parts, p)
		called = called || p.kind == kindTool
	}
	for _, it := range c.items {
		switch it.kind {
		case kindUser:
			flush()
			out = append(out, turn{user: it.text, at: it.at})
		case kindText:
			add(part{kind: kindText, text: it.text}, it.at)
		case kindThinking:
			if keepThinking {
				add(part{kind: kindThinking, text: it.text}, it.at)
			} else {
				add(part{kind: kindText, text: wrapThinking(it.text)}, it.at)
			}
		case kindTool:
			src := *it.call
			if !src.done {
				src.result, src.isError = "(결과가 기록되지 않았습니다)", true
			}
			if n, ok := native(src); ok {
				add(part{kind: kindTool, call: &n}, it.at)
			} else {
				add(part{kind: kindText, text: callText(src)}, it.at)
			}
		}
	}
	flush()
	if len(out) == 0 {
		return out
	}
	if out[0].parts != nil {
		out = append([]turn{{user: "(이전 대화에서 이어집니다)", at: out[0].at}}, out...)
	}
	last := out[len(out)-1]
	ended := last.parts != nil
	for _, p := range last.parts {
		ended = ended && p.kind != kindTool
	}
	if !ended {
		out = append(out, turn{parts: []part{{kind: kindText, text: stopped}}, at: last.at})
	}
	return out
}

// callText is a tool call the target has no tool for, as the assistant's
// words.
func callText(c call) string {
	s := "[도구 호출: " + c.name + "]"
	if len(c.input) > 0 {
		s += "\n" + string(c.input)
	}
	label := "[도구 결과]"
	if c.isError {
		label = "[도구 오류]"
	}
	return s + "\n" + label + "\n" + c.result
}
