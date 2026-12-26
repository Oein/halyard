package api

import (
	"context"
	"crypto/rand"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"remotecl/server/internal/config"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/store"
)

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

func testLimits() guardLimits {
	return guardLimits{
		PendingPerIP: 2, PendingTotal: 5, ConnsPerIP: 2, ConnsTotal: 3,
		MaxFails: 3, FailWindow: time.Minute, BlockFor: 10 * time.Minute, MaxBlock: time.Hour,
		MaxEntries: 4, LogEvery: 30 * time.Second,
	}
}

func newTestGuard(lim guardLimits) (*guard, *clock, *[]string) {
	clk := &clock{t: time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)}
	g := newGuard(lim, clk.now)
	var lines []string
	g.logf = func(f string, a ...any) { lines = append(lines, fmt.Sprintf(f, a...)) }
	return g, clk, &lines
}

func req(remote, cf string) *http.Request {
	r := httptest.NewRequest("GET", "/ws", nil)
	r.RemoteAddr = remote
	if cf != "" {
		r.Header.Set("Cf-Connecting-IP", cf)
	}
	return r
}

// Forwarding headers are believed from loopback (cloudflared) and from
// nobody else.
func TestSourceOf(t *testing.T) {
	for _, c := range []struct {
		remote, cf, xff string
		src             string
		limited         bool
	}{
		{"127.0.0.1:5000", "203.0.113.9", "", "203.0.113.9", true},
		{"[::1]:5000", "203.0.113.9", "", "203.0.113.9", true},
		{"127.0.0.1:5000", "2001:db8:1:2:aaaa:bbbb:cccc:dddd", "", "2001:db8:1:2::/64", true},
		{"127.0.0.1:5000", "2001:db8:1:2:1:1:1:1", "", "2001:db8:1:2::/64", true},
		{"127.0.0.1:5000", "::ffff:203.0.113.9", "", "203.0.113.9", true},
		// A local app says nothing: not limited. So does a bad header.
		{"127.0.0.1:5000", "", "", "", false},
		{"127.0.0.1:5000", "not an ip", "", "", false},
		// Anyone else is their socket, whatever they write.
		{"198.51.100.4:5000", "203.0.113.9", "203.0.113.10", "198.51.100.4", true},
		{"198.51.100.4:5000", "127.0.0.1", "127.0.0.1", "198.51.100.4", true},
		{"[2001:db8:9:9:1::2]:5000", "203.0.113.9", "", "2001:db8:9:9::/64", true},
		{"192.168.1.20:5000", "203.0.113.9", "", "192.168.1.20", true},
	} {
		r := req(c.remote, c.cf)
		if c.xff != "" {
			r.Header.Set("X-Forwarded-For", c.xff)
		}
		src, limited := sourceOf(r)
		if src != c.src || limited != c.limited {
			t.Errorf("%s cf=%q: got %q %v, want %q %v", c.remote, c.cf, src, limited, c.src, c.limited)
		}
	}
}

func TestGuardPending(t *testing.T) {
	g, _, _ := newTestGuard(testLimits())
	var dones []func()
	for i := 0; i < 2; i++ {
		d, ok := g.begin("a", true)
		if !ok {
			t.Fatal("refused too early")
		}
		dones = append(dones, d)
	}
	if _, ok := g.begin("a", true); ok {
		t.Fatal("a third from one source")
	}
	dones[0]()
	dones[0]() // twice is once
	if d, ok := g.begin("a", true); !ok {
		t.Fatal("not freed")
	} else {
		dones = append(dones, d)
	}
	for _, s := range []string{"b", "b", "c"} {
		d, ok := g.begin(s, true)
		if !ok {
			t.Fatalf("%s refused", s)
		}
		dones = append(dones, d)
	}
	if _, ok := g.begin("d", true); ok {
		t.Fatal("past the total")
	}
	// Local apps are not counted at all.
	for i := 0; i < 50; i++ {
		if _, ok := g.begin("", false); !ok {
			t.Fatal("a local app was limited")
		}
	}
	for _, d := range dones {
		d()
	}
	if g.pendingTotal != 0 || len(g.pending) != 0 {
		t.Fatalf("leaked: %d %v", g.pendingTotal, g.pending)
	}
}

