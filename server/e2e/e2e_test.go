// Package e2e runs sailboat's server components against a fake claude, over a
// real encrypted WebSocket, without touching anyone's Claude usage.
package e2e

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/api"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/client"
	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/mcp"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
)

// The test binary doubles as claude and as "sailboat hook".
func TestMain(m *testing.M) {
	if len(os.Args) == 3 && os.Args[1] == "sail" {
		spec, err := sail.Read(os.Args[2])
		if err != nil {
			os.Exit(1)
		}
		os.Exit(sail.Run(spec))
	}
	if len(os.Args) == 2 && os.Args[1] == sail.IdleCommand {
		sail.Idle()
		return
	}
	if len(os.Args) >= 3 && os.Args[1] == sail.DialCommand {
		os.Exit(sail.DialMain(os.Args[2:]))
	}
	if len(os.Args) >= 3 && os.Args[1] == "hook" {
		hooks.RunHook(os.Args[2], os.Args[3:]...)
		return
	}
	if len(os.Args) == 5 && os.Args[1] == "mcp" {
		_ = mcp.Run(os.Args[2], os.Args[3], os.Args[4], "test")
		return
	}
	if len(os.Args) >= 2 && os.Args[1] == "statusline" {
		hooks.RunStatusline(os.Args[2:]...)
		return
	}
	if os.Getenv("FAKE_CLAUDE") == "1" {
		fakeClaude(os.Args[1:])
		return
	}
	os.Exit(m.Run())
}

type env struct {
	t      *testing.T
	cfg    *config.Config
	hub    *api.Hub
	mgr    *session.Manager
	st     *store.Store
	url    string
	cancel context.CancelFunc
	// hookPort is where the containers' hooks are served over TCP, as on
	// a machine that is not Linux.
	hookPort int
}

func start(t *testing.T) *env {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("RCLD_CONFIG_DIR", filepath.Join(dir, "cfg"))
	t.Setenv("RCLD_DATA_DIR", filepath.Join(dir, "data"))
	t.Setenv("CLAUDE_CONFIG_DIR", filepath.Join(dir, "claude"))
	t.Setenv("FAKE_CLAUDE", "1")
	t.Setenv("FAKE_TRUST", "1")
	self, _ := os.Executable()
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	cfg.ClaudePath = self
	cfg.Tunnel.Mode = config.TunnelNone
	cfg.ProjectsDir = filepath.Join(dir, "projects")
	cfg.PermissionTimeoutSec = 30
	st, err := store.Open(cfg.StatePath())
	if err != nil {
		t.Fatal(err)
	}
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	hub := &api.Hub{Key: kp, Pairer: secure.NewPairer(), Store: st, Version: "test"}
	mgr := session.New(cfg, st, self, hub)
	hub.SetManager(mgr)
	ctx, cancel := context.WithCancel(context.Background())
	go ipc.Serve(ctx, cfg.SocketPath(), func(ctx context.Context, req ipc.Request) (any, error) {
		if req.Op == ipc.OpMCP {
			return mgr.HandleMCP(req)
		}
		return mgr.HandleHook(ctx, req)
	})
	containerHooks := func(ctx context.Context, req ipc.Request) (any, error) {
		switch req.Op {
		case ipc.OpMCP:
			return mgr.HandleMCP(req)
		case ipc.OpSail:
			return mgr.HandleSail(req)
		}
		return mgr.HandleHook(ctx, req)
	}
	go ipc.Serve(ctx, cfg.HookSocketPath(), containerHooks)
	hookPort, err := ipc.ServeTCP(ctx, "127.0.0.1:0", containerHooks)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "linux" {
		// As serve does: containers there share none of this machine's
		// sockets. (The fake claude is not fetched: see fakeInDocker.)
		mgr.SetForeign(hookPort, false)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	// Server.Close doesn't wait for upgraded WebSockets. A disconnect may
	// still write the device's last-seen time into the test's directory.
	var handlers sync.WaitGroup
	handler := hub.Handler()
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlers.Add(1)
		defer handlers.Done()
		handler.ServeHTTP(w, r)
	})}
	go srv.Serve(ln)
	e := &env{t: t, cfg: cfg, hub: hub, mgr: mgr, st: st, url: "http://" + ln.Addr().String(), cancel: cancel, hookPort: hookPort}
	hub.SetPublicEndpoint(e.url, "")
	t.Cleanup(func() {
		mgr.Shutdown()
		srv.Close()
		cancel()
		handlers.Wait()
	})
	return e
}

func (e *env) pair(name string) (*client.Client, secure.Keypair) {
	e.t.Helper()
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	code, _ := e.hub.Pairer.NewCode()
	return e.dial(kp, name, code), kp
}

func (e *env) dial(kp secure.Keypair, name, code string) *client.Client {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	c, err := client.Dial(ctx, e.url, kp, e.hub.Key.Public, secure.Hello{Name: name, Pair: code})
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { c.Close() })
	return c
}

func call[T any](t *testing.T, c *client.Client, method string, params any) T {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	var out T
	if err := c.Call(ctx, method, params, &out); err != nil {
		t.Fatalf("%s: %v", method, err)
	}
	return out
}

// await reads pushes until match returns true.
func await(t *testing.T, c *client.Client, what string, match func(client.Push) bool) client.Push {
	t.Helper()
	return awaitFor(t, c, what, 20*time.Second, match)
}

func awaitFor(t *testing.T, c *client.Client, what string, d time.Duration, match func(client.Push) bool) client.Push {
	t.Helper()
	timeout := time.After(d)
	for {
		select {
		case p, ok := <-c.Pushes:
			if !ok {
				t.Fatalf("connection closed waiting for %s", what)
			}
			if match(p) {
				return p
			}
		case <-timeout:
			t.Fatalf("timed out waiting for %s", what)
		}
	}
}

func stateIs(id, state string) func(client.Push) bool {
	return func(p client.Push) bool {
		if p.Event != proto.PushSessionState {
			return false
		}
		var s proto.SessionInfo
		_ = json.Unmarshal(p.Data, &s)
		return s.ID == id && s.State == state
	}
}

func eventKind(id, kind, text string) func(client.Push) bool {
	return func(p client.Push) bool {
		if p.Event != proto.PushSessionEvent {
			return false
		}
		var se proto.SessionEvent
		_ = json.Unmarshal(p.Data, &se)
		for _, e := range se.Events {
			if se.SessionID == id && e.Kind == kind && (text == "" || e.Text == text) {
				return true
			}
		}
		return false
	}
}

func TestPairing(t *testing.T) {
	e := start(t)
	c, kp := e.pair("phone")
	if c.Welcome.DeviceID != secure.DeviceID(kp.Public) {
		t.Fatal("device id mismatch")
	}
	c.Close()
	// A paired device reconnects without a code.
	e.dial(kp, "phone", "")

	// An unpaired device without a valid code is turned away.
	other, _ := secure.Suite.GenerateKeypair(rand.Reader)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := client.Dial(ctx, e.url, other, e.hub.Key.Public, secure.Hello{Pair: "WRONGCODE1"}); err == nil {
		t.Fatal("unpaired device was let in")
	}
}

// A paired device can hand out a link that pairs another device.
func TestPairFromDevice(t *testing.T) {
	e := start(t)
	mac, _ := e.pair("mac")
	pr := call[proto.Pairing](t, mac, "server.pair", proto.PairParams{Uses: 2})
	u, err := secure.ParsePairURI(pr.URI)
	if err != nil {
		t.Fatal(err)
	}
	if u.URL != e.url || u.Code != pr.Code || u.ServerID != e.hub.ServerID() || !bytes.Equal(u.PublicKey, e.hub.Key.Public) {
		t.Fatalf("link %+v does not describe the server", u)
	}
	for _, name := range []string{"phone", "tablet"} {
		kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
		e.dial(kp, name, u.Code)
	}
	// Two uses, then the code is spent.
	other, _ := secure.Suite.GenerateKeypair(rand.Reader)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := client.Dial(ctx, e.url, other, e.hub.Key.Public, secure.Hello{Pair: u.Code}); err == nil {
		t.Fatal("a spent code paired a third device")
	}
	if ds := call[[]proto.DeviceInfo](t, mac, "device.list", nil); len(ds) != 3 {
		t.Fatalf("want 3 devices, got %d", len(ds))
	}
	var ce *proto.Error
	if err := mac.Call(ctx, "server.pair", proto.PairParams{Uses: 50}, nil); !errors.As(err, &ce) {
		t.Fatalf("50 uses: %v", err)
	}
}

func TestDeviceConnectionStatusAndRevocation(t *testing.T) {
	e := start(t)
	desktop, _ := e.pair("desktop")
	phone, key := e.pair("phone")
	id := phone.Welcome.DeviceID
	// A response on the new socket proves that it was registered in the hub.
	call[proto.ServerInfo](t, phone, "server.info", nil)
	await(t, desktop, "a device status change", func(p client.Push) bool {
		return p.Event == proto.PushDevicesChanged
	})
	device := func() (proto.DeviceInfo, bool) {
		t.Helper()
		for _, d := range call[[]proto.DeviceInfo](t, desktop, "device.list", nil) {
			if d.ID == id {
				return d, true
			}
		}
		return proto.DeviceInfo{}, false
	}
	if d, found := device(); !found || !d.Connected || d.Current {
		t.Fatalf("online device: %+v, found=%v", d, found)
	}
	phone.Close()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		d, found := device()
		if found && !d.Connected {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("offline device: %+v, found=%v", d, found)
		}
	}
	phone = e.dial(key, "phone", "")
	other := e.dial(key, "phone", "")
	call[struct{}](t, desktop, "device.revoke", proto.IDParams{ID: id})
	for _, connection := range []*client.Client{phone, other} {
		select {
		case <-connection.Done():
		case <-time.After(5 * time.Second):
			t.Fatal("revoked connection stayed open")
		}
	}
	if d, found := device(); found {
		t.Fatalf("revoked device is still listed: %+v", d)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if c, err := client.Dial(ctx, e.url, key, e.hub.Key.Public, secure.Hello{}); err == nil {
		c.Close()
		t.Fatal("revoked device reconnected")
	}
}

