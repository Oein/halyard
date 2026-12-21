package e2e

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"remotecl/server/internal/client"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// errCode is the code of an error the server answered with.
func errCode(err error) string {
	var pe *proto.Error
	if errors.As(err, &pe) {
		return pe.Code
	}
	if err == nil {
		return ""
	}
	// The client words it "<code>: <message>".
	code, _, _ := strings.Cut(err.Error(), ":")
	return strings.TrimSpace(code)
}

func wantCode(t *testing.T, c *client.Client, method string, params any, code string) {
	t.Helper()
	if _, err := callErr(c, method, params); errCode(err) != code {
		t.Fatalf("%s: got %v, want %s", method, err, code)
	}
}

// guest joins a share from the app: its link's token pairs in place of a
// pairing code.
func (e *env) guest(name string, sh proto.ShareInfo, kp secure.Keypair) *client.Client {
	e.t.Helper()
	u, err := secure.ParsePairURI(sh.AppURI)
	if err != nil {
		e.t.Fatal(err)
	}
	return e.dial(kp, name, u.Code)
}

// webGuest is the shared page's connection: plain JSON over /share/ws.
type webGuest struct {
	t  *testing.T
	ws *websocket.Conn
	id int64
}

func (e *env) web(token string) (*webGuest, map[string]any) {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(e.url, "http")+"/share/ws", nil)
	if err != nil {
		e.t.Fatal(err)
	}
	ws.SetReadLimit(8 << 20)
	e.t.Cleanup(func() { ws.CloseNow() })
	b, _ := json.Marshal(map[string]string{"token": token})
	if err := ws.Write(ctx, websocket.MessageText, b); err != nil {
		e.t.Fatal(err)
	}
	_, b, err = ws.Read(ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	var hello map[string]any
	_ = json.Unmarshal(b, &hello)
	return &webGuest{t: e.t, ws: ws}, hello
}

// call returns the result, or the error's code.
func (w *webGuest) call(method string, params, out any) string {
	w.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	w.id++
	b, _ := json.Marshal(map[string]any{"id": w.id, "method": method, "params": params})
	if err := w.ws.Write(ctx, websocket.MessageText, b); err != nil {
		w.t.Fatal(err)
	}
	for {
		_, b, err := w.ws.Read(ctx)
		if err != nil {
			w.t.Fatalf("%s: %v", method, err)
		}
		var r proto.Response
		var raw struct {
			Result json.RawMessage `json:"result"`
		}
		_ = json.Unmarshal(b, &r)
		if r.ID != w.id {
			continue // a push
		}
		if r.Error != nil {
			return r.Error.Code
		}
		_ = json.Unmarshal(b, &raw)
		if out != nil {
			if err := json.Unmarshal(raw.Result, out); err != nil {
				w.t.Fatalf("%s: %v", method, err)
			}
		}
		return ""
	}
}

func webToken(sh proto.ShareInfo) string {
	_, params, _ := strings.Cut(sh.WebURL, "#")
	q, _ := url.ParseQuery(params)
	return q.Get("c")
}

