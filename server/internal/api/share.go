package api

import (
	"compress/gzip"
	"context"
	"crypto/rand"
	"embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"log"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"slices"
	"strings"
	"time"

	"github.com/coder/websocket"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/store"
)

// Sharing lets other people into one session or one project. A share has
// a token; whoever holds it is a guest:
//
//   - in the app, which pairs with the token in place of a pairing code and
//     is remembered as a guest device;
//   - in a browser, at <public URL>/share#<the pairing link's parameters>:
//     the page is the app itself built for the web (web/app, when the
//     server was built with it: "make web"), which joins as the app does.
//     Without it the page is web/share.html, a small stand-in that speaks
//     this package's protocol over a plain WebSocket (/share/ws).
//
// A guest's connection is a client like any other, with grants: guard
// refuses every request outside them, and the hub sends it only the pushes
// about what it was given.

// link carries a client's messages: a Noise session for the app, a plain
// WebSocket for the shared page in a browser.
type link interface {
	Send(ctx context.Context, msg []byte) error
	Recv(ctx context.Context) ([]byte, error)
	Close() error
}

// webLink is a browser's connection: one JSON message per text frame. It
// is as private as the HTTPS it came over, which a tunnel provider ends.
type webLink struct{ ws *websocket.Conn }

func (l webLink) Send(ctx context.Context, msg []byte) error {
	return l.ws.Write(ctx, websocket.MessageText, msg)
}

func (l webLink) Recv(ctx context.Context) ([]byte, error) {
	_, b, err := l.ws.Read(ctx)
	return b, err
}

func (l webLink) Close() error { return l.ws.Close(websocket.StatusNormalClosure, "") }

// grants are the shares a guest holds.
type grants []store.Share

// roleRank orders the roles: each may do what those below it may.
var roleRank = map[string]int{store.RoleView: 1, store.RoleChat: 2, store.RoleFull: 3}

func betterRole(a, b string) string {
	if roleRank[b] > roleRank[a] {
		return b
	}
	return a
}

// session is the guest's role in a session of project projectID ("" for
// a scratch session); empty when it has none.
func (g grants) session(id, projectID string) string {
	role := ""
	for _, s := range g {
		switch {
		case s.Kind == store.ShareSession && s.TargetID == id,
			s.Kind == store.ShareProject && projectID != "" && s.TargetID == projectID:
			role = betterRole(role, s.Role)
		}
	}
	return role
}

// project is the guest's role in a project shared whole.
func (g grants) project(id string) string {
	role := ""
	for _, s := range g {
		if s.Kind == store.ShareProject && s.TargetID == id {
			role = betterRole(role, s.Role)
		}
	}
	return role
}

func (g grants) has(shareID string) bool {
	return slices.ContainsFunc(g, func(s store.Share) bool { return s.ID == shareID })
}

// grantsOf are the shares a guest device still holds.
func (h *Hub) grantsOf(d store.Device) grants {
	var g grants
	for _, id := range d.Shares {
		if s, ok := h.Store.Share(id); ok {
			g = append(g, s)
		}
	}
	return g
}

func forbidden(msg string) error {
	return &proto.Error{Code: proto.ErrForbidden, Message: msg}
}

// role is what this client may do in a session: "owner", a guest's role,
// or "" when the session is not shared with it.
func (c *client) role(sessionID string) string {
	if !c.guest {
		return "owner"
	}
	s, err := c.hub.Store.Session(sessionID)
	if err != nil {
		return ""
	}
	return c.grants.session(s.ID, s.ProjectID)
}

func (c *client) seesInfo(info proto.SessionInfo) bool {
	return !c.guest || c.grants.session(info.ID, info.ProjectID) != ""
}

// guestRule is how a guest may use a method. Methods without one are the
// owner's alone.
type guestRule struct {
	// session is the params field holding the session the request is
	// about ("id" or "sessionId"); the guest must have a role there. Empty:
	// the method is about no session.
	session string
	// need is the least role that may: empty means view.
	need string
	// app: for guest devices, not browsers.
	app bool
}

