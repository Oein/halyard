package session

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// agentFile is a subagent's transcript a test writes: a prompt, then calls
// and their results.
type agentFile struct {
	t     *testing.T
	m     *Manager
	id    string
	path  string
	codex bool
	calls int
}

func (f *agentFile) lines(from, to int) string {
	var b strings.Builder
	for i := from; i < to; i++ {
		if f.codex {
			fmt.Fprintf(&b, `{"timestamp":"2026-12-01T16:50:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"step %d"}]}}`+"\n", i)
			fmt.Fprintf(&b, `{"timestamp":"2026-12-01T16:50:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"done %d"}]}}`+"\n", i)
			continue
		}
		fmt.Fprintf(&b, `{"type":"assistant","uuid":"u%d","isSidechain":true,"timestamp":"2026-10-31T05:26:54Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t%d","name":"Bash","input":{"command":"step %d"}}]}}`+"\n", i, i, i)
		fmt.Fprintf(&b, `{"type":"user","uuid":"r%d","isSidechain":true,"timestamp":"2026-10-31T05:26:55Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t%d","content":"done %d"}]}}`+"\n", i, i, i)
	}
	return b.String()
}

// add appends n calls, two events each.
func (f *agentFile) add(n int) {
	f.t.Helper()
	f.append(f.lines(f.calls, f.calls+n))
	f.calls += n
}

func (f *agentFile) append(s string) {
	f.t.Helper()
	w, err := os.OpenFile(f.path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		f.t.Fatal(err)
	}
	defer w.Close()
	if _, err := w.WriteString(s); err != nil {
		f.t.Fatal(err)
	}
}

func (f *agentFile) page(p proto.SessionAgentParams) proto.SessionAgentResult {
	f.t.Helper()
	p.ID, p.AgentID = "c1", f.id
	r, err := f.m.AgentPage(p)
	if err != nil {
		f.t.Fatal(err)
	}
	return r
}

// agentFiles are a Claude subagent, one of a workflow run, and a Codex one.
func agentFiles(t *testing.T, run func(t *testing.T, f *agentFile)) {
	claudeFile := func(t *testing.T, sub string) *agentFile {
		m, _, _ := newCodexWatchLive(t, "")
		delete(m.lives, "c1")
		t.Setenv("CLAUDE_CONFIG_DIR", t.TempDir())
		cwd := t.TempDir()
		if _, err := m.store.UpdateSession("c1", func(s *store.Session) { s.Agent, s.Cwd, s.ClaudeID = "", cwd, "s1" }); err != nil {
			t.Fatal(err)
		}
		dir := filepath.Join(claude.AgentsDir(claude.TranscriptPath(cwd, "s1")), sub)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "agent-a1.meta.json"), []byte(`{"agentType":"Explore","description":"d"}`), 0o600); err != nil {
			t.Fatal(err)
		}
		f := &agentFile{t: t, m: m, id: "a1", path: filepath.Join(dir, "agent-a1.jsonl")}
		prompt := `{"type":"user","uuid":"p","isSidechain":true,"timestamp":"2026-10-31T05:26:51Z","message":{"role":"user","content":"go"}}` + "\n"
		if err := os.WriteFile(f.path, []byte(prompt), 0o600); err != nil {
			t.Fatal(err)
		}
		return f
	}
	t.Run("claude", func(t *testing.T) { run(t, claudeFile(t, "")) })
	t.Run("workflow", func(t *testing.T) { run(t, claudeFile(t, "workflows/wf_1")) })
	t.Run("codex", func(t *testing.T) {
		m, _, _ := newCodexWatchLive(t, cxParentID)
		delete(m.lives, "c1")
		path := cxPut(t, cxParent, cxChild)[1]
		run(t, &agentFile{t: t, m: m, id: cxChildID, path: path, codex: true})
	})
}

func TestAgentPages(t *testing.T) {
	agentFiles(t, func(t *testing.T, f *agentFile) {
		f.add(500)
		whole := f.page(proto.SessionAgentParams{})
		if len(whole.Events) < 1001 {
			t.Fatalf("whole timeline: %d events", len(whole.Events))
		}
		// An app from before paging gets the reply it always did.
		b, _ := json.Marshal(whole)
		var keys map[string]json.RawMessage
		_ = json.Unmarshal(b, &keys)
		if len(keys) != 2 || keys["agent"] == nil || keys["events"] == nil {
			t.Fatalf("a whole reply has %d fields", len(keys))
		}
		if !f.codex && whole.Agent.Tools != 500 {
			t.Fatalf("tools %d", whole.Agent.Tools)
		}

		// Backwards to the start, each page summed up as the whole is.
		r := f.page(proto.SessionAgentParams{Limit: 300})
		if len(r.Events) != 300 || !r.HasOlder || r.Mark == "" || r.Reset {
			t.Fatalf("first page: %d events, older %v, mark %q, reset %v", len(r.Events), r.HasOlder, r.Mark, r.Reset)
		}
		mark, got := r.Mark, r.Events
		for pages := 0; r.HasOlder; pages++ {
			if pages > 10 {
				t.Fatal("paging does not end")
			}
			r = f.page(proto.SessionAgentParams{Limit: 200, BeforeSeq: got[0].Seq, Mark: mark})
			if r.Reset || len(r.Events) == 0 || len(r.Events) > 200 {
				t.Fatalf("older page: %d events, reset %v", len(r.Events), r.Reset)
			}
			if !reflect.DeepEqual(r.Agent, whole.Agent) {
				t.Fatalf("a page's agent %+v, the whole's %+v", r.Agent, whole.Agent)
			}
			got = append(append([]proto.Event{}, r.Events...), got...)
		}
		if !reflect.DeepEqual(got, whole.Events) {
			t.Fatalf("pages make %d events, the whole has %d", len(got), len(whole.Events))
		}
	})
}

