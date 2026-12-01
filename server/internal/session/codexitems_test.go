package session

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
)

func codexEvents(lines ...string) []proto.Event {
	return codexParse(agents.NewParser("codex"), lines...)
}

func codexParse(p interface{ Parse([]byte) []proto.Event }, lines ...string) []proto.Event {
	var evs []proto.Event
	for _, l := range lines {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	return evs
}

// A Codex background script's output comes from the rollout: what its
// yield and waits printed, then its command's whole output once it ends.
func TestCodexTaskOutput(t *testing.T) {
	m, l, _ := newCodexWatchLive(t, "")
	p := agents.NewParser("codex")
	l.onEvents(context.Background(), codexParse(p,
		`{"timestamp":"2026-12-01T16:48:30Z","type":"session_meta","payload":{"id":"t","history_mode":"paginated"}}`,
		`{"timestamp":"2026-12-01T16:48:31Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"text(await tools.exec_command({cmd:\"make build\",yield_time_ms:1000}))\n","call_id":"c1"}}`,
		`{"timestamp":"2026-12-01T16:48:32Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"Script running with cell ID g4:1\nWall time 1.0 seconds\nOutput:\nstep 1\n"}}`,
	))
	res, err := m.TaskOutput("c1", "cell g4:1")
	if err != nil || res.Text != "step 1\n" || res.Size != 7 || res.Truncated || res.Task.Command != "make build" {
		t.Fatalf("running: %+v %v", res, err)
	}
	l.onEvents(context.Background(), codexParse(p,
		`{"timestamp":"2026-12-01T16:48:55Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"CommandExecution","id":"exec-1","command":["/usr/bin/zsh","-lc","make build"],"cwd":"file:///w","parsed_cmd":[],"source":"unified_exec_startup","status":"completed","aggregated_output":"step 1\nstep 2\n","exit_code":0}}}`,
	))
	res, err = m.TaskOutput("c1", "cell g4:1")
	if err != nil || res.Text != "step 1\nstep 2\n" || res.Task.Running || res.Task.Status != "completed" || res.Task.Summary != "step 2" {
		t.Fatalf("done: %+v %v", res, err)
	}
	// A long output: its last 64KB, from a line's start.
	big := strings.Repeat("0123456789abcdef\n", 5000)
	l.mu.Lock()
	l.taskOut["cell g4:1"] = big
	l.mu.Unlock()
	res, _ = m.TaskOutput("c1", "cell g4:1")
	if !res.Truncated || res.Size != int64(len(big)) || len(res.Text) > 64<<10 || !strings.HasPrefix(res.Text, "0123") {
		t.Fatalf("long: size %d truncated %v len %d", res.Size, res.Truncated, len(res.Text))
	}
	if _, err := m.TaskOutput("c1", "cell 9"); err != ErrNotFound {
		t.Fatalf("unknown task: %v", err)
	}
}

// The user's "!" command to Codex shows running until its item is written.
func TestCodexBangShell(t *testing.T) {
	_, l, tty := newCodexWatchLive(t, "")
	if err := l.agentInput("!echo hi-there"); err != nil {
		t.Fatal(err)
	}
	l.mu.Lock()
	sh := l.shell
	l.mu.Unlock()
	if sh == nil || sh.Command != "echo hi-there" {
		t.Fatalf("shell %+v", sh)
	}
	if got := strings.Join(tty.got(), ""); !strings.Contains(got, "!echo hi-there") {
		t.Fatalf("typed %q", got)
	}
	l.onEvents(context.Background(), codexEvents(
		`{"timestamp":"2026-12-01T16:48:12.815Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"CommandExecution","id":"b8","command":["/usr/bin/zsh","-lc","echo hi-there"],"cwd":"file:///w","parsed_cmd":[],"source":"user_shell","status":"completed","aggregated_output":"hi-there\n","exit_code":0}}}`,
	))
	l.mu.Lock()
	sh = l.shell
	l.mu.Unlock()
	if sh != nil {
		t.Fatalf("still running: %+v", sh)
	}
	// Text that is no command shows none.
	if err := l.agentInput("hello"); err != nil {
		t.Fatal(err)
	}
	l.mu.Lock()
	sh = l.shell
	l.mu.Unlock()
	if sh != nil {
		t.Fatalf("a prompt shown as a command: %+v", sh)
	}
}

// The lines Codex's patches changed show as Claude Code's statusline
// tells them.
func TestCodexStatusLines(t *testing.T) {
	var st struct {
		Cost *struct {
			Added   int `json:"total_lines_added"`
			Removed int `json:"total_lines_removed"`
		} `json:"cost"`
	}
	if err := json.Unmarshal(codexStatus(agents.CodexState{}), &st); err != nil || st.Cost != nil {
		t.Fatalf("no lines: %+v %v", st.Cost, err)
	}
	if err := json.Unmarshal(codexStatus(agents.CodexState{LinesAdded: 5, LinesRemoved: 2}), &st); err != nil || st.Cost == nil || st.Cost.Added != 5 || st.Cost.Removed != 2 {
		t.Fatalf("lines: %+v %v", st.Cost, err)
	}
}