func TestScratchSessionConversation(t *testing.T) {
	e := start(t)
	c, _ := e.pair("phone")

	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	if !s.Scratch {
		t.Fatal("expected a scratch session")
	}
	sub := call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	if sub.Session.ID != s.ID {
		t.Fatal("subscribe returned another session")
	}
	// The trust dialog is accepted, then SessionStart makes it idle.
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))

	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hello\nworld"})
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: hello\nworld"))

	// Permission round trip: deny with a message.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "needs perm"})
	p := await(t, c, "permission request", func(p client.Push) bool { return p.Event == proto.PushPermission })
	var req proto.PermissionRequest
	_ = json.Unmarshal(p.Data, &req)
	if req.ToolName != "Bash" || req.ToolUseID == "" {
		t.Fatalf("request %+v", req)
	}
	info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.State != proto.StateWaiting || len(info.Pending) != 1 {
		t.Fatalf("state %s pending %d", info.State, len(info.Pending))
	}
	// Typing now would answer the dialog on screen: refused.
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	err := c.Call(ctx, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hello?"}, nil)
	var rejected *proto.Error
	if !errors.As(err, &rejected) || rejected.Code != "bad_request" {
		t.Fatalf("input over a permission prompt: %v", err)
	}
	cancel()
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: req.RequestID, Behavior: "deny", Message: "no thanks"})
	await(t, c, "denied result", func(p client.Push) bool {
		var se proto.SessionEvent
		_ = json.Unmarshal(p.Data, &se)
		for _, ev := range se.Events {
			if ev.Kind == proto.KindToolResult && ev.IsError && ev.Text == "no thanks" {
				return true
			}
		}
		return false
	})

	// Interrupt.
	call[struct{}](t, c, "session.interrupt", proto.IDParams{ID: s.ID})
	await(t, c, "interrupted", eventKind(s.ID, proto.KindInterrupted, ""))

	// Title from the transcript.
	info = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.Title != "Fake session" {
		t.Errorf("title %q", info.Title)
	}

	// Resynchronising after a gap returns only the newer events.
	all := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if len(all) < 6 {
		t.Fatalf("only %d events", len(all))
	}
	mid := all[len(all)/2].Seq
	sub = call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID, SinceSeq: mid})
	if len(sub.Events) == 0 || sub.Events[0].Seq != mid+1 {
		t.Fatalf("resync from %d returned %+v", mid, sub.Events)
	}

	// Kill and resume: same session, transcript keeps its numbering.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	info = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.State != proto.StateExited || info.ExitError != "" {
		t.Fatalf("after kill: %s %q", info.State, info.ExitError)
	}
	before := info.LastSeq
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle after resume", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "again"})
	await(t, c, "echo after resume", eventKind(s.ID, proto.KindAssistantText, "echo: again"))
	info = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.LastSeq <= before {
		t.Fatalf("lastSeq %d after resume, was %d", info.LastSeq, before)
	}

	// Promote the scratch session into a project.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	info = call[proto.SessionInfo](t, c, "session.promote", proto.SessionPromoteParams{ID: s.ID, Name: "kept"})
	if info.Scratch || info.ProjectID == "" {
		t.Fatalf("not promoted: %+v", info)
	}
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if int64(len(evs)) != info.LastSeq || len(evs) == 0 {
		t.Fatalf("transcript did not follow the move: %d events, lastSeq %d", len(evs), info.LastSeq)
	}
	projects := call[[]proto.Project](t, c, "project.list", nil)
	if len(projects) != 1 || projects[0].Name != "kept" {
		t.Fatalf("projects %+v", projects)
	}
}

// alertOf matches an alert push for session id, of kind.
func alertOf(id, kind string, got *proto.Alert) func(client.Push) bool {
	return func(p client.Push) bool {
		if p.Event != proto.PushAlert {
			return false
		}
		var a proto.Alert
		_ = json.Unmarshal(p.Data, &a)
		if a.SessionID != id || a.Kind != kind {
			return false
		}
		*got = a
		return true
	}
}

// Every connected app hears of a finished turn or a question, whether it
// follows that session or not.
func TestAlerts(t *testing.T) {
	e := start(t)
	c, _ := e.pair("phone")
	other, _ := e.pair("desk") // not subscribed
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))

	var a proto.Alert
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hello\nworld"})
	await(t, other, "the done alert", alertOf(s.ID, proto.AlertDone, &a))
	if a.Title != "Fake session" || a.Detail != "echo: hello" || a.Time.IsZero() {
		t.Fatalf("done alert %+v", a)
	}

	// The next turn's alert has its own reply, not the last one's.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "again"})
	await(t, other, "the second done alert", alertOf(s.ID, proto.AlertDone, &a))
	if a.Detail != "echo: again" {
		t.Fatalf("second done alert %+v", a)
	}

	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "needs perm"})
	await(t, other, "the permission alert", alertOf(s.ID, proto.AlertPermission, &a))
	if a.Title != "Fake session" || a.Detail != "Bash: echo hi" {
		t.Fatalf("permission alert %+v", a)
	}
	p := await(t, c, "permission request", func(p client.Push) bool { return p.Event == proto.PushPermission })
	var req proto.PermissionRequest
	_ = json.Unmarshal(p.Data, &req)
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: req.RequestID, Behavior: "allow"})
	await(t, other, "the done alert after it", alertOf(s.ID, proto.AlertDone, &a))
}

func TestProjectSessionsAndHistory(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	again := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	if again.ID != p.ID {
		t.Fatal("adding the same path twice made two projects")
	}
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first", PermissionMode: "acceptEdits"})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "first prompt echo", eventKind(s.ID, proto.KindAssistantText, "echo: first"))

	list := call[[]proto.SessionInfo](t, c, "session.list", proto.SessionListParams{ProjectID: p.ID})
	if len(list) != 1 || list[0].ID != s.ID {
		t.Fatalf("list %+v", list)
	}
	hist := call[[]proto.HistoryEntry](t, c, "project.history", proto.IDParams{ID: p.ID})
	if len(hist) != 1 || !hist[0].Known || hist[0].Title != "Fake session" {
		t.Fatalf("history %+v", hist)
	}
	fs := call[proto.FSListResult](t, c, "fs.list", proto.FSListParams{Path: filepath.Dir(dir)})
	if len(fs.Entries) != 1 || !fs.Entries[0].Dir {
		t.Fatalf("fs.list %+v", fs)
	}
	// Archiving stops the session; removing the project stops the rest.
	second := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: second.ID})
	await(t, c, "second idle", stateIs(second.ID, proto.StateIdle))
	call[proto.SessionInfo](t, c, "session.archive", proto.SessionArchiveParams{ID: s.ID, Archived: true})
	await(t, c, "the archived session stopping", stateIs(s.ID, proto.StateExited))
	call[struct{}](t, c, "project.remove", proto.IDParams{ID: p.ID})
	if e.mgr.Running()[p.ID] != 0 {
		t.Fatalf("still running: %v", e.mgr.Running())
	}
	if _, err := os.Stat(dir); err != nil {
		t.Fatal("removing a project must not delete its directory")
	}
}

func TestTerminalAttach(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: s.ID, Cols: 100, Rows: 30})
	await(t, c, "terminal snapshot", func(p client.Push) bool {
		if p.Event != proto.PushTerminalData {
			return false
		}
		var d proto.TerminalData
		_ = json.Unmarshal(p.Data, &d)
		return d.Reset
	})
}

func TestUploadAttachment(t *testing.T) {
	e := start(t)
	c, _ := e.pair("phone")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	up := call[proto.UploadPutResult](t, c, "upload.put", proto.UploadPutParams{SessionID: s.ID, Name: "../../shot.png", Data: []byte("png")})
	if filepath.Base(up.Path) != up.ID || filepath.Dir(up.Path) != filepath.Join(e.cfg.UploadsDir(), s.ID) {
		t.Fatalf("upload escaped its directory: %+v", up)
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "see", Attachments: []string{up.ID}})
	await(t, c, "echo with attachment", eventKind(s.ID, proto.KindAssistantText, "echo: see\n\nAttached file: "+up.Path))

	// A large file goes up in pieces and shows up only when the last is in.
	retryable := proto.UploadPutParams{
		SessionID: s.ID, Name: "retry.txt", Data: []byte("retry"),
		StartID: "00112233445566778899aabbccddeeff",
	}
	original := call[proto.UploadPutResult](t, c, "upload.put", retryable)
	if retry := call[proto.UploadPutResult](t, c, "upload.put", retryable); retry.ID != original.ID {
		t.Fatalf("retry created another attachment: %q instead of %q", retry.ID, original.ID)
	}

	first := call[proto.UploadPutResult](t, c, "upload.put", proto.UploadPutParams{SessionID: s.ID, Name: "big.bin", Data: []byte("abc"), More: true})
	if _, err := os.Stat(first.Path); !os.IsNotExist(err) {
		t.Fatalf("half an upload is visible: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := c.Call(ctx, "upload.put", proto.UploadPutParams{SessionID: s.ID, ID: first.ID, Offset: 5, Data: []byte("x")}, nil); err == nil {
		t.Fatal("a piece at the wrong offset should be refused")
	}
	start := proto.UploadPutParams{
		SessionID: s.ID, Name: strings.Repeat("한", 75) + ".bin", Data: []byte("abc"),
		StartID: "ffeeddccbbaa99887766554433221100", More: true,
	}
	first = call[proto.UploadPutResult](t, c, "upload.put", start)
	if !strings.HasSuffix(first.ID, ".bin") || !utf8.ValidString(first.ID) {
		t.Fatalf("shortened attachment name = %q", first.ID)
	}
	call[proto.UploadPutResult](t, c, "upload.put", proto.UploadPutParams{SessionID: s.ID, ID: first.ID, Offset: 3, Data: []byte("def"), More: true})
	if retry := call[proto.UploadPutResult](t, c, "upload.put", start); retry.ID != first.ID {
		t.Fatalf("retry created another attachment: %q instead of %q", retry.ID, first.ID)
	}
	last := call[proto.UploadPutResult](t, c, "upload.put", proto.UploadPutParams{SessionID: s.ID, ID: first.ID, Offset: 6, Data: []byte("g")})
	if b, err := os.ReadFile(last.Path); err != nil || string(b) != "abcdefg" || last.ID != first.ID {
		t.Fatalf("pieced upload = %q, %v (%+v)", b, err, last)
	}
	got := call[proto.UploadGetResult](t, c, "upload.get", proto.UploadGetParams{SessionID: s.ID, ID: last.ID})
	if string(got.Data) != "abcdefg" {
		t.Fatalf("upload.get = %q", got.Data)
	}
	if err := c.Call(ctx, "upload.put", proto.UploadPutParams{SessionID: s.ID, ID: "../x", Offset: 1, Data: []byte("x")}, nil); err == nil {
		t.Fatal("an id with a path in it should be refused")
	}
}

