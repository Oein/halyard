package api

import (
	"context"
	"encoding/json"
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
)

// APNs shows a closed app's notifications as sailboat words them, in the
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

func TestProjectDoNotDisturb(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.json")
	st, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	for _, save := range []func() error{
		func() error { return st.PutProject(store.Project{ID: "quiet", DoNotDisturb: true}) },
		func() error { return st.PutProject(store.Project{ID: "normal"}) },
		func() error { return st.PutSession(store.Session{ID: "q", ProjectID: "quiet"}) },
		func() error { return st.PutSession(store.Session{ID: "n", ProjectID: "normal"}) },
		func() error { return st.PutDevice(store.Device{ID: "phone", APNsToken: "token"}) },
	} {
		if err := save(); err != nil {
			t.Fatal(err)
		}
	}
	c := &client{device: store.Device{ID: "desktop"}, ctx: context.Background(), out: make(chan []byte, 4)}
	push := make(fakePusher, 4)
	h := &Hub{Store: st, Push: push, clients: map[*client]struct{}{c: {}}}
	h.Alert("q", proto.AlertPermission, "muted", "")
	h.Permission(proto.PermissionRequest{SessionID: "q", RequestID: "approval"})
	h.Alert("n", proto.AlertDone, "normal", "")
	for _, want := range []string{proto.PushPermission, proto.PushAlert} {
		select {
		case raw := <-c.out:
			var message proto.Push
			if err := json.Unmarshal(raw, &message); err != nil || message.Event != want {
				t.Fatalf("expected %s, got %s (%v)", want, raw, err)
			}
		default:
			t.Fatalf("missing %s", want)
		}
	}
	select {
	case got := <-push:
		if got.title != "normal" {
			t.Fatalf("unexpected push %+v", got)
		}
	case <-time.After(time.Second):
		t.Fatal("normal project did not send a push")
	}
	select {
	case got := <-push:
		t.Fatalf("unexpected push %+v", got)
	case <-time.After(50 * time.Millisecond):
	}
	if _, err := st.UpdateProject("quiet", func(p *store.Project) { p.DoNotDisturb = false }); err != nil {
		t.Fatal(err)
	}
	h.Alert("q", proto.AlertDone, "unmuted", "")
	select {
	case got := <-push:
		if got.title != "unmuted" {
			t.Fatalf("unexpected push %+v", got)
		}
	case <-time.After(time.Second):
		t.Fatal("unmuted project did not send a push")
	}
	reopened, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if p, err := reopened.Project("quiet"); err != nil || p.DoNotDisturb {
		t.Fatalf("setting did not persist: %+v, %v", p, err)
	}
}

func TestTimedMuteScopes(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutDevice(store.Device{ID: "phone", APNsToken: "token"}); err != nil {
		t.Fatal(err)
	}
	if err := st.PutProject(store.Project{ID: "project", Path: t.TempDir()}); err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "s", ProjectID: "project"}); err != nil {
		t.Fatal(err)
	}
	push := make(fakePusher, 8)
	h := &Hub{Store: st, Push: push}
	h.SetManager(session.New(nil, st, "", h))
	c := &client{hub: h, device: store.Device{ID: "phone"}}

	set := func(p proto.SetMuteParams) {
		t.Helper()
		if _, err := c.setMute(p); err != nil {
			t.Fatal(err)
		}
	}
	silent := func() {
		t.Helper()
		h.Alert("s", proto.AlertDone, "muted", "")
		select {
		case got := <-push:
			t.Fatalf("unexpected push: %+v", got)
		case <-time.After(20 * time.Millisecond):
		}
	}
	audible := func() {
		t.Helper()
		h.Alert("s", proto.AlertDone, "audible", "")
		select {
		case got := <-push:
			if got.title != "audible" {
				t.Fatalf("unexpected push: %+v", got)
			}
		case <-time.After(time.Second):
			t.Fatal("expected a push")
		}
	}
	for _, scope := range []struct{ name, id string }{
		{"server", ""}, {"project", "project"}, {"session", "s"},
	} {
		set(proto.SetMuteParams{Scope: scope.name, ID: scope.id, Minutes: 15})
		silent()
		set(proto.SetMuteParams{Scope: scope.name, ID: scope.id, Minutes: 0})
		audible()
	}
	set(proto.SetMuteParams{Scope: "device", Until: proto.MuteForever})
	silent()
	set(proto.SetMuteParams{Scope: "device", Until: time.Now().Add(-time.Second).UnixMilli()})
	audible()
	for _, minutes := range []int{15, 30, 60, 180, 300, 720, 1440} {
		before := time.Now().Add(time.Duration(minutes) * time.Minute).UnixMilli()
		set(proto.SetMuteParams{Scope: "server", Minutes: minutes})
		after := time.Now().Add(time.Duration(minutes) * time.Minute).UnixMilli()
		if until := st.ServerMute(); until < before || until > after {
			t.Fatalf("%d minutes produced deadline %d, want %d to %d", minutes, until, before, after)
		}
	}
	for _, minutes := range []int{1, 480} {
		if _, err := c.setMute(proto.SetMuteParams{Scope: "server", Minutes: minutes}); err == nil {
			t.Fatalf("unsupported duration %d accepted", minutes)
		}
	}
}
