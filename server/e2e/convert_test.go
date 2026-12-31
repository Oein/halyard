package e2e

import (
	"crypto/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// session.convert: a Claude Code conversation goes on as pi's, and that one
// as Claude Code's again, with the source left as it was.
func TestConvertSession(t *testing.T) {
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "pi"), []byte("#!/bin/sh\nsleep 60\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("PI_CODING_AGENT_DIR", t.TempDir())
	e := start(t)
	owner, _ := e.pair("phone")

	a := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, owner, "session.subscribe", proto.SessionSubscribeParams{ID: a.ID})
	call[struct{}](t, owner, "session.input", proto.SessionInputParams{ID: a.ID, Text: "remember the word teapot"})
	await(t, owner, "the reply", eventKind(a.ID, proto.KindAssistantText, "echo: remember the word teapot"))
	before := call[[]proto.Event](t, owner, "session.events", proto.SessionEventsParams{ID: a.ID})

	// A guest, whatever their role, may not.
	full := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: a.ID, Role: "full"})
	kp, err := secure.Suite.GenerateKeypair(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	g := e.guest("colleague", full, kp)
	wantCode(t, g, "session.convert", proto.SessionConvertParams{ID: a.ID, Agent: "pi"}, proto.ErrForbidden)

	wantCode(t, owner, "session.convert", proto.SessionConvertParams{ID: a.ID, Agent: "claude"}, proto.ErrBadRequest)
	wantCode(t, owner, "session.convert", proto.SessionConvertParams{ID: a.ID, Agent: "aider"}, proto.ErrBadRequest)

	b := call[proto.SessionInfo](t, owner, "session.convert", proto.SessionConvertParams{ID: a.ID, Agent: "pi"})
	if b.ID == a.ID || b.Agent != "pi" || b.Cwd != a.Cwd || b.State != proto.StateExited || b.LastSeq == 0 {
		t.Fatalf("converted: %+v", b)
	}
	said := func(id string) string {
		var s strings.Builder
		for _, ev := range call[[]proto.Event](t, owner, "session.events", proto.SessionEventsParams{ID: id}) {
			s.WriteString(ev.Kind + ": " + ev.Text + "\n")
		}
		return s.String()
	}
	if s := said(b.ID); !strings.Contains(s, "user: remember the word teapot") || !strings.Contains(s, "assistant_text: echo: remember the word teapot") {
		t.Fatalf("pi's conversation:\n%s", s)
	}
	if after := call[[]proto.Event](t, owner, "session.events", proto.SessionEventsParams{ID: a.ID}); len(after) != len(before) {
		t.Fatalf("the source changed: %d events, were %d", len(after), len(before))
	}

	// Back to Claude Code, which resumes it.
	c := call[proto.SessionInfo](t, owner, "session.convert", proto.SessionConvertParams{ID: b.ID, Agent: "claude"})
	call[proto.SessionSubscribeResult](t, owner, "session.subscribe", proto.SessionSubscribeParams{ID: c.ID})
	call[proto.SessionInfo](t, owner, "session.resume", proto.IDParams{ID: c.ID})
	await(t, owner, "claude to be ready", stateIs(c.ID, proto.StateIdle))
	call[struct{}](t, owner, "session.input", proto.SessionInputParams{ID: c.ID, Text: "and now"})
	await(t, owner, "the reply after resuming", eventKind(c.ID, proto.KindAssistantText, "echo: and now"))
	if s := said(c.ID); !strings.Contains(s, "teapot") {
		t.Fatalf("claude's conversation:\n%s", s)
	}

	// The scratch folder outlives the session that made it, while others use it.
	call[struct{}](t, owner, "session.delete", proto.IDParams{ID: a.ID})
	if _, err := os.Stat(b.Cwd); err != nil {
		t.Fatal("the shared folder was removed:", err)
	}
	call[struct{}](t, owner, "session.delete", proto.IDParams{ID: b.ID})
	call[struct{}](t, owner, "session.delete", proto.IDParams{ID: c.ID})
	if _, err := os.Stat(b.Cwd); !os.IsNotExist(err) {
		t.Fatal("the folder stayed:", err)
	}
}
