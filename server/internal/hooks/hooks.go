// Package hooks connects Claude Code's hooks and statusline to rcld.
//
// Each session gets its own settings file, passed with claude --settings,
// whose hooks run "rcld hook <Event>". That command forwards the hook's
// payload over rcld's unix socket and prints the daemon's answer, which
// for PermissionRequest is the user's decision from a client.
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
)

// Environment passed to claude and inherited by its hooks.
const (
	EnvSocket  = "RCLD_SOCK"
	EnvSession = "RCLD_SESSION"
	EnvToken   = "RCLD_TOKEN"
)

// Events rcld listens to. PostToolUse is left out on purpose: the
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
// self is the absolute path of the rcld executable. Claude may read the
// folders in readable (absolute paths) without asking.
func WriteSettings(dir, self string, permissionTimeout time.Duration, readable ...string) (string, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	q := shellQuote(self)
	hooks := map[string]any{}
	for _, ev := range Events {
		h := map[string]any{"type": "command", "command": q + " hook " + ev}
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
		"statusLine":                        map[string]any{"type": "command", "command": q + " statusline", "padding": 0},
	}
	if len(readable) > 0 {
		var allow []string
		for _, d := range readable {
			// "//" marks an absolute path in permission rules.
			allow = append(allow, "Read(/"+filepath.ToSlash(d)+"/**)")
		}
		settings["permissions"] = map[string]any{"allow": allow}
	}
	b, _ := json.MarshalIndent(settings, "", "  ")
	path := filepath.Join(dir, "settings.json")
	return path, config.WriteFileAtomic(path, b, 0o600)
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// RunHook implements "rcld hook <event>". It never fails loudly: a broken
// daemon must not break the user's claude session, so on any error it
// prints an empty object and lets Claude Code carry on as if no hook ran.
func RunHook(event string) {
	payload, _ := readAllStdin()
	out := forward(event, payload)
	if len(out) == 0 {
		out = []byte("{}")
	}
	os.Stdout.Write(append(out, '\n'))
}

func forward(event string, payload []byte) []byte {
	sock, session, token := os.Getenv(EnvSocket), os.Getenv(EnvSession), os.Getenv(EnvToken)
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

// RunStatusline implements "rcld statusline": forward the payload, print
// the line Claude Code shows under the prompt.
func RunStatusline() {
	payload, _ := readAllStdin()
	sock, session, token := os.Getenv(EnvSocket), os.Getenv(EnvSession), os.Getenv(EnvToken)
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

// Payload fields rcld reads from hook input.
type Payload struct {
	SessionID        string            `json:"session_id"`
	TranscriptPath   string            `json:"transcript_path"`
	Cwd              string            `json:"cwd"`
	HookEventName    string            `json:"hook_event_name"`
	Source           string            `json:"source"`
	Model            string            `json:"model"`
	PermissionMode   string            `json:"permission_mode"`
	Prompt           string            `json:"prompt"`
	ToolName         string            `json:"tool_name"`
	ToolInput        json.RawMessage   `json:"tool_input"`
	ToolUseID        string            `json:"tool_use_id"`
	Suggestions      []json.RawMessage `json:"permission_suggestions"`
	Message          string            `json:"message"`
	NotificationType string            `json:"notification_type"`
	Error            string            `json:"error"`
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
