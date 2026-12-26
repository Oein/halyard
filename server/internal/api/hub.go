// Package api serves clients over encrypted WebSockets.
package api

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net"
	"net/http"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"remotecl/server/internal/config"
	"remotecl/server/internal/plugins"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
)

// Pusher sends push notifications to devices that are not connected.
type Pusher interface {
	Enabled() bool
	Send(d store.Device, sessionID, title, body string) error
}

type Hub struct {
	Plugins []plugins.Plugin
	Key     secure.Keypair
	Pairer  *secure.Pairer
	Store   *store.Store
	Push    Pusher
	Version string
	// ClaudeVersion is reported in server.info.
	ClaudeVersion string
	ProjectsDir   string
	// PreviewLimitMB is config previewLimitMB, told to clients.
	PreviewLimitMB int
	// WebDir is a folder holding the app built for the web, served to
	// guests in place of the one built into the server (see share.go).
	WebDir string

	mgr *session.Manager

	mu             sync.Mutex
	clients        map[*client]struct{}
	streamSessions map[string]*client
	operations     operations
	publicURL      string
	rendezvous     string
	direct         []string

	handshakeWait time.Duration
	guardOnce     sync.Once
	g             *guard
	// tunneled is set while a tunnel (quick or named) fronts the server:
	// cloudflared reaches it on loopback, and any other peer came in over
	// the direct port.
	tunneled atomic.Bool
}

// handshakeWait overrides handshakeTimeout (tests).
func (h *Hub) handshakeTimeout() time.Duration {
	if h.handshakeWait > 0 {
		return h.handshakeWait
	}
	return handshakeTimeout
}

func (h *Hub) guard() *guard {
	h.guardOnce.Do(func() {
		if h.g == nil {
			h.g = newGuard(defaultLimits, nil)
		}
	})
	return h.g
}

// ConnState is for http.Server.ConnState: it caps the connections a
// source may hold open before they are WebSockets.
func (h *Hub) ConnState(c net.Conn, st http.ConnState) { h.guard().ConnState(c, st) }

// SetTunnelMode tells the hub which tunnel mode is on. With a quick or
// named tunnel, the share pages are for the tunnel's https address and are
// not served to anyone who comes in over the direct port, and that port
// tells strangers nothing of the server.
func (h *Hub) SetTunnelMode(mode string) {
	h.tunneled.Store(mode == config.TunnelQuick || mode == config.TunnelNamed)
}

// viaDirect says whether r came in over the direct port of a tunneled
// server, that is, not from this computer.
func (h *Hub) viaDirect(r *http.Request) bool { return h.tunneled.Load() && !isLoopbackPeer(r) }

func (h *Hub) SetManager(m *session.Manager) { h.mgr = m }

func (h *Hub) ServerID() string { return secure.ServerID(h.Key.Public) }

// SetPublicEndpoint records the URL and its rendezvous and tells
// connected clients when it changes.
func (h *Hub) SetPublicEndpoint(u, rendezvous string) {
	h.mu.Lock()
	changed := h.publicURL != u
	h.publicURL, h.rendezvous = u, rendezvous
	h.mu.Unlock()
	if changed {
		h.each(func(c *client) { c.push(proto.PushServerInfo, h.info(c)) })
	}
}

// SetDirect records the addresses this server is reachable at on its own
// network and tells the owner's connected clients when they change.
func (h *Hub) SetDirect(addrs []string) {
	h.mu.Lock()
	changed := !slices.Equal(h.direct, addrs)
	h.direct = slices.Clone(addrs)
	h.mu.Unlock()
	if changed {
		h.eachOwner(func(c *client) { c.push(proto.PushServerInfo, h.info(c)) })
	}
}

// Direct are the addresses SetDirect last gave.
func (h *Hub) Direct() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return slices.Clone(h.direct)
}

func (h *Hub) PublicURL() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.publicURL
}

// NewPairing issues a pairing code valid for ttl that pairs up to uses
// devices, and the link that carries it.
func (h *Hub) NewPairing(ttl time.Duration, uses int) (proto.Pairing, error) {
	if ttl <= 0 {
		ttl = secure.PairingTTL
	}
	if uses == 0 {
		uses = 1
	}
	if ttl > 24*time.Hour || uses < 1 || uses > 20 {
		return proto.Pairing{}, errors.New("pairing codes may last up to 24h and pair up to 20 devices")
	}
	h.mu.Lock()
	pub, rendezvous, direct := h.publicURL, h.rendezvous, slices.Clone(h.direct)
	h.mu.Unlock()
	if pub == "" {
		return proto.Pairing{}, errors.New("the tunnel has no public URL yet; try again in a few seconds")
	}
	code, exp := h.Pairer.NewCodeFor(ttl, uses)
	u := secure.PairURI{
		URL: pub, PublicKey: h.Key.Public, Code: code, Name: h.Name(),
		ServerID: h.ServerID(), Rendezvous: rendezvous, LAN: direct,
	}
	return proto.Pairing{URI: u.String(), Code: code, URL: pub, Expires: exp}, nil
}