var guestRules = map[string]guestRule{
	"server.info": {},
	"agent.list":  {},

	"session.get":         {session: "id"},
	"session.subscribe":   {session: "id"},
	"session.unsubscribe": {session: "id"},
	"session.events":      {session: "id"},
	"session.agent":       {session: "id"},
	"session.commands":    {session: "id"},
	"session.skills":      {session: "id"},
	"upload.get":          {session: "sessionId"},
	"task.output":         {session: "sessionId"},

	// Talking to the agent. What it then does still waits for an approval
	// a chat guest cannot give (permission.respond: questions only), and
	// "!" commands, which wait for none, are refused (see guestHandle).
	"session.input":      {session: "id", need: store.RoleChat},
	"session.interrupt":  {session: "id", need: store.RoleChat},
	"session.sendNow":    {session: "id", need: store.RoleChat},
	"session.dropQueued": {session: "id", need: store.RoleChat},
	"session.resume":     {session: "id", need: store.RoleChat},
	"permission.respond": {session: "sessionId", need: store.RoleChat},
	"upload.put":         {session: "sessionId", need: store.RoleChat},
	"fs.complete":        {session: "sessionId", need: store.RoleChat},

	// Everything the session itself offers: its terminal (a "job:" or
	// "shell:" id is no session, and stays the owner's), its keys and
	// settings. Each of these runs commands or lets the agent run them
	// unasked.
	"terminal.attach":      {session: "id", need: store.RoleFull},
	"terminal.detach":      {session: "id", need: store.RoleFull},
	"terminal.resize":      {session: "id", need: store.RoleFull},
	"terminal.input":       {session: "id", need: store.RoleFull},
	"session.key":          {session: "id", need: store.RoleFull},
	"session.setMode":      {session: "id", need: store.RoleFull},
	"session.claudeModels": {session: "id", need: store.RoleFull},
	"session.setModel":     {session: "id", need: store.RoleFull},
	"session.setEffort":    {session: "id", need: store.RoleFull},
	"session.setFast":      {session: "id", need: store.RoleFull},
	"session.setAgent":     {session: "id", need: store.RoleFull},
	"session.setWorktree":  {session: "id", need: store.RoleFull},
	"session.rewind":       {session: "id", need: store.RoleFull},
	"session.kill":         {session: "id", need: store.RoleFull},
	"session.rename":       {session: "id", need: store.RoleFull},
	// A file the agent wrote of or read. Full access already runs any
	// command in the session's terminal, so the path is not kept in its
	// folder.
	"fs.read": {session: "sessionId", need: store.RoleFull},

	"device.rename": {app: true},
	"push.register": {app: true},
}

