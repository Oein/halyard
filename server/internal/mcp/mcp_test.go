package mcp

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestServe(t *testing.T) {
	in := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"share_port","arguments":{"port":3000}}}`,
		`{"jsonrpc":"2.0","id":"x","method":"tools/call","params":{"name":"unshare_port","arguments":{"port":1}}}`,
		`{"jsonrpc":"2.0","id":5,"method":"resources/list"}`,
	}, "\n") + "\n"
	var out bytes.Buffer
	err := Serve(strings.NewReader(in), &out, "test", func(tool string, args json.RawMessage) (string, error) {
		if tool == "unshare_port" {
			return "", errors.New("not shared")
		}
		return tool + " " + string(args), nil
	})
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 5 {
		t.Fatalf("%d answers:\n%s", len(lines), out.String())
	}
	for i, want := range []string{
		`"protocolVersion":"2025-03-26"`,
		`"name":"share_port"`,
		`"text":"share_port {\"port\":3000}"`,
		`"isError":true`,
		`"code":-32601`,
	} {
		if !strings.Contains(lines[i], want) {
			t.Errorf("answer %d: %s, want %s", i, lines[i], want)
		}
	}
	if !strings.Contains(lines[3], `"id":"x"`) {
		t.Errorf("id kept: %s", lines[3])
	}
}