func TestGuardFailuresBlockWithBackoff(t *testing.T) {
	g, clk, _ := newTestGuard(testLimits())
	for i := 0; i < 2; i++ {
		g.fail("a")
	}
	if g.blocked("a") {
		t.Fatal("blocked early")
	}
	g.fail("a")
	if !g.blocked("a") || g.blocked("b") {
		t.Fatal("third failure should block a only")
	}
	// Failing while blocked does not push the end away.
	clk.add(9 * time.Minute)
	g.fail("a")
	clk.add(61 * time.Second)
	if g.blocked("a") {
		t.Fatal("block did not end after BlockFor")
	}
	// The next block is twice as long.
	for i := 0; i < 3; i++ {
		g.fail("a")
	}
	clk.add(19 * time.Minute)
	if !g.blocked("a") {
		t.Fatal("second block should last 20 minutes")
	}
	clk.add(2 * time.Minute)
	if g.blocked("a") {
		t.Fatal("second block did not end")
	}
	// Failures spread over more than the window never add up.
	for i := 0; i < 10; i++ {
		g.fail("slow")
		clk.add(40 * time.Second)
	}
	if g.blocked("slow") {
		t.Fatal("slow failures blocked")
	}
}

func TestGuardMemoryIsBounded(t *testing.T) {
	g, clk, _ := newTestGuard(testLimits())
	for i := 0; i < 1000; i++ {
		g.fail(fmt.Sprintf("10.0.%d.%d", i/250, i%250))
		clk.add(time.Second)
		if len(g.fails) > testLimits().MaxEntries {
			t.Fatalf("%d entries", len(g.fails))
		}
	}
	clk.add(time.Hour)
	g.fail("x")
	g.fail("y")
	if len(g.fails) > 4 {
		t.Fatal(len(g.fails))
	}
	// Quiet entries go when there is a newcomer.
	g2, clk2, _ := newTestGuard(testLimits())
	for i := 0; i < 4; i++ {
		g2.fail(fmt.Sprint("s", i))
	}
	clk2.add(time.Hour)
	g2.fail("new")
	if len(g2.fails) != 1 {
		t.Fatalf("%d entries kept", len(g2.fails))
	}
}

// A flood makes one line, with counts and no more.
func TestGuardLogsSummaries(t *testing.T) {
	g, clk, lines := newTestGuard(testLimits())
	for i := 0; i < 500; i++ {
		g.fail(fmt.Sprintf("s%d", i%3))
	}
	if len(*lines) != 0 {
		t.Fatalf("%d lines within the interval", len(*lines))
	}
	clk.add(31 * time.Second)
	g.fail("s0")
	if len(*lines) != 1 || !strings.Contains((*lines)[0], "failed handshakes") {
		t.Fatalf("lines: %q", *lines)
	}
	for i := 0; i < 500; i++ {
		g.fail("s1")
	}
	if len(*lines) != 1 {
		t.Fatalf("flooded: %d lines", len(*lines))
	}
}

type addrConn struct {
	net.Conn
	addr net.Addr
	n    int
}

func (c *addrConn) RemoteAddr() net.Addr { return c.addr }
func (c *addrConn) Close() error         { c.n++; return nil }

func TestGuardConnState(t *testing.T) {
	g, _, _ := newTestGuard(testLimits())
	mk := func(ip string) *addrConn {
		return &addrConn{addr: &net.TCPAddr{IP: net.ParseIP(ip), Port: 1000}}
	}
	a1, a2, a3 := mk("198.51.100.1"), mk("198.51.100.1"), mk("198.51.100.1")
	for _, c := range []*addrConn{a1, a2, a3} {
		g.ConnState(c, http.StateNew)
	}
	if a1.n != 0 || a2.n != 0 || a3.n != 1 {
		t.Fatalf("closed: %d %d %d", a1.n, a2.n, a3.n)
	}
	// A WebSocket leaves the count (the handshake limit counts it).
	g.ConnState(a1, http.StateHijacked)
	g.ConnState(a3, http.StateClosed) // was never counted
	b := mk("198.51.100.1")
	g.ConnState(b, http.StateNew)
	if b.n != 0 {
		t.Fatal("slot not freed")
	}
	// The whole server is capped too; loopback is not counted.
	c1, c2 := mk("198.51.100.2"), mk("198.51.100.3")
	g.ConnState(c1, http.StateNew)
	g.ConnState(c2, http.StateNew)
	if c1.n != 0 || c2.n != 1 {
		t.Fatalf("total: %d %d", c1.n, c2.n)
	}
	for i := 0; i < 20; i++ {
		l := mk("127.0.0.1")
		g.ConnState(l, http.StateNew)
		if l.n != 0 {
			t.Fatal("loopback closed")
		}
	}
	for _, c := range []*addrConn{a2, b, c1} {
		g.ConnState(c, http.StateClosed)
	}
	if g.connsTotal != 0 || len(g.tracked) != 0 || len(g.conns) != 0 {
		t.Fatalf("leaked %d %v %v", g.connsTotal, g.tracked, g.conns)
	}
}

// --- through the hub ---