// guestHandle answers a guest's request: what it may not do is refused,
// lists are cut down to what it was given, and the rest (done false) goes
// on to handle.
func (c *client) guestHandle(req proto.Request) (res any, done bool, err error) {
	m := c.hub.mgr
	if req.Method == "session.create" || req.Method == "session.setAgent" {
		var choice struct{ Agent string }
		if err := json.Unmarshal(req.Params, &choice); err == nil && strings.Contains(choice.Agent, ".") {
			return nil, true, forbidden("플러그인 에이전트는 서버 소유자만 선택할 수 있습니다")
		}
	}
	switch req.Method {
	case "project.list":
		return c.visibleProjects(m.Projects()), true, nil
	case "session.list":
		p, err := decode[proto.SessionListParams](req.Params)
		if err != nil {
			return nil, true, err
		}
		out := []proto.SessionInfo{}
		for _, s := range m.List(p) {
			if c.seesInfo(s) {
				out = append(out, s)
			}
		}
		return out, true, nil
	case "job.list", "shell.list", "usage.get", "device.list":
		// The owner's; a guest's app asks all the same.
		return []struct{}{}, true, nil
	case "session.create":
		p, err := decode[proto.SessionCreateParams](req.Params)
		if err != nil {
			return nil, true, err
		}
		role := c.grants.project(p.ProjectID)
		if roleRank[role] < roleRank[store.RoleChat] {
			return nil, true, forbidden("이 프로젝트에 세션을 만들 권한이 없습니다")
		}
		if p.Account != "" {
			return nil, true, forbidden("Claude 계정은 서버 주인만 고를 수 있습니다")
		}
		if role != store.RoleFull {
			// Nothing that lets the agent act unasked, or names what runs.
			if p.PermissionMode != "" && p.PermissionMode != "default" && p.PermissionMode != "plan" {
				return nil, true, forbidden("전체 권한이 있어야 이 권한 모드로 세션을 만들 수 있습니다")
			}
			if strings.HasPrefix(strings.TrimSpace(p.Prompt), "!") {
				return nil, true, forbidden("전체 권한이 있어야 ! 셸 명령을 실행할 수 있습니다")
			}
		}
		info, err := m.Create(p)
		if err == nil {
			log.Printf("api: guest %s created session %s", c.device.Name, info.ID)
		}
		return info, true, err
	}
	rule, ok := guestRules[req.Method]
	if !ok || (rule.app && c.web) {
		return nil, true, forbidden("공유받은 범위에서는 할 수 없는 작업입니다")
	}
	role := ""
	if rule.session != "" {
		var p struct {
			ID        string `json:"id"`
			SessionID string `json:"sessionId"`
		}
		_ = json.Unmarshal(req.Params, &p)
		id := p.ID
		if rule.session == "sessionId" {
			id = p.SessionID
		}
		if id == "" {
			// Not about a session (fs.read of any path): the owner's.
			return nil, true, forbidden("공유받은 범위에서는 할 수 없는 작업입니다")
		}
		switch role = c.role(id); {
		case role == "":
			// As for a session that does not exist: a guest learns nothing
			// about the ones it was not given.
			return nil, true, &proto.Error{Code: proto.ErrNotFound, Message: "session not found"}
		case roleRank[role] < roleRank[rule.need]:
			if role == store.RoleView {
				return nil, true, forbidden("보기 전용으로 공유된 세션입니다")
			}
			return nil, true, forbidden("전체 권한으로 공유받아야 할 수 있는 작업입니다")
		}
	}
	if role == store.RoleFull {
		return nil, false, nil
	}
	switch req.Method {
	case "session.input":
		var p proto.SessionInputParams
		_ = json.Unmarshal(req.Params, &p)
		// "!" runs a shell command at once, past every permission prompt.
		if strings.HasPrefix(strings.TrimSpace(p.Text), "!") {
			return nil, true, forbidden("전체 권한이 있어야 ! 셸 명령을 실행할 수 있습니다")
		}
	case "permission.respond":
		// A question is the agent asking what is wanted; everything else
		// (a tool, a folder to trust, a menu on the terminal) is approval.
		var p proto.PermissionRespondParams
		_ = json.Unmarshal(req.Params, &p)
		info, err := m.Info(p.SessionID)
		if err != nil {
			return nil, true, err
		}
		// Only a request known to be a question, and only an answer to it:
		// nothing that changes what a tool is given or allows it from now on.
		question := slices.ContainsFunc(info.Pending, func(r proto.PermissionRequest) bool {
			return r.RequestID == p.RequestID && r.Kind == "question"
		})
		if !question || p.Behavior == "terminal" || p.ApplySuggestion != nil || len(p.UpdatedInput) > 0 || p.Option != 0 {
			return nil, true, forbidden("전체 권한이 있어야 권한 요청을 승인하거나 거부할 수 있습니다")
		}
	}
	return nil, false, nil
}

// visibleProjects are the projects shared with a guest, and those of the
// sessions shared with it (which show only those sessions).
func (c *client) visibleProjects(ps []proto.Project) []proto.Project {
	if !c.guest {
		return ps
	}
	seen := map[string]bool{}
	for _, g := range c.grants {
		switch g.Kind {
		case store.ShareProject:
			seen[g.TargetID] = true
		case store.ShareSession:
			if s, err := c.hub.Store.Session(g.TargetID); err == nil && s.ProjectID != "" {
				seen[s.ProjectID] = true
			}
		}
	}
	out := []proto.Project{}
	for _, p := range ps {
		if seen[p.ID] {
			out = append(out, p)
		}
	}
	return out
}

