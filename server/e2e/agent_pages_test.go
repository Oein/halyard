package e2e

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// A subagent's conversation over the wire: whole for an app that asks for
// no page, else in pages, then only what is new.
func TestSubagentPages(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: t.TempDir()})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	st, err := e.st.Session(s.ID)
	if err != nil {
		t.Fatal(err)
	}
	dir := claude.AgentsDir(claude.TranscriptPath(st.Cwd, st.ClaudeID))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	var b strings.Builder
	write := func(n int) {
		t.Helper()
		for i := strings.Count(b.String(), "\n"); n > 0; n-- {
			fmt.Fprintf(&b, `{"type":"assistant","uuid":"u%d","isSidechain":true,"message":{"role":"assistant","content":[{"type":"text","text":"reply %d"}]}}`+"\n", i, i)
			i++
		}
		if err := os.WriteFile(filepath.Join(dir, "agent-a1.jsonl"), []byte(b.String()), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(550)
	if err := os.WriteFile(filepath.Join(dir, "agent-a1.meta.json"), []byte(`{"agentType":"Explore"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	ask := func(more map[string]any) proto.SessionAgentResult {
		t.Helper()
		params := map[string]any{"id": s.ID, "agentId": "a1"}
		for k, v := range more {
			params[k] = v
		}
		return call[proto.SessionAgentResult](t, c, "session.agent", params)
	}
	if r := ask(nil); len(r.Events) != 550 || r.Mark != "" || r.HasOlder {
		t.Fatalf("whole: %d events, mark %q, older %v", len(r.Events), r.Mark, r.HasOlder)
	}
	first := ask(map[string]any{"limit": 300})
	if len(first.Events) != 300 || !first.HasOlder || first.Mark == "" {
		t.Fatalf("first page: %d events, mark %q, older %v", len(first.Events), first.Mark, first.HasOlder)
	}
	older := ask(map[string]any{"limit": 300, "beforeSeq": first.Events[0].Seq, "mark": first.Mark})
	if len(older.Events) != 250 || older.HasOlder || older.Reset || older.Events[249].Seq+1 != first.Events[0].Seq {
		t.Fatalf("older page: %d events, older %v, reset %v", len(older.Events), older.HasOlder, older.Reset)
	}
	write(2)
	if r := ask(map[string]any{"limit": 300, "mark": first.Mark}); len(r.Events) != 2 || r.Reset || r.Events[1].Text != "reply 551" {
		t.Fatalf("new events: %d, reset %v", len(r.Events), r.Reset)
	}
}
