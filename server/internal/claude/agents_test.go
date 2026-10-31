package claude

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAgents(t *testing.T) {
	root := t.TempDir()
	transcript := filepath.Join(root, "s.jsonl")
	dir := AgentsDir(transcript)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	write := func(name, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("agent-a1.meta.json", `{"agentType":"Explore","description":"Read files","toolUseId":"toolu_1","requestShape":"background"}`)
	write("agent-a1.jsonl", `{"type":"user","isSidechain":true,"timestamp":"2026-10-31T05:26:51Z","message":{"role":"user","content":"read f1.txt"}}
{"type":"assistant","isSidechain":true,"timestamp":"2026-10-31T05:26:54Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/x/f1.txt"}}]}}
`)
	var c AgentCache
	got := c.List(transcript)
	if len(got) != 1 {
		t.Fatalf("got %d agents", len(got))
	}
	a := got[0]
	if a.ID != "a1" || a.Type != "Explore" || a.Description != "Read files" || !a.Background || !a.Running {
		t.Fatalf("agent = %+v", a)
	}
	if a.Tools != 1 || a.Activity != "Read f1.txt" || a.StartedAt.IsZero() {
		t.Fatalf("summary = %+v", a)
	}

	write("agent-a1.meta.json", `{"agentType":"Explore","description":"Read files","finished":true}`)
	if got := c.List(transcript); got[0].Running {
		t.Fatal("finished agent still running")
	}

	info, evs, err := Agent(transcript, "a1")
	if err != nil || len(evs) != 2 || info.Tools != 1 {
		t.Fatalf("Agent = %+v, %d events, %v", info, len(evs), err)
	}
	if _, _, err := Agent(transcript, "../s"); err == nil {
		t.Fatal("read outside the subagents folder")
	}
}