// A shared session is all a guest reaches, in the app and in a browser:
// to read with a view share, to talk in with a chat share.
func TestShareSession(t *testing.T) {
	e := start(t)
	owner, _ := e.pair("laptop")
	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, owner, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	a := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first"})
	b := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	call[proto.SessionSubscribeResult](t, owner, "session.subscribe", proto.SessionSubscribeParams{ID: a.ID})
	await(t, owner, "first reply", eventKind(a.ID, proto.KindAssistantText, "echo: first"))
	if info := call[proto.ServerInfo](t, owner, "server.info", nil); !info.Shares || info.Guest != nil {
		t.Fatalf("owner's server.info: %+v", info)
	}

	view := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: a.ID})
	if view.Role != "view" || view.AppURI == "" || !strings.HasPrefix(view.WebURL, e.url+"/share#") {
		t.Fatalf("share: %+v", view)
	}
	if again := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: a.ID, Role: "view"}); again.ID != view.ID {
		t.Fatal("sharing the same thing twice made two shares")
	}

	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	g := e.guest("friend", view, kp)
	info := call[proto.ServerInfo](t, g, "server.info", nil)
	if info.Guest == nil || len(info.Guest.Grants) != 1 || info.Guest.Grants[0].TargetID != a.ID {
		t.Fatalf("guest's server.info: %+v", info.Guest)
	}
	if list := call[[]proto.SessionInfo](t, g, "session.list", proto.SessionListParams{Archived: true}); len(list) != 1 || list[0].ID != a.ID {
		t.Fatalf("guest sees sessions %+v", list)
	}
	if ps := call[[]proto.Project](t, g, "project.list", nil); len(ps) != 1 || ps[0].ID != p.ID {
		t.Fatalf("guest sees projects %+v", ps)
	}
	sub := call[proto.SessionSubscribeResult](t, g, "session.subscribe", proto.SessionSubscribeParams{ID: a.ID})
	if !hasText(sub.Events, "echo: first") {
		t.Fatalf("guest's timeline: %+v", sub.Events)
	}
	wantCode(t, g, "session.subscribe", proto.SessionSubscribeParams{ID: b.ID}, proto.ErrNotFound)
	wantCode(t, g, "session.get", proto.IDParams{ID: b.ID}, proto.ErrNotFound)
	wantCode(t, g, "session.input", proto.SessionInputParams{ID: a.ID, Text: "hi"}, proto.ErrForbidden)
	wantCode(t, g, "session.interrupt", proto.IDParams{ID: a.ID}, proto.ErrForbidden)
	for method, params := range map[string]any{
		"fs.list":         proto.FSListParams{Path: "/"},
		"fs.read":         proto.FSReadParams{Path: "/etc/passwd"},
		"terminal.attach": proto.TerminalAttachParams{ID: a.ID},
		"terminal.input":  proto.TerminalInputParams{ID: a.ID, Data: []byte("ls\r")},
		"shell.open":      proto.ShellOpenParams{ProjectID: p.ID},
		"session.kill":    proto.IDParams{ID: a.ID},
		"session.delete":  proto.IDParams{ID: a.ID},
		"session.setMode": proto.SessionSetModeParams{ID: a.ID, Mode: "bypassPermissions"},
		"session.key":     proto.SessionKeyParams{ID: a.ID, Key: "enter"},
		"session.create":  proto.SessionCreateParams{ProjectID: p.ID},
		"server.pair":     nil,
		"share.create":    proto.ShareCreateParams{Kind: "session", TargetID: b.ID},
		"share.list":      nil,
		"device.revoke":   proto.IDParams{ID: info.DeviceID},
		"port.open":       proto.PortOpenParams{Port: 22},
		"project.remove":  proto.IDParams{ID: p.ID},
	} {
		wantCode(t, g, method, params, proto.ErrForbidden)
	}
	// A file read for a session takes full access there; this guest chats.
	wantCode(t, g, "fs.read", proto.FSReadParams{Path: "/etc/passwd", SessionID: a.ID}, proto.ErrForbidden)

	// The owner sees who came in.
	devs := call[[]proto.DeviceInfo](t, owner, "device.list", nil)
	if len(devs) != 2 || !devs[1].Guest || devs[0].Guest {
		t.Fatalf("devices: %+v", devs)
	}
	shares := call[[]proto.ShareInfo](t, owner, "share.list", nil)
	if len(shares) != 1 || shares[0].Devices != 1 || shares[0].Online != 1 || shares[0].Title != "Fake session" {
		t.Fatalf("shares: %+v", shares)
	}

	// The same share in a browser.
	if _, hello := e.web("nope"); hello["ok"] != false {
		t.Fatalf("a wrong token got in: %v", hello)
	}
	w, hello := e.web(webToken(view))
	if hello["ok"] != true {
		t.Fatalf("web hello: %v", hello)
	}
	var wl []proto.SessionInfo
	if code := w.call("session.list", proto.SessionListParams{}, &wl); code != "" || len(wl) != 1 || wl[0].ID != a.ID {
		t.Fatalf("web session.list: %s %+v", code, wl)
	}
	var ws proto.SessionSubscribeResult
	if code := w.call("session.subscribe", proto.SessionSubscribeParams{ID: a.ID}, &ws); code != "" || !hasText(ws.Events, "echo: first") {
		t.Fatalf("web subscribe: %s", code)
	}
	for _, m := range []string{"session.input", "push.register", "device.rename", "fs.list"} {
		if code := w.call(m, proto.SessionInputParams{ID: a.ID, Text: "hi"}, nil); code != proto.ErrForbidden {
			t.Fatalf("web %s: %q", m, code)
		}
	}

	// A chat share lets the same guest talk; "!" stays the owner's.
	chat := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: a.ID, Role: "chat"})
	g.Close()
	g = e.guest("friend", chat, kp)
	call[proto.SessionSubscribeResult](t, g, "session.subscribe", proto.SessionSubscribeParams{ID: a.ID})
	wantCode(t, g, "session.input", proto.SessionInputParams{ID: a.ID, Text: " !cat /etc/passwd"}, proto.ErrForbidden)
	call[struct{}](t, g, "session.input", proto.SessionInputParams{ID: a.ID, Text: "from the guest"})
	await(t, g, "the guest's reply", eventKind(a.ID, proto.KindAssistantText, "echo: from the guest"))
	wantCode(t, g, "session.input", proto.SessionInputParams{ID: b.ID, Text: "hi"}, proto.ErrNotFound)

	// It approves nothing, and has no way around asking: no terminal, no
	// keys, no change of permission mode.
	for method, params := range map[string]any{
		"terminal.attach": proto.TerminalAttachParams{ID: a.ID},
		"terminal.input":  proto.TerminalInputParams{ID: a.ID, Data: []byte("!ls\r")},
		"session.key":     proto.SessionKeyParams{ID: a.ID, Key: "enter"},
		"session.setMode": proto.SessionSetModeParams{ID: a.ID, Mode: "bypassPermissions"},
		"session.rewind":  proto.SessionRewindParams{ID: a.ID},
		"session.kill":    proto.IDParams{ID: a.ID},
	} {
		wantCode(t, g, method, params, proto.ErrForbidden)
	}
	call[struct{}](t, g, "session.input", proto.SessionInputParams{ID: a.ID, Text: "please perm"})
	var req proto.PermissionRequest
	pushed := await(t, g, "the permission request", func(p client.Push) bool { return p.Event == proto.PushPermission })
	_ = json.Unmarshal(pushed.Data, &req)
	for _, behavior := range []string{"allow", "deny", "terminal"} {
		wantCode(t, g, "permission.respond", proto.PermissionRespondParams{SessionID: a.ID, RequestID: req.RequestID, Behavior: behavior}, proto.ErrForbidden)
	}

	// A guest with full access approves it, and has the session's terminal;
	// the rest of the server stays the owner's.
	full := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: a.ID, Role: "full"})
	fkp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	f := e.guest("colleague", full, fkp)
	sub = call[proto.SessionSubscribeResult](t, f, "session.subscribe", proto.SessionSubscribeParams{ID: a.ID})
	if len(sub.Session.Pending) != 1 {
		t.Fatalf("the full guest sees pending %+v", sub.Session.Pending)
	}
	call[struct{}](t, f, "permission.respond", proto.PermissionRespondParams{SessionID: a.ID, RequestID: req.RequestID, Behavior: "allow"})
	await(t, f, "the approved command's result", eventKind(a.ID, proto.KindToolResult, "hi"))
	call[struct{}](t, f, "terminal.attach", proto.TerminalAttachParams{ID: a.ID})
	await(t, f, "the terminal", func(p client.Push) bool { return p.Event == proto.PushTerminalData })
	call[struct{}](t, f, "session.setMode", proto.SessionSetModeParams{ID: a.ID, Mode: "acceptEdits"})
	wantCode(t, f, "terminal.attach", proto.TerminalAttachParams{ID: b.ID}, proto.ErrNotFound)
	for method, params := range map[string]any{
		"fs.list":        proto.FSListParams{Path: "/"},
		"shell.open":     proto.ShellOpenParams{ProjectID: p.ID},
		"session.delete": proto.IDParams{ID: a.ID},
		"session.create": proto.SessionCreateParams{ProjectID: p.ID},
		"server.pair":    nil,
		"share.create":   proto.ShareCreateParams{Kind: "session", TargetID: a.ID, Role: "full"},
	} {
		wantCode(t, f, method, params, proto.ErrForbidden)
	}
	call[struct{}](t, owner, "share.revoke", proto.IDParams{ID: full.ID})

	// Ending the shares hangs up on the guests and forgets the device.
	call[struct{}](t, owner, "share.revoke", proto.IDParams{ID: view.ID})
	call[struct{}](t, owner, "share.revoke", proto.IDParams{ID: chat.ID})
	select {
	case <-g.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("the guest stayed connected after the share ended")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := client.Dial(ctx, e.url, kp, e.hub.Key.Public, secure.Hello{Name: "friend"}); err == nil {
		t.Fatal("the guest got back in after the share ended")
	}
	if _, hello := e.web(webToken(view)); hello["ok"] != false {
		t.Fatalf("the ended share's link still works: %v", hello)
	}
	if devs := call[[]proto.DeviceInfo](t, owner, "device.list", nil); len(devs) != 1 {
		t.Fatalf("devices after revoke: %+v", devs)
	}
}

