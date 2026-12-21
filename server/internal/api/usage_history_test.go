package api

import (
	"encoding/json"
	"path/filepath"
	"testing"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

func TestGuestsGetNoUsageHistory(t *testing.T) {
	c := &client{hub: &Hub{}, guest: true}
	_, done, err := c.guestHandle(proto.Request{Method: "usage.history"})
	if !done || err == nil {
		t.Fatalf("done %v err %v", done, err)
	}
}

// A guest reads a file only for a session it has full access to: what a
// link the agent wrote points at, or an image it read.
func TestGuestsReadFilesWithFullAccess(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"full", "chat"} {
		if err := st.PutSession(store.Session{ID: id}); err != nil {
			t.Fatal(err)
		}
	}
	c := &client{hub: &Hub{Store: st}, guest: true, grants: grants{
		{Kind: store.ShareSession, TargetID: "full", Role: store.RoleFull},
		{Kind: store.ShareSession, TargetID: "chat", Role: store.RoleChat},
	}}
	read := func(session string) (bool, error) {
		params, _ := json.Marshal(proto.FSReadParams{Path: "/tmp/x", SessionID: session})
		_, done, err := c.guestHandle(proto.Request{Method: "fs.read", Params: params})
		return done, err
	}
	if done, err := read("full"); done || err != nil {
		t.Fatalf("full access: done %v err %v", done, err)
	}
	if done, err := read("chat"); !done || err == nil {
		t.Fatalf("chat access read a file: done %v err %v", done, err)
	}
	if done, err := read(""); !done || err == nil {
		t.Fatalf("no session read a file: done %v err %v", done, err)
	}
}
