package claude

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func putFile(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestLinkAccount(t *testing.T) {
	main, dir := filepath.Join(t.TempDir(), "main"), filepath.Join(t.TempDir(), "acct")
	t.Setenv("CLAUDE_CONFIG_DIR", main)
	putFile(t, filepath.Join(main, "settings.json"), `{"model":"opus"}`)
	putFile(t, filepath.Join(main, ".credentials.json"), "main's")
	putFile(t, filepath.Join(main, "jobs", "ab12cd34", "state.json"), "{}")
	putFile(t, filepath.Join(main, "something-new"), "x")
	putFile(t, filepath.Join(dir, "CLAUDE.md"), "written on the account")
	putFile(t, filepath.Join(dir, "keybindings.json"), "the account's")
	putFile(t, filepath.Join(main, "keybindings.json"), "the machine's")
	for range 2 { // it runs before every launch
		if err := LinkAccount(dir); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"projects", "file-history", "tasks", "settings.json", "CLAUDE.md"} {
		if to, err := os.Readlink(filepath.Join(dir, name)); err != nil || to != filepath.Join(main, name) {
			t.Errorf("%s -> %q %v", name, to, err)
		}
	}
	for _, name := range []string{".credentials.json", "jobs", "something-new", "skills"} {
		if _, err := os.Lstat(filepath.Join(dir, name)); !os.IsNotExist(err) {
			t.Errorf("%s is in the account's dir: %v", name, err)
		}
	}
	if got := readFile(t, filepath.Join(main, "CLAUDE.md")); got != "written on the account" {
		t.Errorf("CLAUDE.md %q", got)
	}
	if got := readFile(t, filepath.Join(dir, "keybindings.json")); got != "the account's" {
		t.Errorf("keybindings.json %q", got)
	}

	// Removing the account leaves what its links lead to.
	putFile(t, filepath.Join(main, "projects", "p", "s.jsonl"), "{}")
	if got := SharedTranscript(dir, filepath.Join(dir, "projects", "p", "s.jsonl")); got != filepath.Join(main, "projects", "p", "s.jsonl") {
		t.Errorf("transcript %s", got)
	}
	if err := os.RemoveAll(dir); err != nil {
		t.Fatal(err)
	}
	readFile(t, filepath.Join(main, "projects", "p", "s.jsonl"))

	// Conversations that would be out of sight are an error, not a surprise.
	putFile(t, filepath.Join(dir, "projects", "p", "s.jsonl"), "{}")
	if err := LinkAccount(dir); err == nil {
		t.Error("an account's own projects folder went unnoticed")
	}
}

func TestSyncAccountConfig(t *testing.T) {
	main, dir := t.TempDir(), t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", main)
	putFile(t, filepath.Join(main, ".claude.json"), `{"theme":"light","userID":"main-user","oauthAccount":{"emailAddress":"main@example.test"},
		"mcpServers":{"a":{"command":"a2"},"b":{"command":"b"}},
		"projects":{"/repo":{"hasTrustDialogAccepted":true,"allowedTools":[],"enabledMcpServers":["computer-use"],"lastCost":3},"/no":{"hasTrustDialogAccepted":false}}}`)
	putFile(t, filepath.Join(dir, ".claude.json"), `{"theme":"dark","oauthAccount":{"emailAddress":"kim@example.test"},
		"mcpServers":{"a":{"command":"a1"},"own":{"command":"own"}},"projects":{"/repo":{"lastCost":7}}}`)
	if err := SyncAccountConfig(dir, "/extra"); err != nil {
		t.Fatal(err)
	}
	var got struct {
		Theme        string
		Onboarded    bool `json:"hasCompletedOnboarding"`
		UserID       string
		OAuthAccount struct{ EmailAddress string }
		MCPServers   map[string]struct{ Command string }
		Projects     map[string]struct {
			Trusted  bool `json:"hasTrustDialogAccepted"`
			LastCost int
			Enabled  []string `json:"enabledMcpServers"`
		}
	}
	text := readFile(t, filepath.Join(dir, ".claude.json"))
	if err := json.Unmarshal([]byte(text), &got); err != nil {
		t.Fatal(err)
	}
	if got.Theme != "dark" || !got.Onboarded || got.UserID != "" || got.OAuthAccount.EmailAddress != "kim@example.test" {
		t.Errorf("config %+v", got)
	}
	if s := got.MCPServers; len(s) != 3 || s["a"].Command != "a2" || s["b"].Command != "b" || s["own"].Command != "own" {
		t.Errorf("mcp servers %+v", s)
	}
	if p := got.Projects; len(p) != 2 || !p["/repo"].Trusted || p["/repo"].LastCost != 7 || !p["/extra"].Trusted {
		t.Errorf("projects %+v", p)
	}
	if e := got.Projects["/repo"].Enabled; len(e) != 1 || e[0] != "computer-use" {
		t.Errorf("enabled mcp servers %v", e)
	}
	if fi, _ := os.Stat(filepath.Join(dir, ".claude.json")); fi.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", fi.Mode())
	}
	// Nothing new: the file is left alone, and so is the lock.
	before, _ := os.Stat(filepath.Join(dir, ".claude.json"))
	if err := SyncAccountConfig(dir, "/extra"); err != nil {
		t.Fatal(err)
	}
	if after, _ := os.Stat(filepath.Join(dir, ".claude.json")); !os.SameFile(before, after) {
		t.Error("rewritten for nothing")
	}
	if _, err := os.Stat(filepath.Join(dir, ".claude.json.lock")); !os.IsNotExist(err) {
		t.Errorf("the lock stayed: %v", err)
	}
	if strings.Contains(readFile(t, filepath.Join(main, ".claude.json")), "kim") {
		t.Error("the machine's config changed")
	}
	// A broken file is not quoted.
	putFile(t, filepath.Join(dir, ".claude.json"), `{"secret`)
	if err := SyncAccountConfig(dir, ""); err == nil || strings.Contains(err.Error(), "secret") {
		t.Errorf("broken config: %v", err)
	}
}