func (c *client) guestInfo() *proto.GuestInfo {
	if !c.guest {
		return nil
	}
	g := &proto.GuestInfo{Grants: []proto.GuestGrant{}}
	for _, s := range c.grants {
		g.Grants = append(g.Grants, proto.GuestGrant{Kind: s.Kind, TargetID: s.TargetID, Role: s.Role})
	}
	return g
}

// eachSeeing calls fn for the clients that may know about a session: the
// owner's, and guests it is shared with.
func (h *Hub) eachSeeing(sessionID string, fn func(*client)) {
	projectID, looked := "", false
	h.each(func(c *client) {
		if c.guest {
			if !looked {
				looked = true
				if s, err := h.Store.Session(sessionID); err == nil {
					projectID = s.ProjectID
				}
			}
			if c.grants.session(sessionID, projectID) == "" {
				return
			}
		}
		fn(c)
	})
}

// eachOwner calls fn for the clients that are not guests.
func (h *Hub) eachOwner(fn func(*client)) {
	h.each(func(c *client) {
		if !c.guest {
			fn(c)
		}
	})
}

func randomToken(n int) []byte {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return b
}

// CreateShare shares a session or a project. Asking again for the same
// target and role returns the share there is.
func (h *Hub) CreateShare(p proto.ShareCreateParams, by string) (proto.ShareInfo, error) {
	if p.Role == "" {
		p.Role = store.RoleView
	}
	if roleRank[p.Role] == 0 {
		return proto.ShareInfo{}, bad("role must be view, chat or full")
	}
	switch p.Kind {
	case store.ShareSession:
		if _, err := h.Store.Session(p.TargetID); err != nil {
			return proto.ShareInfo{}, err
		}
	case store.ShareProject:
		if _, err := h.Store.Project(p.TargetID); err != nil {
			return proto.ShareInfo{}, err
		}
	default:
		return proto.ShareInfo{}, bad("kind must be session or project")
	}
	for _, s := range h.Store.Shares() {
		if s.Kind == p.Kind && s.TargetID == p.TargetID && s.Role == p.Role {
			return h.shareInfo(s), nil
		}
	}
	s := store.Share{
		ID: hex.EncodeToString(randomToken(8)), Kind: p.Kind, TargetID: p.TargetID, Role: p.Role,
		Token: base64.RawURLEncoding.EncodeToString(randomToken(24)), CreatedAt: time.Now(), CreatedBy: by,
	}
	if err := h.Store.PutShare(s); err != nil {
		return proto.ShareInfo{}, err
	}
	log.Printf("api: %s shared %s %s (%s)", by, s.Kind, s.TargetID, s.Role)
	h.sharesChanged()
	return h.shareInfo(s), nil
}

// RevokeShares ends shares: their links stop working and the guests that
// came through them are disconnected.
func (h *Hub) RevokeShares(ids ...string) error {
	if _, err := h.Store.DeleteShares(ids...); err != nil {
		return err
	}
	h.each(func(c *client) {
		if c.guest && slices.ContainsFunc(ids, c.grants.has) {
			c.cancel()
		}
	})
	h.sharesChanged()
	h.devicesChanged()
	return nil
}

// pruneShares ends the shares of sessions and projects that are gone.
func (h *Hub) pruneShares() {
	var gone []string
	for _, s := range h.Store.Shares() {
		var err error
		if s.Kind == store.ShareSession {
			_, err = h.Store.Session(s.TargetID)
		} else {
			_, err = h.Store.Project(s.TargetID)
		}
		if errors.Is(err, store.ErrNotFound) {
			gone = append(gone, s.ID)
		}
	}
	if len(gone) > 0 {
		_ = h.RevokeShares(gone...)
	}
}

