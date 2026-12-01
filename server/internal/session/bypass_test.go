package session

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

type permRecorder struct {
	Notifier
	mu    sync.Mutex
	asked []proto.PermissionRequest
}

func (r *permRecorder) Permission(req proto.PermissionRequest) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.asked = append(r.asked, req)
}
func (r *permRecorder) Alert(string, string, string, string)      {}
func (r *permRecorder) SessionState(proto.SessionInfo)            {}
func (r *permRecorder) PermissionResolved(string, string, string) {}
func (r *permRecorder) count() int                                { r.mu.Lock(); defer r.mu.Unlock(); return len(r.asked) }

// Skipping permissions, what Claude Code still asks about a tool is
// allowed at once; a question still goes to the user.
func TestBypassAllowsWhatClaudeStillAsks(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "s1", Title: "t"}); err != nil {
		t.Fatal(err)
	}
	rec := &permRecorder{}
	l := &live{m: &Manager{store: st, n: rec, cfg: &config.Config{}}, id: "s1", pending: map[string]*pending{}, preTool: map[string]string{}}
	bash := json.RawMessage(`{"command":"rm -rf /var/lib/x/downloads/*"}`)

	out := l.permission(context.Background(), hooks.Payload{ToolName: "Bash", ToolInput: bash, PermissionMode: "bypassPermissions"})
	if !strings.Contains(string(out), `"behavior":"allow"`) || rec.count() != 0 {
		t.Fatalf("bypass: %s, asked %d", out, rec.count())
	}
	// The mode as last seen counts when the hook does not say.
	l.mode = "bypassPermissions"
	out = l.permission(context.Background(), hooks.Payload{ToolName: "Bash", ToolInput: bash})
	if !strings.Contains(string(out), `"behavior":"allow"`) || rec.count() != 0 {
		t.Fatalf("bypass from the mode seen: %s", out)
	}

	// A question, and a tool outside bypass: asked (the hook is dropped here).
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	l.permission(ctx, hooks.Payload{ToolName: "AskUserQuestion", ToolInput: json.RawMessage(`{"questions":[{"question":"Which?"}]}`), PermissionMode: "bypassPermissions"})
	l.mode = "default"
	l.permission(ctx, hooks.Payload{ToolName: "Bash", ToolInput: bash, PermissionMode: "default"})
	if rec.count() != 2 {
		t.Fatalf("asked %d, want the question and the default-mode tool", rec.count())
	}
}
