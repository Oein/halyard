package api

import (
	"log"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// What an unauthenticated peer may cost. The server can be reached from
// the internet (a port forward), so what happens before a peer proves a
// paired key is bounded: how long it may take, how big it may speak, how
// many at once, and how often it may fail.
const (
	// preAuthLimit is the most a peer may send before it is authenticated:
	// a Noise handshake message with a short hello (or a share's token).
	preAuthLimit = 8 << 10
	// postAuthLimit is what an authenticated client's frame may be.
	postAuthLimit = 256 << 10
)

// handshakeTimeout bounds the whole handshake, from the upgrade.
const handshakeTimeout = 15 * time.Second

// guardLimits are the numbers the guard works by; tests set their own.
type guardLimits struct {
	PendingPerIP, PendingTotal int // handshakes in progress
	ConnsPerIP, ConnsTotal     int // connections that have not become WebSockets
	MaxFails                   int // failed handshakes in FailWindow that block a source
	FailWindow                 time.Duration
	BlockFor, MaxBlock         time.Duration // the first block, and where doubling stops
	MaxEntries                 int           // sources remembered
	LogEvery                   time.Duration
}

var defaultLimits = guardLimits{
	PendingPerIP: 8, PendingTotal: 256, ConnsPerIP: 32, ConnsTotal: 512,
	MaxFails: 20, FailWindow: 10 * time.Minute, BlockFor: 10 * time.Minute, MaxBlock: time.Hour,
	MaxEntries: 4096, LogEvery: 30 * time.Second,
}

type failure struct {
	n       int
	first   time.Time
	last    time.Time
	until   time.Time // blocked until
	strikes int
}

// guard limits what unauthenticated peers may do, by source address.
type guard struct {
	lim  guardLimits
	now  func() time.Time
	logf func(string, ...any)

	mu           sync.Mutex
	pending      map[string]int
	pendingTotal int
	conns        map[string]int
	connsTotal   int
	tracked      map[net.Conn]string
	fails        map[string]*failure

	// Counted since the last summary line.
	lastLog                   time.Time
	nFailed, nRefused, nBlock int
	sources                   map[string]struct{}
}

func newGuard(lim guardLimits, now func() time.Time) *guard {
	if now == nil {
		now = time.Now
	}
	return &guard{
		lim: lim, now: now, logf: log.Printf, lastLog: now(),
		pending: map[string]int{}, conns: map[string]int{}, tracked: map[net.Conn]string{},
		fails: map[string]*failure{}, sources: map[string]struct{}{},
	}
}

// prefixKey names a source: an IPv4 address, or an IPv6 /64 (what one
// subscriber is given, so that it has not 2^64 addresses to rotate through).
func prefixKey(a netip.Addr) string {
	a = a.Unmap()
	if a.Is6() {
		return netip.PrefixFrom(a, 64).Masked().String()
	}
	return a.String()
}

func addrOf(hostport string) netip.Addr {
	host, _, err := net.SplitHostPort(hostport)
	if err != nil {
		host = hostport
	}
	a, err := netip.ParseAddr(host)
	if err != nil {
		return netip.Addr{}
	}
	return a.WithZone("").Unmap()
}

// isLoopbackPeer says whether the request arrived from this computer.
func isLoopbackPeer(r *http.Request) bool {
	a := addrOf(r.RemoteAddr)
	return a.IsValid() && a.IsLoopback()
}

// sourceOf names who a request comes from, and whether it is to be
// limited. A peer on loopback is cloudflared, which says who it relays in
// Cf-Connecting-IP (it cannot be set by the visitor: Cloudflare replaces
// it); a loopback peer without that header is a local app and is not
// limited. Any other peer is who its socket says it is: forwarding headers
// are never believed from it, for it could write anything in them.
func sourceOf(r *http.Request) (string, bool) {
	peer := addrOf(r.RemoteAddr)
	if !peer.IsValid() {
		return "", false
	}
	if peer.IsLoopback() {
		ip, err := netip.ParseAddr(strings.TrimSpace(r.Header.Get("Cf-Connecting-IP")))
		if err != nil {
			return "", false
		}
		peer = ip.WithZone("")
	}
	return prefixKey(peer), true
}

// begin counts a handshake starting from src. It reports false when that
// source or the server has too many going; done must be called once the
// handshake ends.
func (g *guard) begin(src string, limited bool) (done func(), ok bool) {
	if !limited {
		return func() {}, true
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	g.summaryLocked()
	if g.pending[src] >= g.lim.PendingPerIP || g.pendingTotal >= g.lim.PendingTotal {
		g.nRefused++
		g.sources[src] = struct{}{}
		return nil, false
	}
	g.pending[src]++
	g.pendingTotal++
	var once sync.Once
	return func() {
		once.Do(func() {
			g.mu.Lock()
			defer g.mu.Unlock()
			if g.pending[src]--; g.pending[src] <= 0 {
				delete(g.pending, src)
			}
			g.pendingTotal--
		})
	}, true
}

// blocked says whether src failed too often lately.
func (g *guard) blocked(src string) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	f := g.fails[src]
	return f != nil && g.now().Before(f.until)
}

// fail records a handshake src did not pass: a key that is not paired
// (with no code or a wrong one), or a message that is no handshake. A
// source that is already blocked adds nothing, so a block ends when it
// says it does.
func (g *guard) fail(src string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	g.summaryLocked()
	f := g.fails[src]
	if f == nil {
		if len(g.fails) >= g.lim.MaxEntries {
			g.evictLocked(now)
		}
		f = &failure{first: now}
		g.fails[src] = f
	}
	if now.Before(f.until) {
		return
	}
	if now.Sub(f.first) > g.lim.FailWindow {
		f.n, f.first = 0, now
	}
	f.n++
	f.last = now
	g.nFailed++
	if len(g.sources) < 1024 {
		g.sources[src] = struct{}{}
	}
	if f.n >= g.lim.MaxFails {
		f.strikes++
		d := g.lim.BlockFor
		for i := 1; i < f.strikes && d < g.lim.MaxBlock; i++ {
			d *= 2
		}
		f.until = now.Add(min(d, g.lim.MaxBlock))
		f.n, f.first = 0, now
		g.nBlock++
	}
}

// evictLocked makes room: expired entries go, and if all are live, the one
// that failed longest ago (a block that ends soonest, among blocks).
func (g *guard) evictLocked(now time.Time) {
	var oldest string
	var oldestAt time.Time
	for k, f := range g.fails {
		if now.After(f.until) && now.Sub(f.last) > g.lim.FailWindow {
			delete(g.fails, k)
			continue
		}
		at := f.last
		if now.Before(f.until) {
			at = f.until
		}
		if oldest == "" || at.Before(oldestAt) {
			oldest, oldestAt = k, at
		}
	}
	if len(g.fails) >= g.lim.MaxEntries && oldest != "" {
		delete(g.fails, oldest)
	}
}

// summaryLocked writes one line for what failed since the last, at most
// every LogEvery, so that an attack does not fill the log. It holds
// addresses and counts, nothing a peer sent.
func (g *guard) summaryLocked() {
	now := g.now()
	if now.Sub(g.lastLog) < g.lim.LogEvery {
		return
	}
	if g.nFailed+g.nRefused > 0 {
		g.logf("api: in the last %s, %d failed handshakes from %d sources (%d sources blocked, %d connections refused as too many)",
			now.Sub(g.lastLog).Round(time.Second), g.nFailed, len(g.sources), g.nBlock, g.nRefused)
	}
	g.lastLog, g.nFailed, g.nRefused, g.nBlock = now, 0, 0, 0
	clear(g.sources)
}

// ConnState is an http.Server's ConnState hook: it closes a connection
// that is one too many from its source before it has asked for anything,
// and forgets one once it is a WebSocket (the handshake limit takes over)
// or gone. Peers on loopback (cloudflared, a local app) are not counted.
func (g *guard) ConnState(c net.Conn, st http.ConnState) {
	switch st {
	case http.StateNew:
		a := addrOf(c.RemoteAddr().String())
		if !a.IsValid() || a.IsLoopback() {
			return
		}
		src := prefixKey(a)
		g.mu.Lock()
		if g.conns[src] >= g.lim.ConnsPerIP || g.connsTotal >= g.lim.ConnsTotal {
			g.nRefused++
			g.sources[src] = struct{}{}
			g.mu.Unlock()
			_ = c.Close()
			return
		}
		g.conns[src]++
		g.connsTotal++
		g.tracked[c] = src
		g.mu.Unlock()
	case http.StateHijacked, http.StateClosed:
		g.mu.Lock()
		defer g.mu.Unlock()
		if src, ok := g.tracked[c]; ok {
			delete(g.tracked, c)
			if g.conns[src]--; g.conns[src] <= 0 {
				delete(g.conns, src)
			}
			g.connsTotal--
		}
	}
}
