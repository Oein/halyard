package api

import (
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// APNs shows a closed app's notifications as rcld words them, in the
// wording they had before the apps were told of alerts themselves.
func TestPushBody(t *testing.T) {
	for _, c := range []struct{ kind, detail, want string }{
		{proto.AlertDone, "Fixed it.", "Fixed it."},
		{proto.AlertDone, "", "Finished."},
		{proto.AlertError, "Rate limited", "⚠️ Rate limited"},
		{proto.AlertError, "", "⚠️ The turn ended with an error."},
		{proto.AlertQuestion, "", "❓ Claude has a question for you"},
		{proto.AlertQuestion, "Which database?", "❓ Claude has a question for you"},
		{proto.AlertPermission, "Bash: ls", "🔐 Permission needed: Bash: ls"},
		{proto.AlertPermission, "", "🔐 Permission needed"},
	} {
		if got := pushBody(c.kind, c.detail); got != c.want {
			t.Errorf("%s %q: got %q, want %q", c.kind, c.detail, got, c.want)
		}
	}
}

type sent struct{ title, body string }

type fakePusher chan sent

func (fakePusher) Enabled() bool { return true }

func (p fakePusher) Send(d store.Device, sessionID, title, body string) error {
	p <- sent{title, body}
	return nil
}

// An alert worded by the manager keeps its words on APNs; one that is not
// gets the session's title and the kind's usual body.
func TestAlertWorded(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutDevice(store.Device{ID: "d1", Name: "phone", APNsToken: "tok"}); err != nil {
		t.Fatal(err)
	}
	p := make(fakePusher, 1)
	h := &Hub{Store: st, Push: p}
	next := func() sent {
		t.Helper()
		select {
		case s := <-p:
			return s
		case <-time.After(2 * time.Second):
			t.Fatal("nothing sent")
			return sent{}
		}
	}

	h.AlertWorded("s1", proto.AlertQuestion, "Fix the bug", "Pick a model", "Pick a model", "Claude Code is waiting for a choice.")
	if got := next(); got != (sent{"Pick a model", "Claude Code is waiting for a choice."}) {
		t.Errorf("worded: %+v", got)
	}
	h.Alert("s1", proto.AlertPermission, "Fix the bug", "Bash: ls")
	if got := next(); got != (sent{"Fix the bug", "🔐 Permission needed: Bash: ls"}) {
		t.Errorf("usual: %+v", got)
	}
}
