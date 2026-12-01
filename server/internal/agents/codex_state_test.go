package agents

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// Records as Codex 0.172 writes them (developer_instructions and the
// permission profile trimmed).
const (
	codexTokenCount = `{"timestamp":"2026-12-01T16:52:11.711Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":36127,"cached_input_tokens":27392,"output_tokens":44,"reasoning_output_tokens":0,"total_tokens":36171},"last_token_usage":{"input_tokens":18075,"cached_input_tokens":13696,"output_tokens":39,"reasoning_output_tokens":0,"total_tokens":18114},"last_usage_includes_reasoning":true,"model_context_window":475000},"rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":79.0,"window_minutes":10080,"resets_at":1796284918},"secondary":null,"credits":{"has_credits":false,"unlimited":false,"balance":"0"},"plan_type":"promax","rate_limit_reached_type":null}}}`
	codexTokenNull  = `{"timestamp":"2026-12-01T16:52:12.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":null}}`
	codexSettings1  = `{"timestamp":"2026-12-01T16:52:09.523Z","ordinal":10,"type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"t","thread_settings":{"model":"gpt-6.2-sol","model_provider_id":"openai","service_tier":"default","approval_policy":"on-request","approvals_reviewer":"user","requested_approvals_reviewer":"user","permission_profile":{"type":"managed"},"active_permission_profile":{"id":":workspace"},"cwd":"/w","reasoning_effort":null,"collaboration_mode":{"mode":"default","settings":{"model":"gpt-6.2-sol","reasoning_effort":null,"developer_instructions":"<collaboration_mode># Collaboration Mode: Default</collaboration_mode>"}},"disabled_plugin_ids":[]}}}`
	codexSettings2  = `{"timestamp":"2026-12-01T16:53:19.164Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"t","thread_settings":{"model":"gpt-6.1-terra","service_tier":"priority","approval_policy":"never","approvals_reviewer":"user","active_permission_profile":{"id":":read-only"},"reasoning_effort":"high","collaboration_mode":{"mode":"plan","settings":{"model":"gpt-6.1-terra","reasoning_effort":"high","developer_instructions":"…"}}}}}`
	codexTurnCtx    = `{"timestamp":"2026-12-01T17:14:12.234Z","type":"turn_context","payload":{"turn_id":"u","cwd":"/w","approval_policy":"on-request","approvals_reviewer":"user","active_permission_profile":{"id":":workspace"},"model":"gpt-6.2-sol","effort":"medium","collaboration_mode":{"mode":"default","settings":{"model":"gpt-6.2-sol","reasoning_effort":"medium","developer_instructions":"…"}},"summary":"none","sandbox_policy":{"type":"workspace-write","network_access":false}}}`
	codexStarted    = `{"timestamp":"2026-12-01T16:52:08.880Z","type":"event_msg","payload":{"type":"task_started","turn_id":"u","started_at":1796143928,"model_context_window":272000,"collaboration_mode_kind":"default"}}`
)

func TestCodexStateTokenCount(t *testing.T) {
	p := &CodexParser{}
	if evs := p.Parse([]byte(codexTokenCount)); len(evs) != 0 {
		t.Fatalf("events %+v", evs)
	}
	if !p.TakeChanged() || p.TakeChanged() {
		t.Fatal("TakeChanged should be true once, then false")
	}
	st := p.State()
	if c := st.Context; c == nil || c.Used != 18114 || c.Window != 475000 || c.Total != 36171 {
		t.Fatalf("context %+v", st.Context)
	}
	r := st.RateLimits
	if r == nil || r.PlanType != "promax" || r.Secondary != nil || r.Primary == nil ||
		r.Primary.UsedPercent != 79 || r.Primary.WindowMinutes != 10080 || r.Primary.ResetsAt != 1796284918 ||
		!r.At.Equal(time.Date(2026, 12, 1, 16, 52, 11, 711e6, time.UTC)) {
		t.Fatalf("rate limits %+v", r)
	}
	// No info, no limits: what was known stays.
	p.Parse([]byte(codexTokenNull))
	if p.TakeChanged() {
		t.Fatal("a token_count with nothing in it changed the state")
	}
	if c := p.State().Context; c == nil || c.Used != 18114 {
		t.Fatalf("context lost: %+v", c)
	}
	// A model's own limit is not the account's; a sparse codex one keeps
	// the plan.
	p.Parse([]byte(`{"timestamp":"2026-12-01T16:52:13.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex_other","limit_name":"GPT-6.2-Sol-Spark","primary":{"used_percent":3.0,"window_minutes":300,"resets_at":1796200000},"secondary":null,"plan_type":null}}}`))
	if p.TakeChanged() || p.State().RateLimits.Primary.UsedPercent != 79 {
		t.Fatalf("a model's limit taken for the account's: %+v", p.State().RateLimits.Primary)
	}
	p.Parse([]byte(`{"timestamp":"2026-12-01T16:52:14.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":{"used_percent":80.0,"window_minutes":10080,"resets_at":1796284918},"secondary":null,"plan_type":null}}}`))
	if r := p.State().RateLimits; r.Primary.UsedPercent != 80 || r.PlanType != "promax" {
		t.Fatalf("sparse codex limits %+v plan %q", r.Primary, r.PlanType)
	}
	// State hands out a copy.
	st.Context.Used = 1
	if p.State().Context.Used != 18114 {
		t.Fatal("State shares its context")
	}
}

