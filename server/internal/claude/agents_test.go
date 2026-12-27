package claude

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"remotecl/server/internal/proto"
)

func TestAgents(t *testing.T) {
	root := t.TempDir()
	transcript := filepath.Join(root, "s.jsonl")
	dir := AgentsDir(transcript)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	write := func(name, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("agent-a1.meta.json", `{"agentType":"Explore","description":"Read files","toolUseId":"toolu_1","requestShape":"background"}`)
	write("agent-a1.jsonl", `{"type":"user","isSidechain":true,"timestamp":"2026-10-31T05:26:51Z","message":{"role":"user","content":"read f1.txt"}}
{"type":"assistant","isSidechain":true,"timestamp":"2026-10-31T05:26:54Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/x/f1.txt"}}]}}
`)
	// Its model: the last reply's, not Claude Code's own "<synthetic>"; before
	// any reply, the one it was started with.
	write("agent-m1.meta.json", `{"agentType":"Explore","model":"sonnet"}`)
	write("agent-m1.jsonl", `{"type":"user","timestamp":"2026-10-31T05:26:51Z","message":{"role":"user","content":"go"}}`+"\n")
	model := func() string {
		t.Helper()
		info, _, err := Agent(transcript, "m1", nil, ReadAll)
		if err != nil {
			t.Fatal(err)
		}
		var c AgentCache
		for _, a := range c.List(transcript, nil) {
			if a.ID == "m1" && a.Model != info.Model {
				t.Fatalf("listed %q, read %q", a.Model, info.Model)
			}
		}
		return info.Model
	}
	if got := model(); got != "sonnet" {
		t.Fatalf("model before a reply = %q", got)
	}
	write("agent-m1.jsonl", `{"type":"assistant","message":{"model":"claude-opus-5-6","usage":{"input_tokens":1}}}
{"type":"assistant","message":{"model":"claude-sonnet-5-6","usage":{"input_tokens":1}}}
{"type":"assistant","message":{"model":"<synthetic>","usage":{"input_tokens":0}}}
{"type":"api-request","params":{"model":"claude-haiku-5-5"},"usage":{}}
`)
	if got := model(); got != "claude-sonnet-5-6" {
		t.Fatalf("model = %q", got)
	}
	for _, n := range []string{"agent-m1.meta.json", "agent-m1.jsonl"} {
		_ = os.Remove(filepath.Join(dir, n))
	}

	var c AgentCache
	got := c.List(transcript, nil)
	if len(got) != 1 {
		t.Fatalf("got %d agents", len(got))
	}
	a := got[0]
	if a.ID != "a1" || a.Type != "Explore" || a.Description != "Read files" || !a.Background || !a.Running {
		t.Fatalf("agent = %+v", a)
	}
	if a.Tools != 1 || a.Activity != "Read f1.txt" || a.StartedAt.IsZero() {
		t.Fatalf("summary = %+v", a)
	}

	write("agent-a1.meta.json", `{"agentType":"Explore","description":"Read files","finished":true}`)
	if got := c.List(transcript, nil); got[0].Running {
		t.Fatal("finished agent still running")
	}

	info, evs, err := Agent(transcript, "a1", nil, ReadAll)
	if err != nil || len(evs) != 2 || info.Tools != 1 {
		t.Fatalf("Agent = %+v, %d events, %v", info, len(evs), err)
	}
	if _, _, err := Agent(transcript, "../s", nil, ReadAll); err == nil {
		t.Fatal("read outside the subagents folder")
	}
}

func TestTasks(t *testing.T) {
	// Recorded from claude 2.1.316: a Bash call with run_in_background and
	// a Monitor, each running to the end.
	evs, err := ReadAll("testdata/background-tasks.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	tasks := Tasks(evs)
	if len(tasks) != 2 {
		t.Fatalf("%+v", tasks)
	}
	sh, mon := tasks[0], tasks[1]
	if sh.ID != "b14qvm2v6" || sh.Kind != "shell" || sh.Description != "Print six ticks, five seconds apart" ||
		sh.Running || sh.Status != "completed" || !strings.HasSuffix(sh.OutputFile, "/tasks/b14qvm2v6.output") {
		t.Errorf("shell %+v", sh)
	}
	if mon.ID != "b1vvtl1jn" || mon.Kind != "monitor" || mon.Command != "for i in 1 2 3; do echo event $i; sleep 4; done" ||
		mon.Events != 3 || mon.LastEvent != "event 3" || mon.Running || !strings.HasSuffix(mon.OutputFile, "/tasks/b1vvtl1jn.output") {
		t.Errorf("monitor %+v", mon)
	}
	if got := TaskOutputPath("/root/.claude/projects/-root-x/05aa.jsonl", "b1"); got != filepath.Join(os.TempDir(), "claude-"+strconv.Itoa(os.Getuid()), "-root-x/05aa/tasks/b1.output") {
		t.Errorf("output path %s", got)
	}
	// Before its end notice, a task is running.
	var cut []proto.Event
	for _, e := range evs {
		if e.Kind == proto.KindTask && strings.Contains(e.Text, "completed (exit code 0)") {
			break
		}
		cut = append(cut, e)
	}
	if ts := Tasks(cut); !ts[0].Running || ts[1].Running {
		t.Errorf("midway %+v", ts)
	}
}

// jsonl joins transcript lines.
func jsonl(lines ...string) string { return strings.Join(lines, "\n") + "\n" }

func readLines(t *testing.T, lines ...string) []proto.Event {
	t.Helper()
	evs, err := ReadEvents(strings.NewReader(jsonl(lines...)), &Parser{})
	if err != nil {
		t.Fatal(err)
	}
	return evs
}

func TestAgentEnds(t *testing.T) {
	use := func(id, name, input string) string {
		return `{"type":"assistant","timestamp":"2026-10-31T05:00:00Z","message":{"id":"m` + id + `","role":"assistant","content":[{"type":"tool_use","id":"` + id + `","name":"` + name + `","input":` + input + `}]}}`
	}
	result := func(id, text string) string {
		return `{"type":"user","timestamp":"2026-10-31T05:00:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"` + id + `","content":"` + text + `"}]}}`
	}
	failed := func(id, text string) string {
		return strings.Replace(result(id, text), `"type":"tool_result"`, `"type":"tool_result","is_error":true`, 1)
	}
	note := func(id, status string) string {
		return "<task-notification>\\n<task-id>" + id + "</task-id>\\n<status>" + status + "</status>\\n<summary>Agent</summary>\\n</task-notification>"
	}
	// The notification as a queued attachment, as Claude Code writes it
	// when it arrives in the middle of a turn.
	queued := func(id, status string) string {
		return `{"type":"attachment","timestamp":"2026-10-31T05:00:02Z","attachment":{"type":"queued_command","prompt":"` + note(id, status) +
			`","commandMode":"task-notification","origin":{"kind":"task-notification"}}}`
	}
	asUser := func(id, status string) string {
		return `{"type":"user","timestamp":"2026-10-31T05:00:02Z","message":{"role":"user","content":"` + note(id, status) + `"}}`
	}
	cases := []struct {
		name  string
		lines []string
		want  map[string]string // agent id → status; absent: running
	}{
		{"queued notification", []string{queued("a1", "killed")}, map[string]string{"a1": "killed"}},
		{"user line notification", []string{asUser("a1", "completed")}, map[string]string{"a1": "completed"}},
		{"TaskStop result alone", []string{use("s1", "TaskStop", `{"task_id":"a1"}`), result("s1", "Successfully stopped task: a1")}, map[string]string{"a1": "stopped"}},
		{"TaskStop failed", []string{use("s1", "TaskStop", `{"task_id":"a1"}`), failed("s1", "no such task")}, nil},
		{"resumed after stop", []string{
			queued("a1", "killed"), use("m1", "SendMessage", `{"to":"a1","message":"go on"}`), result("m1", "ok"),
		}, nil},
		{"ends again after resume", []string{
			queued("a1", "killed"), use("m1", "SendMessage", `{"to":"a1","message":"go on"}`), result("m1", "ok"), queued("a1", "completed"),
		}, map[string]string{"a1": "completed"}},
		{"other agents untouched", []string{queued("a1", "failed")}, map[string]string{"a1": "failed"}},
		{"resumed by name", []string{
			queued("a1", "killed"), use("m1", "SendMessage", `{"to":"helper","message":"go on"}`), result("m1", `{\"success\":true,\"pin\":{\"id\":\"a1\"}}`),
		}, nil},
		{"message not delivered", []string{
			queued("a1", "killed"), use("m1", "SendMessage", `{"to":"a1","message":"go on"}`), result("m1", `{\"success\":false}`),
		}, map[string]string{"a1": "killed"}},
		{"foreground agent returned", []string{use("t1", "Agent", `{"prompt":"x"}`), result("t1", "moved to the background")}, nil},
		{"foreground agent failed", []string{use("t1", "Agent", `{"prompt":"x"}`), failed("t1", "API error")}, map[string]string{"t1": "failed"}},
		{"foreground agent interrupted", []string{use("t1", "Agent", `{"prompt":"x"}`), failed("t1", "[Request interrupted by user for tool use]")}, map[string]string{"t1": "stopped"}},
		{"background launch", []string{use("t1", "Agent", `{"prompt":"x"}`), result("t1", "Async agent launched successfully.")}, nil},
	}
	for _, c := range cases {
		ends := AgentEnds(readLines(t, c.lines...))
		got := map[string]string{}
		for id, e := range ends {
			got[id] = e.Status
		}
		if len(got) != len(c.want) {
			t.Errorf("%s: ends = %v, want %v", c.name, got, c.want)
			continue
		}
		for id, st := range c.want {
			if got[id] != st {
				t.Errorf("%s: ends = %v, want %v", c.name, got, c.want)
			}
		}
	}

	// The list shows an ended agent as stopped, and a live one running.
	root := t.TempDir()
	transcript := filepath.Join(root, "s.jsonl")
	dir := AgentsDir(transcript)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"a1", "a2"} {
		if err := os.WriteFile(filepath.Join(dir, "agent-"+id+".meta.json"), []byte(`{"agentType":"x","toolUseId":"t_`+id+`","requestShape":"background"}`), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	var c AgentCache
	got := c.List(transcript, AgentEnds(readLines(t, queued("a1", "killed"))))
	if len(got) != 2 || got[0].Running || got[0].Status != "killed" || !got[1].Running || got[1].Status != "" {
		t.Fatalf("list = %+v", got)
	}
}
