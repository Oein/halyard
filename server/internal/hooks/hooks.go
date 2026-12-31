// Package hooks connects Claude Code's hooks and statusline to sailboat.
//
// Each session gets its own settings file, passed with claude --settings,
// whose hooks run "sailboat hook <Event>". That command forwards the hook's
// payload over sailboat's unix socket and prints the daemon's answer, which
// for PermissionRequest is the user's decision from a client. Codex,
// whose hooks take the same payloads, gets some of them as config
// overrides (CodexHookArgs).
package hooks

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
)

// Environment passed to claude and inherited by its hooks.
const (
	EnvSocket  = "RCLD_SOCK"
	EnvSession = "RCLD_SESSION"
	EnvToken   = "RCLD_TOKEN"
)

// Events sailboat listens to. PostToolUse is left out on purpose: the
// transcript already records results, and every hook costs a process.
var Events = []string{
	"SessionStart",
	"SessionEnd",
	"UserPromptSubmit",
	"PreToolUse",
	"PermissionRequest",
	"Notification",
	"Stop",
	"StopFailure",
	"SubagentStart",
	"SubagentStop",
	"PreCompact",
	"PostCompact",
}

var toolEvents = map[string]bool{"PreToolUse": true, "PermissionRequest": true}

// WriteSettings writes the session's settings file and returns its path.
// self is the absolute path of the sailboat executable. Claude may read the
// folders in readable (absolute paths) without asking. memory, unless
// empty, is where it keeps its memory.
//
// The hooks get the way back to sailboat (link) as arguments, not only in the
// environment: Claude Code can scrub variables named like secrets
// (CLAUDE_CODE_SUBPROCESS_ENV_SCRUB) from what hooks see, and the file is
// only readable by its owner.
func WriteSettings(dir, self string, link Link, permissionTimeout time.Duration, memory string, readable ...string) (string, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	q := shellQuote(self)
	hooks := map[string]any{}
	for _, ev := range Events {
		h := map[string]any{"type": "command", "command": HookCommand(self, ev, link)}
		if ev == "PermissionRequest" {
			// Long enough for the user to pick up their phone.
			h["timeout"] = int((permissionTimeout + 30*time.Second).Seconds())
		} else {
			h["timeout"] = 10
		}
		entry := map[string]any{"hooks": []any{h}}
		if toolEvents[ev] {
			entry["matcher"] = "*"
		}
		hooks[ev] = []any{entry}
	}
	settings := map[string]any{
		// Sessions may switch to bypass mode from the app; its one-time
		// confirmation dialog cannot be answered from there.
		"skipDangerousModePermissionPrompt": true,
		"hooks":                             hooks,
		"statusLine":                        map[string]any{"type": "command", "command": q + " statusline" + linkArgs(link), "padding": 0},
	}
	// sailboat's own MCP tools (sailboat mcp) only reach the user's app.
	allow := []string{"mcp__halyard__share_port", "mcp__halyard__unshare_port", "mcp__halyard__list_shared_ports"}
	for _, d := range readable {
		// "//" marks an absolute path in permission rules.
		allow = append(allow, "Read(/"+filepath.ToSlash(d)+"/**)")
	}
	settings["permissions"] = map[string]any{"allow": allow}
	if memory != "" {
		settings["autoMemoryDirectory"] = memory
	}
	b, _ := json.MarshalIndent(settings, "", "  ")
	path := filepath.Join(dir, "settings.json")
	return path, config.WriteFileAtomic(path, b, 0o600)
}

// HookCommand is the shell command that runs "sailboat hook <event>" for the
// session link names.
func HookCommand(self, event string, link Link) string {
	return shellQuote(self) + " hook " + event + linkArgs(link)
}

// linkArgs are link's parts as a command's last arguments, quoted.
func linkArgs(link Link) string {
	if link.Socket == "" {
		return ""
	}
	return " " + shellQuote(link.Socket) + " " + shellQuote(link.Session) + " " + shellQuote(link.Token)
}

// CodexEvents are the hooks sailboat gives Codex. Its turns' start and end
// come from its rollout (session/codexstate.go), so Stop and
// UserPromptSubmit would only tell them twice.
var CodexEvents = []string{"SessionStart", "PreToolUse", "PermissionRequest"}