func TestCodexStateSettings(t *testing.T) {
	p := &CodexParser{}
	p.Parse([]byte(codexStarted))
	if c := p.State().Context; c == nil || c.Window != 272000 {
		t.Fatalf("task_started window: %+v", c)
	}
	p.Parse([]byte(codexSettings1))
	st := p.State()
	if st.Model != "gpt-6.2-sol" || st.Effort != "" || st.ServiceTier != "default" || st.ApprovalPolicy != "on-request" ||
		st.ApprovalsReviewer != "user" || st.PermissionProfile != ":workspace" || st.Collab != "default" || st.SettingsSeq != 1 {
		t.Fatalf("settings %+v", st)
	}
	p.TakeChanged()
	p.Parse([]byte(codexSettings2))
	st = p.State()
	if st.Model != "gpt-6.1-terra" || st.Effort != "high" || st.Collab != "plan" || st.PermissionProfile != ":read-only" ||
		st.ApprovalPolicy != "never" || st.ServiceTier != "priority" || st.SettingsSeq != 2 || !p.TakeChanged() {
		t.Fatalf("settings %+v", st)
	}
	// turn_context: the same fields and the sandbox, no settings count.
	p.Parse([]byte(codexTurnCtx))
	st = p.State()
	if st.Model != "gpt-6.2-sol" || st.Effort != "medium" || st.SandboxType != "workspace-write" || st.SettingsSeq != 2 || st.Collab != "default" {
		t.Fatalf("turn_context %+v", st)
	}
	// The record's own effort first, else the collaboration mode's.
	p.Parse([]byte(`{"type":"turn_context","payload":{"model":"gpt-6.2-sol","collaboration_mode":{"mode":"default","settings":{"reasoning_effort":"xhigh"}},"summary":"auto"}}`))
	if st := p.State(); st.Effort != "xhigh" {
		t.Fatalf("collaboration effort: %+v", st)
	}
	// The conversation still reads around the state records.
	evs := p.Parse([]byte(`{"timestamp":"2026-12-01T16:52:09Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"hi"}]}}`))
	if len(evs) != 1 || evs[0].Text != "hi" {
		t.Fatalf("events %+v", evs)
	}
}

func TestCodexContextPercent(t *testing.T) {
	if got := CodexContextPercent(18796, 475000); got < 1.3 || got > 1.6 || 100-got < 98.5 {
		t.Errorf("18796 of 475000: %v", got)
	}
	if got := CodexContextPercent(0, 475000); got != 0 {
		t.Errorf("empty: %v", got)
	}
	if got := CodexContextPercent(5000, 10000); got != 50 {
		t.Errorf("small window: %v", got)
	}
	if got := CodexContextPercent(600000, 475000); got != 100 {
		t.Errorf("over: %v", got)
	}
	if got := CodexContextPercent(10, 0); got != 0 {
		t.Errorf("no window: %v", got)
	}
}

const codexModelsCache = `{"fetched_at":"2026-12-01T10:00:00Z","etag":"x","client_version":"0.172.0","models":[
 {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","description":"Fast, go-to model.","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low","description":"a"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"}],"visibility":"list","context_window":500000,"effective_context_window_percent":95,"service_tiers":[{"id":"priority","name":"Fast","description":"2x speed"}]},
 {"slug":"gpt-reserve","display_name":"GPT-Reserve","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}],"visibility":"hide","context_window":272000},
 {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","description":"Fast and affordable.","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"}],"visibility":"list","context_window":272000}
]}`

// writeCodexModels puts a models cache in a temporary CODEX_HOME.
func writeCodexModels(t *testing.T, body string) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	if err := os.WriteFile(filepath.Join(home, "models_cache.json"), []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return home
}

