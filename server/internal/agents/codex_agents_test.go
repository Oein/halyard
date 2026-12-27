package agents

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/vt10x"
)

// Real rollouts (trimmed) under testdata/codex:
//   - a thread that spawned two subagents ("counter", "lister") and the
//     first one's own rollout;
//   - a thread rewound twice: "one" "two" "three", back to before "two",
//     "four", back to before "four", "five".
const (
	fxParent = "rollout-2026-12-01T16-39-56-01a2327a-2afc-7070-9f36-a6d8684943bf.jsonl"
	fxChild  = "rollout-2026-12-01T16-42-39-01a2327c-a54d-7072-a4d5-8a8d8c33bebc.jsonl"
	fxBase   = "rollout-2026-12-01T18-19-09-01a232d4-ff21-70e1-a200-1f8e1418d81c.jsonl"
	fxSeg1   = "rollout-2026-12-01T18-20-12-01a232d4-ff21-70e1-a200-1f8e1418d81c_01a232d5-f5ac-7550-8af5-8c431525fc45.jsonl"
	fxSeg2   = "rollout-2026-12-01T18-20-37-01a232d4-ff21-70e1-a200-1f8e1418d81c_01a232d6-5843-7e33-a5dd-1617d54252b4.jsonl"

	parentID = "01a2327a-2afc-7070-9f36-a6d8684943bf"
	childID  = "01a2327c-a54d-7072-a4d5-8a8d8c33bebc"
	chainID  = "01a232d4-ff21-70e1-a200-1f8e1418d81c"
)

