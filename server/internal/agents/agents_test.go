package agents

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// A CLI installed for the user is found even off the PATH (a service's).
func TestPathUserBin(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip()
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("PATH", "/nonexistent")
	bin := filepath.Join(home, ".local", "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bin, "agy"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	a, _ := Find("antigravity")
	if got := a.Path(); got != filepath.Join(bin, "agy") {
		t.Fatalf("path %q", got)
	}
	c, _ := Find("cline")
	if got := c.Path(); got != "" {
		t.Fatalf("cline %q", got)
	}
}

func TestTrust(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("CODEX_HOME", "")
	t.Setenv("GEMINI_HOME", "")
	codex := filepath.Join(home, ".codex", "config.toml")
	_ = os.MkdirAll(filepath.Dir(codex), 0o700)
	_ = os.WriteFile(codex, []byte("model = \"o3\"\n"), 0o600)
	for i := 0; i < 2; i++ { // twice: no second table
		if err := Trust("codex", "/srv/my app"); err != nil {
			t.Fatal(err)
		}
		if err := Trust("antigravity", "/srv/my app"); err != nil {
			t.Fatal(err)
		}
	}
	b, _ := os.ReadFile(codex)
	if string(b) != "model = \"o3\"\n\n[projects.\"/srv/my app\"]\ntrust_level = \"trusted\"\n" {
		t.Fatalf("codex config:\n%s", b)
	}
	b, _ = os.ReadFile(filepath.Join(home, ".gemini", "antigravity-cli", "settings.json"))
	if !strings.Contains(string(b), `"trustedWorkspaces": [`) || strings.Count(string(b), "/srv/my app") != 1 {
		t.Fatalf("agy settings:\n%s", b)
	}
}

func TestModeArgs(t *testing.T) {
	for _, c := range []struct {
		agent, mode, want string
	}{
		{"codex", "bypassPermissions", "--dangerously-bypass-approvals-and-sandbox"},
		{"codex", "auto", "--approve-for-me"},
		{"codex", "plan", "-s read-only"},
		{"codex", "default", ""},
		{"antigravity", "bypassPermissions", "--dangerously-skip-permissions"},
		{"antigravity", "acceptEdits", "--mode accept-edits"},
		{"claude", "bypassPermissions", ""},
	} {
		if got := strings.Join(ModeArgs(c.agent, c.mode), " "); got != c.want {
			t.Errorf("%s %s: %q, want %q", c.agent, c.mode, got, c.want)
		}
	}
}
