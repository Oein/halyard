package convert

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strings"
	"testing"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

func sample() []proto.Event {
	use := func(id, name, input string) proto.Event {
		return proto.Event{Kind: proto.KindToolUse, ToolUseID: id, ToolName: name, Input: json.RawMessage(input)}
	}
	return []proto.Event{
		{Kind: proto.KindUser, Text: "fix it", Images: 1},
		{Kind: proto.KindThinking, Text: "look first"},
		{Kind: proto.KindAssistantText, Text: "Looking."},
		use("1", "Bash", `{"command":"ls","timeout":5}`),
		use("2", "Read", `{"file_path":"/a"}`),
		{Kind: proto.KindToolResult, ToolUseID: "1", Text: "a b"},
		{Kind: proto.KindToolResult, ToolUseID: "2", Text: "no such file", IsError: true},
		{Kind: proto.KindThinking, Text: "<thinking>\nwrapped already\n</thinking>"},
		{Kind: proto.KindThinking, Text: "  "},
		use("3", "WebSearch", `{"query":"q"}`),
		{Kind: proto.KindToolResult, ToolUseID: "3", Text: "found"},
		{Kind: proto.KindAssistantText, Text: "sidechain", Sidechain: true},
		use("4", "Edit", `{"file_path":"/a","old_string":"x","new_string":"y"}`),
		{Kind: proto.KindToolResult, ToolUseID: "gone", Text: "orphan result"},
	}
}

// read reads a written file back as sailboat reads the target's sessions.
func read(t *testing.T, target string, f File) []proto.Event {
	t.Helper()
	var evs []proto.Event
	var err error
	switch target {
	case agents.Claude:
		evs, err = claude.ReadAll(f.Path)
	case "codex":
		evs, _, err = agents.ReadCodexAll(f.Path)
	default:
		evs, err = claude.ReadAllWith(f.Path, agents.NewParser(target))
	}
	if err != nil {
		t.Fatal(err)
	}
	evs, _ = claude.Active(evs, "")
	return evs
}

func homes(t *testing.T) {
	t.Setenv("CLAUDE_CONFIG_DIR", t.TempDir())
	t.Setenv("CODEX_HOME", t.TempDir())
	t.Setenv("PI_CODING_AGENT_DIR", t.TempDir())
}

func write(t *testing.T, target string, evs []proto.Event) []proto.Event {
	t.Helper()
	c, err := Read(evs)
	if err != nil {
		t.Fatal(err)
	}
	f, err := Write(target, c, Options{Cwd: "/srv/my.app", Title: "title"})
	if err != nil {
		t.Fatal(err)
	}
	return read(t, target, f)
}

// all is everything the events say, in order.
func all(evs []proto.Event) string {
	var b strings.Builder
	for _, e := range evs {
		b.WriteString(e.Kind + " " + e.ToolName + " " + e.Text + " " + string(e.Input) + "\n")
	}
	return b.String()
}

func inOrder(t *testing.T, s string, parts ...string) {
	t.Helper()
	at := 0
	for _, p := range parts {
		i := strings.Index(s[at:], p)
		if i < 0 {
			t.Fatalf("%q missing or out of order in:\n%s", p, s)
		}
		at += i + len(p)
	}
}

func TestTargets(t *testing.T) {
	for _, target := range []string{agents.Claude, "codex", agents.Pi} {
		t.Run(target, func(t *testing.T) {
			homes(t)
			evs := write(t, target, sample())
			s := all(evs)
			inOrder(t, s, "fix it", "이미지 1개", "look first", "Looking.", "ls", "a b", "no such file",
				"wrapped already", "WebSearch", "found", "/a", "결과가 기록되지 않았습니다")
			// A call left open ends the file: something is said after it.
			// Codex has it as text, which says that already.
			if closed := strings.Contains(s, stopped); closed == (target == "codex") {
				t.Errorf("closing line %v:\n%s", closed, s)
			}
			for _, bad := range []string{"sidechain", "orphan result", "<thinking>\n<thinking>"} {
				if strings.Contains(s, bad) {
					t.Errorf("%q carried over:\n%s", bad, s)
				}
			}
			// Each call that stayed a call has its result.
			var calls, results []string
			for _, e := range evs {
				switch e.Kind {
				case proto.KindToolUse:
					calls = append(calls, e.ToolUseID)
				case proto.KindToolResult:
					results = append(results, e.ToolUseID)
				}
			}
			want := map[string]int{agents.Claude: 3, "codex": 1, agents.Pi: 3}[target]
			if len(calls) != want || !slices.Equal(calls, results) {
				t.Errorf("calls %v, results %v, want %d pairs", calls, results, want)
			}
			// pi stores thinking as such, the others as text.
			thinking := 0
			for _, e := range evs {
				if e.Kind == proto.KindThinking {
					thinking++
				}
			}
			if target == agents.Pi {
				if thinking != 2 || strings.Contains(s, "<thinking>") {
					t.Errorf("thinking %d:\n%s", thinking, s)
				}
			} else if strings.Count(s, "<thinking>") != 2 {
				t.Errorf("want two wrapped thoughts:\n%s", s)
			}
		})
	}
}