// codexHome copies fixtures into a CODEX_HOME's day folder (day, or the
// fixtures' own), and returns their paths.
func codexHome(t *testing.T, day time.Time, names ...string) (string, []string) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	if day.IsZero() {
		day = time.Date(2026, 12, 1, 0, 0, 0, 0, time.Local)
	}
	dir := filepath.Join(home, "sessions", day.Format("2006"), day.Format("01"), day.Format("02"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, n := range names {
		b, err := os.ReadFile(filepath.Join("testdata", "codex", n))
		if err != nil {
			t.Fatal(err)
		}
		p := filepath.Join(dir, n)
		if err := os.WriteFile(p, b, 0o644); err != nil {
			t.Fatal(err)
		}
		out = append(out, p)
	}
	return home, out
}

func fx(n string) string { return filepath.Join("testdata", "codex", n) }

func TestReadCodexMetaSubagent(t *testing.T) {
	m, ok := ReadCodexMeta(fx(fxChild))
	if !ok || m.ID != childID || !m.Subagent || m.ParentThreadID != parentID || m.SessionID != parentID ||
		m.Nickname != "Banach" || m.AgentPath != "/root/counter" || m.HistoryStart != 19 || m.ThreadSource != "subagent" || m.HistoryBase != nil {
		t.Fatalf("child %+v", m)
	}
	m, ok = ReadCodexMeta(fx(fxParent))
	if !ok || m.ID != parentID || m.Subagent || m.ThreadSource != "user" || m.Cwd != "/work" || m.HistoryBase != nil {
		t.Fatalf("parent %+v", m)
	}
	m, ok = ReadCodexMeta(fx(fxSeg2))
	if !ok || m.ID != chainID || m.Subagent || m.HistoryBase == nil || m.HistoryBase.ThreadID != "01a232d5-f5ac-7550-8af5-8c431525fc45" ||
		m.HistoryBase.EndOrdinal != 23 || m.HistoryBase.EndByte <= 0 || m.HistoryMode != "paginated" {
		t.Fatalf("segment %+v %+v", m, m.HistoryBase)
	}
}

func TestFindNewSkipsSubagent(t *testing.T) {
	_, paths := codexHome(t, time.Now(), fxParent, fxChild, fxBase, fxSeg1)
	// The segment is of another folder's thread here: its cwd made /work too.
	for _, p := range paths {
		_ = os.Chtimes(p, time.Now(), time.Now())
	}
	id, path := FindNew("codex", "/work", time.Now().Add(-time.Minute))
	// The rewound thread's first file is the newest the user began.
	if id != chainID || filepath.Base(path) != fxBase {
		t.Fatalf("found %s %s", id, path)
	}
	_ = os.Remove(paths[2])
	_ = os.Remove(paths[3])
	if id, path := FindNew("codex", "/work", time.Now().Add(-time.Minute)); id != parentID || filepath.Base(path) != fxParent {
		t.Fatalf("found %s %s, not the parent", id, path)
	}
}

func TestTranscriptPathSegment(t *testing.T) {
	_, paths := codexHome(t, time.Time{}, fxParent, fxChild, fxBase, fxSeg1, fxSeg2)
	if got := TranscriptPath("codex", chainID); got != paths[4] {
		t.Fatalf("thread's newest %s", got)
	}
	if got := TranscriptPath("codex", parentID); got != paths[0] {
		t.Fatalf("parent %s", got)
	}
	if got := TranscriptPath("codex", childID); got != paths[1] {
		t.Fatalf("child %s", got)
	}
	if got := TranscriptPath("codex", "01a232d5-f5ac-7550-8af5-8c431525fc45"); got != "" {
		t.Fatalf("a segment's id is no thread: %s", got)
	}
}

func userTexts(evs []proto.Event) []string {
	var out []string
	for _, e := range evs {
		if e.Kind == proto.KindUser {
			out = append(out, e.Text)
		}
	}
	return out
}

func ordinals(t *testing.T, b []byte) []int64 {
	var out []int64
	for _, ln := range strings.Split(strings.TrimSpace(string(b)), "\n") {
		n, ok := lineOrdinal([]byte(ln))
		if !ok {
			t.Fatalf("no ordinal: %.80s", ln)
		}
		out = append(out, n)
	}
	return out
}

func TestCodexPrefixChain(t *testing.T) {
	_, paths := codexHome(t, time.Time{}, fxBase, fxSeg1, fxSeg2)
	evs, st, err := ReadCodexAll(paths[2])
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(userTexts(evs), "|"); got != "Reply with just the word: one|Reply with just the word: five" {
		t.Fatalf("prompts %q", got)
	}
	if st.Model != "gpt-6.2-sol" {
		t.Fatalf("state %+v", st)
	}
	for i, e := range evs {
		if e.Seq != int64(i+1) || i > 0 && e.Parent != evs[i-1].UUID {
			t.Fatalf("event %d: %+v", i, e)
		}
	}
	evs, _, _ = ReadCodexAll(paths[1])
	if got := strings.Join(userTexts(evs), "|"); got != "Reply with just the word: one|Reply with just the word: four" {
		t.Fatalf("first segment's prompts %q", got)
	}
	// The ordinals go on from the base to the segment.
	pre, err := CodexPrefix(paths[2])
	if err != nil {
		t.Fatal(err)
	}
	seg, _ := os.ReadFile(paths[2])
	all := ordinals(t, append(append([]byte(nil), pre...), seg...))
	for i := 1; i < len(all); i++ {
		if all[i] <= all[i-1] {
			t.Fatalf("ordinals %v", all)
		}
	}
	segOrd := ordinals(t, seg)
	if m, _ := ReadCodexMeta(paths[2]); segOrd[0] != m.HistoryBase.EndOrdinal || ordinals(t, pre)[len(ordinals(t, pre))-1] >= segOrd[0] {
		t.Fatalf("prefix %v segment %v", ordinals(t, pre), segOrd)
	}
	if pre, _ := CodexPrefix(paths[0]); pre != nil {
		t.Fatalf("a first file's prefix %q", pre)
	}
}

func codexLines(t *testing.T, p *CodexParser, lines ...string) []proto.Event {
	t.Helper()
	var evs []proto.Event
	for _, l := range lines {
		evs = append(evs, p.Parse([]byte(l))...)
	}
	return evs
}

func userLine(id, text string) string {
	return `{"timestamp":"2026-12-01T10:00:00Z","type":"response_item","payload":{"type":"message","id":"` + id + `","role":"user","content":[{"type":"input_text","text":"` + text + `"}]}}`
}

func replyLine(id, text string) string {
	return `{"timestamp":"2026-12-01T10:00:01Z","type":"response_item","payload":{"type":"message","id":"` + id + `","role":"assistant","content":[{"type":"output_text","text":"` + text + `"}]}}`
}

func TestCodexRolledBack(t *testing.T) {
	p := &CodexParser{}
	evs := codexLines(t, p,
		userLine("u1", "first"), replyLine("a1", "one"),
		userLine("u2", "second"), replyLine("a2", "two"),
		`{"timestamp":"2026-12-01T10:00:02Z","type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}`,
		userLine("u3", "third"), replyLine("a3", "three"),
	)
	active, branches := claude.Active(evs, "")
	var got []string
	for _, e := range active {
		got = append(got, e.Text)
	}
	if strings.Join(got, ",") != "first,one,third,three" || branches != 1 {
		t.Fatalf("active %v (%d branches)", got, branches)
	}
	// More turns than there are: all of them go, as in Codex.
	evs = codexLines(t, p, replyLine("a0", "before"), userLine("u5", "fifth"), replyLine("a5", "five"),
		`{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":9}}`, userLine("u4", "fourth"))
	if evs[len(evs)-1].Parent != "" {
		t.Fatalf("parent %q", evs[len(evs)-1].Parent)
	}
}

// Codex counts a subagent's message to the parent as a turn when it rolls
// back.
func TestCodexRolledBackAgentMessage(t *testing.T) {
	p := &CodexParser{}
	evs := codexLines(t, p,
		userLine("u1", "first"), replyLine("a1", "one"),
		`{"type":"response_item","payload":{"type":"agent_message","id":"m1","author":"/root/counter","recipient":"/root","content":[{"type":"input_text","text":"Message Type: MESSAGE\nTask name: /root\nSender: /root/counter\nPayload:\nhalfway"}]}}`,
		replyLine("a2", "noted"),
		userLine("u2", "second"), replyLine("a3", "two"),
		`{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":2}}`,
		userLine("u3", "third"),
	)
	if last := evs[len(evs)-1]; last.Parent != "a1" {
		t.Fatalf("parent %q, want a1 (before the agent's message)", last.Parent)
	}
}

func TestCodexSpawnAgent(t *testing.T) {
	raw, err := os.ReadFile(fx(fxParent))
	if err != nil {
		t.Fatal(err)
	}
	p := &CodexParser{}
	var evs []proto.Event
	var mid CodexState
	for _, ln := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		evs = append(evs, p.Parse([]byte(ln))...)
		if n, _ := lineOrdinal([]byte(ln)); n == 22 {
			mid = p.State()
		}
	}
	const call = "call_2aa5247fd469412eb43c572609444738"
	var use *proto.Event
	results := 0
	names := map[string]bool{}
	for i, e := range evs {
		if e.Kind == proto.KindToolUse {
			names[e.ToolName] = true
		}
		if e.Kind == proto.KindToolUse && e.ToolUseID == call {
			use = &evs[i]
		}
		if e.Kind == proto.KindToolResult && e.ToolUseID == call {
			results++
			if e.Text != "`wc -l a.txt` reported 1 line." || e.IsError {
				t.Fatalf("result %+v", e)
			}
		}
	}
	if use == nil || use.ToolName != "Agent" {
		t.Fatalf("no Agent call: %+v", use)
	}
	var in map[string]string
	_ = json.Unmarshal(use.Input, &in)
	if in["description"] != "counter" || in["subagent_type"] != "codex" || in["prompt"] != "" || strings.Contains(string(use.Input), "gAAAA") {
		t.Fatalf("input %s", use.Input)
	}
	if results != 1 {
		t.Fatalf("%d results for the spawn (its output is none)", results)
	}
	if !names["AgentWait"] || !names["AgentList"] || names["wait_agent"] {
		t.Fatalf("tools %v", names)
	}
	if len(mid.Agents) != 1 || mid.Agents[0].Status != CodexAgentRunning || mid.Agents[0].CallID != call ||
		mid.Agents[0].ThreadID != childID || mid.Agents[0].Model != "gpt-6.2-sol" || mid.Agents[0].Effort != "low" || mid.Agents[0].Path != "/root/counter" {
		t.Fatalf("while it runs %+v", mid.Agents)
	}
	st := p.State()
	if len(st.Agents) != 2 || st.Agents[0].Status != CodexAgentCompleted || st.Agents[1].Status != CodexAgentCompleted ||
		st.Agents[1].Path != "/root/lister" || st.Agents[0].EndedAt.IsZero() {
		t.Fatalf("agents %+v", st.Agents)
	}

	// One interrupted: its call ends in an error; a legacy record will do.
	p = &CodexParser{}
	evs = codexLines(t, p,
		`{"timestamp":"2026-12-01T10:00:00Z","type":"response_item","payload":{"type":"function_call","name":"spawn_agent","namespace":"collaboration","arguments":"{\"task_name\":\"slow\",\"message\":\"Count to ten.\"}","call_id":"c1"}}`,
		`{"timestamp":"2026-12-01T10:00:00Z","type":"event_msg","payload":{"type":"sub_agent_activity","event_id":"c1","agent_thread_id":"t1","agent_path":"/root/slow","kind":"started","model":"m"}}`,
		`{"timestamp":"2026-12-01T10:00:00Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"task_name\":\"/root/slow\"}"}}`,
		`{"timestamp":"2026-12-01T10:00:01Z","type":"response_item","payload":{"type":"function_call","name":"interrupt_agent","namespace":"collaboration","arguments":"{\"target\":\"/root/slow\"}","call_id":"c2"}}`,
		`{"timestamp":"2026-12-01T10:00:02Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"SubAgentActivity","id":"x","kind":"interrupted","agent_thread_id":"t1","agent_path":"/root/slow"}}}`,
		`{"timestamp":"2026-12-01T10:00:03Z","type":"response_item","payload":{"type":"agent_message","author":"/root/slow","recipient":"/root","content":[{"type":"input_text","text":"Message Type: PROGRESS\nTask name: /root\nSender: /root/slow\nPayload:\nStopped at five.\nmore"}]}}`,
	)
	if len(evs) != 4 {
		t.Fatalf("events %+v", evs)
	}
	_ = json.Unmarshal(evs[0].Input, &in)
	if in["prompt"] != "Count to ten." {
		t.Fatalf("a plain message is shown: %s", evs[0].Input)
	}
	if evs[1].ToolName != "AgentStop" || !strings.Contains(string(evs[1].Input), `"to":"/root/slow"`) {
		t.Fatalf("stop %+v", evs[1])
	}
	if evs[2].Kind != proto.KindToolResult || evs[2].ToolUseID != "c1" || !evs[2].IsError || evs[2].Text != "중단됨" {
		t.Fatalf("interrupted %+v", evs[2])
	}
	if evs[3].Kind != proto.KindTask || evs[3].Text != "/root/slow: Stopped at five." {
		t.Fatalf("note %+v", evs[3])
	}
	if st := p.State(); len(st.Agents) != 1 || st.Agents[0].Status != CodexAgentInterrupted || st.Agents[0].CallID != "c1" || st.Agents[0].Model != "m" {
		t.Fatalf("agents %+v", st.Agents)
	}
}