// A client closing its socket doesn't mean the server has finished handling
// it. Wait between sequential cases and before removing the server's files.
type hubTestServer struct {
	*httptest.Server
	handlers sync.WaitGroup
}

func testHub(t *testing.T, lim guardLimits) (*Hub, *hubTestServer, *clock) {
	t.Helper()
	return testHubWait(t, lim, 0)
}

func testHubWait(t *testing.T, lim guardLimits, wait time.Duration) (*Hub, *hubTestServer, *clock) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	key, _ := secure.Suite.GenerateKeypair(rand.Reader)
	g, clk, _ := newTestGuard(lim)
	h := &Hub{Key: key, Pairer: secure.NewPairer(), Store: st, g: g, handshakeWait: wait}
	srv := &hubTestServer{}
	handler := h.Handler()
	srv.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		srv.handlers.Add(1)
		defer srv.handlers.Done()
		handler.ServeHTTP(w, r)
	}))
	t.Cleanup(func() {
		srv.Close()
		srv.handlers.Wait()
	})
	return h, srv, clk
}

// try runs the client side of a handshake from a source (as cloudflared
// would name it).
func try(t *testing.T, h *Hub, srv *hubTestServer, from string, kp secure.Keypair, code string) error {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/ws",
		&websocket.DialOptions{HTTPHeader: http.Header{"Cf-Connecting-Ip": {from}}})
	if err != nil {
		return err
	}
	defer srv.handlers.Wait()
	defer ws.CloseNow()
	_, _, err = secure.Dial(ctx, secure.WS{C: ws}, kp, h.Key.Public, secure.Hello{Name: "test", Pair: code})
	return err
}

func TestWrongCodesBlockASourceButNotAPairedDevice(t *testing.T) {
	h, srv, clk := testHub(t, testLimits())
	owner, _ := secure.Suite.GenerateKeypair(rand.Reader)
	code, _ := h.Pairer.NewCode()
	if err := try(t, h, srv, "203.0.113.1", owner, code); err != nil {
		t.Fatal(err)
	}
	stranger, _ := secure.Suite.GenerateKeypair(rand.Reader)
	for i := 0; i < 3; i++ {
		if err := try(t, h, srv, "203.0.113.7", stranger, "WRONGCODE1"); err == nil {
			t.Fatal("a wrong code paired")
		}
	}
	if !h.guard().blocked("203.0.113.7") || h.guard().blocked("203.0.113.1") {
		t.Fatal("expected only the guesser blocked")
	}
	// From the blocked address, the paired device still gets in...
	if err := try(t, h, srv, "203.0.113.7", owner, ""); err != nil {
		t.Fatalf("a paired device was locked out: %v", err)
	}
	// ...and even the right code is not tried: the code is still good for
	// a source that is not blocked.
	other, _ := secure.Suite.GenerateKeypair(rand.Reader)
	good, _ := h.Pairer.NewCode()
	if err := try(t, h, srv, "203.0.113.7", other, good); err == nil {
		t.Fatal("a blocked source paired")
	}
	if err := try(t, h, srv, "203.0.113.8", other, good); err != nil {
		t.Fatalf("the code was used up by the blocked source: %v", err)
	}
	clk.add(11 * time.Minute)
	if h.guard().blocked("203.0.113.7") {
		t.Fatal("still blocked")
	}
}

// Sockets that drop, as phones on bad networks do and as the loser of the
// app's dialing race does, are not failures.
func TestDroppedHandshakesAreNotFailures(t *testing.T) {
	h, srv, _ := testHub(t, testLimits())
	owner, _ := secure.Suite.GenerateKeypair(rand.Reader)
	code, _ := h.Pairer.NewCode()
	if err := try(t, h, srv, "203.0.113.1", owner, code); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 20; i++ {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/ws",
			&websocket.DialOptions{HTTPHeader: http.Header{"Cf-Connecting-Ip": {"203.0.113.1"}}})
		if err != nil {
			t.Fatal(err)
		}
		if i%2 == 0 {
			ws.CloseNow() // before saying anything
		} else {
			// In the middle: the first message is sent, the answer is not waited for.
			go secure.Dial(ctx, secure.WS{C: ws}, owner, h.Key.Public, secure.Hello{Name: "x"})
			time.Sleep(time.Millisecond)
			ws.CloseNow()
		}
		cancel()
		srv.handlers.Wait()
	}
	g := h.guard()
	g.mu.Lock()
	n := len(g.fails)
	g.mu.Unlock()
	if n != 0 || g.blocked("203.0.113.1") {
		t.Fatalf("dropped sockets counted: %d entries", n)
	}
}