// Name is the server's name: the one its owner set, else the hostname.
func (h *Hub) Name() string {
	if n := h.Store.ServerName(); n != "" {
		return n
	}
	host, _ := os.Hostname()
	return host
}

// Rename sets the server's name ("" goes back to the hostname) and tells
// every client.
func (h *Hub) Rename(name string) error {
	if err := h.Store.SetServerName(strings.TrimSpace(name)); err != nil {
		return err
	}
	h.each(func(c *client) { c.push(proto.PushServerInfo, h.info(c)) })
	return nil
}

// projectsDir is the projects folder set from the app, else the config's.
func (h *Hub) projectsDir() string {
	if h.mgr != nil {
		return h.mgr.ProjectsDir()
	}
	if d := h.Store.ProjectsDir(); d != "" {
		return d
	}
	return h.ProjectsDir
}

func (h *Hub) info(c *client) proto.ServerInfo {
	home, _ := os.UserHomeDir()
	info := h.baseInfo(c, home)
	if h.mgr != nil {
		info.Sailfiles = true
		info.DockerMode = h.mgr.DockerMode()
		info.DockerProblem = h.mgr.KnownDockerProblem()
		info.ContainerRetentionMinutes = h.Store.ContainerRetentionMinutes()
		info.Shares = true
		accountsCapability(c, &info)
	}
	info.Guest = c.guestInfo()
	if !c.guest {
		auto := h.Store.ClaudeUsageAuto()
		info.ClaudeUsageAuto = &auto
		info.Direct = h.Direct()
		if info.Direct == nil {
			info.Direct = []string{}
		}
	}
	return info
}

func (h *Hub) baseInfo(c *client, home string) proto.ServerInfo {
	return proto.ServerInfo{
		Version: h.Version, ProtocolVersion: proto.ProtocolVersion, Hostname: h.Name(),
		PublicURL: h.PublicURL(), ClaudeVersion: h.ClaudeVersion, DeviceID: c.device.ID,
		Home: home, ProjectsDir: h.projectsDir(), PushEnabled: h.Push != nil && h.Push.Enabled(),
		TerminalInputSize: true, CheckedFileWrites: true, IdleStopMinutes: h.Store.IdleStopMinutes(), MuteUntil: h.Store.ServerMute(),
		PreviewLimitMB: &h.PreviewLimitMB,
	}
}

// Handler serves /ws and /healthz.
func (h *Hub) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if h.viaDirect(r) {
			// What a stranger at the open port may learn: that something
			// answers. The server id is for the tunnel's checks.
			_, _ = w.Write([]byte("{\"ok\":true}\n"))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "serverId": h.ServerID(), "protocol": proto.ProtocolVersion})
	})
	mux.HandleFunc("/ws", h.serveWS)
	mux.HandleFunc("/share", h.serveShare)
	mux.HandleFunc("/share/", h.serveShare)
	mux.HandleFunc("/share/ws", h.serveShareWS)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" || h.viaDirect(r) {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = w.Write([]byte("Sailboat server. Connect with the Halyard app.\n"))
	})
	return mux
}