func TestCodexChildMinOrdinal(t *testing.T) {
	evs, err := ReadCodexWith(fx(fxChild), &CodexParser{MinOrdinal: 19})
	if err != nil {
		t.Fatal(err)
	}
	if len(evs) == 0 || evs[0].Kind != proto.KindUser || evs[0].Text != "작업: /root/counter" {
		t.Fatalf("first %+v", evs)
	}
	bash := false
	for _, e := range evs {
		if strings.Contains(e.Text, "Do these steps") || strings.Contains(e.Text, "plan tool") {
			t.Fatalf("the parent's history: %+v", e)
		}
		if e.Kind == proto.KindToolUse && e.ToolName == "Bash" && strings.Contains(string(e.Input), "wc -l a.txt") {
			bash = true
		}
	}
	if !bash || evs[len(evs)-1].Text != "`wc -l a.txt` reported 1 line." {
		t.Fatalf("events %+v", evs)
	}
	// Without MinOrdinal the copy shows.
	all, _ := ReadCodexWith(fx(fxChild), &CodexParser{})
	if len(all) <= len(evs) {
		t.Fatalf("all %d, own %d", len(all), len(evs))
	}

	codexHome(t, time.Time{}, fxParent, fxChild)
	info, evs2, m, err := CodexChild(childID, &CodexAgent{ThreadID: childID, Path: "/root/counter", CallID: "c", Status: CodexAgentCompleted}, ReadCodexChild)
	if err != nil || len(evs2) != len(evs) || m.Nickname != "Banach" {
		t.Fatalf("child %v %d %+v", err, len(evs2), m)
	}
	if info.Type != "Banach" || info.Description != "counter" || info.ToolUseID != "c" || info.Running || info.Tools != 1 ||
		info.Activity != "`wc -l a.txt` reported 1 line." || info.UpdatedAt.IsZero() {
		t.Fatalf("info %+v", info)
	}
	if _, _, _, err := CodexChild(parentID, nil, ReadCodexChild); err == nil {
		t.Fatal("the parent passed for a subagent")
	}
}

