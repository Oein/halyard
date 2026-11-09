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
	monitor := proto.TaskInfo{ID: "m", Kind: "monitor", Running: true, OutputFile: done}
	if EndFromOutput(&monitor) {
		t.Fatal("monitors end their own way")
	}
}