func (h *Hub) shareInfo(s store.Share) proto.ShareInfo {
	info := proto.ShareInfo{ID: s.ID, Kind: s.Kind, TargetID: s.TargetID, Role: s.Role, CreatedAt: s.CreatedAt}
	if s.Kind == store.ShareSession {
		if x, err := h.Store.Session(s.TargetID); err == nil {
			info.Title = x.Title
		}
	} else if x, err := h.Store.Project(s.TargetID); err == nil {
		info.Title = x.Name
	}
	h.mu.Lock()
	pub, rendezvous := h.publicURL, h.rendezvous
	h.mu.Unlock()
	if pub != "" {
		u := secure.PairURI{
			URL: pub, PublicKey: h.Key.Public, Code: s.Token, Name: h.Name(),
			ServerID: h.ServerID(), Rendezvous: rendezvous,
		}
		info.AppURI = u.String()
		// The same parameters after "#", where they stay in the browser;
		// the page knows its own address.
		_, params, _ := strings.Cut(info.AppURI, "?")
		q, _ := url.ParseQuery(params)
		q.Del("u")
		info.WebURL = strings.TrimRight(pub, "/") + "/share#" + q.Encode()
	}
	for _, d := range h.Store.Devices() {
		if d.Guest && slices.Contains(d.Shares, s.ID) {
			info.Devices++
		}
	}
	h.each(func(c *client) {
		if c.guest && c.ctx.Err() == nil && c.grants.has(s.ID) {
			info.Online++
		}
	})
	return info
}

func (h *Hub) shares() []proto.ShareInfo {
	out := []proto.ShareInfo{}
	for _, s := range h.Store.Shares() {
		out = append(out, h.shareInfo(s))
	}
	return out
}

// sharesChanged tells the owner's apps: a share came or went, or a guest
// did.
func (h *Hub) sharesChanged() {
	var list []proto.ShareInfo
	h.eachOwner(func(c *client) {
		if list == nil {
			list = h.shares()
		}
		c.push(proto.PushSharesChanged, list)
	})
}

// web holds share.html and, when the server was built with it, the app
// built for the web in web/app (flutter build web --base-href /share/).
//
//go:embed all:web
var webFiles embed.FS

// webApp is the app built for the web: the folder WebDir names, else the
// one built in; nil when there is neither.
func (h *Hub) webApp() fs.FS {
	var app fs.FS
	if h.WebDir != "" {
		app = os.DirFS(h.WebDir)
	} else {
		app, _ = fs.Sub(webFiles, "web/app")
	}
	if _, err := fs.Stat(app, "index.html"); err != nil {
		return nil
	}
	return app
}

// serveShare serves the shared page at /share and what it loads under
// /share/.
func (h *Hub) serveShare(w http.ResponseWriter, r *http.Request) {
	if h.viaDirect(r) {
		http.NotFound(w, r)
		return
	}
	// The token is in the URL's fragment: it must not leak to other sites.
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	name := strings.TrimPrefix(strings.TrimPrefix(r.URL.Path, "/share"), "/")
	if app := h.webApp(); app != nil {
		if name == "" {
			name = "index.html"
		}
		// A new server's page must not run an old app: the browser asks
		// each time whether its copy still stands.
		w.Header().Set("Cache-Control", "no-cache")
		serveWebFile(w, r, app, name)
		return
	}
	if name != "" {
		http.NotFound(w, r)
		return
	}
	page, _ := webFiles.ReadFile("web/share.html")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Security-Policy",
		"default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; base-uri 'none'; form-action 'none'")
	_, _ = w.Write(page)
}

