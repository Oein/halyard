package session

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/config"
	"remotecl/server/internal/plugins"
	"remotecl/server/internal/store"
)

func TestPluginAgentsRequireExplicitSelection(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	original := agents.Catalog
	agents.Catalog = nil
	t.Cleanup(func() { agents.Catalog = original })
	agents.RegisterPlugins([]plugins.Plugin{{Agents: []plugins.Agent{
		{ID: "test.wrapper", Name: "Wrapper", Command: exe},
	}}})
	a, ok := agents.Find("test.wrapper")
	if !ok || a.Path() == "" {
		t.Fatal("plugin wrapper unavailable for explicit selection")
	}
	m := Manager{cfg: &config.Config{ClaudePath: "nonexistent-test-claude"}}
	if got := m.defaultAgent(); got != "" {
		t.Fatalf("implicit plugin selected: %s", got)
	}
	if got := m.Agents(); len(got) != 0 {
		t.Fatalf("plugin exposed to legacy clients: %+v", got)
	}
}

func TestPluginLaunchRejectsChangedManifest(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "plugin.json")
	data := []byte(`{"apiVersion":1,"name":"Test","version":"1","id":"test","agents":[{"id":"test.agent","name":"Test","command":"unused"}]}`)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	p, err := plugins.Read(dir)
	if err != nil {
		t.Fatal(err)
	}
	original := agents.Catalog
	agents.Catalog = nil
	t.Cleanup(func() { agents.Catalog = original })
	agents.RegisterPlugins([]plugins.Plugin{p})
	if err := os.WriteFile(path, append(data, '\n'), 0600); err != nil {
		t.Fatal(err)
	}
	err = (&Manager{}).launchAgent(store.Session{Agent: "test.agent"}, "")
	if err == nil || !strings.Contains(err.Error(), "changed") {
		t.Fatalf("expected manifest change error, got %v", err)
	}
}