func TestWorktreeSessionsAndModes(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	repo := filepath.Join(t.TempDir(), "app")
	for _, args := range [][]string{{"init", "-q", "-b", "main", repo}, {"-C", repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"}} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: repo})
	if !p.Git {
		t.Fatal("project should be detected as a git repository")
	}
	on := true
	p = call[proto.Project](t, c, "project.update", proto.ProjectUpdateParams{ID: p.ID, AlwaysWorktree: &on})
	if !p.AlwaysWorktree {
		t.Fatal("alwaysWorktree not saved")
	}

	// The folder was never trusted: sailboat trusts it first, since claude -w
	// refuses untrusted folders.
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Title: "Fix login bug!"})
	if s.Worktree != "fix-login-bug" || s.Branch != "worktree-fix-login-bug" {
		t.Fatalf("worktree %q branch %q", s.Worktree, s.Branch)
	}
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	wt := filepath.Join(repo, ".claude", "worktrees", "fix-login-bug")
	if real, err := filepath.EvalSymlinks(wt); err == nil {
		wt = real
	}
	s = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if s.Cwd != wt {
		t.Fatalf("cwd %s, want the worktree %s", s.Cwd, wt)
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hi"})
	await(t, c, "echo in worktree", eventKind(s.ID, proto.KindAssistantText, "echo: hi"))

	// Modes: read from the footer, switched with Shift+Tab, bypass included.
	if s.PermissionMode != "default" {
		t.Fatalf("mode %q, want default", s.PermissionMode)
	}
	call[struct{}](t, c, "session.setMode", proto.SessionSetModeParams{ID: s.ID, Mode: "bypassPermissions"})
	if m := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).PermissionMode; m != "bypassPermissions" {
		t.Fatalf("mode %q after switching to bypass", m)
	}
	call[struct{}](t, c, "session.setMode", proto.SessionSetModeParams{ID: s.ID, Mode: "plan"})
	if m := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).PermissionMode; m != "plan" {
		t.Fatalf("mode %q after switching to plan", m)
	}

	// Resume runs in the worktree, in the mode it was left in.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle after resume", stateIs(s.ID, proto.StateIdle))
	s = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if s.Cwd != wt || s.PermissionMode != "plan" {
		t.Fatalf("after resume: cwd %s mode %s", s.Cwd, s.PermissionMode)
	}

	// Deleting removes the worktree but keeps its branch.
	call[struct{}](t, c, "session.delete", proto.IDParams{ID: s.ID})
	if _, err := os.Stat(wt); !os.IsNotExist(err) {
		t.Fatalf("worktree still there: %v", err)
	}
	out, _ := exec.Command("git", "-C", repo, "branch", "--list", "worktree-fix-login-bug").Output()
	if !strings.Contains(string(out), "worktree-fix-login-bug") {
		t.Fatal("the worktree's branch should be kept")
	}

	// A session can opt out of the project's default.
	off := false
	plain := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Worktree: &off})
	if plain.Worktree != "" {
		t.Fatal("opted-out session got a worktree")
	}
}

func TestLazySession(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	repo := filepath.Join(t.TempDir(), "app")
	for _, args := range [][]string{{"init", "-q", "-b", "main", repo}, {"-C", repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"}} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: repo})
	on := true
	call[proto.Project](t, c, "project.update", proto.ProjectUpdateParams{ID: p.ID, AlwaysWorktree: &on})

	// Created without claude: it waits for the first message.
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Lazy: true})
	if s.State != proto.StateNew || !s.WantWorktree || s.Worktree != "" {
		t.Fatalf("lazy session: state %s want %v worktree %q", s.State, s.WantWorktree, s.Worktree)
	}
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})

	// Settings chosen before the start are kept.
	call[struct{}](t, c, "session.setMode", proto.SessionSetModeParams{ID: s.ID, Mode: "plan"})
	off := call[proto.SessionInfo](t, c, "session.setWorktree", proto.SessionSetWorktreeParams{ID: s.ID, On: false})
	if off.WantWorktree {
		t.Fatal("worktree still wanted")
	}
	s = call[proto.SessionInfo](t, c, "session.setWorktree", proto.SessionSetWorktreeParams{ID: s.ID, On: true})
	if !s.WantWorktree || s.PermissionMode != "plan" {
		t.Fatalf("want %v mode %s", s.WantWorktree, s.PermissionMode)
	}

	// The first message starts claude in a worktree named after it.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Add dark mode"})
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: Add dark mode"))
	s = call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if s.Worktree != "add-dark-mode" || s.PermissionMode != "plan" {
		t.Fatalf("after start: worktree %q mode %s", s.Worktree, s.PermissionMode)
	}
	if _, err := os.Stat(filepath.Join(repo, ".claude", "worktrees", "add-dark-mode")); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err := c.Call(ctx, "session.setWorktree", proto.SessionSetWorktreeParams{ID: s.ID, On: false}, nil); err == nil {
		t.Fatal("setWorktree should fail once started")
	}

	// Scratch sessions work the same way.
	sc := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{Lazy: true})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: sc.ID})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: sc.ID, Text: "hello"})
	await(t, c, "scratch echo", eventKind(sc.ID, proto.KindAssistantText, "echo: hello"))
}

// A session started from the terminal view, and left before anything was
// said, starts again rather than resuming a conversation that never was.
func TestStartWithoutMessage(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{Lazy: true})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle after start", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle after second start", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hi"})
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: hi"))
}

func TestPortForward(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	big := strings.Repeat("x", 3<<20) // several chunks, more than the bulk queue holds
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, big)
	})}
	go srv.Serve(ln)
	defer srv.Close()
	port := ln.Addr().(*net.TCPAddr).Port

	ports := call[[]proto.ListeningPort](t, c, "port.list", nil)
	found := false
	for _, p := range ports {
		found = found || p.Port == port
	}
	if !found {
		t.Fatalf("port %d not listed: %+v", port, ports)
	}

	open := call[proto.PortOpenResult](t, c, "port.open", proto.PortOpenParams{Port: port})
	call[struct{}](t, c, "port.write", proto.PortWriteParams{Stream: open.Stream, Data: []byte("GET / HTTP/1.0\r\nHost: x\r\n\r\n")})
	var got []byte
	await(t, c, "the whole response, then close", func(p client.Push) bool {
		switch p.Event {
		case proto.PushPortData:
			var d proto.PortData
			_ = json.Unmarshal(p.Data, &d)
			if d.Stream == open.Stream {
				got = append(got, d.Data...)
			}
		case proto.PushPortClosed:
			return true
		}
		return false
	})
	if !strings.HasPrefix(string(got), "HTTP/1.0 200") || !strings.HasSuffix(string(got), big) {
		t.Fatalf("got %d bytes: %.80q", len(got), got)
	}
}

func TestTerminalMenu(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))

	menu := func() (proto.PermissionRequest, claude.Menu) {
		p := await(t, c, "menu request", func(p client.Push) bool {
			var r proto.PermissionRequest
			_ = json.Unmarshal(p.Data, &r)
			return p.Event == proto.PushPermission && r.Kind == "menu"
		})
		var r proto.PermissionRequest
		var m claude.Menu
		_ = json.Unmarshal(p.Data, &r)
		_ = json.Unmarshal(r.Input, &m)
		return r, m
	}

	// The menu shows up as a request; choosing moves the cursor and confirms.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/pick"})
	r, m := menu()
	if m.Title != "Pick a fruit" || m.Body != "The one you like best." || len(m.Options) != 3 || m.Options[2].Label != "Cherry" {
		t.Fatalf("menu %+v", m)
	}
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: r.RequestID, Behavior: "allow", Option: 3})
	await(t, c, "the choice", eventKind(s.ID, proto.KindAssistantText, "picked Cherry"))
	await(t, c, "the request closing", func(p client.Push) bool {
		var d struct {
			RequestID string `json:"requestId"`
		}
		_ = json.Unmarshal(p.Data, &d)
		return p.Event == proto.PushPermissionResolved && d.RequestID == r.RequestID
	})

	// Declining presses Esc.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/pick"})
	r, _ = menu()
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: r.RequestID, Behavior: "deny"})
	await(t, c, "cancelled", eventKind(s.ID, proto.KindAssistantText, "picked nothing"))

	// A plan's approval: feedback is typed into its last option.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/plan"})
	r, m = menu()
	if m.Kind != "plan" || len(m.Options) != 3 || !m.Options[2].Input || m.Options[1].Input {
		t.Fatalf("plan menu %+v", m)
	}
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: r.RequestID, Behavior: "allow", Option: 3, Message: "say bye"})
	await(t, c, "the feedback", eventKind(s.ID, proto.KindAssistantText, "feedback: say bye"))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/plan"})
	r, _ = menu()
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: r.RequestID, Behavior: "allow", Option: 2})
	await(t, c, "the approval", eventKind(s.ID, proto.KindAssistantText, "approved, edits by hand"))
}

func TestBangCommandShowsWhileRunning(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	shell := func(want string) func(client.Push) bool {
		return func(p client.Push) bool {
			var info proto.SessionInfo
			_ = json.Unmarshal(p.Data, &info)
			if p.Event != proto.PushSessionState || info.ID != s.ID {
				return false
			}
			return want == "" && info.Shell == nil || info.Shell != nil && info.Shell.Command == want
		}
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "! sleep 1"})
	await(t, c, "the running command", shell("sleep 1"))
	// Its output so far, as it grows.
	for _, want := range []string{"first\n", "first\nsecond\n"} {
		await(t, c, "output "+strings.TrimSpace(want), func(p client.Push) bool {
			var info proto.SessionInfo
			_ = json.Unmarshal(p.Data, &info)
			return p.Event == proto.PushSessionState && info.ID == s.ID && info.Shell != nil && info.Shell.Output == want
		})
	}
	await(t, c, "its output", eventKind(s.ID, proto.KindShellOutput, "ran sleep 1"))
	await(t, c, "the command ending", shell(""))
}

func TestBackgroundTasks(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "bg please"})
	tasks := func(running bool) func(client.Push) bool {
		return func(p client.Push) bool {
			var info proto.SessionInfo
			_ = json.Unmarshal(p.Data, &info)
			return p.Event == proto.PushSessionState && info.ID == s.ID && len(info.Tasks) == 1 && info.Tasks[0].Running == running
		}
	}
	p := await(t, c, "a running task", tasks(true))
	var info proto.SessionInfo
	_ = json.Unmarshal(p.Data, &info)
	task := info.Tasks[0]
	if task.Kind != "shell" || task.Command != "./ticks" || task.Description != "Print ticks" {
		t.Fatalf("task %+v", task)
	}
	out := call[proto.TaskOutputResult](t, c, "task.output", proto.TaskOutputParams{SessionID: s.ID, TaskID: task.ID})
	if out.Text != "tick 1\ntick 2\n" {
		t.Fatalf("output %+v", out)
	}
	p = await(t, c, "the task finishing", tasks(false))
	_ = json.Unmarshal(p.Data, &info)
	if info.Tasks[0].Status != "completed" {
		t.Fatalf("finished %+v", info.Tasks[0])
	}
}

// A background command whose end Claude Code never reports in the
// transcript still ends, by its output file.
func TestBackgroundTaskEndsByItsOutput(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "bg quiet please"})
	tasks := func(running bool) func(client.Push) bool {
		return func(p client.Push) bool {
			var info proto.SessionInfo
			_ = json.Unmarshal(p.Data, &info)
			return p.Event == proto.PushSessionState && info.ID == s.ID && len(info.Tasks) == 1 && info.Tasks[0].Running == running
		}
	}
	await(t, c, "a running task", tasks(true))
	p := await(t, c, "the task ending", tasks(false))
	var info proto.SessionInfo
	_ = json.Unmarshal(p.Data, &info)
	if info.Tasks[0].Status != "failed" || info.Tasks[0].EndedAt.IsZero() {
		t.Fatalf("ended %+v", info.Tasks[0])
	}
}

