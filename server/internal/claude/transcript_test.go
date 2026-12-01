package claude

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/proto"
)

func TestReadAllSpike(t *testing.T) {
	evs, err := ReadAll("testdata/spike.jsonl")
	if err != nil {
		t.Fatal(err)
	}
	kinds := map[string]int{}
	for i, e := range evs {
		if e.Seq != int64(i+1) {
			t.Fatalf("event %d has seq %d", i, e.Seq)
		}
		kinds[e.Kind]++
	}
	// The spike session: two prompts, a Write, four Bash calls, an
	// AskUserQuestion, one denied Bash, and a repeated title.
	if kinds[proto.KindUser] != 2 {
		t.Errorf("user events = %d, want 2", kinds[proto.KindUser])
	}
	if kinds[proto.KindTitle] != 1 {
		t.Errorf("title events = %d, want 1 (repeats dropped)", kinds[proto.KindTitle])
	}
	if kinds[proto.KindToolUse] != kinds[proto.KindToolResult] || kinds[proto.KindToolUse] < 6 {
		t.Errorf("tool_use %d / tool_result %d", kinds[proto.KindToolUse], kinds[proto.KindToolResult])
	}
	if kinds[proto.KindThinking] != 0 {
		t.Errorf("redacted thinking should be dropped, got %d", kinds[proto.KindThinking])
	}
	var denied bool
	for _, e := range evs {
		if e.Kind == proto.KindToolResult && e.IsError && e.Text == "User denied from remote client: not now" {
			denied = true
		}
	}
	if !denied {
		t.Error("denied tool result not found")
	}
}

func TestParseCommandsAndInterrupts(t *testing.T) {
	var p Parser
	lines := []string{
		`{"type":"system","subtype":"local_command","content":"<command-name>/context</command-name>\n<command-message>context</command-message>\n<command-args></command-args>"}`,
		`{"type":"system","subtype":"local_command","content":"<local-command-stdout> \u001b[1mContext Usage\u001b[22m</local-command-stdout>"}`,
		`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}`,
		`{"type":"user","isMeta":true,"message":{"role":"user","content":"Caveat: hidden"}}`,
		`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"look"},{"type":"image","source":{}}]}}`,
		`{"type":"system","subtype":"compact_boundary"}`,
		`{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"This session is being continued"}}`,
		`{"type":"user","message":{"role":"user","content":"<bash-input>ls && pwd</bash-input>"}}`,
		`{"type":"user","message":{"role":"user","content":"<bash-stdout>a &amp; b</bash-stdout><bash-stderr></bash-stderr>"}}`,
		`{"type":"user","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification>\n<task-id>b1</task-id>\n<status>failed</status>\n<summary>Background command \"build\" failed</summary>\n</task-notification>"}}`,
		`not json`,
	}
	var got []proto.Event
	for _, l := range lines {
		got = append(got, p.Parse([]byte(l))...)
	}
	want := []struct{ kind, text string }{
		{proto.KindCommand, "/context"},
		{proto.KindCommandOutput, "Context Usage"},
		{proto.KindInterrupted, "Request interrupted by user"},
		{proto.KindUser, "look"},
		{proto.KindCompact, ""},
		{proto.KindSummary, "This session is being continued"},
		{proto.KindShell, "ls && pwd"},
		{proto.KindShellOutput, "a & b"},
		{proto.KindTask, `Background command "build" failed`},
	}
	if len(got) != len(want) {
		t.Fatalf("got %d events: %+v", len(got), got)
	}
	for i, w := range want {
		if got[i].Kind != w.kind || got[i].Text != w.text {
			t.Errorf("event %d = %s %q, want %s %q", i, got[i].Kind, got[i].Text, w.kind, w.text)
		}
	}
	if got[3].Images != 1 {
		t.Errorf("images = %d", got[3].Images)
	}
}

func TestTruncateInput(t *testing.T) {
	big := make([]byte, maxInputStr*2)
	for i := range big {
		big[i] = 'a'
	}
	in := []byte(`{"file_path":"/x","content":"` + string(big) + `"}`)
	out, trunc := truncateInput(in)
	if !trunc || len(out) > maxInputStr+200 {
		t.Fatalf("trunc=%v len=%d", trunc, len(out))
	}
}

