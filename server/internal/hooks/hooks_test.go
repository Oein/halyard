package hooks

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTomlString(t *testing.T) {
	for in, want := range map[string]string{
		`plain`:            `"plain"`,
		`a "q" b`:          `"a \"q\" b"`,
		`back\slash`:       `"back\\slash"`,
		"tab\tnl\ncr\r":    `"tab\tnl\ncr\r"`,
		"bell\x07del\x7f":  `"bell\u0007del\u007F"`,
		`'it'\''s' quoted`: `"'it'\\''s' quoted"`,
		"한글":               `"한글"`,
	} {
		if got := tomlString(in); got != want {
			t.Errorf("tomlString(%q) = %s, want %s", in, got, want)
		}
	}
}

// Codex gets sailboat's hooks as config overrides: the bypass flag first,
// then one -c per event, the matcher only on the tool events, the
// command a TOML string holding the shell-quoted one.
func TestCodexHookArgs(t *testing.T) {
	self := `/opt/my "sailboat"/sailboat`
	link := Link{Socket: "/run/sailboat sock", Session: "s1", Token: "tok"}
	args := CodexHookArgs(self, link, 5*time.Minute)
	if len(args) != 1+2*len(CodexEvents) || args[0] != "--dangerously-bypass-hook-trust" {
		t.Fatalf("args %q", args)
	}
	for i, ev := range CodexEvents {
		if args[1+2*i] != "-c" {
			t.Fatalf("%s: no -c: %q", ev, args)
		}
		v := args[2+2*i]
		prefix := "hooks." + ev + "=[{"
		if !strings.HasPrefix(v, prefix) {
			t.Fatalf("%s: %s", ev, v)
		}
		tool := ev == "PreToolUse" || ev == "PermissionRequest"
		if got := strings.HasPrefix(v, prefix+`matcher="*",`); got != tool {
			t.Errorf("%s: matcher %v: %s", ev, got, v)
		}
		timeout := ",timeout=10}]}]"
		if ev == "PermissionRequest" {
			timeout = ",timeout=330}]}]"
		}
		if !strings.HasSuffix(v, timeout) {
			t.Errorf("%s: timeout: %s", ev, v)
		}
		// The command, read back as TOML reads a basic string, is the
		// shell command the settings file gives Claude Code.
		i0 := strings.Index(v, "command=")
		j := strings.LastIndex(v, ",timeout=")
		if i0 < 0 || j < i0 {
			t.Fatalf("%s: no command: %s", ev, v)
		}
		var cmd string
		if err := json.Unmarshal([]byte(v[i0+len("command="):j]), &cmd); err != nil {
			t.Fatalf("%s: command not a basic string: %v: %s", ev, err, v)
		}
		if want := HookCommand(self, ev, link); cmd != want {
			t.Errorf("%s: command %s, want %s", ev, cmd, want)
		}
		if want := `'/opt/my "sailboat"/sailboat' hook ` + ev + ` '/run/sailboat sock' 's1' 'tok'`; cmd != want {
			t.Errorf("%s: command %s, want %s", ev, cmd, want)
		}
	}
	for _, ev := range []string{"Stop", "UserPromptSubmit"} {
		if strings.Contains(strings.Join(args, " "), "hooks."+ev+"=") {
			t.Errorf("%s given to Codex", ev)
		}
	}
}

func TestCodexMCPArgs(t *testing.T) {
	got := CodexMCPArgs(`/usr/bin/rc"ld`, Link{Socket: "/s", Session: "id", Token: "t"})
	want := []string{
		"-c", `mcp_servers.halyard.command="/usr/bin/rc\"ld"`,
		"-c", `mcp_servers.halyard.args=["mcp","/s","id","t"]`,
		"-c", `mcp_servers.halyard.default_tools_approval_mode="approve"`,
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("got %q", got)
	}
}

// The settings file's hook commands are HookCommand's.
func TestWriteSettingsCommands(t *testing.T) {
	dir := t.TempDir()
	link := Link{Socket: "/s", Session: "id", Token: "t"}
	path, err := WriteSettings(dir, "/bin/sailboat", link, time.Minute, "")
	if err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(dir, "settings.json"))
	if err != nil || path != filepath.Join(dir, "settings.json") {
		t.Fatal(err)
	}
	var s struct {
		Hooks map[string][]struct {
			Matcher string `json:"matcher"`
			Hooks   []struct {
				Command string `json:"command"`
				Timeout int    `json:"timeout"`
			} `json:"hooks"`
		} `json:"hooks"`
		StatusLine struct {
			Command string `json:"command"`
		} `json:"statusLine"`
	}
	if err := json.Unmarshal(b, &s); err != nil {
		t.Fatal(err)
	}
	if got := s.Hooks["Stop"][0].Hooks[0].Command; got != HookCommand("/bin/sailboat", "Stop", link) {
		t.Errorf("Stop: %s", got)
	}
	if got := s.Hooks["PermissionRequest"][0]; got.Matcher != "*" || got.Hooks[0].Timeout != 90 {
		t.Errorf("PermissionRequest: %+v", got)
	}
	if s.StatusLine.Command != `'/bin/sailboat' statusline '/s' 'id' 't'` {
		t.Errorf("statusline: %s", s.StatusLine.Command)
	}
}