// A command that cd's elsewhere must not move the session: sailboat would look
// for the transcript under the new folder and show an empty conversation.
func TestSessionStaysInItsFolder(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	dir := filepath.Join(t.TempDir(), "app")
	if err := os.MkdirAll(filepath.Join(dir, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "before"})
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: before"))

	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/cd sub"})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "after"})
	await(t, c, "echo after the cd", eventKind(s.ID, proto.KindAssistantText, "echo: after"))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); got.Cwd != dir {
		t.Fatalf("session moved to %s", got.Cwd)
	}
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if !hasText(evs, "echo: before") || !hasText(evs, "echo: after") {
		t.Fatalf("conversation lost after the cd: %+v", evs)
	}

	// A session an older sailboat had already moved finds its transcript and
	// goes back to where it began.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	if _, err := e.st.UpdateSession(s.ID, func(x *store.Session) { x.Cwd = filepath.Join(dir, "sub") }); err != nil {
		t.Fatal(err)
	}
	if evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID}); !hasText(evs, "echo: before") {
		t.Fatalf("stopped session lost its conversation: %+v", evs)
	}
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle after resume", stateIs(s.ID, proto.StateIdle))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); got.Cwd != dir {
		t.Fatalf("resumed in %s", got.Cwd)
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "again"})
	await(t, c, "echo after resume", eventKind(s.ID, proto.KindAssistantText, "echo: again"))
	evs = call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if !hasText(evs, "echo: before") || !hasText(evs, "echo: again") {
		t.Fatalf("conversation lost after resume: %+v", evs)
	}
}

func hasText(evs []proto.Event, text string) bool {
	for _, e := range evs {
		if e.Text == text {
			return true
		}
	}
	return false
}

// Claude Code's background sessions show up, follow their state file, and
// open in a terminal through `claude attach`.
func TestBackgroundJobs(t *testing.T) {
	e := start(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go e.mgr.RunJobs(ctx)
	c, _ := e.pair("desk")
	dir := filepath.Join(claude.JobsDir(), "ab12cd34")
	// A folder Claude Code was never told to trust: attaching trusts it.
	work := filepath.Join(t.TempDir(), "work")
	if err := os.MkdirAll(work, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	write := func(state string, needs bool) {
		tempo, what := "active", ""
		if needs {
			// As Claude Code writes it while a question waits.
			tempo, what = "blocked", "pick a plan"
		}
		b, _ := json.Marshal(map[string]any{
			"state": state, "detail": "reading the docs", "tempo": tempo, "needs": what,
			"intent": "research the API", "name": "research", "sessionId": "ab12cd34-0000-4000-8000-000000000000",
			"cwd": work, "template": "bg", "updatedAt": time.Now().UTC().Format(time.RFC3339Nano),
		})
		if err := os.WriteFile(filepath.Join(dir, "state.json"), b, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("working", false)
	_ = os.WriteFile(filepath.Join(claude.JobsDir(), "pins.json"), []byte("[]"), 0o600)

	jobs := call[[]proto.BackgroundJob](t, c, "job.list", nil)
	if len(jobs) != 1 || jobs[0].ID != "ab12cd34" || jobs[0].Name != "research" || jobs[0].NeedsYou {
		t.Fatalf("jobs %+v", jobs)
	}
	write("working", true)
	await(t, c, "jobs.changed", func(p client.Push) bool {
		if p.Event != proto.PushJobsChanged {
			return false
		}
		var js []proto.BackgroundJob
		_ = json.Unmarshal(p.Data, &js)
		return len(js) == 1 && js[0].NeedsYou && js[0].Needs == "pick a plan"
	})

	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: "job:ab12cd34", Cols: 80, Rows: 24})
	termHas := func(text string) func(client.Push) bool {
		var seen []byte
		return func(p client.Push) bool {
			if p.Event != proto.PushTerminalData {
				return false
			}
			var d proto.TerminalData
			_ = json.Unmarshal(p.Data, &d)
			seen = append(seen, d.Data...)
			return d.SessionID == "job:ab12cd34" && bytes.Contains(seen, []byte(text))
		}
	}
	await(t, c, "attached", termHas("attached to ab12cd34"))
	if !claude.Trusted(work) {
		t.Fatal("attaching did not trust the session's folder")
	}
	call[struct{}](t, c, "terminal.input", proto.TerminalInputParams{ID: "job:ab12cd34", Data: []byte("1")})
	await(t, c, "key reached the job", termHas(`got "1"`))

	ctx2, cancel2 := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel2()
	for _, id := range []string{"job:nothere1", "job:../../x", "job:ffffffff"} {
		if err := c.Call(ctx2, "terminal.attach", proto.TerminalAttachParams{ID: id}, nil); err == nil {
			t.Fatalf("%s should not attach", id)
		}
	}

	// A session whose folder is gone says so, and can be removed.
	gone := filepath.Join(claude.JobsDir(), "dead0000")
	_ = os.MkdirAll(gone, 0o700)
	// Marked working, but its daemon lost it: claude rm refuses it.
	b, _ := json.Marshal(map[string]any{"state": "working", "name": "stuck", "cwd": filepath.Join(work, "deleted")})
	_ = os.WriteFile(filepath.Join(gone, "state.json"), b, 0o600)
	await(t, c, "the dead session listed", func(p client.Push) bool {
		var js []proto.BackgroundJob
		_ = json.Unmarshal(p.Data, &js)
		return p.Event == proto.PushJobsChanged && slices.ContainsFunc(js, func(j proto.BackgroundJob) bool {
			return j.ID == "dead0000" && j.CwdProblem == "missing"
		})
	})
	err := c.Call(ctx2, "terminal.attach", proto.TerminalAttachParams{ID: "job:dead0000", Cols: 80, Rows: 24}, nil)
	if err == nil || !strings.Contains(err.Error(), "no longer exists") {
		t.Fatalf("attaching to a session whose folder is gone: %v", err)
	}
	call[struct{}](t, c, "job.remove", proto.JobRemoveParams{ID: "dead0000"})
	if _, err := os.Stat(gone); !os.IsNotExist(err) {
		t.Fatal("job.remove left the session")
	}
	for _, j := range call[[]proto.BackgroundJob](t, c, "job.list", nil) {
		if j.ID == "dead0000" {
			t.Fatal("a removed session is still listed")
		}
	}
}

// Esc before Claude replies leaves no trace in the transcript and puts
// the prompt back in Claude Code's input box. The session must still go
// idle, show the interruption, and the next message must go alone.
func TestInterruptBeforeReply(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hang on"})
	await(t, c, "working", stateIs(s.ID, proto.StateWorking))
	call[struct{}](t, c, "session.interrupt", proto.IDParams{ID: s.ID})
	await(t, c, "idle after Esc", stateIs(s.ID, proto.StateIdle))
	await(t, c, "interruption recorded", func(p client.Push) bool {
		if p.Event != proto.PushSessionState {
			return false
		}
		var info proto.SessionInfo
		_ = json.Unmarshal(p.Data, &info)
		return info.ID == s.ID && len(info.Interrupts) == 1
	})
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if info.Interrupts[0] != evs[len(evs)-1].Seq {
		t.Fatalf("interrupt after %d, last event %d", info.Interrupts[0], evs[len(evs)-1].Seq)
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "next"})
	await(t, c, "the next message alone", eventKind(s.ID, proto.KindAssistantText, "echo: next"))
}

// "@" completion lists the session folder's files and folders.
func TestFileCompletion(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	dir := filepath.Join(t.TempDir(), "app")
	for _, f := range []string{"README.md", "src/main.go"} {
		_ = os.MkdirAll(filepath.Dir(filepath.Join(dir, f)), 0o755)
		_ = os.WriteFile(filepath.Join(dir, f), nil, 0o644)
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Lazy: true})
	got := call[[]proto.FSMatch](t, c, "fs.complete", proto.FSCompleteParams{SessionID: s.ID, Query: "mai"})
	if len(got) != 1 || got[0].Path != "src/main.go" {
		t.Fatalf("mai: %+v", got)
	}
	got = call[[]proto.FSMatch](t, c, "fs.complete", proto.FSCompleteParams{SessionID: s.ID})
	if len(got) != 2 || got[0].Path != "src/" || !got[0].Dir {
		t.Fatalf("top level: %+v", got)
	}
}

// A reply shows as Claude writes it, read off the terminal, and gives way
// to the transcript's once that has it.
func TestStreamingReply(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "stream please"})
	streaming := func(prefix string) func(client.Push) bool {
		return func(p client.Push) bool {
			if p.Event != proto.PushSessionState {
				return false
			}
			var info proto.SessionInfo
			_ = json.Unmarshal(p.Data, &info)
			return info.ID == s.ID && strings.HasPrefix(info.Streaming, prefix) && info.Streaming != ""
		}
	}
	await(t, c, "the start of the reply", streaming("Streaming replies"))
	await(t, c, "more of it", streaming("Streaming replies show up before"))
	full := "Streaming replies show up before the transcript has them."
	await(t, c, "the transcript's reply", eventKind(s.ID, proto.KindAssistantText, full))
	got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
	if got.Streaming != "" {
		t.Fatalf("still streaming once the transcript has it: %q", got.Streaming)
	}
}

// Rewinding goes through Claude Code's own rewind screens; the chat then
// shows the conversation from before the prompt, and goes on from there.
func TestRewind(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	for _, p := range []string{"first", "second\nwith a second line", "third"} {
		call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: p})
		await(t, c, "echo "+p, eventKind(s.ID, proto.KindAssistantText, "echo: "+p))
	}
	texts := func() []string {
		var out []string
		for _, e := range call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID}) {
			if e.Kind == proto.KindUser || e.Kind == proto.KindAssistantText {
				out = append(out, e.Text)
			}
		}
		return out
	}
	var second string
	for _, e := range call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID}) {
		if e.Kind == proto.KindUser && strings.HasPrefix(e.Text, "second") {
			second = e.UUID
		}
	}
	if second == "" {
		t.Fatal("prompts carry their uuid")
	}
	before := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).TranscriptID

	// Code only: nothing to restore after a prompt that changed nothing.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	err := c.Call(ctx, "session.rewind", proto.SessionRewindParams{ID: s.ID, UUID: second, Restore: claude.RestoreCode}, nil)
	if err == nil || !strings.Contains(err.Error(), "no code changes") {
		t.Fatalf("code only: %v", err)
	}

	res := call[proto.SessionRewindResult](t, c, "session.rewind", proto.SessionRewindParams{ID: s.ID, UUID: second})
	if res.Text != "second\nwith a second line" {
		t.Fatalf("rewound to %q", res.Text)
	}
	if got := strings.Join(texts(), " / "); got != "first / echo: first" {
		t.Fatalf("after the rewind: %s", got)
	}
	if after := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).TranscriptID; after == before {
		t.Fatal("the view changed, so clients fetch it again")
	}
	// sailboat emptied the input box Claude Code put the prompt back in.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "again"})
	await(t, c, "echo again", eventKind(s.ID, proto.KindAssistantText, "echo: again"))
	if got := strings.Join(texts(), " / "); got != "first / echo: first / again / echo: again" {
		t.Fatalf("going on: %s", got)
	}

	// A stopped session shows the same branch.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	if got := strings.Join(texts(), " / "); got != "first / echo: first / again / echo: again" {
		t.Fatalf("stopped: %s", got)
	}
}

