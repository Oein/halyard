package session

import (
	"path/filepath"
	"testing"

	"remotecl/server/internal/config"
	"remotecl/server/internal/store"
)

// A model and effort picked before the start stay with their agent only:
// another agent would fail to start with them.
func TestSetAgentDropsTheOtherAgentsModel(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "s1", Title: "t", Agent: "codex", Model: "gpt-x", Effort: "high"}); err != nil {
		t.Fatal(err)
	}
	m := &Manager{store: st, n: &permRecorder{}, cfg: &config.Config{}, lives: map[string]*live{}}

	if _, err := m.SetAgent("s1", "claude"); err != nil {
		t.Fatal(err)
	}
	s, _ := st.Session("s1")
	if s.Agent != "" || s.Model != "" || s.Effort != "" {
		t.Fatalf("after switching: agent %q, model %q, effort %q", s.Agent, s.Model, s.Effort)
	}

	if _, err := m.SetModel("s1", "opus", "max"); err != nil {
		t.Fatal(err)
	}
	// The same agent again keeps what was picked.
	if _, err := m.SetAgent("s1", "claude"); err != nil {
		t.Fatal(err)
	}
	if s, _ = st.Session("s1"); s.Model != "opus" || s.Effort != "max" {
		t.Fatalf("same agent: model %q, effort %q", s.Model, s.Effort)
	}
}