func (h *Hub) serveWS(w http.ResponseWriter, r *http.Request) {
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
		// Origins do not matter: the handshake needs a paired device's
		// key, and a page in a browser has none (no cookie or other
		// credential of the browser is ever looked at).
		InsecureSkipVerify: true,
	})
	if err != nil {
		return
	}
	// Until the handshake is passed, a peer may say little.
	ws.SetReadLimit(preAuthLimit)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	// A source that failed too often may still connect with a key that is
	// paired: that is a lookup, and costs no more than any handshake. What
	// it may not do is try codes.
	blocked := limited && g.blocked(src)
	hctx, hcancel := context.WithTimeout(ctx, h.handshakeTimeout())
	var device store.Device
	var parent *client
	var streamSession string
	var release func()
	defer func() {
		if release != nil {
			release()
		}
	}()
	conn, hello, err := secure.Accept(hctx, secure.WS{C: ws}, h.Key, func(peer []byte, hello secure.Hello) secure.Welcome {
		if hello.Parent != "" || hello.Lane != "" {
			var ok bool
			parent, device, release, ok = h.reserveLane(peer, hello)
			if !ok {
				return secure.Welcome{Error: "stream connection unavailable"}
			}
			return secure.Welcome{OK: true, DeviceID: device.ID, ServerID: h.ServerID(), TerminalStream: hello.TerminalStream, Lane: hello.Lane}
		}
		d, ok, msg := h.authorize(peer, hello, blocked)
		if !ok {
			return secure.Welcome{Error: msg}
		}
		device = d
		if hello.SeparateStreams {
			streamSession = uuid.NewString()
		}
		return secure.Welcome{OK: true, DeviceID: d.ID, ServerID: h.ServerID(), Name: h.Name(), TerminalStream: hello.TerminalStream, StreamSession: streamSession}
	})
	hcancel()
	done()
	if err != nil {
		// Counted: a key that is not paired, a wrong code, a message that
		// is no handshake. Not counted: a socket that dropped or ran out
		// of time, as phones on bad networks and the app's dialing race do.
		if !limited {
			log.Printf("api: handshake from %s: %v", r.RemoteAddr, err)
		} else if errors.Is(err, secure.ErrRejected) || errors.Is(err, secure.ErrBadHandshake) {
			g.fail(src)
		}
		ws.Close(websocket.StatusPolicyViolation, "handshake failed")
		return
	}
	ws.SetReadLimit(postAuthLimit)
	defer ws.CloseNow()
	if parent != nil {
		stop := context.AfterFunc(parent.ctx, cancel)
		defer stop()
		c := h.newClient(ctx, cancel, conn, device)
		c.lane = hello.Lane
		c.grants = parent.grants
		c.stream = hello.TerminalStream
		c.resumeTerminal = hello.Lane == "terminal"
		c.ping = ws.Ping
		defer func() {
			c.closeTerms()
			release()
			release = nil
		}()
		if c.lane == "terminal" {
			go c.writeLoop()
		}
		go c.keepalive(ws)
		c.readLoop()
		return
	}
	route := "from " + r.RemoteAddr
	if h.tunneled.Load() && isLoopbackPeer(r) {
		route = "tunnel"
	}
	since := time.Now()
	log.Printf("api: %s connected (%s, app %s, %s)", device.Name, device.ID, hello.App, route)
	_ = h.Store.UpdateDevice(device.ID, func(d *store.Device) { d.LastSeen = time.Now() })

	c := h.newClient(ctx, cancel, conn, device)
	c.grants = h.grantsOf(device)
	c.stream = hello.TerminalStream
	c.resumeTerminal = streamSession != ""
	c.trackOperations = streamSession != ""
	c.ping = ws.Ping
	h.mu.Lock()
	// A revoke may have landed while the encrypted handshake was finishing.
	if _, ok := h.Store.DeviceByKey(device.PublicKey); !ok {
		h.mu.Unlock()
		_ = ws.Close(websocket.StatusPolicyViolation, "device is no longer paired")
		return
	}
	h.clients[c] = struct{}{}
	if streamSession != "" {
		if h.streamSessions == nil {
			h.streamSessions = make(map[string]*client)
		}
		h.streamSessions[streamSession] = c
	}
	h.mu.Unlock()
	h.devicesChanged()
	if c.guest {
		h.sharesChanged()
		defer h.sharesChanged()
	}
	defer func() {
		h.mu.Lock()
		delete(h.clients, c)
		delete(h.streamSessions, streamSession)
		h.mu.Unlock()
		c.closeTerms()
		c.closePorts()
		_ = h.Store.UpdateDevice(device.ID, func(d *store.Device) { d.LastSeen = time.Now() })
		h.devicesChanged()
		log.Printf("api: %s disconnected (%s, after %s: %s)", device.Name, route, time.Since(since).Round(time.Second), c.endedBy())
	}()

	go c.writeLoop()
	go c.keepalive(ws)
	c.readLoop()
}