func TestCodexChildCache(t *testing.T) {
	_, paths := codexHome(t, time.Time{}, fxChild)
	raw, _ := os.ReadFile(paths[0])
	lines := strings.SplitAfter(string(raw), "\n")
	// Half of it written so far.
	if err := os.WriteFile(paths[0], []byte(strings.Join(lines[:15], "")), 0o644); err != nil {
		t.Fatal(err)
	}
	var c CodexChildCache
	a := CodexAgent{ThreadID: childID, Path: "/root/counter", CallID: "c", Status: CodexAgentRunning}
	info := c.Info(a)
	if !info.Running || info.Tools != 1 || info.Activity != "Bash wc -l a.txt" || info.Type != "Banach" {
		t.Fatalf("half %+v", info)
	}
	if err := os.WriteFile(paths[0], raw, 0o644); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(time.Minute)
	_ = os.Chtimes(paths[0], future, future)
	a.Status = CodexAgentCompleted
	info = c.Info(a)
	if info.Running || info.Tools != 1 || info.Activity != "`wc -l a.txt` reported 1 line." {
		t.Fatalf("whole %+v", info)
	}
	if info.Model != "gpt-6.2-sol" {
		t.Fatalf("model %q", info.Model)
	}
}

func TestCodexThreadName(t *testing.T) {
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	if CodexThreadName("x") != "" {
		t.Fatal("a name without an index")
	}
	idx := `{"id":"01a2327a-2afc-7070-9f36-a6d8684943bf","thread_name":"Run checks","updated_at":"2026-12-01T16:42:35Z"}
{"id":"other","thread_name":"Other","updated_at":"2026-12-01T16:42:36Z"}
not json
{"id":"01a2327a-2afc-7070-9f36-a6d8684943bf","thread_name":"Run parallel file checks","updated_at":"2026-12-01T16:43:00Z"}
`
	if err := os.WriteFile(filepath.Join(home, "session_index.jsonl"), []byte(idx), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := CodexThreadName(parentID); got != "Run parallel file checks" {
		t.Fatalf("name %q", got)
	}
}

func TestCodexHistoryScan(t *testing.T) {
	home, paths := codexHome(t, time.Time{}, fxParent, fxChild, fxBase, fxSeg1, fxSeg2)
	_ = os.WriteFile(filepath.Join(home, "session_index.jsonl"), []byte(`{"id":"`+parentID+`","thread_name":"Run parallel file checks"}`+"\n"), 0o644)
	old := time.Now().Add(-time.Hour)
	_ = os.Chtimes(paths[0], old, old)
	list := CodexHistory("/work/")
	if len(list) != 2 {
		t.Fatalf("history %+v", list)
	}
	c, p := list[0], list[1]
	if c.ID != chainID || c.Path != paths[4] || c.FirstPrompt != "Reply with just the word: one" || c.Title != "" || c.Size == 0 {
		t.Fatalf("rewound thread %+v", c)
	}
	if p.ID != parentID || p.Title != "Run parallel file checks" || !strings.HasPrefix(p.FirstPrompt, "Do these steps") || !p.ModTime.Before(c.ModTime) {
		t.Fatalf("parent %+v", p)
	}
	if len(CodexHistory("/elsewhere")) != 0 {
		t.Fatal("another folder's threads")
	}
}

// Codex's transcript browser as tmux captured it (Esc Esc, then ←): the
// prompt chosen is drawn in reverse video.
func TestCodexBacktrackSelected(t *testing.T) {
	load := func(name string) vt10x.Terminal {
		b, err := os.ReadFile(fx(name))
		if err != nil {
			t.Fatal(err)
		}
		term := vt10x.New(vt10x.WithSize(120, 40))
		_, _ = term.Write([]byte(strings.ReplaceAll(strings.TrimRight(string(b), "\n"), "\n", "\r\n")))
		return term
	}
	term := load("backtrack-bt0.ansi")
	if !CodexBrowsing(term.String()) {
		t.Fatal("not browsing")
	}
	sel, row, ok := CodexBacktrackSelection(term)
	if !ok || sel != "Reply with just the word: three" {
		t.Fatalf("first %q %v", sel, ok)
	}
	sel2, row2, ok := CodexBacktrackSelection(load("backtrack-bt1.ansi"))
	if !ok || sel2 != "Reply with just the word: two" || row2 >= row {
		t.Fatalf("after ← %q row %d (was %d)", sel2, row2, row)
	}
	if !CodexSameStart(sel2, "Reply with just the word: two") || CodexSameStart(sel2, "Reply with just the word: three") || CodexSameStart("", "x") {
		t.Fatal("same start")
	}
	if CodexSameStart("Reply with just the", "Reply with just the word: two\nmore") != true {
		t.Fatal("a wrapped first line")
	}
	plain := vt10x.New(vt10x.WithSize(80, 10))
	_, _ = plain.Write([]byte("› Reply with just the word: two\r\n\r\n› Ask Codex to do anything\r\n"))
	if _, ok := CodexBacktrackSelected(plain); ok {
		t.Fatal("a choice without the browser")
	}
}

// A segment written on a later day is found from the day of the file
// followed; days before it are not looked in.
func TestCodexNewerFile(t *testing.T) {
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	id := "01a232d4-ff21-70e1-a200-1f8e1418d81c"
	put := func(day, name string) string {
		dir := filepath.Join(home, "sessions", day)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte("{}\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	base := put("2026/12/01", "rollout-2026-12-01T18-19-09-"+id+".jsonl")
	if got := CodexNewerFile(id, base); got != "" {
		t.Fatalf("nothing newer, got %s", got)
	}
	// A file named as newer, in a day before the one followed: not looked
	// at (no segment is written there after it).
	put("2026/11/30", "rollout-2026-12-01T19-00-00-"+id+"_x.jsonl")
	if got := CodexNewerFile(id, base); got != "" {
		t.Fatalf("an earlier day's file %s", got)
	}
	seg := put("2026/12/02", "rollout-2026-12-02T09-00-00-"+id+"_01a232d5-f5ac-7550-8af5-8c431525fc45.jsonl")
	put("2026/12/02", "rollout-2026-12-02T10-00-00-01a232d4-0000-70e1-a200-1f8e1418d81c.jsonl") // another thread
	if got := CodexNewerFile(id, base); got != seg {
		t.Fatalf("got %q, want %q", got, seg)
	}
	if got := CodexNewerFile(id, seg); got != "" {
		t.Fatalf("newest already, got %s", got)
	}
	if got := CodexNewerFile("../x", base); got != "" {
		t.Fatalf("bad id %s", got)
	}
}

func TestCodexAgentMessageBodies(t *testing.T) {
	var p CodexParser
	events := codexLines(t, &p,
		nsCall("m1", "collaboration", "send_message", `{"target":"/root/check","message":"First line\nSecond line"}`),
		nsCall("m2", "collaboration", "followup_task", `{"target":"/root/check","message":"gAAAAexample="}`),
		`{"type":"response_item","payload":{"type":"agent_message","author":"/root/check","recipient":"/root","content":[{"type":"input_text","text":"Message Type: MESSAGE\nPayload:\nReply\nSecond line"},{"type":"encrypted_content","encrypted_content":"gAAAAexample="}]}}`,
	)
	if len(events) != 3 {
		t.Fatalf("events %+v", events)
	}
	if got := string(events[0].Input); got != `{"message":"First line\nSecond line","to":"/root/check"}` {
		t.Fatalf("plaintext: %s", got)
	}
	if got := string(events[1].Input); got != `{"encrypted":true,"to":"/root/check"}` {
		t.Fatalf("encrypted: %s", got)
	}
	var note proto.TaskNote
	if err := json.Unmarshal(events[2].Input, &note); err != nil || note.AgentMessage == nil ||
		note.AgentMessage.From != "/root/check" || note.AgentMessage.To != "/root" ||
		note.AgentMessage.Message != "Reply\nSecond line" || note.AgentMessage.Encrypted {
		t.Fatalf("received: %s (%v)", events[2].Input, err)
	}
}
