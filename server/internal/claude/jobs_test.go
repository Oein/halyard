package claude

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

func TestJobLive(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", dir)
	roster := func(pid int, workers string) {
		_ = os.MkdirAll(filepath.Join(dir, "daemon"), 0o700)
		b := fmt.Sprintf(`{"proto":1,"supervisorPid":%d,"workers":%s}`, pid, workers)
		if err := os.WriteFile(filepath.Join(dir, "daemon", "roster.json"), []byte(b), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if JobLive("ab12cd34", "") {
		t.Fatal("no roster: nothing runs")
	}
	roster(os.Getpid(), `{}`)
	if JobLive("ab12cd34", "") {
		t.Fatal("a running daemon without the session does not run it")
	}
	roster(os.Getpid(), `{"w1":{"job":"ab12cd34"}}`)
	if !JobLive("ab12cd34", "") {
		t.Fatal("the roster names it")
	}
	roster(os.Getpid(), `{"w1":{"sessionId":"ab12cd34-0000"}}`)
	if !JobLive("ffffffff", "ab12cd34-0000") {
		t.Fatal("the roster names its session")
	}
	// A daemon that is gone runs nothing, whatever its roster says.
	roster(1<<22+12345, `{"w1":{"job":"ab12cd34"}}`)
	if JobLive("ab12cd34", "") {
		t.Fatal("a dead daemon's roster")
	}
}