// Send now: a message typed while Claude works goes in at once, cutting
// the turn short, as Ctrl+X Ctrl+S does in Claude Code.
func TestSendNow(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := c.Call(ctx, "session.sendNow", proto.IDParams{ID: s.ID}, nil); err == nil {
		t.Fatal("nothing to send while idle")
	}
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hang on"})
	await(t, c, "working", stateIs(s.ID, proto.StateWorking))
	// Typed, not submitted: the fake's stand-in for Claude Code's queue.
	call[struct{}](t, c, "terminal.input", proto.TerminalInputParams{ID: s.ID, Data: []byte("do this first")})
	time.Sleep(300 * time.Millisecond)
	call[struct{}](t, c, "session.sendNow", proto.IDParams{ID: s.ID})
	await(t, c, "the message answered", eventKind(s.ID, proto.KindAssistantText, "sent now: do this first"))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).State; got != proto.StateIdle {
		t.Fatalf("state %s after the turn", got)
	}
}

// An archived session picked from a project's past sessions comes back out
// of the archive.
func TestHistoryBringsBackArchived(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	dir := filepath.Join(t.TempDir(), "proj")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "keep me"})
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: keep me"))
	call[proto.SessionInfo](t, c, "session.archive", proto.SessionArchiveParams{ID: s.ID, Archived: true})

	hist := call[[]proto.HistoryEntry](t, c, "project.history", proto.IDParams{ID: p.ID})
	if len(hist) != 1 || !hist[0].Known || !hist[0].Archived {
		t.Fatalf("history %+v", hist)
	}
	back := call[proto.SessionInfo](t, c, "session.import", proto.SessionImportParams{ProjectID: p.ID, ClaudeSessionID: hist[0].ClaudeSessionID})
	if back.ID != s.ID || back.Archived {
		t.Fatalf("picked from history: %+v", back)
	}
	if hist := call[[]proto.HistoryEntry](t, c, "project.history", proto.IDParams{ID: p.ID}); hist[0].Archived {
		t.Fatal("still archived")
	}
}

// The prompt Claude Code suggests in its input box reaches the app while
// Claude is idle.
func TestSuggestion(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "suggest something"})
	await(t, c, "the suggestion", func(p client.Push) bool {
		var info proto.SessionInfo
		_ = json.Unmarshal(p.Data, &info)
		return p.Event == proto.PushSessionState && info.ID == s.ID && info.Suggestion == "now write the tests"
	})
	// Working on the next prompt, there is none.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hang on"})
	await(t, c, "working", stateIs(s.ID, proto.StateWorking))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).Suggestion; got != "" {
		t.Fatalf("suggestion while working: %q", got)
	}
}

// Claude Code can keep secret-looking variables from hooks; the hooks
// still reach sailboat, with the way back in their arguments.
func TestHooksWithoutEnvironment(t *testing.T) {
	t.Setenv("FAKE_SCRUB", "1")
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle (SessionStart came through)", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hi"})
	await(t, c, "working (UserPromptSubmit came through)", stateIs(s.ID, proto.StateWorking))
	await(t, c, "echo", eventKind(s.ID, proto.KindAssistantText, "echo: hi"))
}

// A manual /compact may end without a Stop; the session is idle after it.
func TestManualCompactEnds(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/compact"})
	await(t, c, "compacting", stateIs(s.ID, proto.StateWorking))
	await(t, c, "idle after it", stateIs(s.ID, proto.StateIdle))
}

// A plain shell in a project's folder, its terminal reached like a
// session's.
func TestShell(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	dir := filepath.Join(t.TempDir(), "proj")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	sh := call[proto.ShellInfo](t, c, "shell.open", proto.ShellOpenParams{ProjectID: p.ID})
	if sh.Cwd != dir || sh.ID == "" {
		t.Fatalf("shell %+v", sh)
	}
	if got := call[[]proto.ShellInfo](t, c, "shell.list", nil); len(got) != 1 {
		t.Fatalf("list %+v", got)
	}
	id := "shell:" + sh.ID
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: id, Cols: 80, Rows: 24})
	call[struct{}](t, c, "terminal.input", proto.TerminalInputParams{ID: id, Cols: 96, Rows: 32, Data: []byte("echo in-$(basename $PWD)-$(stty size)-ok\r")})
	var seen strings.Builder
	await(t, c, "the command's output", func(p client.Push) bool {
		if p.Event != proto.PushTerminalData {
			return false
		}
		var d proto.TerminalData
		_ = json.Unmarshal(p.Data, &d)
		seen.Write(d.Data)
		return d.SessionID == id && strings.Contains(seen.String(), "in-proj-32 96-ok")
	})
	call[struct{}](t, c, "shell.close", proto.IDParams{ID: sh.ID})
	await(t, c, "the shell gone", func(p client.Push) bool {
		var list []proto.ShellInfo
		_ = json.Unmarshal(p.Data, &list)
		return p.Event == proto.PushShellsChanged && len(list) == 0
	})
}

// A frame that loses the reply for a moment does not take it away from
// the app and put it back.
func TestStreamingHoldsThroughAFrame(t *testing.T) {
	e := start(t)
	c, _ := e.pair("laptop")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "stream with a flicker"})
	seen, gaps := false, 0
	full := "Streaming replies show up before the transcript has them."
	await(t, c, "the transcript's reply", func(p client.Push) bool {
		if p.Event == proto.PushSessionState {
			var info proto.SessionInfo
			_ = json.Unmarshal(p.Data, &info)
			if info.ID == s.ID {
				if info.Streaming != "" {
					seen = true
				} else if seen {
					gaps++
				}
			}
		}
		return eventKind(s.ID, proto.KindAssistantText, full)(p)
	})
	if !seen {
		t.Fatal("never streamed")
	}
	// It is cleared only after the transcript has it (after this).
	if gaps > 0 {
		t.Fatalf("the reply went away %d times while streaming", gaps)
	}
}

// Claude shares a port through sailboat's MCP server; the app sees it, and
// it goes when the session's Claude does.
func TestSharePort(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))

	// Nothing listening: refused, so Claude starts the server first.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "share port 1"})
	await(t, c, "the refusal", eventKind(s.ID, proto.KindAssistantText, "mcp: error: nothing is listening on port 1; start the server first"))

	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: fmt.Sprintf("share port %d", port)})
	await(t, c, "the shared port", func(p client.Push) bool {
		var info proto.SessionInfo
		_ = json.Unmarshal(p.Data, &info)
		return p.Event == proto.PushSessionState && info.ID == s.ID && len(info.Ports) == 1 &&
			info.Ports[0].Port == port && info.Ports[0].Label == "dev server" && info.Ports[0].Path == "/"
	})
	await(t, c, "Claude told", func(p client.Push) bool {
		return eventKind(s.ID, proto.KindAssistantText, fmt.Sprintf("mcp: Shared port %d: the user can open it in the Halyard app now. It is unshared when this session ends.", port))(p)
	})

	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	await(t, c, "exited", stateIs(s.ID, proto.StateExited))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); len(got.Ports) != 0 {
		t.Fatalf("still shared after the session ended: %+v", got.Ports)
	}
}

// A question answered in the terminal goes from the app, even when Claude
// Code leaves its hook waiting.
func TestPermissionAnsweredInTerminal(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "termanswer"})
	p := await(t, c, "the request", func(p client.Push) bool { return p.Event == proto.PushPermission })
	var req proto.PermissionRequest
	_ = json.Unmarshal(p.Data, &req)
	await(t, c, "it going", func(p client.Push) bool {
		var d struct {
			RequestID string `json:"requestId"`
		}
		_ = json.Unmarshal(p.Data, &d)
		return p.Event == proto.PushPermissionResolved && d.RequestID == req.RequestID
	})
	await(t, c, "idle after the turn", stateIs(s.ID, proto.StateIdle))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); len(got.Pending) != 0 || got.State != proto.StateIdle {
		t.Fatalf("pending %d state %s", len(got.Pending), got.State)
	}
}

// Another agent than Claude Code: started in its terminal, its state read
// off the screen, prompts typed in.
func TestOtherAgent(t *testing.T) {
	bin := t.TempDir()
	script := "#!/bin/sh\nprintf 'fake agent ready\\r\\n> '\n" +
		"while IFS= read -r line; do printf '\\r\\nworking on %s (esc to interrupt)\\r\\n' \"$line\"; sleep 1; " +
		"printf '\\033[2J\\033[Hdone: %s\\r\\n> ' \"$line\"; done\n"
	if err := os.WriteFile(filepath.Join(bin, "aider"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	e := start(t)
	c, _ := e.pair("desk")
	list := call[[]proto.CodingAgent](t, c, "agent.list", nil)
	found := false
	for _, a := range list {
		if a.ID == "aider" {
			found = a.Installed
		}
	}
	if !found || list[0].ID != "claude" {
		t.Fatalf("agents %+v", list)
	}
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{Agent: "aider"})
	if s.Agent != "aider" {
		t.Fatalf("agent %q", s.Agent)
	}
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	isIdle := stateIs(s.ID, proto.StateIdle)
	await(t, c, "idle", func(p client.Push) bool {
		if p.Event == proto.PushAlert {
			t.Errorf("an alert while starting up: %s", p.Data)
		}
		return isIdle(p)
	})
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: s.ID, Cols: 80, Rows: 24})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hello"})
	await(t, c, "working", stateIs(s.ID, proto.StateWorking))
	var seen strings.Builder
	await(t, c, "its answer", func(p client.Push) bool {
		if p.Event != proto.PushTerminalData {
			return false
		}
		var d proto.TerminalData
		_ = json.Unmarshal(p.Data, &d)
		seen.Write(d.Data)
		return strings.Contains(seen.String(), "done: hello")
	})
	await(t, c, "idle again", stateIs(s.ID, proto.StateIdle))
	// The turn is over: the apps are told.
	var a proto.Alert
	await(t, c, "the done alert", alertOf(s.ID, proto.AlertDone, &a))
	if a.Detail != "" {
		t.Errorf("done alert %+v", a)
	}

	if _, err := callErr(c, "session.create", proto.SessionCreateParams{Agent: "goose"}); err == nil || !strings.Contains(err.Error(), "not installed") {
		t.Fatalf("an agent not installed: %v", err)
	}
}

func callErr(c *client.Client, method string, params any) (json.RawMessage, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var out json.RawMessage
	err := c.Call(ctx, method, params, &out)
	return out, err
}

// Claude Code's limits, from its statusline payload, are the server's
// usage, sent to every device as they change.
func TestClaudeUsage(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "limits"})
	await(t, c, "the usage", func(p client.Push) bool {
		var u []proto.AgentUsage
		_ = json.Unmarshal(p.Data, &u)
		return p.Event == proto.PushUsageChanged && len(u) > 0 && u[0].Agent == "claude" && len(u[0].Windows) == 2 &&
			u[0].Windows[0].Minutes == 300 && u[0].Windows[0].UsedPercent == 42.5 && u[0].Windows[1].Minutes == 10080 &&
			u[0].Windows[0].ResetsAt.Unix() == 1796284918
	})
	got := call[[]proto.AgentUsage](t, c, "usage.get", nil)
	if len(got) == 0 || got[0].Agent != "claude" {
		t.Fatalf("usage.get %+v", got)
	}
}

