package agents

import (
	"os"
	"path/filepath"
	"testing"

	"remotecl/server/internal/proto"
)

func TestCodexCommands(t *testing.T) {
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	names := func(model string) map[string]string {
		out := map[string]string{}
		for _, c := range CodexCommands(t.TempDir(), model, false) {
			if _, dup := out[c.Name]; dup {
				t.Fatalf("%s twice", c.Name)
			}
			out[c.Name] = c.Description
		}
		return out
	}
	got := names("")
	for _, n := range []string{"security-review", "pr-comments", "memory", "context", "cost", "add-dir", "rewind", "new", "quit", "exit", "btw", "side", "resume", "clear", "fork", "fast"} {
		if _, ok := got[n]; ok {
			t.Errorf("%s offered", n)
		}
	}
	for _, n := range []string{"model", "permissions", "plan", "diff", "goal", "compact", "review", "approve", "status", "subagents"} {
		if got[n] == "" {
			t.Errorf("%s missing", n)
		}
	}
	for _, c := range CodexCommands("", "", false) {
		switch c.Name {
		case "compact", "review", "init", "plan", "recap", "export":
			if !c.IdleOnly {
				t.Errorf("%s not idle-only", c.Name)
			}
		case "model", "permissions", "diff", "status":
			if !c.Terminal || c.IdleOnly {
				t.Errorf("%s %+v", c.Name, c)
			}
		}
	}

	// With Codex's hooks, sailboat follows it to another thread: the commands
	// that start one are offered.
	threads := map[string]proto.SlashCommand{}
	for _, c := range CodexCommands("", "", true) {
		threads[c.Name] = c
	}
	for _, n := range []string{"new", "clear", "fork", "resume"} {
		if threads[n].Description == "" {
			t.Errorf("%s missing with hooks", n)
		}
	}
	if !threads["resume"].Terminal || threads["new"].Terminal {
		t.Errorf("resume %+v new %+v", threads["resume"], threads["new"])
	}
	if _, ok := threads["quit"]; ok {
		t.Error("quit offered with hooks")
	}

	// Service tiers: only those the model lists.
	cache := `{"models":[
	 {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","service_tiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"},{"id":"ultrafast","name":"Ultrafast","description":"The fastest available responses for latency-sensitive work."}]},
	 {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","service_tiers":[{"id":"priority","name":"Fast","description":"1.5x speed"}]},
	 {"slug":"gpt-plain","display_name":"GPT-Plain"}
	]}`
	if err := os.WriteFile(filepath.Join(home, "models_cache.json"), []byte(cache), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := names("gpt-6.2-sol"); got["fast"] != "2배 빠르게, 사용량 증가" || got["ultrafast"] == "" {
		t.Fatalf("sol: fast %q ultrafast %q", got["fast"], got["ultrafast"])
	}
	if got := names("gpt-6-luna"); got["fast"] != "1.5배 빠르게" || got["ultrafast"] != "" {
		t.Fatalf("luna: fast %q ultrafast %q", got["fast"], got["ultrafast"])
	}
	if got := names("gpt-plain"); got["fast"] != "" {
		t.Fatal("a tier the model does not list")
	}

	// Custom prompts are not Codex 0.172's: none offered.
	if err := os.MkdirAll(filepath.Join(home, "prompts"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, "prompts", "deploy.md"), []byte("---\ndescription: Deploy it\n---\nDeploy.\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for n := range names("gpt-plain") {
		if filepath.Base(n) != n || n == "prompts:deploy" || n == "deploy" {
			t.Fatalf("prompt offered: %s", n)
		}
	}
}
