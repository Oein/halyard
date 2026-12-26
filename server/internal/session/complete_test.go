package session

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"remotecl/server/internal/proto"
)

func TestMatchPaths(t *testing.T) {
	ix := withDirs([]string{"README.md", "server/main.go", "server/internal/session/live.go", "client/lib/ui/session_view.dart"})
	paths := func(ms []proto.FSMatch) []string {
		var out []string
		for _, m := range ms {
			out = append(out, m.Path)
		}
		return out
	}
	if got := paths(matchPaths(ix, "")); len(got) != 3 || got[0] != "server/" {
		t.Errorf("top level: %v", got)
	}
	got := paths(matchPaths(ix, "sess"))
	want := []string{"server/internal/session/", "client/lib/ui/session_view.dart", "server/internal/session/live.go"}
	if len(got) != 3 || got[0] != want[0] || got[1] != want[1] || got[2] != want[2] {
		t.Errorf("sess: %v", got)
	}
	if got := paths(matchPaths(ix, "srvmain")); len(got) != 1 || got[0] != "server/main.go" {
		t.Errorf("letters in order: %v", got)
	}
	if got := paths(matchPaths(ix, "server/m")); len(got) != 1 || got[0] != "server/main.go" {
		t.Errorf("by path: %v", got)
	}
	if got := paths(matchPaths(withDirs([]string{"문서/설계 노트.md"}), "설노")); len(got) != 1 || got[0] != "문서/설계 노트.md" {
		t.Errorf("Unicode letters in order: %v", got)
	}
}

func TestWalkFilesSkipsHeavyFolders(t *testing.T) {
	dir := t.TempDir()
	for _, f := range []string{"a.txt", "src/b.go", "node_modules/x/index.js", ".git/HEAD"} {
		p := filepath.Join(dir, f)
		_ = os.MkdirAll(filepath.Dir(p), 0o755)
		_ = os.WriteFile(p, nil, 0o644)
	}
	got := walkFiles(dir)
	if len(got) != 2 || got[0] != "a.txt" || got[1] != "src/b.go" {
		t.Fatalf("walk: %v", got)
	}
}

func TestGitFilesUnicode(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git unavailable")
	}
	dir := t.TempDir()
	if output, err := exec.Command("git", "init", "--quiet", dir).CombinedOutput(); err != nil {
		t.Fatal(err, string(output))
	}
	const name = "개발 가이드.md"
	if err := os.WriteFile(filepath.Join(dir, name), []byte("test"), 0600); err != nil {
		t.Fatal(err)
	}
	got := gitFiles(dir)
	if len(got) != 1 || got[0] != name {
		t.Fatalf("git paths: %q", got)
	}
}