// CodexHookArgs are the flags that give Codex (0.172 or later) sailboat's
// hooks for this run only, as config overrides: Codex takes Claude Code's
// hook payloads and answers. Hooks from flags are not trusted until the
// user reviews them in /hooks; the bypass flag runs them at once. It also
// runs the user's own hooks from ~/.codex/hooks.json that they never
// trusted.
func CodexHookArgs(self string, link Link, permissionTimeout time.Duration) []string {
	args := []string{"--dangerously-bypass-hook-trust"}
	for _, ev := range CodexEvents {
		timeout := 10
		if ev == "PermissionRequest" {
			timeout = int((permissionTimeout + 30*time.Second).Seconds())
		}
		matcher := ""
		if toolEvents[ev] {
			matcher = `matcher="*",`
		}
		args = append(args, "-c", fmt.Sprintf(`hooks.%s=[{%shooks=[{type="command",command=%s,timeout=%d}]}]`,
			ev, matcher, tomlString(HookCommand(self, ev, link)), timeout))
	}
	return args
}

// CodexMCPArgs are the flags that give Codex sailboat's MCP server for this
// run, as WriteMCPConfig gives it to Claude Code. Its tools only reach
// the user's app: Codex runs them without asking
// (default_tools_approval_mode "approve", McpServerConfig in
// codex-rs/config/src/mcp_types.rs).
func CodexMCPArgs(self string, link Link) []string {
	return []string{
		"-c", "mcp_servers.halyard.command=" + tomlString(self),
		"-c", "mcp_servers.halyard.args=[" + strings.Join([]string{tomlString("mcp"), tomlString(link.Socket), tomlString(link.Session), tomlString(link.Token)}, ",") + "]",
		"-c", `mcp_servers.halyard.default_tools_approval_mode="approve"`,
	}
}