// The effort level goes to a running Claude Code as /effort, and to its
// next start as --effort.
func TestEffort(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))
	got := call[proto.SessionInfo](t, c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: "high"})
	if got.Effort != "high" {
		t.Fatalf("effort %q", got.Effort)
	}
	await(t, c, "/effort typed", eventKind(s.ID, proto.KindUser, "/effort high"))
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	await(t, c, "exited", stateIs(s.ID, proto.StateExited))
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle again", stateIs(s.ID, proto.StateIdle))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "whateffort"})
	await(t, c, "started with it", eventKind(s.ID, proto.KindAssistantText, "effort: high"))
	if _, err := callErr(c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: "turbo"}); err == nil {
		t.Fatal("an unknown effort was taken")
	}
}

// With the real CLIs (REAL_AGENTS=1): a Codex or agy session's
// conversation comes into the chat from its transcript.
func TestRealAgentChat(t *testing.T) {
	if os.Getenv("REAL_AGENTS") == "" {
		t.Skip("set REAL_AGENTS=1 to run Codex and agy for real")
	}
	for _, agent := range strings.Split(os.Getenv("REAL_AGENTS"), ",") {
		if agent == "1" {
			agent = "codex"
		}
		t.Run(agent, func(t *testing.T) {
			e := start(t)
			c, _ := e.pair("desk")
			dir := t.TempDir()
			p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
			s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: agent, Prompt: "Reply with just the word pong."})
			if !s.Chat {
				t.Fatal("no chat")
			}
			call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
			await(t, c, "the prompt in the chat", eventKind(s.ID, proto.KindUser, "Reply with just the word pong."))
			awaitFor(t, c, "the answer", 90*time.Second, func(p client.Push) bool {
				var ev proto.SessionEvent
				_ = json.Unmarshal(p.Data, &ev)
				for _, e := range ev.Events {
					if e.Kind == proto.KindAssistantText && strings.Contains(strings.ToLower(e.Text), "pong") {
						return true
					}
				}
				return false
			})
			info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
			t.Logf("state %s", info.State)
		})
	}
}

// A session left idle past the owner's limit has its Claude stopped, and
// its next message starts it again; one with something under way is kept.
func TestIdleStop(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	info := call[proto.ServerInfo](t, c, "server.setIdleStop", proto.ServerSetIdleStopParams{Minutes: 10})
	if info.IdleStopMinutes != 10 {
		t.Fatalf("idle minutes %d", info.IdleStopMinutes)
	}
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	await(t, c, "idle", stateIs(s.ID, proto.StateIdle))

	// Not yet: idle for less than the limit.
	e.mgr.StopIdle(time.Now().Add(5 * time.Minute))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); got.State == proto.StateExited {
		t.Fatal("stopped before its time")
	}
	// A port it shares keeps it up (stopping Claude would stop that server).
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: fmt.Sprintf("share port %d", port)})
	await(t, c, "shared", func(p client.Push) bool {
		var i proto.SessionInfo
		_ = json.Unmarshal(p.Data, &i)
		return p.Event == proto.PushSessionState && i.ID == s.ID && len(i.Ports) == 1 && i.State == proto.StateIdle
	})
	e.mgr.StopIdle(time.Now().Add(time.Hour))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); got.State == proto.StateExited {
		t.Fatal("stopped while it shares a port")
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	await(t, c, "exited", stateIs(s.ID, proto.StateExited))

	// Plain idle: stopped once past the limit.
	s2 := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s2.ID})
	await(t, c, "idle 2", stateIs(s2.ID, proto.StateIdle))
	e.mgr.StopIdle(time.Now().Add(11 * time.Minute))
	await(t, c, "stopped for idling", func(p client.Push) bool {
		var i proto.SessionInfo
		_ = json.Unmarshal(p.Data, &i)
		return p.Event == proto.PushSessionState && i.ID == s2.ID && i.State == proto.StateExited && i.IdleStopped
	})
	// The next message brings it back and goes through.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s2.ID, Text: "back again"})
	await(t, c, "the answer after the restart", eventKind(s2.ID, proto.KindAssistantText, "echo: back again"))
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s2.ID}); got.IdleStopped {
		t.Fatal("still marked idle-stopped once running")
	}
}

// Back in the default mode, whose footer names no mode, the app follows.
func TestModeFromScreen(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{PermissionMode: "acceptEdits"})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	mode := func(want string) func(client.Push) bool {
		return func(p client.Push) bool {
			var i proto.SessionInfo
			_ = json.Unmarshal(p.Data, &i)
			return p.Event == proto.PushSessionState && i.ID == s.ID && i.PermissionMode == want
		}
	}
	await(t, c, "accept edits", mode("acceptEdits"))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "realfooter"})
	await(t, c, "default, from the screen", mode("default"))
}

// With the real Claude Code (REAL_CLAUDE=1, signed in, run outside a
// Claude Code session or with its CLAUDE_CODE_* variables unset):
// turning ultracode on and off shows in the session's info at once.
func TestRealUltracode(t *testing.T) {
	if os.Getenv("REAL_CLAUDE") == "" {
		t.Skip("set REAL_CLAUDE=1 to run Claude Code for real")
	}
	real, err := exec.LookPath("claude")
	if err != nil {
		t.Skip("no claude on PATH")
	}
	e := start(t)
	// The real one, with the owner's sign-in.
	e.cfg.ClaudePath = real
	t.Setenv("FAKE_CLAUDE", "")
	os.Unsetenv("CLAUDE_CONFIG_DIR")
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	awaitFor(t, c, "idle", 60*time.Second, stateIs(s.ID, proto.StateIdle))
	ultracode := func(on bool) func(client.Push) bool {
		return func(p client.Push) bool {
			var i proto.SessionInfo
			_ = json.Unmarshal(p.Data, &i)
			return p.Event == proto.PushSessionState && i.ID == s.ID && i.Ultracode == on
		}
	}
	if call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}).Ultracode {
		t.Fatal("on at the start")
	}
	call[proto.SessionInfo](t, c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: "ultracode on"})
	awaitFor(t, c, "ultracode on", 30*time.Second, ultracode(true))
	call[proto.SessionInfo](t, c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: "ultracode off"})
	awaitFor(t, c, "ultracode off", 30*time.Second, ultracode(false))
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// The projects folder set from the app: made if missing, shown to every
// device, a file or a relative path refused, empty back to the config's.
func TestSetProjectsDir(t *testing.T) {
	e := start(t)
	c, _ := e.pair("desk")
	dir := filepath.Join(t.TempDir(), "work", "projects")
	info := call[proto.ServerInfo](t, c, "server.setProjectsDir", proto.ServerSetProjectsDirParams{Path: dir})
	if info.ProjectsDir != dir {
		t.Fatalf("projects dir %q", info.ProjectsDir)
	}
	if st, err := os.Stat(dir); err != nil || !st.IsDir() {
		t.Fatalf("not made: %v", err)
	}
	if e.mgr.ProjectsDir() != dir {
		t.Fatalf("manager uses %q", e.mgr.ProjectsDir())
	}
	file := filepath.Join(t.TempDir(), "f")
	_ = os.WriteFile(file, nil, 0o600)
	for _, bad := range []string{file, "relative/path"} {
		if _, err := callErr(c, "server.setProjectsDir", proto.ServerSetProjectsDirParams{Path: bad}); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
	info = call[proto.ServerInfo](t, c, "server.setProjectsDir", proto.ServerSetProjectsDirParams{Path: ""})
	if info.ProjectsDir != e.cfg.ProjectsDir {
		t.Fatalf("back to the config's: %q, want %q", info.ProjectsDir, e.cfg.ProjectsDir)
	}
}

// With the real Codex (REAL_AGENTS=codex): a session skipping permissions
// starts Codex in its yolo mode, and a shell command runs with no
// approval asked.
func TestRealCodexYolo(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	marker := fmt.Sprintf("yolo-%d", time.Now().UnixNano()%100000)
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "bypassPermissions",
		Prompt: "Run this shell command and reply with only its output: echo " + marker + " > marker.txt && cat marker.txt",
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	// Codex runs with the flag.
	out, _ := exec.Command("ps", "-eo", "args").Output()
	if !strings.Contains(string(out), "--dangerously-bypass-approvals-and-sandbox") {
		t.Fatalf("codex not in yolo mode:\n%s", out)
	}
	asked := false
	awaitFor(t, c, "the command's output", 120*time.Second, func(pu client.Push) bool {
		if pu.Event == proto.PushPermission {
			asked = true
		}
		b, err := os.ReadFile(filepath.Join(dir, "marker.txt"))
		return err == nil && strings.Contains(string(b), marker)
	})
	if asked {
		t.Fatal("an approval was asked for")
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: started asking for approvals, then switched to
// skipping permissions, its approval is answered yes by sailboat.
func TestRealCodexApprovalAnswered(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "codex", Lazy: true})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Run this shell command, which needs the network, and reply with only its first line of output: curl -sI https://example.com"})
	// Its approval, as a request the app could answer: from its
	// PermissionRequest hook, or (an older Codex) a menu.
	var menu proto.PermissionRequest
	awaitFor(t, c, "an approval", 120*time.Second, func(pu client.Push) bool {
		if pu.Event != proto.PushPermission {
			return false
		}
		_ = json.Unmarshal(pu.Data, &menu)
		return menu.SessionID == s.ID && (menu.Kind == "menu" || menu.Kind == "tool")
	})
	t.Logf("asked: %s", menu.Input)
	// Skipping permissions now: sailboat answers it, and those after it.
	call[struct{}](t, c, "session.setMode", proto.SessionSetModeParams{ID: s.ID, Mode: "bypassPermissions"})
	awaitFor(t, c, "the reply", 120*time.Second, func(pu client.Push) bool {
		var ev proto.SessionEvent
		_ = json.Unmarshal(pu.Data, &ev)
		for _, x := range ev.Events {
			if x.Kind == proto.KindAssistantText && strings.Contains(x.Text, "HTTP") {
				return true
			}
		}
		return false
	})
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// pollInfo asks for a session's info until ok holds of it.
func pollInfo(t *testing.T, c *client.Client, id, what string, d time.Duration, ok func(proto.SessionInfo) bool) proto.SessionInfo {
	t.Helper()
	for end := time.Now().Add(d); ; time.Sleep(300 * time.Millisecond) {
		info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: id})
		if ok(info) {
			return info
		}
		if time.Now().After(end) {
			t.Fatalf("timed out waiting for %s: state %s model %q effort %q status %s", what, info.State, info.Model, info.Effort, info.Status)
		}
	}
}

// statusModel is the model's display name in a session's status.
func statusModel(info proto.SessionInfo) string {
	var st struct {
		Model struct {
			DisplayName string `json:"display_name"`
		} `json:"model"`
	}
	_ = json.Unmarshal(info.Status, &st)
	return st.Model.DisplayName
}