func TestProjectKey(t *testing.T) {
	got := ProjectKey("/tmp/claude-0/-root-projects-remote-cl/x.y")
	want := "-tmp-claude-0--root-projects-remote-cl-x-y"
	if got != want {
		t.Errorf("got %s want %s", got, want)
	}
}

func TestScreenTrust(t *testing.T) {
	var s Screen
	if s.Feed([]byte("hello")) {
		t.Fatal("false positive")
	}
	frame := "\x1b[2K ❯ No, exit\r\n\x1b[1C  Yes,\x1b[1CI trust this folder\r\n"
	if !s.Feed([]byte(frame)) {
		t.Fatal("dialog not detected")
	}
	if s.TrustYesSelected() {
		t.Fatal("yes is not selected yet")
	}
	s.Feed([]byte("   No, exit\r\n ❯ Yes, I trust this folder"))
	if !s.TrustYesSelected() {
		t.Fatal("yes should be selected")
	}
}

func TestScreenMode(t *testing.T) {
	var s Screen
	if s.Mode() != "" {
		t.Fatal("no mode before a footer")
	}
	for footer, want := range map[string]string{
		"\x1b[2m  ⏸ manual mode on · ← for agents":                         "default",
		"  ⏵⏵ accept edits on (shift+tab to cycle)":                        "acceptEdits",
		"  ⏸ plan mode on (shift+tab to cycle)":                            "plan",
		"  ⏵⏵ bypass\x1b[1Cpermissions\x1b[1Con (shift+tab to cycle)":      "bypassPermissions",
		"  ⏵⏵ auto mode on (shift+tab to cycle) · ← for agents\r\n❯ hello": "auto",
	} {
		s.Feed([]byte(footer))
		if s.Mode() != want {
			t.Errorf("%q: mode %q, want %q", footer, s.Mode(), want)
		}
	}
	// A footer split across two chunks is still seen.
	s.Feed([]byte("  ⏸ plan mo"))
	s.Feed([]byte("de on"))
	if s.Mode() != "plan" {
		t.Errorf("split footer: %q", s.Mode())
	}
}

