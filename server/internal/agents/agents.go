// Package agents is the catalog of coding agents sailboat can run besides
// Claude Code: how to find each one's CLI, start it, and resume it. The
// list and the commands follow Orca's (stablyai/orca, MIT), which runs
// the same CLIs in terminals.
package agents

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// Claude is Claude Code's id: the agent sailboat knows best, and the default.
const Claude = "claude"

// Agent is a coding agent's CLI.
type Agent struct {
	ID   string
	Name string
	// Cmds are the executable's names, the first one found used.
	Cmds []string
	// Resume gives the arguments that go back to conversation id; nil
	// when it cannot (the agent then starts afresh).
	Resume func(id string) []string
	// Paste submits a prompt as a bracketed paste then Enter, as the
	// agent's composer expects; otherwise it is typed.
	Paste bool
	// Plugin is nil for built-in agents.
	Plugin *PluginHandler
}

func flag(f string) func(string) []string {
	return func(id string) []string { return []string{f, id} }
}

// Catalog lists the agents, Claude Code first.
var Catalog = []Agent{
	{ID: Claude, Name: "Claude Code", Cmds: []string{"claude"}, Resume: flag("--resume")},
	{ID: "codex", Name: "Codex", Cmds: []string{"codex"}, Resume: func(id string) []string { return []string{"resume", id} }, Paste: true},
	{ID: "antigravity", Name: "Antigravity", Cmds: []string{"agy"}, Resume: flag("--conversation"), Paste: true},
	{ID: "opencode", Name: "OpenCode", Cmds: []string{"opencode"}, Resume: flag("--session"), Paste: true},
	{ID: "cursor", Name: "Cursor", Cmds: []string{"cursor-agent"}, Resume: flag("--resume"), Paste: true},
	{ID: "copilot", Name: "GitHub Copilot", Cmds: []string{"copilot"}, Resume: func(id string) []string { return []string{"--resume=" + id} }, Paste: true},
	{ID: "qwen-code", Name: "Qwen Code", Cmds: []string{"qwen"}, Resume: flag("--resume")},
	{ID: "droid", Name: "Droid", Cmds: []string{"droid"}, Resume: flag("--resume"), Paste: true},
	{ID: "grok", Name: "Grok", Cmds: []string{"grok"}, Resume: flag("--resume"), Paste: true},
	{ID: "kimi", Name: "Kimi", Cmds: []string{"kimi", "kimi-code"}, Resume: flag("--session"), Paste: true},
	{ID: "kiro", Name: "Kiro", Cmds: []string{"kiro-cli"}, Resume: flag("--resume-id"), Paste: true},
	{ID: "amp", Name: "Amp", Cmds: []string{"amp"}, Paste: true},
	{ID: "aider", Name: "Aider", Cmds: []string{"aider"}},
	{ID: "goose", Name: "Goose", Cmds: []string{"goose"}},
	{ID: "crush", Name: "Charm Crush", Cmds: []string{"crush"}, Paste: true},
	{ID: "cline", Name: "Cline", Cmds: []string{"cline"}, Paste: true},
	{ID: "aug", Name: "Auggie", Cmds: []string{"auggie"}, Paste: true},
	{ID: "continue", Name: "Continue", Cmds: []string{"cn"}, Paste: true},
	{ID: "kilo", Name: "Kilocode", Cmds: []string{"kilo"}, Paste: true},
	{ID: "mistral-vibe", Name: "Mistral Vibe", Cmds: []string{"vibe", "mistral-vibe"}, Paste: true},
	{ID: "codebuddy", Name: "CodeBuddy", Cmds: []string{"codebuddy", "cbc"}, Resume: flag("--resume"), Paste: true},
	{ID: "qoder", Name: "Qoder CLI", Cmds: []string{"qodercli", "qoder"}, Resume: flag("--resume"), Paste: true},
	{ID: "trae", Name: "Trae", Cmds: []string{"traecli"}, Paste: true},
	{ID: "devin", Name: "Devin", Cmds: []string{"devin"}, Resume: flag("--resume"), Paste: true},
	{ID: "hermes", Name: "Hermes", Cmds: []string{"hermes"}, Resume: flag("--resume"), Paste: true},
	{ID: "codebuff", Name: "Codebuff", Cmds: []string{"codebuff"}, Paste: true},
	{ID: "pi", Name: "Pi", Cmds: []string{"pi"}, Paste: true},
}

// Find returns the agent with id; "" is Claude Code.
func Find(id string) (Agent, bool) {
	if id == "" {
		id = Claude
	}
	for _, a := range Catalog {
		if a.ID == id {
			return a, true
		}
	}
	return Agent{}, false
}

// userBins are where CLIs installed for the user land, which a service's
// PATH (sailboat under systemd, say) leaves out.
func userBins() []string {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	var out []string
	for _, d := range []string{".local/bin", "bin", ".npm-global/bin", ".bun/bin", ".cargo/bin", ".opencode/bin", ".volta/bin", "go/bin"} {
		out = append(out, filepath.Join(home, d))
	}
	return append(out, "/opt/homebrew/bin", "/usr/local/bin")
}

// Path is where the agent's CLI is, or "" when it is not installed.
func (a Agent) Path() string {
	if p := a.lookPath(); p != "" {
		return p
	}
	if runtime.GOOS == "windows" {
		return ""
	}
	for _, dir := range userBins() {
		for _, c := range a.Cmds {
			if filepath.Base(c) != c {
				continue
			}
			p := filepath.Join(dir, c)
			if fi, err := os.Stat(p); err == nil && !fi.IsDir() && fi.Mode()&0o111 != 0 {
				return p
			}
		}
	}
	return ""
}

func (a Agent) lookPath() string {
	for _, c := range a.Cmds {
		if runtime.GOOS == "windows" && !strings.HasSuffix(c, ".exe") {
			for _, ext := range []string{".exe", ".cmd"} {
				if p, err := exec.LookPath(c + ext); err == nil {
					return p
				}
			}
		}
		if p, err := exec.LookPath(c); err == nil {
			if abs, err := filepath.Abs(p); err == nil {
				return abs
			}
			return p
		}
	}
	return ""
}

// ModeArgs are the flags that start agent id in the app's permission mode
// (Claude Code's names: bypassPermissions, auto, acceptEdits, plan).
// Codex skipping permissions is its "yolo" mode; acceptEdits is Codex's
// default workspace profile (it asks before what the sandbox stops), plan
// its read-only one. A running Codex switches with /permissions
// (CodexProfileFor).
func ModeArgs(id, mode string) []string {
	switch id {
	case "codex":
		switch mode {
		case "bypassPermissions":
			return []string{"--dangerously-bypass-approvals-and-sandbox"}
		case "auto":
			return []string{"--approve-for-me"}
		case "acceptEdits":
			return []string{"-s", "workspace-write", "-a", "on-request"}
		case "plan":
			return []string{"-s", "read-only"}
		}
	case "antigravity":
		switch mode {
		case "bypassPermissions":
			return []string{"--dangerously-skip-permissions"}
		case "auto":
			return []string{"--mode", "auto"}
		case "acceptEdits":
			return []string{"--mode", "accept-edits"}
		case "plan":
			return []string{"--mode", "plan"}
		}
	}
	return nil
}