func TestHandshakeIsBounded(t *testing.T) {
	h, srv, _ := testHubWait(t, testLimits(), 300*time.Millisecond)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	dial := func() *websocket.Conn {
		ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/ws",
			&websocket.DialOptions{HTTPHeader: http.Header{"Cf-Connecting-Ip": {"203.0.113.50"}}})
		if err != nil {
			t.Fatal(err)
		}
		return ws
	}
	// Silence is closed after the timeout.
	ws := dial()
	start := time.Now()
	if _, _, err := ws.Read(ctx); err == nil || time.Since(start) > 3*time.Second {
		t.Fatalf("silent peer: %v after %s", err, time.Since(start))
	}
	// A big first message is closed at the small limit, not read.
	ws = dial()
	if err := ws.Write(ctx, websocket.MessageBinary, make([]byte, preAuthLimit+1)); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ws.Read(ctx); err == nil {
		t.Fatal("a message over the pre-auth limit was accepted")
	}
	// Nothing leaked from the pending count.
	srv.handlers.Wait()
	g := h.guard()
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.pendingTotal != 0 {
		t.Fatalf("pending %d", g.pendingTotal)
	}
}

func TestTooManyHandshakesAtOnce(t *testing.T) {
	_, srv, _ := testHub(t, testLimits())
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var open []*websocket.Conn
	defer func() {
		for _, w := range open {
			w.CloseNow()
		}
	}()
	dial := func() (*http.Response, error) {
		ws, res, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/ws",
			&websocket.DialOptions{HTTPHeader: http.Header{"Cf-Connecting-Ip": {"203.0.113.60"}}})
		if ws != nil {
			open = append(open, ws)
		}
		return res, err
	}
	for i := 0; i < 2; i++ {
		if _, err := dial(); err != nil {
			t.Fatal(err)
		}
	}
	res, err := dial()
	if err == nil || res == nil || res.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("third: %v %v", res, err)
	}
}

// With a tunnel, the share pages and the server's identity are for the
// tunnel's address; over the direct port, strangers get nothing.
func TestDirectPortWithATunnel(t *testing.T) {
	h, _, _ := testHub(t, testLimits())
	get := func(remote, path string) *httptest.ResponseRecorder {
		w := httptest.NewRecorder()
		r := httptest.NewRequest("GET", path, nil)
		r.RemoteAddr = remote
		h.Handler().ServeHTTP(w, r)
		return w
	}
	h.SetTunnelMode(config.TunnelQuick)
	for _, p := range []string{"/share", "/share/", "/share/app.js", "/share/ws", "/"} {
		if w := get("203.0.113.5:4000", p); w.Code != 404 {
			t.Errorf("direct %s: %d", p, w.Code)
		}
	}
	if w := get("203.0.113.5:4000", "/healthz"); w.Code != 200 || strings.Contains(w.Body.String(), "serverId") || strings.Contains(w.Body.String(), h.ServerID()) {
		t.Errorf("healthz over the direct port: %d %s", w.Code, w.Body)
	}
	// Through cloudflared, which is on loopback, as before.
	if w := get("127.0.0.1:4000", "/share"); w.Code != 200 {
		t.Errorf("loopback /share: %d", w.Code)
	}
	if w := get("[::1]:4000", "/"); w.Code != 200 {
		t.Errorf("loopback /: %d", w.Code)
	}
	if w := get("127.0.0.1:4000", "/healthz"); !strings.Contains(w.Body.String(), h.ServerID()) {
		t.Errorf("loopback healthz: %s", w.Body)
	}
	// Direct mode has no tunnel: the page is served where the server is.
	h.SetTunnelMode(config.TunnelDirect)
	if w := get("203.0.113.5:4000", "/share"); w.Code != 200 {
		t.Errorf("direct mode /share: %d", w.Code)
	}
	if w := get("203.0.113.5:4000", "/healthz"); !strings.Contains(w.Body.String(), h.ServerID()) {
		t.Errorf("direct mode healthz: %s", w.Body)
	}
}

// Guessing share tokens is limited like guessing codes.
func TestShareTokenGuessesAreCounted(t *testing.T) {
	h, srv, _ := testHub(t, testLimits())
	for i := 0; i < 3; i++ {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/share/ws",
			&websocket.DialOptions{HTTPHeader: http.Header{"Cf-Connecting-Ip": {"203.0.113.70"}}})
		if err != nil {
			t.Fatal(err)
		}
		_ = ws.Write(ctx, websocket.MessageText, []byte(`{"token":"nope"}`))
		_, _, _ = ws.Read(ctx)
		ws.CloseNow()
		cancel()
		srv.handlers.Wait()
	}
	if !h.guard().blocked("203.0.113.70") {
		t.Fatal("wrong tokens were not counted")
	}
}