func TestAccountEnv(t *testing.T) {
	env := []string{"PATH=/bin", "ANTHROPIC_API_KEY=k", "CLAUDE_CODE_OAUTH_TOKEN=t", "CLAUDE_CONFIG_DIR=/main", "ANTHROPIC_BASE_URL=u"}
	if got := AccountEnv(env, ""); !slices.Equal(got, env) {
		t.Errorf("the machine's own: %q", got)
	}
	if got := AccountEnv(env, "/a"); !slices.Equal(got, []string{"PATH=/bin", "ANTHROPIC_BASE_URL=u", "CLAUDE_CONFIG_DIR=/a"}) {
		t.Errorf("an account: %q", got)
	}
}

func TestAccountMemory(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	main, repo := t.TempDir(), filepath.Join(base, "My_App")
	t.Setenv("CLAUDE_CONFIG_DIR", main)
	for _, args := range [][]string{{"init", "-q", repo}, {"-C", repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"},
		{"-C", repo, "worktree", "add", "-q", "-b", "wt", filepath.Join(repo, ".claude", "worktrees", "wt")}} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	// The repository's, whichever of its folders the session is in.
	want := filepath.Join(main, "projects", ProjectKey(repo), "memory")
	for _, dir := range []string{repo, filepath.Join(repo, ".claude"), filepath.Join(repo, ".claude", "worktrees", "wt")} {
		if got := AccountMemory(dir); got != want {
			t.Errorf("%s: %s, want %s", dir, got, want)
		}
	}
	plain := t.TempDir()
	if got := AccountMemory(plain); got != filepath.Join(main, "projects", ProjectKey(plain), "memory") {
		t.Errorf("no repository: %s", got)
	}
	putFile(t, filepath.Join(main, "settings.json"), `{"autoMemoryDirectory":"~/mine"}`)
	if got := AccountMemory(repo); got != "" {
		t.Errorf("the user's own folder is overridden: %s", got)
	}
}