func TestAgentPageNewEvents(t *testing.T) {
	agentFiles(t, func(t *testing.T, f *agentFile) {
		f.add(200)
		r := f.page(proto.SessionAgentParams{Limit: 300})
		poll := func(mark string) proto.SessionAgentResult {
			return f.page(proto.SessionAgentParams{Limit: 300, Mark: mark})
		}
		if same := poll(r.Mark); len(same.Events) != 0 || same.Reset || same.Mark != r.Mark {
			t.Fatalf("nothing new: %d events, reset %v", len(same.Events), same.Reset)
		}
		// More than a page holds, all of it comes, and nothing else. A line
		// still being written is no event yet and changes no number.
		last := r.Events[len(r.Events)-1].Seq
		next := f.lines(f.calls, f.calls+1)
		f.add(250)
		half := f.lines(f.calls, f.calls+1)
		f.append(half[:40])
		more := poll(r.Mark)
		if len(more.Events) != 500 || more.Events[0].Seq != last+1 || more.Reset {
			t.Fatalf("%d new events, reset %v (after %q)", len(more.Events), more.Reset, next[:20])
		}
		f.append(half[40:])
		f.calls++
		rest := poll(more.Mark)
		if len(rest.Events) != 2 || rest.Reset || rest.Events[0].Seq != last+501 {
			t.Fatalf("after the half line: %d events, reset %v", len(rest.Events), rest.Reset)
		}
		// An older page asked for with a mark that new events came after.
		if old := f.page(proto.SessionAgentParams{Limit: 10, BeforeSeq: r.Events[0].Seq, Mark: r.Mark}); old.Reset || len(old.Events) != 10 {
			t.Fatalf("older page while it grows: %d events, reset %v", len(old.Events), old.Reset)
		}
	})
}

func TestAgentPageRewritten(t *testing.T) {
	agentFiles(t, func(t *testing.T, f *agentFile) {
		f.add(400)
		r := f.page(proto.SessionAgentParams{Limit: 300})
		b, err := os.ReadFile(f.path)
		if err != nil {
			t.Fatal(err)
		}
		// As many events under the same numbers, one of them another.
		b = bytes.Replace(b, []byte("step 20\""), []byte("other\""), 1)
		if err := os.WriteFile(f.path, b, 0o600); err != nil {
			t.Fatal(err)
		}
		f.add(1)
		for _, before := range []int64{0, r.Events[0].Seq} {
			got := f.page(proto.SessionAgentParams{Limit: 300, Mark: r.Mark, BeforeSeq: before})
			if !got.Reset || len(got.Events) != 300 || !got.HasOlder || got.Events[299].Seq != r.Events[299].Seq+2 {
				t.Fatalf("before %d: reset %v, %d events", before, got.Reset, len(got.Events))
			}
		}
		// Cut short.
		if err := os.Truncate(f.path, int64(bytes.LastIndex(b, []byte("step 10")))); err != nil {
			t.Fatal(err)
		}
		if got := f.page(proto.SessionAgentParams{Limit: 300, Mark: r.Mark}); !got.Reset || got.HasOlder {
			t.Fatalf("cut short: reset %v, %d events", got.Reset, len(got.Events))
		}
		if got := f.page(proto.SessionAgentParams{Limit: 300, Mark: "?"}); !got.Reset {
			t.Fatal("a mark of no timeline was taken")
		}
	})
}

// Turns a Codex subagent rolled back leave the timeline: what the app has
// is no longer how it begins.
func TestAgentPageRolledBack(t *testing.T) {
	agentFiles(t, func(t *testing.T, f *agentFile) {
		if !f.codex {
			t.Skip("Codex only")
		}
		f.append(`{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"again"}]}}` + "\n")
		f.add(5)
		r := f.page(proto.SessionAgentParams{Limit: 300})
		f.append(`{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}` + "\n")
		f.add(1)
		got := f.page(proto.SessionAgentParams{Limit: 300, Mark: r.Mark})
		if !got.Reset || len(got.Events) >= len(r.Events) {
			t.Fatalf("reset %v, %d events of %d", got.Reset, len(got.Events), len(r.Events))
		}
	})
}

// Pages of a transcript that does not change parse it once.
func TestAgentPagesReuseParse(t *testing.T) {
	agentFiles(t, func(t *testing.T, f *agentFile) {
		f.add(300)
		r := f.page(proto.SessionAgentParams{Limit: 300})
		if len(f.m.transcripts.entries) != 1 {
			t.Fatalf("%d cached", len(f.m.transcripts.entries))
		}
		first := &f.m.transcripts.entries[0].events[0]
		f.page(proto.SessionAgentParams{Limit: 200, BeforeSeq: r.Events[0].Seq, Mark: r.Mark})
		if &f.m.transcripts.entries[0].events[0] != first {
			t.Fatal("parsed again")
		}
		f.add(1)
		f.page(proto.SessionAgentParams{Limit: 300, Mark: r.Mark})
		if len(f.m.transcripts.entries) != 1 || &f.m.transcripts.entries[0].events[0] == first {
			t.Fatal("the old parse is kept")
		}
	})
}
