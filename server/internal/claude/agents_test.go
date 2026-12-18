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
	var c AgentCache
	got := c.List(transcript)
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
	if got := c.List(transcript); got[0].Running {
		t.Fatal("finished agent still running")
	}

	info, evs, err := Agent(transcript, "a1", ReadAll)
	if err != nil || len(evs) != 2 || info.Tools != 1 {
		t.Fatalf("Agent = %+v, %d events, %v", info, len(evs), err)
	}
	if _, _, err := Agent(transcript, "../s", ReadAll); err == nil {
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