// authorize decides on a handshake. With blocked set (its source failed
// too often) a paired device still passes, but no code or share token is
// tried.
func (h *Hub) authorize(peer []byte, hello secure.Hello, blocked bool) (store.Device, bool, string) {
	if len(hello.Name) > 64 {
		hello.Name = strings.ToValidUTF8(hello.Name[:64], "")
	}
	if blocked {
		if d, ok := h.Store.DeviceByKey(peer); ok {
			return d, true, ""
		}
		return store.Device{}, false, "too many failed attempts; try again later"
	}
	share, shared := h.Store.ShareByToken(hello.Pair)
	if d, ok := h.Store.DeviceByKey(peer); ok {
		switch {
		case !d.Guest || hello.Pair == "":
			// An owner's device that opens a share link stays what it is.
		case shared && !slices.Contains(d.Shares, share.ID):
			// A guest given one more share.
			d.Shares = append(d.Shares, share.ID)
			_ = h.Store.UpdateDevice(d.ID, func(x *store.Device) { x.Shares = d.Shares })
			log.Printf("api: guest %q (%s) joined share %s", d.Name, d.ID, share.ID)
		case !shared && h.Pairer.Redeem(hello.Pair):
			// A guest paired in full is the owner's device from now on.
			d.Guest, d.Shares = false, nil
			_ = h.Store.UpdateDevice(d.ID, func(x *store.Device) { x.Guest, x.Shares = false, nil })
			log.Printf("api: guest %q (%s) paired in full", d.Name, d.ID)
		}
		return d, true, ""
	}
	if hello.Pair == "" {
		return store.Device{}, false, "this device is not paired with the server"
	}
	if shared {
		name := hello.Name
		if name == "" {
			name = "guest"
		}
		d := store.Device{
			ID: secure.DeviceID(peer), Name: name, PublicKey: peer, CreatedAt: time.Now(), LastSeen: time.Now(),
			Guest: true, Shares: []string{share.ID},
		}
		if err := h.Store.PutDevice(d); err != nil {
			return store.Device{}, false, "could not save device"
		}
		log.Printf("api: guest %q (%s) joined share %s (%s %s)", name, d.ID, share.ID, share.Kind, share.TargetID)
		return d, true, ""
	}
	if !h.Pairer.Redeem(hello.Pair) {
		return store.Device{}, false, "pairing code is invalid or expired"
	}
	name := hello.Name
	if name == "" {
		name = "device"
	}
	d := store.Device{ID: secure.DeviceID(peer), Name: name, PublicKey: peer, CreatedAt: time.Now(), LastSeen: time.Now()}
	if err := h.Store.PutDevice(d); err != nil {
		return store.Device{}, false, "could not save device"
	}
	log.Printf("api: paired new device %q (%s)", name, d.ID)
	return d, true, ""
}

func (h *Hub) each(fn func(*client)) {
	h.mu.Lock()
	cs := make([]*client, 0, len(h.clients))
	for c := range h.clients {
		cs = append(cs, c)
	}
	h.mu.Unlock()
	for _, c := range cs {
		fn(c)
	}
}

func (h *Hub) devices(current string) []proto.DeviceInfo {
	online := map[string]bool{}
	h.each(func(c *client) {
		if c.ctx.Err() == nil {
			online[c.device.ID] = true
		}
	})
	devices := h.Store.Devices()
	out := make([]proto.DeviceInfo, 0, len(devices))
	for _, d := range devices {
		out = append(out, proto.DeviceInfo{
			ID: d.ID, Name: d.Name, CreatedAt: d.CreatedAt, LastSeen: d.LastSeen,
			Current: d.ID == current, Push: d.APNsToken != "", Connected: online[d.ID], Guest: d.Guest,
		})
	}
	return out
}

func (h *Hub) devicesChanged() {
	h.eachOwner(func(c *client) { c.push(proto.PushDevicesChanged, struct{}{}) })
}

// DisconnectDevice drops a revoked device's connections.
func (h *Hub) DisconnectDevice(id string) {
	h.each(func(c *client) {
		if c.device.ID == id {
			c.cancel()
		}
	})
	h.devicesChanged()
}

// session.Notifier

// The manager words some push notifications itself, through a hub that
// can: one that could not would quietly send them in other words.
var _ session.PushWorder = (*Hub)(nil)

func (h *Hub) SessionState(info proto.SessionInfo) {
	h.each(func(c *client) {
		if c.seesInfo(info) {
			c.push(proto.PushSessionState, info)
		}
	})
}

func (h *Hub) SessionEvents(id string, evs []proto.Event) {
	msg := proto.SessionEvent{SessionID: id, Events: evs}
	h.each(func(c *client) {
		if c.subscribed(id) {
			c.push(proto.PushSessionEvent, msg)
		}
	})
}

func (h *Hub) SessionBtw(id string, b proto.Btw) {
	msg := proto.SessionBtw{SessionID: id, Btw: b}
	h.each(func(c *client) {
		if c.subscribed(id) {
			c.push(proto.PushSessionBtw, msg)
		}
	})
}

func (h *Hub) SessionRemoved(id string) {
	h.each(func(c *client) {
		// The session is gone, and its project with it: a guest of a
		// project hears of every removal, which tells it an id and no more.
		if c.guest && !slices.ContainsFunc(c.grants, func(s store.Share) bool {
			return s.Kind == store.ShareProject || s.TargetID == id
		}) {
			return
		}
		c.push(proto.PushSessionRemoved, map[string]string{"id": id})
	})
	h.pruneShares()
}

