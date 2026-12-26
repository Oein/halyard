package plugins

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPluginLifecycle(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "demo")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	write := func(file, data string) {
		if err := os.WriteFile(filepath.Join(dir, file), []byte(data), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write("handler", "#!/bin/sh\ncat\n")
	write("plugin.json", `{"apiVersion":1,"id":"demo","name":"Example","version":"1","actions":{"echo":"./handler"},"agents":[{"id":"demo.local","command":"./handler","name":"Local"}]}`)
	list := Load(root)
	if len(list) != 1 {
		t.Fatal(list)
	}
	p := list[0]
	public, err := json.Marshal(p.Public(func(string) bool { return true }))
	if err != nil || strings.Contains(string(public), "handler") {
		t.Fatalf("%s %v", public, err)
	}
	r := Request{ID: p.ID, Digest: p.Digest, Action: "echo", Input: map[string]any{"value": "한글"}}
	call := func(r Request) error {
		got, err := Call(context.Background(), list, r)
		if err == nil && got["value"] != "한글" {
			t.Fatal(got)
		}
		return err
	}
	if err := call(r); err != nil {
		t.Fatal(err)
	}
	invalid := r
	invalid.Digest = ""
	if call(invalid) == nil {
		t.Fatal("missing digest")
	}
	invalid = r
	invalid.Action = "../handler"
	if call(invalid) == nil {
		t.Fatal("undeclared action")
	}
	write("handler", "#!/bin/sh\nexit 1\n")
	if err := call(r); err == nil || !strings.Contains(err.Error(), "changed") {
		t.Fatal(err)
	}
	for _, extra := range []string{`"actions":{"test":"../outside"}`, `"agents":[{"id":"codex","command":"codex","name":"override"}]`} {
		write("plugin.json", `{"apiVersion":1,"id":"demo","name":"Example","version":"1",`+extra+"}")
		if _, err := Read(dir); err == nil {
			t.Fatal(extra)
		}
	}
}