// tomlString is s as a TOML basic string. A literal one cannot hold the
// single quotes shell quoting puts in a command.
func tomlString(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range s {
		switch {
		case r == '\\':
			b.WriteString(`\\`)
		case r == '"':
			b.WriteString(`\"`)
		case r == '\n':
			b.WriteString(`\n`)
		case r == '\t':
			b.WriteString(`\t`)
		case r == '\r':
			b.WriteString(`\r`)
		case r < 0x20 || r == 0x7f:
			fmt.Fprintf(&b, `\u%04X`, r)
		default:
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String()
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// RunHook implements "sailboat hook <event>". It never fails loudly: a broken
// daemon must not break the user's claude session, so on any error it
// prints an empty object and lets Claude Code carry on as if no hook ran.
func RunHook(event string, args ...string) {
	payload, _ := readAllStdin()
	out := forward(event, payload, linkFrom(args))
	if len(out) == 0 {
		out = []byte("{}")
	}
	os.Stdout.Write(append(out, '\n'))
}

// Link is how a hook reaches the session that runs it.
type Link struct{ Socket, Session, Token string }

// linkFrom reads the link from a hook's arguments, else its environment.
// None in a background job's worker: it inherits the session's settings
// and environment, but its hooks are about another conversation.
func linkFrom(args []string) Link {
	if os.Getenv("CLAUDE_JOB_DIR") != "" {
		return Link{}
	}
	if len(args) == 3 {
		return Link{Socket: args[0], Session: args[1], Token: args[2]}
	}
	return Link{Socket: os.Getenv(EnvSocket), Session: os.Getenv(EnvSession), Token: os.Getenv(EnvToken)}
}

func forward(event string, payload []byte, link Link) []byte {
	sock, session, token := link.Socket, link.Session, link.Token
	if sock == "" || session == "" || len(payload) == 0 || !json.Valid(payload) {
		return nil
	}
	wait := 5 * time.Second
	if event == "PermissionRequest" {
		wait = 24 * time.Hour // the settings file's hook timeout governs
	}
	var res ipc.HookResult
	err := ipc.Call(sock, wait, ipc.Request{Op: ipc.OpHook, Session: session, Token: token, Event: event, Payload: payload}, &res)
	if err != nil {
		return nil
	}
	return res.Output
}

// RunStatusline implements "sailboat statusline": forward the payload, print
// the line Claude Code shows under the prompt.
func RunStatusline(args ...string) {
	payload, _ := readAllStdin()
	link := linkFrom(args)
	sock, session, token := link.Socket, link.Session, link.Token
	if sock != "" && session != "" && json.Valid(payload) {
		_ = ipc.Call(sock, 2*time.Second, ipc.Request{Op: ipc.OpStatus, Session: session, Token: token, Payload: payload}, nil)
	}
	fmt.Println(StatusText(payload))
}

// StatusText renders a short statusline: model and context use.
func StatusText(payload []byte) string {
	var s struct {
		Model struct {
			DisplayName string `json:"display_name"`
		} `json:"model"`
		ContextWindow struct {
			UsedPercentage *float64 `json:"used_percentage"`
		} `json:"context_window"`
	}
	_ = json.Unmarshal(payload, &s)
	parts := []string{"remote-cl"}
	if s.Model.DisplayName != "" {
		parts = append(parts, s.Model.DisplayName)
	}
	if s.ContextWindow.UsedPercentage != nil {
		parts = append(parts, fmt.Sprintf("ctx %.0f%%", *s.ContextWindow.UsedPercentage))
	}
	return strings.Join(parts, " · ")
}

func readAllStdin() ([]byte, error) {
	var b []byte
	buf := make([]byte, 64<<10)
	for {
		n, err := os.Stdin.Read(buf)
		b = append(b, buf[:n]...)
		if err != nil {
			return b, nil
		}
	}
}

// Payload fields sailboat reads from hook input.
type Payload struct {
	SessionID        string               `json:"session_id"`
	TranscriptPath   string               `json:"transcript_path"`
	Cwd              string               `json:"cwd"`
	HookEventName    string               `json:"hook_event_name"`
	Source           string               `json:"source"`
	Model            string               `json:"model"`
	PermissionMode   string               `json:"permission_mode"`
	Prompt           string               `json:"prompt"`
	ToolName         string               `json:"tool_name"`
	ToolInput        json.RawMessage      `json:"tool_input"`
	ToolUseID        string               `json:"tool_use_id"`
	Suggestions      []json.RawMessage    `json:"permission_suggestions"`
	Message          string               `json:"message"`
	NotificationType string               `json:"notification_type"`
	Error            string               `json:"error"`
	Trigger          string               `json:"trigger"`        // PreCompact, PostCompact: manual or auto
	ThinkingLevel    string               `json:"thinking_level"` // pi's extension (pi.go)
	Status           json.RawMessage      `json:"status"`         // pi's extension: a statusline payload
	Models           []proto.ModelChoice  `json:"models"`         // pi's extension
	Commands         []proto.SlashCommand `json:"commands"`       // pi's extension
	// LastAssistantMessage is the turn's reply, in Stop (newer Claude Code).
	LastAssistantMessage string `json:"last_assistant_message"`
}

// Decision builds a PermissionRequest hook's output.
func Decision(behavior, message string, updatedInput json.RawMessage, permissions []json.RawMessage) []byte {
	d := map[string]any{"behavior": behavior}
	if message != "" && behavior == "deny" {
		d["message"] = message
	}
	if len(updatedInput) > 0 {
		d["updatedInput"] = updatedInput
	}
	if len(permissions) > 0 {
		d["updatedPermissions"] = permissions
	}
	b, _ := json.Marshal(map[string]any{
		"hookSpecificOutput": map[string]any{"hookEventName": "PermissionRequest", "decision": d},
	})
	return b
}

// WriteMCPConfig writes the session's MCP config (for --mcp-config) and
// returns its path: sailboat's own server, "sailboat mcp" (see package mcp).
func WriteMCPConfig(dir, self string, link Link) (string, error) {
	cfg := map[string]any{"mcpServers": map[string]any{
		"halyard": map[string]any{
			"type":    "stdio",
			"command": self,
			"args":    []string{"mcp", link.Socket, link.Session, link.Token},
		},
	}}
	b, _ := json.MarshalIndent(cfg, "", "  ")
	path := filepath.Join(dir, "mcp.json")
	if err := os.WriteFile(path, b, 0o600); err != nil {
		return "", err
	}
	return path, nil
}