func (h *Hub) ProjectsChanged() {
	if h.mgr == nil {
		return
	}
	ps := h.mgr.Projects()
	h.each(func(c *client) { c.push(proto.PushProjectsChanged, c.visibleProjects(ps)) })
	h.pruneShares()
}

func (h *Hub) UsageChanged(usage []proto.AgentUsage) {
	h.eachOwner(func(c *client) { c.push(proto.PushUsageChanged, orEmpty(usage)) })
}

func (h *Hub) ShellsChanged(shells []proto.ShellInfo) {
	h.eachOwner(func(c *client) { c.push(proto.PushShellsChanged, orEmpty(shells)) })
}

func (h *Hub) JobsChanged(jobs []proto.BackgroundJob) {
	h.eachOwner(func(c *client) { c.push(proto.PushJobsChanged, orEmpty(jobs)) })
}

func (h *Hub) Permission(req proto.PermissionRequest) {
	h.eachSeeing(req.SessionID, func(c *client) { c.push(proto.PushPermission, req) })
}

func (h *Hub) PermissionResolved(sessionID, requestID, behavior string) {
	msg := map[string]string{"sessionId": sessionID, "requestId": requestID, "behavior": behavior}
	h.eachSeeing(sessionID, func(c *client) { c.push(proto.PushPermissionResolved, msg) })
}

// Alert tells every connected app (each shows a notification or not by
// its own settings), and sends a push notification to each registered iOS
// device that has no open connection.
func (h *Hub) Alert(sessionID, kind, title, detail string) {
	h.AlertWorded(sessionID, kind, title, detail, "", "")
}

// AlertWorded is Alert with the push notification's own title and body,
// when not empty (see session.PushWorder).
func (h *Hub) AlertWorded(sessionID, kind, title, detail, pushTitle, body string) {
	now := time.Now()
	if proto.MuteActive(h.Store.ServerMute(), now) {
		return
	}
	if s, err := h.Store.Session(sessionID); err == nil {
		if proto.MuteActive(s.MuteUntil, now) {
			return
		}
		if p, err := h.Store.Project(s.ProjectID); err == nil && proto.MuteActive(p.NotificationMute(), now) {
			return
		}
	}
	a := proto.Alert{SessionID: sessionID, Kind: kind, Title: title, Detail: detail, Time: time.Now()}
	connected := map[string]bool{}
	h.each(func(c *client) { connected[c.device.ID] = true })
	h.eachSeeing(sessionID, func(c *client) { c.push(proto.PushAlert, a) })
	projectID := ""
	if s, err := h.Store.Session(sessionID); err == nil {
		projectID = s.ProjectID
	}
	if h.Push == nil || !h.Push.Enabled() {
		return
	}
	if pushTitle == "" {
		pushTitle = title
	}
	if body == "" {
		body = pushBody(kind, detail)
	}
	for _, d := range h.Store.Devices() {
		if d.APNsToken == "" || connected[d.ID] || proto.MuteActive(d.MuteUntil, now) {
			continue
		}
		if d.Guest && h.grantsOf(d).session(sessionID, projectID) == "" {
			continue
		}
		go func(d store.Device) {
			if err := h.Push.Send(d, sessionID, pushTitle, body); err != nil {
				log.Printf("push to %s: %v", d.Name, err)
				if errors.Is(err, ErrPushTokenGone) {
					_ = h.Store.UpdateDevice(d.ID, func(x *store.Device) { x.APNsToken = "" })
				}
			}
		}(d)
	}
}

// pushBody words an alert for APNs, which shows it as it is: the app has
// no say in the text of a notification that arrives while it is closed.
// The wording is the one these notifications have always had; a question
// is not quoted, as it never was.
func pushBody(kind, detail string) string {
	switch kind {
	case proto.AlertError:
		if detail == "" {
			detail = "The turn ended with an error."
		}
		return "⚠️ " + detail
	case proto.AlertBackground:
		if detail == "" {
			return "Replied; agents are still working."
		}
		return detail + " (agents still working)"
	case proto.AlertQuestion:
		return "❓ Claude has a question for you"
	case proto.AlertPermission:
		if detail == "" {
			return "🔐 Permission needed"
		}
		return "🔐 Permission needed: " + detail
	default:
		if detail == "" {
			return "Finished."
		}
		return detail
	}
}

// ErrPushTokenGone is returned by a Pusher when the device token is no
// longer valid, so it can be forgotten.
var ErrPushTokenGone = errors.New("push token is no longer valid")