func TestCodexModels(t *testing.T) {
	home := writeCodexModels(t, codexModelsCache)
	ms := CodexModels()
	if len(ms) != 3 {
		t.Fatalf("models %+v", ms)
	}
	var listed []string
	for _, m := range ms {
		if !m.Hidden {
			listed = append(listed, m.Slug)
		}
	}
	if len(listed) != 2 || listed[0] != "gpt-6.2-sol" || listed[1] != "gpt-6-luna" {
		t.Fatalf("listed %v", listed)
	}
	m, ok := FindCodexModel("gpt-6.2-sol")
	if !ok || m.DisplayName != "GPT-6.2-Sol" || m.DefaultEffort != "low" || len(m.Efforts) != 6 || m.Efforts[5] != "ultra" ||
		m.ContextWindow != 500000 || m.EffectivePercent != 95 || len(m.ServiceTiers) != 1 || m.ServiceTiers[0].Name != "Fast" {
		t.Fatalf("model %+v", m)
	}
	if !m.SupportsEffort("ultra") || m.SupportsEffort("none") {
		t.Fatal("SupportsEffort")
	}
	if m, ok := CodexModelByName("gpt-6-luna"); !ok || m.Slug != "gpt-6-luna" {
		t.Fatal("by name")
	}
	// Rewritten: read again.
	path := filepath.Join(home, "models_cache.json")
	if err := os.WriteFile(path, []byte(`{"models":[{"slug":"gpt-7","display_name":"GPT-7","supported_reasoning_levels":[{"effort":"low"}]}]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	later := time.Now().Add(time.Minute)
	_ = os.Chtimes(path, later, later)
	if ms := CodexModels(); len(ms) != 1 || ms[0].Slug != "gpt-7" {
		t.Fatalf("after rewrite %+v", ms)
	}
	if _, ok := FindCodexModel("gpt-6.2-sol"); ok {
		t.Fatal("the old cache is still used")
	}
}

// Started (or resumed) with -s/-a flags, Codex records no named profile:
// the one an earlier /permissions chose is gone, and the sandbox is told
// by the permission_profile itself (records as Codex 0.172 writes them).
func TestCodexStateSettingsWithoutProfile(t *testing.T) {
	p := &CodexParser{}
	p.Parse([]byte(codexTurnCtx))
	p.Parse([]byte(codexSettings1))
	if st := p.State(); st.PermissionProfile != ":workspace" || st.SandboxType != "workspace-write" {
		t.Fatalf("settings %+v", st)
	}
	readOnly := `{"timestamp":"2026-12-01T17:59:27.784Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"t","thread_settings":{"model":"gpt-6.2-sol","approval_policy":"on-request","approvals_reviewer":"user","permission_profile":{"type":"managed","file_system":{"type":"restricted","entries":[{"path":{"type":"special","value":{"kind":"root"}},"access":"read"}]},"network":"restricted"},"collaboration_mode":{"mode":"default","settings":{"model":"gpt-6.2-sol","reasoning_effort":null}}}}}`
	p.Parse([]byte(readOnly))
	st := p.State()
	if st.PermissionProfile != "" || st.SandboxType != "read-only" {
		t.Fatalf("read-only settings %+v", st)
	}
	if m := CodexModeFrom(st, "default"); m != "plan" {
		t.Fatalf("read-only resumed: mode %q", m)
	}
	yolo := `{"timestamp":"2026-12-01T18:00:23.161Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"t","thread_settings":{"model":"gpt-6.2-sol","approval_policy":"never","approvals_reviewer":"user","permission_profile":{"type":"disabled"},"collaboration_mode":{"mode":"default","settings":{"model":"gpt-6.2-sol","reasoning_effort":null}}}}}`
	p.Parse([]byte(yolo))
	if st := p.State(); st.SandboxType != "danger-full-access" || CodexModeFrom(st, "default") != "bypassPermissions" {
		t.Fatalf("yolo settings %+v", st)
	}
	workspace := `{"timestamp":"2026-12-01T17:58:44.079Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"t","thread_settings":{"model":"gpt-6.2-sol","approval_policy":"on-request","approvals_reviewer":"user","permission_profile":{"type":"managed","file_system":{"type":"restricted","entries":[{"path":{"type":"special","value":{"kind":"root"}},"access":"read"},{"path":{"type":"path","path":"/w"},"access":"write"}]},"network":"restricted"},"collaboration_mode":{"mode":"default","settings":{"model":"gpt-6.2-sol","reasoning_effort":null}}}}}`
	p.Parse([]byte(workspace))
	if st := p.State(); st.SandboxType != "workspace-write" || CodexModeFrom(st, "acceptEdits") != "acceptEdits" {
		t.Fatalf("workspace settings %+v", st)
	}
}