func TestCommands(t *testing.T) {
	home, proj := t.TempDir(), t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", home)
	write := func(path, s string) {
		_ = os.MkdirAll(filepath.Dir(path), 0o755)
		if err := os.WriteFile(path, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(proj, ".claude/commands/ops/deploy.md"), "---\ndescription: \"Ship it\"\nargument-hint: <env>\n---\nDeploy to $ARGUMENTS\n")
	write(filepath.Join(proj, ".claude/commands/fix.md"), "# Fix the bug\n\nbody")
	write(filepath.Join(home, "commands/fix.md"), "user version")
	write(filepath.Join(home, "skills/pdf/SKILL.md"), "---\nname: pdf\ndescription: Read PDFs\n---\n")
	write(filepath.Join(home, "skills/hidden/SKILL.md"), "---\nname: hidden\nuser-invocable: false\n---\n")
	write(filepath.Join(home, "skills/cli/SKILL.md"), "---\nname: cli\ndescription: >-\n  Drive the CLI\n  from chat.\nlicense: MIT\n---\n")
	write(filepath.Join(home, "skills/synced/b1/docx/SKILL.md"), "---\nname: docx\ndescription: Word files\n---\n")
	write(filepath.Join(home, "plugins/synced/b1/design~g2/.claude-plugin/plugin.json"), `{"name":"design"}`)
	write(filepath.Join(home, "plugins/synced/b1/design~g2/skills/ux-copy/SKILL.md"), "---\nname: ux-copy\ndescription: Write UX copy\n---\n")
	write(filepath.Join(home, "plugins/synced/b1/design~g2/commands/critique.md"), "---\ndescription: Critique\n---\n")
	write(filepath.Join(home, "plugins/cache/m/lint/.claude-plugin/plugin.json"), `{"name":"lint"}`)
	write(filepath.Join(home, "plugins/cache/m/lint/commands/run.md"), "Run the linter")
	write(filepath.Join(home, "plugins/cache/m/off/.claude-plugin/plugin.json"), `{"name":"off"}`)
	write(filepath.Join(home, "plugins/cache/m/off/commands/run.md"), "Off")
	write(filepath.Join(home, "plugins/installed_plugins.json"), `{"version":2,"plugins":{
		"lint@m":[{"scope":"user","installPath":"`+filepath.Join(home, "plugins/cache/m/lint")+`"}],
		"off@m":[{"scope":"user","installPath":"`+filepath.Join(home, "plugins/cache/m/off")+`"}]}}`)
	write(filepath.Join(home, "settings.json"), `{"enabledPlugins":{"lint@m":true,"off@m":false}}`)

	got := map[string]proto.SlashCommand{}
	for _, c := range Commands(proj) {
		got[c.Name] = c
	}
	if c := got["deploy"]; c.Description != "Ship it" || c.Hint != "<env>" || c.Source != "project" {
		t.Fatalf("deploy %+v", c)
	}
	if c := got["fix"]; c.Description != "Fix the bug" || c.Source != "project" {
		t.Fatalf("project commands should win: %+v", c)
	}
	if c := got["pdf"]; c.Description != "Read PDFs" || c.Source != "user" {
		t.Fatalf("skill %+v", c)
	}
	if c := got["cli"]; c.Description != "Drive the CLI from chat." {
		t.Fatalf("folded description: %+v", c)
	}
	for name, source := range map[string]string{
		"anthropic-skills:docx": "synced",
		"design:ux-copy":        "plugin",
		"design:critique":       "plugin",
		"lint:run":              "plugin",
	} {
		if got[name].Source != source {
			t.Errorf("%s = %+v, want source %s", name, got[name], source)
		}
	}
	if _, ok := got["off:run"]; ok {
		t.Error("a plugin turned off in settings should be left out")
	}
	if _, ok := got["hidden"]; ok {
		t.Fatal("skills that are not user-invocable should be left out")
	}
	if !got["context"].Terminal || got["compact"].Source != "" {
		t.Fatal("built-in commands missing")
	}
}

func TestParseGoal(t *testing.T) {
	var p Parser
	lines := []string{
		`{"type":"attachment","attachment":{"type":"goal_status","met":false,"sentinel":true,"condition":"tests pass"}}`,
		`{"type":"attachment","attachment":{"type":"goal_status","met":false,"condition":"tests pass","reason":"2 still fail"}}`,
		`{"type":"attachment","attachment":{"type":"goal_status","met":true,"condition":"tests pass","reason":"all pass","iterations":2,"durationMs":61000}}`,
		`{"type":"attachment","attachment":{"type":"goal_status","met":false,"failed":true,"condition":"x","reason":"no"}}`,
		`{"type":"attachment","attachment":{"type":"goal_status","met":true,"sentinel":true,"condition":"y"}}`,
	}
	want := []proto.GoalStatus{
		{Status: proto.GoalSet},
		{Status: proto.GoalChecked, Reason: "2 still fail"},
		{Status: proto.GoalMet, Reason: "all pass", Iterations: 2, DurationMs: 61000},
		{Status: proto.GoalFailed, Reason: "no"},
		{Status: proto.GoalCleared},
	}
	for i, l := range lines {
		evs := p.Parse([]byte(l))
		if len(evs) != 1 || evs[0].Kind != proto.KindGoal {
			t.Fatalf("line %d: %+v", i, evs)
		}
		var g proto.GoalStatus
		if err := json.Unmarshal(evs[0].Input, &g); err != nil || g != want[i] {
			t.Errorf("line %d = %+v, want %+v", i, g, want[i])
		}
	}
}

func TestParseUltracode(t *testing.T) {
	var p Parser
	for _, c := range []struct{ line, want string }{
		{`{"type":"attachment","attachment":{"type":"ultra_effort_enter","reminderType":"full"},"timestamp":"2026-11-30T13:39:44.442Z"}`, "on"},
		{`{"type":"attachment","attachment":{"type":"ultra_effort_exit"},"timestamp":"2026-12-01T06:28:18.144Z"}`, "off"},
	} {
		evs := p.Parse([]byte(c.line))
		if len(evs) != 1 || evs[0].Kind != proto.KindUltracode || evs[0].Text != c.want || evs[0].Time.IsZero() {
			t.Fatalf("%s: %+v", c.want, evs)
		}
	}
}

// /effort ultracode on|off, as Claude Code records it: the command's
// answer, with no ultra_effort attachment until the next turn.
func TestParseUltracodeCommand(t *testing.T) {
	var p Parser
	for _, c := range []struct{ out, want string }{
		{"Ultracode on (this session only): dynamic workflows on every task. Effort stays high.", "on"},
		{"Ultracode off. Effort stays high.", "off"},
	} {
		line := `{"type":"user","timestamp":"2026-12-01T06:35:37.477Z","message":{"role":"user","content":"<local-command-stdout>` + c.out + `</local-command-stdout>"}}`
		var kinds []string
		var got string
		for _, e := range p.Parse([]byte(line)) {
			kinds = append(kinds, e.Kind)
			if e.Kind == proto.KindUltracode {
				got = e.Text
			}
		}
		if got != c.want {
			t.Fatalf("%q: %v, ultracode %q", c.out, kinds, got)
		}
	}
	// The transcript from a real run parses to on, then off.
	var seen []string
	for _, l := range []string{
		`{"type":"user","timestamp":"2026-12-01T06:35:37.477Z","message":{"role":"user","content":"<command-name>/effort</command-name>\n            <command-message>effort</command-message>\n            <command-args>ultracode on</command-args>"}}`,
		`{"type":"user","timestamp":"2026-12-01T06:35:37.477Z","message":{"role":"user","content":"<local-command-stdout>Ultracode on (this session only): dynamic workflows on every task. Effort stays high.</local-command-stdout>"}}`,
		`{"type":"user","timestamp":"2026-12-01T06:35:44.546Z","message":{"role":"user","content":"<local-command-stdout>Ultracode off. Effort stays high.</local-command-stdout>"}}`,
	} {
		for _, e := range p.Parse([]byte(l)) {
			if e.Kind == proto.KindUltracode {
				seen = append(seen, e.Text)
			}
		}
	}
	if strings.Join(seen, ",") != "on,off" {
		t.Fatalf("real run: %v", seen)
	}
}

// Queued messages leave the queue however Claude Code takes them: a
// dequeue or remove, all at once back to the input (popAll), or sent
// along with the next prompt with no record of it.
func TestQueueLeaves(t *testing.T) {
	var p Parser
	kinds := func(lines ...string) []string {
		var out []string
		for _, l := range lines {
			for _, e := range p.Parse([]byte(l)) {
				if e.Kind == proto.KindQueued || e.Kind == proto.KindUnqueued {
					out = append(out, e.Kind+":"+e.Text)
				}
			}
		}
		return out
	}
	got := kinds(
		`{"type":"queue-operation","operation":"enqueue","content":"also do the mobile UI on PC"}`,
		`{"type":"user","message":{"role":"user","content":"look at this screenshot\n\nalso do the mobile UI on PC"}}`,
	)
	if strings.Join(got, "|") != "queued:also do the mobile UI on PC|unqueued:also do the mobile UI on PC" {
		t.Fatalf("sent along with a prompt: %v", got)
	}
	got = kinds(
		`{"type":"queue-operation","operation":"enqueue","content":"first"}`,
		`{"type":"queue-operation","operation":"enqueue","content":"second"}`,
		`{"type":"queue-operation","operation":"popAll","content":"first\nsecond"}`,
	)
	if strings.Join(got, "|") != "queued:first|queued:second|unqueued:first|unqueued:second" {
		t.Fatalf("popAll: %v", got)
	}
	if len(p.queue) != 0 {
		t.Fatalf("left %v", p.queue)
	}
}

// stateParser yields no events and says its state changed on every line.
type stateParser struct{ lines int }

func (p *stateParser) Parse([]byte) []proto.Event { p.lines++; return nil }
func (p *stateParser) TakeChanged() bool          { return p.lines > 0 }

// A parser keeping state aside has fn called for lines that tell no event.
func TestTailWithStateOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "r.jsonl")
	if err := os.WriteFile(path, []byte("{\"type\":\"token_count\"}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	called := make(chan int, 4)
	go func() {
		_ = TailWith(ctx, path, &stateParser{}, func(evs []proto.Event) { called <- len(evs) })
	}()
	select {
	case n := <-called:
		if n != 0 {
			t.Fatalf("%d events", n)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("fn not called for a state-only line")
	}
}
