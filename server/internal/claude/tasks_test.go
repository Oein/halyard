package claude

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"remotecl/server/internal/proto"
)

func TestTaskEnded(t *testing.T) {
	dir := t.TempDir()
	write := func(name, s string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	// As Claude Code ends an output file.
	done := write("a.output", strings.Repeat("x", 1000)+"\nilspycmd: command not found\n\n[exited with code 127]\n")
	if code, _, ok := TaskEnded(done); !ok || code != 127 {
		t.Fatalf("%d %v", code, ok)
	}
	running := write("b.output", "tick 1\ntick 2\n")
	if _, _, ok := TaskEnded(running); ok {
		t.Fatal("still running")
	}
	if _, _, ok := TaskEnded(filepath.Join(dir, "gone.output")); ok {
		t.Fatal("no file")
	}
	task := proto.TaskInfo{ID: "a", Kind: "shell", Running: true, OutputFile: write("c.output", "ok\n\n[exited with code 0]\n")}
	if !EndFromOutput(&task) || task.Running || task.Status != "completed" || task.EndedAt.IsZero() {
		t.Fatalf("%+v", task)
	}
	if EndFromOutput(&task) {
		t.Fatal("already ended")
	}
	// A monitor's command that exited ends the monitor as well (its end
	// notification may never come).
	monitor := proto.TaskInfo{ID: "m", Kind: "monitor", Running: true, OutputFile: done}
	if !EndFromOutput(&monitor) || monitor.Running || monitor.Status != "failed" {
		t.Fatalf("monitor %+v", monitor)
	}
}

// A shell or monitor stopped ([killed] at the end of its output) ends,
// whether or not its notification reached the transcript.
func TestEndFromOutputKilled(t *testing.T) {
	dir := t.TempDir()
	for _, kind := range []string{"shell", "monitor"} {
		out := dir + "/" + kind + ".output"
		if err := os.WriteFile(out, []byte("tick 1\ntick 2\n\n[killed]\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		task := proto.TaskInfo{ID: kind, Kind: kind, Running: true, OutputFile: out}
		if !EndFromOutput(&task) || task.Running || task.Status != "killed" {
			t.Fatalf("%s: %+v", kind, task)
		}
	}
	// Still going: no end line yet.
	out := dir + "/live.output"
	_ = os.WriteFile(out, []byte("tick 1\n"), 0o644)
	task := proto.TaskInfo{Kind: "monitor", Running: true, OutputFile: out}
	if EndFromOutput(&task) || !task.Running {
		t.Fatalf("live: %+v", task)
	}
}

// A command moved to the background is listed however the result words it.
func TestTasksMovedToBackground(t *testing.T) {
	p := &Parser{}
	var events []proto.Event
	for _, l := range []string{
		`{"type":"assistant","uuid":"a","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"sleep 90","description":"Wait"}}]}}`,
		`{"type":"user","uuid":"b","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"Command was moved to the background (ID: b1) so that a message that arrived while it was running can reach you; it was not interrupted. Output is being written to: /tmp/b1.output."}]},"toolUseResult":{"backgroundTaskId":"b1","backgroundOutputPath":"/tmp/b1.output","backgroundedToDeliverMessage":true}}`,
	} {
		events = append(events, p.Parse([]byte(l))...)
	}
	got := Tasks(events)
	if len(got) != 1 || got[0].ID != "b1" || got[0].OutputFile != "/tmp/b1.output" || !got[0].Running || got[0].Description != "Wait" {
		t.Fatalf("%+v", got)
	}
}