func TestConvertAgain(t *testing.T) {
	homes(t)
	evs := write(t, agents.Claude, sample())
	for _, target := range []string{agents.Pi, "codex", agents.Claude} {
		evs = write(t, target, evs)
		if s := all(evs); strings.Count(s, "<thinking>") != 2 || strings.Count(s, stopped) != 1 {
			t.Fatalf("%s:\n%s", target, s)
		}
	}
}

// Claude Code takes a call only with its result in the next user entry.
func TestClaudePairing(t *testing.T) {
	homes(t)
	c, _ := Read(sample())
	f, err := Write(agents.Claude, c, Options{Cwd: "/srv/app"})
	if err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(f.Path)
	type block struct {
		Type      string `json:"type"`
		ID        string `json:"id"`
		ToolUseID string `json:"tool_use_id"`
	}
	var pending []string
	for _, line := range bytes.Split(bytes.TrimSpace(b), []byte("\n")) {
		var l struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
		}
		if err := json.Unmarshal(line, &l); err != nil {
			t.Fatal(err)
		}
		var blocks []block
		_ = json.Unmarshal(l.Message.Content, &blocks)
		var uses, results []string
		for _, x := range blocks {
			switch x.Type {
			case "tool_use":
				uses = append(uses, x.ID)
			case "tool_result":
				results = append(results, x.ToolUseID)
			case "thinking":
				t.Fatal("a thinking block without a signature")
			case "text":
				if len(uses) > 0 {
					t.Fatal("text after a call in one message")
				}
			}
		}
		if !slices.Equal(pending, results) {
			t.Fatalf("results %v after calls %v", results, pending)
		}
		pending = uses
	}
}

func TestCompaction(t *testing.T) {
	homes(t)
	s := all(write(t, agents.Pi, []proto.Event{
		{Kind: proto.KindUser, Text: "old question"},
		{Kind: proto.KindCompact},
		{Kind: proto.KindSummary, Text: "we talked"},
		{Kind: proto.KindUser, Text: "new question"},
	}))
	if strings.Contains(s, "old question") {
		t.Fatal(s)
	}
	inOrder(t, s, "we talked", "new question")
}

func TestEmpty(t *testing.T) {
	if _, err := Read([]proto.Event{{Kind: proto.KindTitle, Text: "x"}}); !errors.Is(err, ErrEmpty) {
		t.Fatal(err)
	}
}

// pi takes its own default model again, not the one the file's replies name.
func TestPiDefaultModel(t *testing.T) {
	homes(t)
	os.WriteFile(os.Getenv("PI_CODING_AGENT_DIR")+"/settings.json", []byte(`{"defaultProvider":"p","defaultModel":"m"}`), 0o600)
	c, _ := Read(sample())
	f, err := Write(agents.Pi, c, Options{Cwd: "/srv/app"})
	if err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(f.Path)
	inOrder(t, string(b), `"role":"assistant"`, `"modelId":"m","parentId"`)
}

func TestCodexProvider(t *testing.T) {
	dir := t.TempDir()
	if got := codexProvider(dir); got != "openai" {
		t.Fatal(got)
	}
	os.WriteFile(dir+"/config.toml", []byte("model = \"x\"\nmodel_provider = \"mine\"\n[profiles.a]\nmodel_provider = \"no\"\n"), 0o600)
	if got := codexProvider(dir); got != "mine" {
		t.Fatal(got)
	}
}