// With the real Codex: its effort and model switch from the app while it
// runs, before its first turn (confirmed off its footer, as it has no
// rollout yet) and after (confirmed by the rollout's settings).
func TestRealCodexEffortSwitch(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "codex"})
	info := pollInfo(t, c, s.ID, "Codex to show its model", 90*time.Second, func(i proto.SessionInfo) bool {
		return i.State == proto.StateIdle && i.Model != ""
	})
	if len(info.Models) == 0 || len(info.Efforts) < 2 || info.Efforts[0] != "auto" {
		t.Fatalf("models %v efforts %v", info.Models, info.Efforts)
	}
	m, ok := agents.FindCodexModel(info.Model)
	if !ok {
		t.Fatalf("model %q not in Codex's cache", info.Model)
	}
	target := "high"
	if m.DefaultEffort == "high" {
		target = "medium"
	}
	got := call[proto.SessionInfo](t, c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: target})
	if got.Effort != target || statusModel(got) != m.DisplayName {
		t.Fatalf("after setEffort %s: effort %q, model %q (status %s)", target, got.Effort, statusModel(got), got.Status)
	}
	// A turn starts the rollout, which tells the effort and the context.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Reply with just: ok"})
	info = pollInfo(t, c, s.ID, "the rollout's context", 120*time.Second, func(i proto.SessionInfo) bool {
		return i.State == proto.StateIdle && strings.Contains(string(i.Status), `"current_tokens"`)
	})
	if info.Effort != target {
		t.Fatalf("effort from the rollout %q, want %s", info.Effort, target)
	}
	got = call[proto.SessionInfo](t, c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: "xhigh"})
	if got.Effort != "xhigh" {
		t.Fatalf("after setEffort xhigh: %q", got.Effort)
	}
	// Back to the model's default: Codex names it, the session keeps auto.
	got = call[proto.SessionInfo](t, c, "session.setEffort", proto.SessionSetEffortParams{ID: s.ID, Effort: "auto"})
	if got.Effort != m.DefaultEffort && got.Effort != "auto" {
		t.Fatalf("after setEffort auto: %q, default %s", got.Effort, m.DefaultEffort)
	}
	// The model it has, at the effort it has: nothing to switch, at once.
	t0 := time.Now()
	call[proto.SessionInfo](t, c, "session.setModel", proto.SessionSetModelParams{ID: s.ID, Model: info.Model})
	if d := time.Since(t0); d > 2*time.Second {
		t.Fatalf("setModel to the same model took %v", d)
	}
	// Another model listed, at its default effort.
	var other proto.ModelChoice
	for _, x := range info.Models {
		if x.ID != info.Model {
			other = x
			break
		}
	}
	if other.ID != "" {
		got = call[proto.SessionInfo](t, c, "session.setModel", proto.SessionSetModelParams{ID: s.ID, Model: other.ID, Effort: "auto"})
		if got.Model != other.ID || statusModel(got) != other.Name {
			t.Fatalf("after setModel %s: model %q status %s", other.ID, got.Model, got.Status)
		}
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// codexRolloutSettings is the last thread_settings_applied of the Codex
// rollout kept for a conversation in cwd: its permission profile, approval
// reviewer and policy.
func codexRolloutSettings(t *testing.T, cwd string) (profile, reviewer, policy string) {
	t.Helper()
	home := os.Getenv("CODEX_HOME")
	if home == "" {
		h, _ := os.UserHomeDir()
		home = filepath.Join(h, ".codex")
	}
	var newest string
	var newestAt time.Time
	_ = filepath.WalkDir(filepath.Join(home, "sessions"), func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(p, ".jsonl") {
			return nil
		}
		fi, err := d.Info()
		if err != nil || time.Since(fi.ModTime()) > time.Hour || !fi.ModTime().After(newestAt) {
			return nil
		}
		f, err := os.Open(p)
		if err != nil {
			return nil
		}
		defer f.Close()
		var meta struct {
			Payload struct {
				Cwd string `json:"cwd"`
			} `json:"payload"`
		}
		line, _ := bufio.NewReaderSize(f, 1<<20).ReadBytes('\n')
		if json.Unmarshal(line, &meta) == nil && meta.Payload.Cwd == cwd {
			newest, newestAt = p, fi.ModTime()
		}
		return nil
	})
	if newest == "" {
		t.Fatalf("no Codex rollout for %s", cwd)
	}
	b, err := os.ReadFile(newest)
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(string(b), "\n") {
		if !strings.Contains(line, `"thread_settings_applied"`) {
			continue
		}
		var r struct {
			Payload struct {
				Type     string `json:"type"`
				Settings struct {
					Policy   json.RawMessage `json:"approval_policy"`
					Reviewer string          `json:"approvals_reviewer"`
					Profile  struct {
						ID string `json:"id"`
					} `json:"active_permission_profile"`
				} `json:"thread_settings"`
			} `json:"payload"`
		}
		if json.Unmarshal([]byte(line), &r) == nil && r.Payload.Type == "thread_settings_applied" {
			profile, reviewer = r.Payload.Settings.Profile.ID, r.Payload.Settings.Reviewer
			policy = strings.Trim(string(r.Payload.Settings.Policy), `"`)
		}
	}
	return profile, reviewer, policy
}