// serveShareWS is a browser guest's connection. Its first message is
// {"token": …}; the answer is {"ok": true, "name": <server>} or {"ok":
// false, "error": …}, and from then on it is the app's protocol, one JSON
// message per frame.
func (h *Hub) serveShareWS(w http.ResponseWriter, r *http.Request) {
	if h.viaDirect(r) {
		http.NotFound(w, r)
		return
	}
	g := h.guard()
	src, limited := sourceOf(r)
	done, ok := g.begin(src, limited)
	if !ok {
		w.Header().Set("Retry-After", "30")
		http.Error(w, "too many connections", http.StatusTooManyRequests)
		return
	}
	defer done()
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		// The token is what lets a browser in, from whatever page.
		InsecureSkipVerify: true,
	})
	if err != nil {
		return
	}
	ws.SetReadLimit(preAuthLimit)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	blocked := limited && g.blocked(src)
	hctx, hcancel := context.WithTimeout(ctx, h.handshakeTimeout())
	_, b, err := ws.Read(hctx)
	var hello struct {
		Token string `json:"token"`
	}
	malformed := false
	if err == nil {
		if err = json.Unmarshal(b, &hello); err != nil {
			malformed = true
		}
	}
	var share store.Share
	if blocked {
		hello.Token = "" // no token is tried from a source that failed too often
	}
	share, ok = h.Store.ShareByToken(hello.Token)
	if err == nil {
		reply := map[string]any{"ok": ok, "name": h.Name()}
		if !ok {
			reply = map[string]any{"ok": false, "error": "공유가 끝났거나 잘못된 링크입니다"}
		}
		rb, _ := json.Marshal(reply)
		err = ws.Write(hctx, websocket.MessageText, rb)
	}
	hcancel()
	done()
	if limited && !blocked && (malformed || (err == nil && !ok)) {
		g.fail(src)
	}
	if err != nil || !ok {
		ws.Close(websocket.StatusPolicyViolation, "not shared")
		return
	}
	ws.SetReadLimit(1 << 20)
	device := store.Device{ID: "web:" + hex.EncodeToString(randomToken(6)), Name: "웹 손님", Guest: true, Shares: []string{share.ID}}
	log.Printf("api: a browser opened share %s (%s %s) from %s", share.ID, share.Kind, share.TargetID, r.RemoteAddr)
	c := h.newClient(ctx, cancel, webLink{ws}, device)
	c.web = true
	c.ping = ws.Ping
	c.grants = grants{share}
	h.mu.Lock()
	// The share may have been revoked while the page was saying hello.
	if _, ok := h.Store.Share(share.ID); !ok {
		h.mu.Unlock()
		ws.Close(websocket.StatusPolicyViolation, "not shared")
		return
	}
	h.clients[c] = struct{}{}
	h.mu.Unlock()
	h.sharesChanged()
	defer func() {
		h.mu.Lock()
		delete(h.clients, c)
		h.mu.Unlock()
		h.sharesChanged()
	}()
	go c.writeLoop()
	go c.keepalive(ws)
	c.readLoop()
}

// serveWebFile serves a file of the web app, which "make web" stores
// compressed (name.gz) where that helps.
func serveWebFile(w http.ResponseWriter, r *http.Request, app fs.FS, name string) {
	z, err := app.Open(name + ".gz")
	if err != nil {
		http.ServeFileFS(w, r, app, name)
		return
	}
	defer z.Close()
	if ct := mime.TypeByExtension(path.Ext(name)); ct != "" {
		w.Header().Set("Content-Type", ct)
	}
	if strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		w.Header().Set("Vary", "Accept-Encoding")
		_, _ = io.Copy(w, z)
		return
	}
	plain, err := gzip.NewReader(z)
	if err != nil {
		http.Error(w, "unreadable", http.StatusInternalServerError)
		return
	}
	_, _ = io.Copy(w, plain)
}

func (h *Hub) newClient(ctx context.Context, cancel context.CancelFunc, l link, d store.Device) *client {
	h.mu.Lock()
	if h.clients == nil {
		h.clients = map[*client]struct{}{}
	}
	h.mu.Unlock()
	return &client{
		hub: h, conn: l, device: d, guest: d.Guest, out: make(chan []byte, 1024), bulk: make(chan []byte, 8),
		subs: map[string]bool{}, terms: map[string]*term{}, wake: make(chan struct{}, 1), ports: map[string]net.Conn{}, ctx: ctx, cancel: cancel,
	}
}
