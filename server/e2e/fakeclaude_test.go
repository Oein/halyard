package e2e

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/term"

	"remotecl/server/internal/claude"
)

// fakeClaude imitates the parts of Claude Code's TUI that rcld relies on:
// the folder trust dialog, hooks from the --settings file, a transcript,
// bracketed-paste prompts and Esc. Prompts containing "perm" ask for
// permission to run a Bash command first.
func fakeClaude(args []string) {
	var id, settingsPath string
	resume := false
	for i := 0; i < len(args)-1; i++ {
		switch args[i] {
		case "--session-id":
			id = args[i+1]
		case "--resume":
			id, resume = args[i+1], true
		case "--settings":
			settingsPath = args[i+1]
		}
	}
	var settings struct {
		Hooks map[string][]struct {
			Hooks []struct {
				Command string `json:"command"`
			} `json:"hooks"`
		} `json:"hooks"`
	}
	b, _ := os.ReadFile(settingsPath)
	_ = json.Unmarshal(b, &settings)
	cwd, _ := os.Getwd()
	transcript := claude.TranscriptPath(cwd, id)
	_ = os.MkdirAll(filepath.Dir(transcript), 0o700)

	hook := func(event string, payload map[string]any) []byte {
		payload["session_id"] = id
		payload["transcript_path"] = transcript
		payload["cwd"] = cwd
		payload["hook_event_name"] = event
		in, _ := json.Marshal(payload)
		var out []byte
		for _, m := range settings.Hooks[event] {
			for _, h := range m.Hooks {
				cmd := exec.Command("sh", "-c", h.Command)
				cmd.Stdin = bytes.NewReader(in)
				out, _ = cmd.Output()
			}
		}
		return out
	}
	write := func(v any) {
		f, err := os.OpenFile(transcript, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			return
		}
		b, _ := json.Marshal(v)
		f.Write(append(b, '\n'))
		f.Close()
	}

	old, err := term.MakeRaw(0)
	if err == nil {
		defer term.Restore(0, old)
	}
	in := make(chan []byte, 16)
	go func() {
		buf := make([]byte, 4096)
		for {
			n, err := os.Stdin.Read(buf)
			if err != nil {
				close(in)
				return
			}
			in <- append([]byte(nil), buf[:n]...)
		}
	}()

	if os.Getenv("FAKE_TRUST") == "1" && !resume {
		draw := func(yes bool) {
			a, b := "❯", " "
			if yes {
				a, b = " ", "❯"
			}
			fmt.Printf("\x1b[2J\x1b[HQuick safety check: Is this a project you trust?\r\n\r\n %s No, exit\r\n %s Yes, I trust this folder\r\n", a, b)
		}
		draw(false)
		yes := false
	dialog:
		for chunk := range in {
			for _, c := range string(chunk) {
				switch c {
				case '\x1b', '[':
				case 'B':
					yes = true
					draw(true)
				case 'A':
					yes = false
					draw(false)
				case '\r':
					if !yes {
						os.Exit(1)
					}
					break dialog
				}
			}
		}
	}

	hook("SessionStart", map[string]any{"source": map[bool]string{true: "resume", false: "startup"}[resume]})
	fmt.Print("\x1b[2J\x1b[H> ")
	if !resume {
		write(map[string]any{"type": "ai-title", "aiTitle": "Fake session"})
	}

	var text []byte
	pasting := false
	msg := 0
	for chunk := range in {
		s := string(chunk)
		for len(s) > 0 {
			switch {
			case strings.HasPrefix(s, "\x1b[200~"):
				pasting, s = true, s[6:]
			case strings.HasPrefix(s, "\x1b[201~"):
				pasting, s = false, s[6:]
			case !pasting && s[0] == '\x1b':
				write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "text", "text": "[Request interrupted by user]"}}}})
				hook("Stop", map[string]any{})
				s = s[1:]
			case !pasting && s[0] == '\r':
				s = s[1:]
				prompt := string(text)
				text = nil
				if prompt == "" {
					continue
				}
				msg++
				mid := fmt.Sprintf("msg_%d", msg)
				write(map[string]any{"type": "user", "timestamp": time.Now(), "message": map[string]any{"role": "user", "content": prompt}})
				hook("UserPromptSubmit", map[string]any{"prompt": prompt})
				if strings.Contains(prompt, "perm") {
					input := map[string]any{"command": "echo hi"}
					hook("PreToolUse", map[string]any{"tool_name": "Bash", "tool_input": input, "tool_use_id": "toolu_" + mid})
					out := hook("PermissionRequest", map[string]any{"tool_name": "Bash", "tool_input": input})
					var d struct {
						HookSpecificOutput struct {
							Decision struct {
								Behavior string `json:"behavior"`
								Message  string `json:"message"`
							} `json:"decision"`
						} `json:"hookSpecificOutput"`
					}
					_ = json.Unmarshal(out, &d)
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "tool_use", "id": "toolu_" + mid, "name": "Bash", "input": input}}}})
					result, isErr := "hi", false
					if d.HookSpecificOutput.Decision.Behavior != "allow" {
						result, isErr = d.HookSpecificOutput.Decision.Message, true
					}
					write(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "tool_result", "tool_use_id": "toolu_" + mid, "content": result, "is_error": isErr}}}})
				}
				if strings.Contains(prompt, "demo") {
					// A richer turn for looking at the client's rendering.
					tool := func(id, name string, input map[string]any, result string) {
						write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "tool_use", "id": id, "name": name, "input": input}}}})
						write(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": []any{map[string]any{"type": "tool_result", "tool_use_id": id, "content": result}}}})
					}
					tool("t1"+mid, "TodoWrite", map[string]any{"todos": []any{
						map[string]any{"content": "Read the handler", "status": "completed"},
						map[string]any{"content": "Fix the off-by-one", "status": "in_progress"},
						map[string]any{"content": "Run the tests", "status": "pending"},
					}}, "Todos updated")
					tool("t2"+mid, "Read", map[string]any{"file_path": cwd + "/server/handler.go"}, "1\tpackage server\n2\t\n3\tfunc page(n int) int {\n4\t\treturn n * size\n5\t}")
					tool("t3"+mid, "Edit", map[string]any{"file_path": cwd + "/server/handler.go", "old_string": "func page(n int) int {\n\treturn n * size\n}", "new_string": "func page(n int) int {\n\treturn (n - 1) * size\n}"}, "The file has been updated.")
					tool("t4"+mid, "Bash", map[string]any{"command": "go test ./...", "description": "Run the tests"}, "ok  \texample/server\t0.412s")
					write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "Fixed the pagination bug: pages are **1-based**, so the offset is now\n\n```go\nreturn (n - 1) * size\n```\n\nAll tests pass. Next steps:\n\n- add a test for page 1\n- check `limit` handling"}}}})
					hook("Stop", map[string]any{})
					continue
				}
				write(map[string]any{"type": "assistant", "message": map[string]any{"id": mid, "role": "assistant", "content": []any{map[string]any{"type": "text", "text": "echo: " + prompt}}}})
				hook("Stop", map[string]any{})
			default:
				text = append(text, s[0])
				s = s[1:]
			}
		}
	}
}
