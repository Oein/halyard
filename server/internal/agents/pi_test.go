package agents

import (
	"encoding/json"
	"testing"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

func TestPiParserBranches(t *testing.T) {
	p := &PiParser{}
	var evs []proto.Event
	for _, line := range []string{
		`{"type":"session","version":3,"id":"s","cwd":"/p"}`,
		`{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"one"}}`,
		`{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":[{"type":"text","text":"reply"},{"type":"toolCall","id":"t","name":"read","arguments":{"path":"x"}}]}}`,
		`{"type":"message","id":"c","parentId":"b","message":{"role":"toolResult","toolCallId":"t","content":[{"type":"text","text":"ok"}]}}`,
		`{"type":"message","id":"d","parentId":"c","message":{"role":"user","content":"left behind"}}`,
		// An entry that shows nothing, then /tree back to before "left behind".
		`{"type":"model_change","id":"e","parentId":"c"}`,
		`{"type":"message","id":"f","parentId":"e","message":{"role":"user","content":"instead"}}`,
	} {
		evs = append(evs, p.Parse([]byte(line))...)
	}
	active, _ := claude.Active(evs, "")
	var got []string
	for _, e := range active {
		got = append(got, e.Kind+":"+e.Text+e.ToolName)
	}
	want := []string{"user:one", "assistant_text:reply", "tool_use:Read", "tool_result:ok", "user:instead"}
	a, _ := json.Marshal(got)
	b, _ := json.Marshal(want)
	if string(a) != string(b) {
		t.Fatalf("got %s want %s", a, b)
	}
}

func TestPiTool(t *testing.T) {
	for _, c := range []struct{ name, in, wantName, want string }{
		{"bash", `{"command":"ls"}`, "Bash", `{"command":"ls"}`},
		{"write", `{"path":"f","content":"c"}`, "Write", `{"content":"c","file_path":"f"}`},
		{"edit", `{"path":"f","edits":[{"oldText":"a","newText":"b"}]}`, "Edit", `{"file_path":"f","new_string":"b","old_string":"a"}`},
		{"edit", `{"path":"f","oldText":"a","newText":"b"}`, "Edit", `{"file_path":"f","new_string":"b","old_string":"a"}`},
		{"edit", `{"path":"f","edits":[{"oldText":"a","newText":"b"},{"oldText":"c","newText":"d"}]}`, "MultiEdit",
			`{"edits":[{"new_string":"b","old_string":"a"},{"new_string":"d","old_string":"c"}],"file_path":"f"}`},
		{"mine", `{"a":1}`, "mine", `{"a":1}`},
	} {
		name, in := PiTool(c.name, json.RawMessage(c.in))
		if name != c.wantName || string(in) != c.want {
			t.Errorf("%s %s: got %s %s", c.name, c.in, name, in)
		}
	}
}

func TestParsePiModels(t *testing.T) {
	got := parsePiModels("Warning: something\nprovider  model  context  max-out  thinking  images\nfake      m      128K     16.4K    no        no\nrouter    a/b    1M       64K      yes       yes\n")
	if len(got) != 2 || got[0].ID != "fake/m" || got[0].Efforts != nil || got[1].ID != "router/a/b" || len(got[1].Efforts) == 0 {
		t.Fatalf("%+v", got)
	}
}

// The app's rewind leaves an entry that shows nothing: what came after the
// point it went back to is gone, to the first message too.
func TestPiParserRewind(t *testing.T) {
	p := &PiParser{}
	var evs []proto.Event
	shown := func(line string) (got string) {
		evs = append(evs, p.Parse([]byte(line))...)
		active, _ := claude.Active(evs, "")
		for _, e := range active {
			if e.Kind == proto.KindUser {
				got += e.Text + ";"
			}
		}
		return got
	}
	shown(`{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"one"}}`)
	shown(`{"type":"message","id":"b","parentId":"a","message":{"role":"user","content":"two"}}`)
	if got := shown(`{"type":"custom","id":"c","parentId":"a","customType":"sailboat-rewind"}`); got != "one;" {
		t.Fatalf("after rewind: %q", got)
	}
	if got := shown(`{"type":"custom","id":"d","parentId":null,"customType":"sailboat-rewind"}`); got != "" {
		t.Fatalf("after rewind to the start: %q", got)
	}
	if got := shown(`{"type":"message","id":"e","parentId":"d","message":{"role":"user","content":"three"}}`); got != "three;" {
		t.Fatalf("after going on: %q", got)
	}
}