// With the real Codex: its permission mode switches from the app while it
// runs (its /permissions), before its first turn (confirmed off its
// screen) and after (by the rollout's settings), full access's
// confirmation answered by sailboat.
func TestRealCodexPermissionSwitch(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "codex", PermissionMode: "default"})
	pollInfo(t, c, s.ID, "Codex to start", 90*time.Second, func(i proto.SessionInfo) bool {
		return i.State == proto.StateIdle && i.Model != ""
	})
	setMode := func(mode string) {
		t.Helper()
		t0 := time.Now()
		call[struct{}](t, c, "session.setMode", proto.SessionSetModeParams{ID: s.ID, Mode: mode})
		info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
		if info.PermissionMode != mode {
			t.Fatalf("after setMode %s: %q", mode, info.PermissionMode)
		}
		t.Logf("setMode %s: %v", mode, time.Since(t0))
	}
	// No rollout yet: the screen confirms.
	setMode("auto")
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Reply with just: ok"})
	pollInfo(t, c, s.ID, "the turn", 120*time.Second, func(i proto.SessionInfo) bool {
		return i.State == proto.StateIdle && strings.Contains(string(i.Status), `"current_tokens"`)
	})
	if info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); info.PermissionMode != "auto" {
		t.Fatalf("read back after the turn: %q", info.PermissionMode)
	}
	if prof, rev, _ := codexRolloutSettings(t, dir); prof != ":workspace" || rev != "auto_review" {
		t.Fatalf("auto: rollout %s %s", prof, rev)
	}
	setMode("bypassPermissions")
	if prof, _, pol := codexRolloutSettings(t, dir); prof != ":danger-full-access" || pol != "never" {
		t.Fatalf("bypass: rollout %s %s", prof, pol)
	}
	setMode("plan")
	if prof, rev, _ := codexRolloutSettings(t, dir); prof != ":read-only" || rev != "user" {
		t.Fatalf("plan: rollout %s %s", prof, rev)
	}
	setMode("acceptEdits")
	if prof, rev, _ := codexRolloutSettings(t, dir); prof != ":workspace" || rev != "user" {
		t.Fatalf("acceptEdits: rollout %s %s", prof, rev)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: subagents it spawns are listed while they run and
// end not running; each one's own conversation can be read.
func TestRealCodexSubagents(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("one line\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "bypassPermissions",
		Prompt: "spawn two subagents: one runs wc -l a.txt, one runs ls",
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	info := pollInfo(t, c, s.ID, "two subagents done", 300*time.Second, func(i proto.SessionInfo) bool {
		if len(i.Agents) != 2 || i.State != proto.StateIdle {
			return false
		}
		for _, a := range i.Agents {
			if a.Running {
				return false
			}
		}
		return true
	})
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID, Limit: 2000})
	calls := map[string]bool{}
	for _, x := range evs {
		if x.Kind == proto.KindToolUse && x.ToolName == "Agent" {
			calls[x.ToolUseID] = true
		}
	}
	for _, a := range info.Agents {
		if a.ToolUseID == "" || !calls[a.ToolUseID] {
			t.Fatalf("agent %+v has no Agent call in %v", a, calls)
		}
		r := call[proto.SessionAgentResult](t, c, "session.agent", proto.SessionAgentParams{ID: s.ID, AgentID: a.ID})
		bash := false
		for _, x := range r.Events {
			bash = bash || x.Kind == proto.KindToolUse && x.ToolName == "Bash"
		}
		if !bash || r.Agent.Running {
			t.Fatalf("agent %s (%s): bash %v, running %v, %d events", a.ID, a.Description, bash, r.Agent.Running, len(r.Events))
		}
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// TestRealCodexRewind rewinds a real Codex from the app: the prompt comes
// back, Codex's input box is left empty, and the conversation goes on in
// the segment Codex writes, which the app is told to fetch again.
func TestRealCodexRewind(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: t.TempDir()})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "bypassPermissions",
		Prompt: "Reply with just the word: one",
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	prompts := func() (users []proto.Event, replies int) {
		for _, x := range call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID, Limit: 2000}) {
			switch x.Kind {
			case proto.KindUser:
				users = append(users, x)
			case proto.KindAssistantText:
				replies++
			}
		}
		return users, replies
	}
	answered := func(n int) func(proto.SessionInfo) bool {
		return func(i proto.SessionInfo) bool {
			if i.State != proto.StateIdle {
				return false
			}
			u, r := prompts()
			return len(u) == n && r >= n
		}
	}
	pollInfo(t, c, s.ID, "the first reply", 180*time.Second, answered(1))
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Reply with just the word: two"})
	before := pollInfo(t, c, s.ID, "the second reply", 180*time.Second, answered(2))
	users, _ := prompts()
	time.Sleep(time.Second) // Codex's screen settled
	r := call[proto.SessionRewindResult](t, c, "session.rewind", proto.SessionRewindParams{ID: s.ID, UUID: users[1].UUID, Restore: "Restore conversation"})
	if r.Text != "Reply with just the word: two" {
		t.Fatalf("rewound to %q", r.Text)
	}
	pollInfo(t, c, s.ID, "the segment followed", 30*time.Second, func(i proto.SessionInfo) bool {
		u, _ := prompts()
		return i.TranscriptID != before.TranscriptID && len(u) == 1
	})
	// The input box was emptied: the next prompt is sent alone.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Reply with just the word: three"})
	pollInfo(t, c, s.ID, "the reply after the rewind", 180*time.Second, answered(2))
	users, _ = prompts()
	if users[0].Text != "Reply with just the word: one" || users[1].Text != "Reply with just the word: three" {
		t.Fatalf("prompts %q, %q", users[0].Text, users[1].Text)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// codexReply waits for Codex's reply containing want.
func codexReply(t *testing.T, c *client.Client, id, want string, d time.Duration) {
	t.Helper()
	awaitFor(t, c, "a reply with "+want, d, func(pu client.Push) bool {
		var ev proto.SessionEvent
		_ = json.Unmarshal(pu.Data, &ev)
		for _, x := range ev.Events {
			if ev.SessionID == id && x.Kind == proto.KindAssistantText && strings.Contains(x.Text, want) {
				return true
			}
		}
		return false
	})
}

// With the real Codex (0.172 or later): its approval is asked by its
// PermissionRequest hook, before it draws one, as a tool request with
// Codex's reason for asking; allowed from the app, the command runs, and
// the turn's end is alerted with its reply.
func TestRealCodexHookApproval(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "codex", PermissionMode: "default", Lazy: true})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Run this shell command, which needs the network, and reply with only its first line of output: curl -sI https://example.com"})
	var req proto.PermissionRequest
	awaitFor(t, c, "the approval", 120*time.Second, func(pu client.Push) bool {
		if pu.Event != proto.PushPermission {
			return false
		}
		_ = json.Unmarshal(pu.Data, &req)
		if req.SessionID == s.ID && req.Kind == "menu" {
			t.Fatalf("asked by a menu, not the hook: %s", req.Input)
		}
		return req.SessionID == s.ID && req.Kind == "tool"
	})
	var in struct{ Command, Description string }
	_ = json.Unmarshal(req.Input, &in)
	t.Logf("asked: %s (%s), call %s", in.Command, in.Description, req.ToolUseID)
	if req.ToolName != "Bash" || !strings.Contains(in.Command, "curl") || in.Description == "" {
		t.Fatalf("request %+v", req)
	}
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: req.RequestID, Behavior: "allow"})
	var alert proto.Alert
	awaitFor(t, c, "the turn's end", 120*time.Second, func(pu client.Push) bool {
		if pu.Event != proto.PushAlert {
			return false
		}
		_ = json.Unmarshal(pu.Data, &alert)
		return alert.SessionID == s.ID && (alert.Kind == proto.AlertDone || alert.Kind == proto.AlertError)
	})
	if alert.Kind != proto.AlertDone || !strings.Contains(alert.Detail, "HTTP") {
		t.Fatalf("alert %+v", alert)
	}
	if info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); info.State != proto.StateIdle || len(info.Pending) != 0 {
		t.Fatalf("state %s pending %d", info.State, len(info.Pending))
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: /new starts another thread, which the session
// follows (Codex's SessionStart hook), and shows.
func TestRealCodexNewThreadFollowed(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "codex", PermissionMode: "bypassPermissions", Prompt: "Reply with just the word alpha."})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	codexReply(t, c, s.ID, "alpha", 120*time.Second)
	first := pollInfo(t, c, s.ID, "the first thread", 30*time.Second, func(i proto.SessionInfo) bool {
		st, err := e.st.Session(s.ID)
		return err == nil && st.AgentSession != "" && i.State == proto.StateIdle
	})
	st1, _ := e.st.Session(s.ID)
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "/new"})
	time.Sleep(3 * time.Second)
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "Reply with just the word bravo."})
	codexReply(t, c, s.ID, "bravo", 120*time.Second)
	pollInfo(t, c, s.ID, "the new thread", 30*time.Second, func(i proto.SessionInfo) bool {
		st, err := e.st.Session(s.ID)
		return err == nil && st.AgentSession != st1.AgentSession && i.TranscriptID != first.TranscriptID
	})
	st2, _ := e.st.Session(s.ID)
	t.Logf("thread %s -> %s (%s)", st1.AgentSession, st2.AgentSession, st2.AgentTranscript)
	// The timeline is the new thread's: its prompt, not the first one's.
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID, Limit: 2000})
	var users []string
	for _, x := range evs {
		if x.Kind == proto.KindUser {
			users = append(users, x.Text)
		}
	}
	if len(users) != 1 || !strings.Contains(users[0], "bravo") {
		t.Fatalf("prompts %q", users)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: a session in a worktree has Codex work there, not
// in the project's own checkout.
func TestRealCodexWorktree(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	for _, args := range [][]string{
		{"init", "-q"},
		{"-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "first"},
	} {
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	yes := true
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "bypassPermissions", Worktree: &yes, WorktreeName: "wtree",
		Prompt: "Create a file named marker.txt containing the word inside, in the current directory, then reply with just: done",
	})
	if s.Worktree != "wtree" || s.Branch != "worktree-wtree" {
		t.Fatalf("worktree %q branch %q", s.Worktree, s.Branch)
	}
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	wt := filepath.Join(dir, ".claude", "worktrees", "wtree")
	awaitFor(t, c, "the file in the worktree", 180*time.Second, func(client.Push) bool {
		_, err := os.Stat(filepath.Join(wt, "marker.txt"))
		return err == nil
	})
	if _, err := os.Stat(filepath.Join(dir, "marker.txt")); err == nil {
		t.Fatal("written in the project's checkout")
	}
	st, _ := e.st.Session(s.ID)
	if st.WorktreePath != wt || st.Cwd != wt {
		t.Fatalf("stored worktree %q cwd %q", st.WorktreePath, st.Cwd)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: sailboat's MCP server is Codex's too, its tools run
// without asking, and a port Codex shares shows in the session.
func TestRealCodexSharePort(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "default",
		Prompt: fmt.Sprintf("Call the halyard share_port tool with port %d and label \"test server\", then reply with just: shared", port),
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	awaitFor(t, c, "the shared port", 120*time.Second, func(pu client.Push) bool {
		if pu.Event == proto.PushPermission {
			t.Fatalf("asked: %s", pu.Data)
		}
		var i proto.SessionInfo
		_ = json.Unmarshal(pu.Data, &i)
		return pu.Event == proto.PushSessionState && i.ID == s.ID && len(i.Ports) == 1 && i.Ports[0].Port == port
	})
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: after one turn the session tells Codex's model and
// its context window (from the rollout), a plan Codex makes (update_plan)
// comes into the chat as a TodoWrite with its steps, and its slash
// commands are listed.
func TestRealCodexTurnInfo(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	// Codex 0.172 offers its update_plan tool only when its config asks
	// for it: the project's own config, which a trusted project's is.
	if err := os.MkdirAll(filepath.Join(dir, ".codex"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".codex", "config.toml"), []byte("[tools.update_plan]\nenabled = true\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "bypassPermissions",
		Prompt: `Call your update_plan tool once with two steps: "alpha" completed and "beta" in_progress. Then reply with just: ok`,
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	info := pollInfo(t, c, s.ID, "the turn's context", 180*time.Second, func(i proto.SessionInfo) bool {
		return i.State == proto.StateIdle && strings.Contains(string(i.Status), `"current_tokens"`)
	})
	var st struct {
		Model struct {
			ID   string `json:"id"`
			Name string `json:"display_name"`
		} `json:"model"`
		Context struct {
			Used    float64 `json:"used_percentage"`
			Size    int64   `json:"context_window_size"`
			Current int64   `json:"current_tokens"`
		} `json:"context_window"`
	}
	if err := json.Unmarshal(info.Status, &st); err != nil {
		t.Fatal(err)
	}
	t.Logf("model %q (%s), context %d/%d %.1f%%", info.Model, st.Model.Name, st.Context.Current, st.Context.Size, st.Context.Used)
	if info.Model == "" || st.Model.ID != info.Model || st.Model.Name == "" {
		t.Fatalf("model %q, status %s", info.Model, info.Status)
	}
	if st.Context.Size <= 0 || st.Context.Current <= 0 || st.Context.Current > st.Context.Size || st.Context.Used <= 0 {
		t.Fatalf("context %s", info.Status)
	}
	// The plan, as the app reads todos.
	var todos []struct{ Content, Status string }
	for _, x := range call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID, Limit: 2000}) {
		if x.Kind == proto.KindToolUse && x.ToolName == "TodoWrite" {
			var in struct {
				Todos []struct{ Content, Status string }
			}
			_ = json.Unmarshal(x.Input, &in)
			todos = in.Todos
		}
	}
	if len(todos) != 2 || todos[0].Content != "alpha" || todos[0].Status != "completed" || todos[1].Content != "beta" || todos[1].Status != "in_progress" {
		t.Fatalf("todos %+v", todos)
	}
	// Its slash commands, those that switch settings among them.
	cmds := call[[]proto.SlashCommand](t, c, "session.commands", proto.IDParams{ID: s.ID})
	names := map[string]bool{}
	for _, x := range cmds {
		names[x.Name] = true
	}
	for _, want := range []string{"model", "permissions", "compact", "status", "goal"} {
		if !names[want] {
			t.Fatalf("no /%s in %d commands", want, len(cmds))
		}
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// With the real Codex: its permissions switch from the app while a turn
// runs, to read-only and to full access, the session's mode following;
// the turn goes on, and the rollout ends with the last one.
func TestRealCodexPermissionSwitchMidTurn(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	e := start(t)
	c, _ := e.pair("desk")
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{
		ProjectID: p.ID, Agent: "codex", PermissionMode: "acceptEdits",
		Prompt: "Run this shell command and reply with only its output: sleep 40; echo slept",
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	// The command running.
	pollInfo(t, c, s.ID, "the command under way", 120*time.Second, func(i proto.SessionInfo) bool {
		if i.State != proto.StateWorking {
			return false
		}
		for _, x := range call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID, Limit: 2000}) {
			var in struct{ Command string }
			_ = json.Unmarshal(x.Input, &in)
			if x.Kind == proto.KindToolUse && strings.Contains(in.Command, "sleep 40") {
				return true
			}
		}
		return false
	})
	pushed := ""
	setMode := func(mode string) {
		t.Helper()
		t0 := time.Now()
		call[struct{}](t, c, "session.setMode", proto.SessionSetModeParams{ID: s.ID, Mode: mode})
		info := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID})
		if info.PermissionMode != mode || info.State != proto.StateWorking {
			t.Fatalf("after setMode %s: mode %q state %s", mode, info.PermissionMode, info.State)
		}
		awaitFor(t, c, "the mode pushed", 5*time.Second, func(pu client.Push) bool {
			var i proto.SessionInfo
			_ = json.Unmarshal(pu.Data, &i)
			if pu.Event == proto.PushSessionState && i.ID == s.ID {
				pushed = i.PermissionMode
			}
			return pushed == mode
		})
		t.Logf("setMode %s mid-turn: %v", mode, time.Since(t0))
	}
	setMode("plan")
	if prof, _, _ := codexRolloutSettings(t, dir); prof != ":read-only" {
		t.Fatalf("plan: rollout %s", prof)
	}
	setMode("bypassPermissions")
	if prof, _, pol := codexRolloutSettings(t, dir); prof != ":danger-full-access" || pol != "never" {
		t.Fatalf("bypass: rollout %s %s", prof, pol)
	}
	codexReply(t, c, s.ID, "slept", 120*time.Second)
	info := pollInfo(t, c, s.ID, "the turn's end", 60*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle })
	if info.PermissionMode != "bypassPermissions" {
		t.Fatalf("after the turn: %q", info.PermissionMode)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}
