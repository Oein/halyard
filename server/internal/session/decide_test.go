package session

import (
	"encoding/json"
	"testing"

	"remotecl/server/internal/proto"
)

func TestDecide(t *testing.T) {
	q := proto.PermissionRequest{Kind: "question", Input: json.RawMessage(`{"questions":[{"question":"Pick","options":[{"label":"A"},{"label":"B"}]}]}`)}
	out := decide(q, proto.PermissionRespondParams{Behavior: "allow", Answers: map[string]string{"Pick": "B"}})
	var d struct {
		HookSpecificOutput struct {
			HookEventName string `json:"hookEventName"`
			Decision      struct {
				Behavior           string            `json:"behavior"`
				Message            string            `json:"message"`
				UpdatedInput       json.RawMessage   `json:"updatedInput"`
				UpdatedPermissions []json.RawMessage `json:"updatedPermissions"`
			} `json:"decision"`
		} `json:"hookSpecificOutput"`
	}
	if err := json.Unmarshal(out, &d); err != nil {
		t.Fatal(err)
	}
	if d.HookSpecificOutput.HookEventName != "PermissionRequest" || d.HookSpecificOutput.Decision.Behavior != "allow" {
		t.Fatalf("%s", out)
	}
	var in struct {
		Answers   map[string]string `json:"answers"`
		Questions []any             `json:"questions"`
	}
	_ = json.Unmarshal(d.HookSpecificOutput.Decision.UpdatedInput, &in)
	if in.Answers["Pick"] != "B" || len(in.Questions) != 1 {
		t.Fatalf("updatedInput %s", d.HookSpecificOutput.Decision.UpdatedInput)
	}

	tool := proto.PermissionRequest{Kind: "tool", Suggestions: []json.RawMessage{json.RawMessage(`{"type":"setMode","mode":"acceptEdits","destination":"session"}`)}}
	zero := 0
	out = decide(tool, proto.PermissionRespondParams{Behavior: "allow", ApplySuggestion: &zero})
	_ = json.Unmarshal(out, &d)
	if len(d.HookSpecificOutput.Decision.UpdatedPermissions) != 1 {
		t.Fatalf("suggestion not applied: %s", out)
	}

	out = decide(tool, proto.PermissionRespondParams{Behavior: "deny"})
	d.HookSpecificOutput.Decision.Message = ""
	_ = json.Unmarshal(out, &d)
	if d.HookSpecificOutput.Decision.Behavior != "deny" || d.HookSpecificOutput.Decision.Message == "" {
		t.Fatalf("deny: %s", out)
	}
	if decide(tool, proto.PermissionRespondParams{Behavior: "terminal"}) != nil {
		t.Fatal("terminal should hand back to the TUI")
	}
}

func TestWorktreeName(t *testing.T) {
	for _, c := range []struct{ asked, title, prompt, want string }{
		{"", "Fix login bug!", "", "fix-login-bug"},
		{"My_Branch", "x", "", "my-branch"},
		{"", "로그인 버그", "fix the login page please, it breaks on Safari and Firefox", "fix-the-login-page-please-it-breaks-on-s"},
		{"", "버그", "고쳐줘", "session-12345678"},
	} {
		if got := worktreeName(c.asked, c.title, c.prompt, "12345678-aaaa"); got != c.want {
			t.Errorf("worktreeName(%q,%q,%q) = %q, want %q", c.asked, c.title, c.prompt, got, c.want)
		}
	}
}

func TestPromptTitleSkipsPasteTags(t *testing.T) {
	if got := promptTitle("<pasted_content id=\"9eb5\">\nfix this error\n</pasted_content>"); got != "fix this error" {
		t.Fatalf("got %q", got)
	}
}