// A shared project is its sessions, old and new; a chat guest may start
// one there and nowhere else.
func TestShareProject(t *testing.T) {
	e := start(t)
	owner, _ := e.pair("laptop")
	p := call[proto.Project](t, owner, "project.add", proto.ProjectAddParams{Path: filepath.Join(t.TempDir(), "one"), Create: true})
	other := call[proto.Project](t, owner, "project.add", proto.ProjectAddParams{Path: filepath.Join(t.TempDir(), "two"), Create: true})
	a := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	hidden := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{ProjectID: other.ID})
	scratch := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{})

	sh := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "project", TargetID: p.ID, Role: "chat"})
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	g := e.guest("friend", sh, kp)
	if list := call[[]proto.SessionInfo](t, g, "session.list", proto.SessionListParams{}); len(list) != 1 || list[0].ID != a.ID {
		t.Fatalf("guest sees sessions %+v", list)
	}
	if ps := call[[]proto.Project](t, g, "project.list", nil); len(ps) != 1 || ps[0].ID != p.ID {
		t.Fatalf("guest sees projects %+v", ps)
	}
	wantCode(t, g, "session.get", proto.IDParams{ID: hidden.ID}, proto.ErrNotFound)
	wantCode(t, g, "session.get", proto.IDParams{ID: scratch.ID}, proto.ErrNotFound)
	wantCode(t, g, "session.create", proto.SessionCreateParams{}, proto.ErrForbidden)
	wantCode(t, g, "session.create", proto.SessionCreateParams{ProjectID: other.ID}, proto.ErrForbidden)
	wantCode(t, g, "session.create", proto.SessionCreateParams{ProjectID: p.ID, PermissionMode: "bypassPermissions"}, proto.ErrForbidden)
	wantCode(t, g, "session.create", proto.SessionCreateParams{ProjectID: p.ID, PermissionMode: "acceptEdits"}, proto.ErrForbidden)
	wantCode(t, g, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "!cat /etc/passwd"}, proto.ErrForbidden)

	// What happens elsewhere does not reach the guest; its own session does.
	call[struct{}](t, owner, "session.input", proto.SessionInputParams{ID: hidden.ID, Text: "secret"})
	mine := call[proto.SessionInfo](t, g, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "guest's own"})
	call[proto.SessionSubscribeResult](t, g, "session.subscribe", proto.SessionSubscribeParams{ID: mine.ID})
	await(t, g, "the guest's session", func(p client.Push) bool {
		if p.Event == proto.PushSessionState || p.Event == proto.PushPermission || p.Event == proto.PushAlert {
			var x struct{ ID, SessionID string }
			_ = json.Unmarshal(p.Data, &x)
			if x.ID == hidden.ID || x.ID == scratch.ID || x.SessionID == hidden.ID {
				t.Errorf("the guest heard of another session: %s %s", p.Event, p.Data)
			}
		}
		switch p.Event {
		case proto.PushUsageChanged, proto.PushShellsChanged, proto.PushJobsChanged, proto.PushDevicesChanged, proto.PushSharesChanged:
			t.Errorf("the guest got the owner's %s", p.Event)
		}
		return eventKind(mine.ID, proto.KindAssistantText, "echo: guest's own")(p)
	})

	// Removing the project ends its share.
	call[struct{}](t, owner, "project.remove", proto.IDParams{ID: p.ID})
	select {
	case <-g.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("the guest stayed connected after the project went")
	}
	if shares := call[[]proto.ShareInfo](t, owner, "share.list", nil); len(shares) != 0 {
		t.Fatalf("shares after the project went: %+v", shares)
	}
}

