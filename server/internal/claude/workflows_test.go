package claude

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/proto"
)

func write(t *testing.T, path, s string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(s), 0o644); err != nil {
		t.Fatal(err)
	}
}

// A run under way, as Claude Code leaves it on disk, and one that ended:
// the counts, phase and tokens match what its terminal shows.
func TestWorkflowRuns(t *testing.T) {
	dir := t.TempDir()
	tr := filepath.Join(dir, "s1.jsonl")
	write(t, tr, "")
	sess := filepath.Join(dir, "s1")
	write(t, filepath.Join(sess, "workflows", "scripts", "cost-research-wf_aaa-111.js"),
		"export const meta = {\n  name: 'cost-research',\n  description: \"Price it out\",\n  phases: [{ title: 'Research', detail: 'x' }, { title: `Verify` }],\n}\nphase('Research')\n")
	run := filepath.Join(sess, "subagents", "workflows", "wf_aaa-111")
	write(t, filepath.Join(run, "journal.jsonl"),
		`{"type":"launched"}`+"\n"+
			`{"type":"started","key":"k1","agentId":"a1","label":"research:aws","phase":"Research"}`+"\n"+
			`{"type":"started","key":"k2","agentId":"a2","label":"verify:aws","phase":"Verify"}`+"\n"+
			`{"type":"result","key":"k1","agentId":"a1","result":"ok"}`+"\n"+
			`{"type":"started","key":"k3","agentId":"a3"`) // half-written
	usage := func(in, cc, cr int) string {
		return `{"type":"assistant","timestamp":"2026-11-29T18:40:00Z","message":{"id":"m","model":"claude-opus-5-6","role":"assistant","content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":` +
			itoa(in) + `,"cache_creation_input_tokens":` + itoa(cc) + `,"cache_read_input_tokens":` + itoa(cr) + `,"output_tokens":9}}}` + "\n"
	}
	user := `{"type":"user","timestamp":"2026-11-29T18:36:25Z","message":{"role":"user","content":"go"}}` + "\n"
	write(t, filepath.Join(run, "agent-a1.jsonl"), user+usage(1, 100, 900)+usage(2, 200, 1000))
	write(t, filepath.Join(run, "agent-a2.jsonl"), user+usage(3, 0, 500))
	write(t, filepath.Join(sess, "workflows", "wf_bbb-222.json"), `{"runId":"wf_bbb-222","workflowName":"review","summary":"Review it","status":"completed",
		"startTime":1795967495136,"durationMs":60000,"totalTokens":4242,"phases":[{"title":"Review"}],
		"workflowProgress":[{"type":"workflow_phase","index":1,"title":"Review"},
		{"type":"workflow_agent","label":"review:a","phaseTitle":"Review","agentId":"b1","model":"claude-sonnet-5-6","state":"done","tokens":4242,"toolCalls":3}]}`)

	in, _ := json.Marshal(map[string]string{"script": "export const meta = {name:'cost-research'}"})
	note, _ := json.Marshal(proto.TaskNote{TaskID: "wtask2", Status: "completed"})
	events := []proto.Event{
		{Kind: proto.KindToolUse, ToolName: "Workflow", ToolUseID: "toolu_1", Input: in},
		{Kind: proto.KindToolResult, ToolUseID: "toolu_1", Text: "Workflow launched in background. Task ID: wtask1\nRun ID: wf_aaa-111\n"},
		{Kind: proto.KindToolUse, ToolName: "Workflow", ToolUseID: "toolu_2", Input: in},
		{Kind: proto.KindToolResult, ToolUseID: "toolu_2", Text: "Task ID: wtask2\nRun ID: wf_bbb-222"},
		{Kind: proto.KindTask, Input: note, Time: time.Unix(1795970000, 0)},
	}
	var c WorkflowCache
	runs := c.List(tr, WorkflowLinks(events))
	if len(runs) != 2 {
		t.Fatalf("runs %+v", runs)
	}
	ended, live := runs[0], runs[1]
	if ended.ID != "wf_bbb-222" || ended.Running || ended.Status != "completed" || ended.Tokens != 4242 || ended.Done != 1 || ended.Total != 1 || ended.ToolUseID != "toolu_2" {
		t.Fatalf("ended %+v", ended)
	}
	if live.Name != "cost-research" || live.Description != "Price it out" || len(live.Phases) != 2 || live.Phases[1] != "Verify" {
		t.Fatalf("meta %+v", live)
	}
	// 1 of 2 agents returned; the half-written line is no agent yet.
	if !live.Running || live.Done != 1 || live.Total != 2 || live.Phase != "Verify" || live.ToolUseID != "toolu_1" || live.TaskID != "wtask1" {
		t.Fatalf("live %+v", live)
	}
	// Tokens: each agent's latest context (input + cache creation + reads).
	if live.Tokens != 1202+503 || live.Agents[0].Tokens != 1202 || live.Agents[0].Running || !live.Agents[1].Running || live.Agents[1].Description != "verify:aws" {
		t.Fatalf("tokens %d agents %+v", live.Tokens, live.Agents)
	}

	if ended.Agents[0].Model != "claude-sonnet-5-6" || live.Agents[0].Model != "claude-opus-5-6" {
		t.Fatalf("models %q %q", ended.Agents[0].Model, live.Agents[0].Model)
	}

	// A run agent opens like any subagent.
	write(t, filepath.Join(run, "agent-a2.meta.json"), `{"agentType":"workflow-subagent","description":"verify:aws","workflowPhase":"Verify"}`)
	info, evs, err := Agent(tr, "a2", nil, ReadAll)
	if err != nil || !info.Running || info.Phase != "Verify" || info.Description != "verify:aws" || len(evs) == 0 {
		t.Fatalf("agent %+v %d %v", info, len(evs), err)
	}
	info, _, _ = Agent(tr, "a1", nil, ReadAll)
	if info.Running {
		t.Fatal("a returned agent still running")
	}

	// Its notification ends a run.
	note1, _ := json.Marshal(proto.TaskNote{TaskID: "wtask1", Status: "failed"})
	runs = c.List(tr, WorkflowLinks(append(events, proto.Event{Kind: proto.KindTask, Input: note1})))
	if runs[1].Running || runs[1].Status != "failed" || runs[1].Agents[1].Running || !runs[1].Agents[1].Unfinished || runs[1].Agents[0].Unfinished {
		t.Fatalf("after its notification %+v", runs[1])
	}

	// Resumed under the same id: a new launch after its end record is live
	// again, and the call run again counts once.
	write(t, filepath.Join(sess, "workflows", "wf_aaa-111.json"), `{"runId":"wf_aaa-111","workflowName":"cost-research","status":"failed","timestamp":"2026-11-29T18:50:00Z","workflowProgress":[]}`)
	write(t, filepath.Join(run, "journal.jsonl"),
		`{"type":"started","key":"k1","agentId":"a1","label":"research:aws","phase":"Research"}`+"\n"+
			`{"type":"result","key":"k1","agentId":"a1"}`+"\n"+
			`{"type":"started","key":"k2","agentId":"a2","label":"verify:aws","phase":"Verify"}`+"\n"+
			`{"type":"launched"}`+"\n"+
			`{"type":"started","key":"k2","agentId":"a9","label":"verify:aws","phase":"Verify"}`+"\n")
	resumed := append(events,
		proto.Event{Kind: proto.KindTask, Input: note1, Time: time.Date(2026, 11, 29, 18, 50, 0, 0, time.UTC)},
		proto.Event{Kind: proto.KindToolUse, ToolName: "Workflow", ToolUseID: "toolu_3", Input: in},
		proto.Event{Kind: proto.KindToolResult, ToolUseID: "toolu_3", Text: "Task ID: wtask3\nRun ID: wf_aaa-111", Time: time.Date(2026, 11, 29, 19, 0, 0, 0, time.UTC)},
	)
	runs = c.List(tr, WorkflowLinks(resumed))
	r := runs[len(runs)-1]
	if r.ID != "wf_aaa-111" || !r.Running || r.Status != "" || r.ToolUseID != "toolu_3" || r.Total != 2 || r.Done != 1 || r.Agents[1].ID != "a9" {
		t.Fatalf("resumed %+v", r)
	}
}

// A last line longer than the read window still gives the tokens.
func TestLatestContextLongLine(t *testing.T) {
	p := filepath.Join(t.TempDir(), "agent-x.jsonl")
	big := `{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"` + string(make([]byte, 0)) + strings.Repeat("x", 900<<10) + `"}],"usage":{"input_tokens":1,"cache_creation_input_tokens":2,"cache_read_input_tokens":3}}}` + "\n"
	write(t, p, big)
	if got := latestContext(p); got != 6 {
		t.Fatalf("tokens %d", got)
	}
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }
