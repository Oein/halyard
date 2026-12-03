package agents

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"remotecl/server/internal/proto"
)

// Turn records as Codex 0.172 writes them (a real run's; the error one
// from a model the account does not have).
const (
	cxTurnStarted   = `{"timestamp":"2026-12-01T20:23:28.900Z","ordinal":3,"type":"event_msg","payload":{"type":"task_started","turn_attribution":{"turn_id":"01a23346-ceee-7fe0-816b-1af6f00ea2b9","turn_trigger":"user","parent_turn_id":null,"initiating_agent_path":null,"root_turn_id":"01a23346-ceee-7fe0-816b-1af6f00ea2b9"},"turn_id":"01a23346-ceee-7fe0-816b-1af6f00ea2b9","root_turn_id":"01a23346-ceee-7fe0-816b-1af6f00ea2b9","started_at":1796156608,"model_context_window":475000,"collaboration_mode_kind":"default"}}`
	cxTurnComplete  = `{"timestamp":"2026-12-01T20:23:57.700Z","ordinal":40,"type":"event_msg","payload":{"type":"task_complete","root_turn_id":"01a23346-ceee-7fe0-816b-1af6f00ea2b9","turn_id":"01a23346-ceee-7fe0-816b-1af6f00ea2b9","last_agent_message":"HTTP/2 200","started_at":1796156608,"completed_at":1796156637,"duration_ms":29503,"time_to_first_token_ms":2233}}`
	cxTurnStarted2  = `{"timestamp":"2026-12-01T20:25:02.000Z","ordinal":41,"type":"event_msg","payload":{"type":"task_started","turn_id":"01a23348-3d47-7c82-a4b6-50cbf47fba03","started_at":1796156702,"model_context_window":475000,"collaboration_mode_kind":"default"}}`
	cxTurnAborted   = `{"timestamp":"2026-12-01T20:25:25.900Z","ordinal":60,"type":"event_msg","payload":{"type":"turn_aborted","root_turn_id":"01a23348-3d47-7c82-a4b6-50cbf47fba03","turn_id":"01a23348-3d47-7c82-a4b6-50cbf47fba03","reason":"interrupted","started_at":1796156702,"completed_at":1796156725,"duration_ms":23930}}`
	cxTurnErrored   = `{"timestamp":"2026-12-01T20:24:35.973Z","ordinal":9,"type":"event_msg","payload":{"type":"task_complete","root_turn_id":"01a23347-d323-7a53-a1d2-2732872fcaae","turn_id":"01a23347-d323-7a53-a1d2-2732872fcaae","last_agent_message":null,"error":{"message":"The 'no-such-model-x' model is not supported when using Codex with a ChatGPT account.","codex_error_info":"model_not_found"},"started_at":1796156674,"completed_at":1796156675,"duration_ms":1114}}`
	cxBudgetAborted = `{"timestamp":"2026-12-01T21:00:00.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"b1","reason":"budget_limited"}}`
)

func TestCodexTurnState(t *testing.T) {
	p := &CodexParser{}
	if evs := p.Parse([]byte(cxTurnStarted)); len(evs) != 0 {
		t.Fatalf("task_started events %+v", evs)
	}
	st := p.State()
	if tu := st.Turn; tu.ID != "01a23346-ceee-7fe0-816b-1af6f00ea2b9" || !tu.Active || !tu.StartedAt.Equal(time.Unix(1796156608, 0)) || !tu.EndedAt.IsZero() {
		t.Fatalf("started %+v", tu)
	}
	if st.Context == nil || st.Context.Window != 475000 {
		t.Fatalf("context %+v", st.Context)
	}
	if evs := p.Parse([]byte(cxTurnComplete)); len(evs) != 0 {
		t.Fatalf("task_complete events %+v", evs)
	}
	if !p.TakeChanged() {
		t.Fatal("no change told")
	}
	tu := p.State().Turn
	if tu.Active || tu.LastMessage != "HTTP/2 200" || tu.Aborted != "" || tu.Error != "" ||
		!tu.StartedAt.Equal(time.Unix(1796156608, 0)) || !tu.EndedAt.Equal(time.Unix(1796156637, 0)) {
		t.Fatalf("complete %+v", tu)
	}

	// Esc: the turn is aborted, and the timeline still shows it.
	p.Parse([]byte(cxTurnStarted2))
	if tu := p.State().Turn; !tu.Active || tu.ID != "01a23348-3d47-7c82-a4b6-50cbf47fba03" || tu.LastMessage != "" {
		t.Fatalf("second %+v", tu)
	}
	evs := p.Parse([]byte(cxTurnAborted))
	if len(evs) != 1 || evs[0].Kind != proto.KindInterrupted {
		t.Fatalf("aborted events %+v", evs)
	}
	if tu := p.State().Turn; tu.Active || tu.Aborted != "interrupted" || !tu.EndedAt.Equal(time.Unix(1796156725, 0)) {
		t.Fatalf("aborted %+v", tu)
	}

	// A turn that ends on an error says it.
	p.Parse([]byte(cxTurnErrored))
	if tu := p.State().Turn; tu.Active || tu.LastMessage != "" || tu.Error == "" || tu.Aborted != "" {
		t.Fatalf("errored %+v", tu)
	}

	// The goal's budget: without times of its own, the record's.
	evs = p.Parse([]byte(cxBudgetAborted))
	if len(evs) != 1 || evs[0].Kind != proto.KindTask {
		t.Fatalf("budget events %+v", evs)
	}
	at := time.Date(2026, 12, 1, 21, 0, 0, 0, time.UTC)
	if tu := p.State().Turn; tu.Aborted != "budget_limited" || !tu.EndedAt.Equal(at) || !tu.StartedAt.Equal(at) {
		t.Fatalf("budget %+v", tu)
	}

	// Other reasons, as Codex names them.
	for _, reason := range []string{"replaced", "review_ended"} {
		p := &CodexParser{}
		p.Parse([]byte(`{"timestamp":"2026-12-01T21:00:00.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"r","reason":"` + reason + `","started_at":1796156702,"completed_at":1796156725}}`))
		if tu := p.State().Turn; tu.Aborted != reason || tu.Active {
			t.Errorf("%s: %+v", reason, tu)
		}
	}
}

func TestCodexErrorLine(t *testing.T) {
	screen := "› hi\n" +
		"■ Conversation interrupted - use /feedback if something went wrong\n" +
		"■ The 'no-such-model-x' model is not supported when using Codex with a ChatGPT account.\n" +
		"\n" +
		"› Ask Codex to do anything\n" +
		"  no-such-model-x default · /w\n"
	if got := CodexErrorLine(screen); got != "The 'no-such-model-x' model is not supported when using Codex with a ChatGPT account." {
		t.Fatalf("got %q", got)
	}
	// The last one counts; an interruption is no error.
	if got := CodexErrorLine("■ Model 'x' is unavailable. Use /model to see available models.\n• ok\n■ Conversation interrupted - use /feedback if something went wrong\n"); got != "Model 'x' is unavailable. Use /model to see available models." {
		t.Fatalf("got %q", got)
	}
	if got := CodexErrorLine("■ Conversation interrupted - use /feedback\n› Ask Codex\n"); got != "" {
		t.Fatalf("interrupted: %q", got)
	}
	if got := CodexErrorLine("• all good\n"); got != "" {
		t.Fatalf("none: %q", got)
	}
}

func TestCodexVersionGate(t *testing.T) {
	for in, want := range map[string][3]int{
		"codex-cli 0.172.0\n":       {0, 172, 0},
		"codex-cli 0.180.2-alpha.1": {0, 180, 2},
		"codex 1.0.0":               {1, 0, 0},
	} {
		got, ok := ParseCodexVersion(in)
		if !ok || got != want {
			t.Errorf("%q: %v %v", in, got, ok)
		}
	}
	if _, ok := ParseCodexVersion("codex-cli dev"); ok {
		t.Error("no version read as one")
	}
	since := [3]int{0, 172, 0}
	for v, want := range map[[3]int]bool{
		{0, 172, 0}: true, {0, 172, 1}: true, {0, 173, 0}: true, {1, 0, 0}: true,
		{0, 171, 9}: false, {0, 99, 0}: false,
	} {
		if got := VersionAtLeast(v, since); got != want {
			t.Errorf("%v >= %v: %v", v, since, got)
		}
	}

	if runtime.GOOS == "windows" {
		return
	}
	// The installed one's, asked once per executable.
	bin := t.TempDir()
	t.Setenv("PATH", bin)
	exe := filepath.Join(bin, "codex")
	count := filepath.Join(bin, "count")
	write := func(version string) {
		script := "#!/bin/sh\necho x >> " + count + "\necho 'codex-cli " + version + "'\n"
		if err := os.WriteFile(exe, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write("0.172.0")
	if v, ok := CodexVersion(); !ok || v != since || !CodexHasHooks() {
		t.Fatalf("version %v %v", v, ok)
	}
	if b, _ := os.ReadFile(count); string(b) != "x\n" {
		t.Fatalf("asked %q", b)
	}
	write("0.99.0") // another executable: another size
	if CodexHasHooks() {
		t.Fatal("0.99 has sailboat's hooks")
	}
}