// A guest's device paired in full becomes the owner's.
func TestGuestPairedInFull(t *testing.T) {
	e := start(t)
	owner, _ := e.pair("laptop")
	s := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{})
	sh := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: s.ID})
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	g := e.guest("phone", sh, kp)
	wantCode(t, g, "fs.list", proto.FSListParams{Path: "/"}, proto.ErrForbidden)
	g.Close()
	code, _ := e.hub.Pairer.NewCode()
	g = e.dial(kp, "phone", code)
	if info := call[proto.ServerInfo](t, g, "server.info", nil); info.Guest != nil {
		t.Fatalf("still a guest: %+v", info.Guest)
	}
	call[proto.FSListResult](t, g, "fs.list", proto.FSListParams{Path: "/"})
}

// /share is the app built for the web where the server has it (built in,
// or in WebDir), and the stand-in page otherwise.
func TestSharePage(t *testing.T) {
	e := start(t)
	get := func(path string, gz bool) (*http.Response, string) {
		t.Helper()
		req, _ := http.NewRequest("GET", e.url+path, nil)
		if gz {
			req.Header.Set("Accept-Encoding", "gzip")
		}
		resp, err := http.DefaultTransport.RoundTrip(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp, string(b)
	}
	resp, body := get("/share", false)
	if resp.StatusCode != 200 || resp.Header.Get("Referrer-Policy") != "no-referrer" ||
		!(strings.Contains(body, "/share/ws") || strings.Contains(body, "flutter_bootstrap.js")) {
		t.Fatalf("share page: %d, %d bytes, %v", resp.StatusCode, len(body), resp.Header)
	}

	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "index.html"), []byte("<html>the app</html>"), 0o600)
	var z bytes.Buffer
	zw := gzip.NewWriter(&z)
	zw.Write([]byte("console.log('app')"))
	zw.Close()
	os.WriteFile(filepath.Join(dir, "main.dart.js.gz"), z.Bytes(), 0o600)
	e.hub.WebDir = dir
	for _, path := range []string{"/share", "/share/"} {
		if resp, body := get(path, false); resp.StatusCode != 200 || body != "<html>the app</html>" {
			t.Fatalf("%s: %d %q", path, resp.StatusCode, body)
		}
	}
	if resp, body := get("/share/main.dart.js", false); body != "console.log('app')" || !strings.Contains(resp.Header.Get("Content-Type"), "javascript") {
		t.Fatalf("a compressed file, plain: %q %v", body, resp.Header)
	}
	if resp, body := get("/share/main.dart.js", true); resp.Header.Get("Content-Encoding") != "gzip" || body != z.String() {
		t.Fatalf("a compressed file, as it is: %v", resp.Header)
	}
	if resp, _ := get("/share/nope.js", false); resp.StatusCode != 404 {
		t.Fatalf("a missing file: %d", resp.StatusCode)
	}
	if resp, _ := get("/share/../../etc/passwd", false); resp.StatusCode == 200 {
		t.Fatal("a path outside the app was served")
	}
}
