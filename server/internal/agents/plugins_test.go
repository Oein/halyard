package agents

import (
	"slices"
	"testing"

	"remotecl/server/internal/plugins"
)

func TestRegisterPluginHandlers(t *testing.T) {
	original := Catalog
	Catalog = slices.Clone(Catalog)
	t.Cleanup(func() { Catalog = original })
	RegisterPlugins([]plugins.Plugin{{Agents: []plugins.Agent{
		{ID: "demo.alt", Name: "Alternate", Command: "alt", Args: []string{"--key={id}", "a b"}, Resume: []string{"resume", "{id}"}, Paste: true, Replaces: "codex"},
		{ID: "demo.other", Name: "Other", Command: "other"},
		{ID: "codex", Command: "collision"},
	}}})
	builtin, ok := Find("codex")
	if !ok || builtin.Plugin != nil || builtin.Cmds[0] != "codex" {
		t.Fatal("lost built-in codex handler")
	}
	a, ok := Find("demo.alt")
	if !ok || !a.Paste || a.Cmds[0] != "alt" {
		t.Fatalf("registration: %+v", a)
	}
	if got := a.Plugin.Args("one", true); !slices.Equal(got, []string{"--key=one", "a b", "resume", "one"}) {
		t.Fatalf("resume: %q", got)
	}
	if got := a.Plugin.Args("two", false); !slices.Equal(got, []string{"--key=two", "a b"}) {
		t.Fatalf("launch: %q", got)
	}
}
