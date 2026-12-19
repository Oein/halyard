package main

import (
	"context"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"remotecl/server/internal/config"
	"remotecl/server/internal/lan"
)

func TestNetworkReloadKeepsWebSocket(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake cloudflared uses a shell script")
	}
	t.Setenv("RCLD_CONFIG_DIR", t.TempDir())
	t.Setenv("RCLD_DATA_DIR", t.TempDir())
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		for {
			kind, data, err := conn.Read(r.Context())
			if err != nil || conn.Write(r.Context(), kind, data) != nil {
				return
			}
		}
	})}
	defer srv.Close()
	type endpoint struct{ url, rendezvous string }
	urls := make(chan endpoint, 8)
	n := &network{ctx: ctx, stop: cancel, cfg: cfg, srv: srv,
		onURL: func(_ context.Context, rendezvous, url string) { urls <- endpoint{url, rendezvous} },
	}
	address := ln.Addr().String()
	n.serveLocked(ln, address)

	conn, _, err := websocket.Dial(ctx, "ws://"+address, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()

	_, port, err := net.SplitHostPort(address)
	if err != nil {
		t.Fatal(err)
	}
	fake := filepath.Join(t.TempDir(), "cloudflared")
	if err := os.WriteFile(fake, []byte("#!/bin/sh\necho https://test-tunnel.trycloudflare.com >&2\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	for _, mode := range []struct {
		listen, mode, hostname, want string
	}{
		{"0.0.0.0:" + port, config.TunnelDirect, address, "http://" + address},
		{address, config.TunnelQuick, "", "https://test-tunnel.trycloudflare.com"},
		{address, config.TunnelNone, "", "http://" + address},
	} {
		next, err := config.Load()
		if err != nil {
			t.Fatal(err)
		}
		next.ListenAddr = mode.listen
		next.Tunnel = config.Tunnel{Mode: mode.mode, Hostname: mode.hostname, CloudflaredPath: fake}
		next.Rendezvous.URL = "https://rendezvous.example"
		if err := next.Save(); err != nil {
			t.Fatal(err)
		}
		if err := n.reload(); err != nil {
			t.Fatalf("reload %s: %v", mode.mode, err)
		}
		select {
		case got := <-urls:
			if got.url != mode.want || got.rendezvous != next.Rendezvous.URL {
				t.Fatalf("reload %s: endpoint %+v", mode.mode, got)
			}
		case <-ctx.Done():
			t.Fatalf("reload %s: endpoint not published", mode.mode)
		}
		if err := conn.Write(ctx, websocket.MessageText, []byte(mode.mode)); err != nil {
			t.Fatal(err)
		}
		if _, data, err := conn.Read(ctx); err != nil || string(data) != mode.mode {
			t.Fatalf("WebSocket after %s: %q, %v", mode.mode, data, err)
		}
	}

	occupied, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()
	next, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	next.ListenAddr = occupied.Addr().String()
	if err := next.Save(); err != nil {
		t.Fatal(err)
	}
	if err := n.reload(); err == nil {
		t.Fatal("the occupied address should fail to reload")
	}
	conn2, _, err := websocket.Dial(ctx, "ws://"+address, nil)
	if err != nil {
		t.Fatalf("the previous listener did not recover: %v", err)
	}
	defer conn2.CloseNow()
}

// Turning the LAN address on and off rebinds the listener without a
// restart: connections stay up, and a quick tunnel is not restarted (it
// would come back on a new address).
func TestNetworkReloadLANKeepsConnectionsAndTunnel(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake cloudflared uses a shell script")
	}
	t.Setenv("RCLD_CONFIG_DIR", t.TempDir())
	t.Setenv("RCLD_DATA_DIR", t.TempDir())
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := ln.Addr().String()
	_, port, _ := net.SplitHostPort(address)

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		for {
			kind, data, err := conn.Read(r.Context())
			if err != nil || conn.Write(r.Context(), kind, data) != nil {
				return
			}
		}
	})}
	defer srv.Close()

	// A fake cloudflared that counts its starts and runs on.
	dir := t.TempDir()
	starts := filepath.Join(dir, "starts")
	fake := filepath.Join(dir, "cloudflared")
	script := "#!/bin/sh\necho x >> " + starts + "\necho https://test-tunnel.trycloudflare.com >&2\nexec sleep 30\n"
	if err := os.WriteFile(fake, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var direct [][]string
	n := &network{ctx: ctx, stop: cancel, cfg: cfg, srv: srv,
		onURL: func(context.Context, string, string) {},
		onDirect: func(a []string) {
			mu.Lock()
			direct = append(direct, a)
			mu.Unlock()
		},
		interfaces: func() []lan.Iface {
			return []lan.Iface{{Name: "eth0", Up: true, Addrs: []netip.Addr{netip.MustParseAddr("192.168.0.5")}}}
		},
	}
	n.serveLocked(ln, address)

	reload := func(on bool) {
		t.Helper()
		next, err := config.Load()
		if err != nil {
			t.Fatal(err)
		}
		next.ListenAddr = address
		next.Tunnel = config.Tunnel{Mode: config.TunnelQuick, CloudflaredPath: fake, LAN: on}
		if err := next.Save(); err != nil {
			t.Fatal(err)
		}
		if err := n.reload(); err != nil {
			t.Fatalf("reload lan=%v: %v", on, err)
		}
	}
	reload(false) // the tunnel starts
	waitFor := func(what string, ok func() bool) {
		t.Helper()
		for end := time.Now().Add(5 * time.Second); !ok(); time.Sleep(10 * time.Millisecond) {
			if time.Now().After(end) {
				t.Fatalf("timed out: %s", what)
			}
		}
	}
	startCount := func() int {
		b, _ := os.ReadFile(starts)
		return len(b) / 2
	}
	waitFor("cloudflared started", func() bool { return startCount() == 1 })

	conn, _, err := websocket.Dial(ctx, "ws://"+address, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	echo := func(msg string) {
		t.Helper()
		if err := conn.Write(ctx, websocket.MessageText, []byte(msg)); err != nil {
			t.Fatal(err)
		}
		if _, data, err := conn.Read(ctx); err != nil || string(data) != msg {
			t.Fatalf("WebSocket %q: %q, %v", msg, data, err)
		}
	}

	reload(true)
	if l, _ := n.addr(); l != "0.0.0.0:"+port {
		t.Fatalf("listening on %s", l)
	}
	echo("on")
	waitFor("addresses told", func() bool {
		mu.Lock()
		defer mu.Unlock()
		return len(direct) > 0 && len(direct[len(direct)-1]) == 1 && direct[len(direct)-1][0] == "192.168.0.5:"+port
	})
	// Loopback still reaches it, as the tunnel does, and so does a new
	// connection to the LAN-side listener.
	c2, _, err := websocket.Dial(ctx, "ws://127.0.0.1:"+port, nil)
	if err != nil {
		t.Fatalf("loopback after LAN on: %v", err)
	}
	c2.CloseNow()

	reload(false)
	if l, _ := n.addr(); l != address {
		t.Fatalf("listening on %s", l)
	}
	echo("off")
	waitFor("told none", func() bool {
		mu.Lock()
		defer mu.Unlock()
		return len(direct[len(direct)-1]) == 0
	})
	time.Sleep(200 * time.Millisecond)
	if got := startCount(); got != 1 {
		t.Fatalf("cloudflared was started %d times; the LAN option must not restart it", got)
	}
	n.mu.Lock()
	if n.endTunnel != nil {
		n.endTunnel()
	}
	n.mu.Unlock()
}

// The external address (a router's port forward) is told with or without
// the LAN's, binds the port on every address, and, like the LAN option,
// applies without restarting the tunnel or dropping a connection.
func TestNetworkReloadExternalKeepsConnectionsAndTunnel(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake cloudflared uses a shell script")
	}
	t.Setenv("RCLD_CONFIG_DIR", t.TempDir())
	t.Setenv("RCLD_DATA_DIR", t.TempDir())
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := ln.Addr().String()
	_, port, _ := net.SplitHostPort(address)

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		for {
			kind, data, err := conn.Read(r.Context())
			if err != nil || conn.Write(r.Context(), kind, data) != nil {
				return
			}
		}
	})}
	defer srv.Close()

	dir := t.TempDir()
	starts := filepath.Join(dir, "starts")
	fake := filepath.Join(dir, "cloudflared")
	script := "#!/bin/sh\necho x >> " + starts + "\necho https://test-tunnel.trycloudflare.com >&2\nexec sleep 30\n"
	if err := os.WriteFile(fake, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var direct [][]string
	var modes []string
	n := &network{ctx: ctx, stop: cancel, cfg: cfg, srv: srv,
		onURL:  func(context.Context, string, string) {},
		onMode: func(m string) { mu.Lock(); modes = append(modes, m); mu.Unlock() },
		onDirect: func(a []string) {
			mu.Lock()
			direct = append(direct, a)
			mu.Unlock()
		},
		interfaces: func() []lan.Iface {
			return []lan.Iface{{Name: "eth0", Up: true, Addrs: []netip.Addr{netip.MustParseAddr("192.168.0.5")}}}
		},
	}
	n.serveLocked(ln, address)

	reload := func(lanOn bool, external string) error {
		t.Helper()
		next, err := config.Load()
		if err != nil {
			t.Fatal(err)
		}
		next.ListenAddr = address
		next.Tunnel = config.Tunnel{Mode: config.TunnelQuick, CloudflaredPath: fake, LAN: lanOn, External: external}
		if err := next.Save(); err != nil {
			t.Fatal(err)
		}
		return n.reload()
	}
	mustReload := func(lanOn bool, external string) {
		t.Helper()
		if err := reload(lanOn, external); err != nil {
			t.Fatalf("reload lan=%v external=%q: %v", lanOn, external, err)
		}
	}
	waitFor := func(what string, ok func() bool) {
		t.Helper()
		for end := time.Now().Add(5 * time.Second); !ok(); time.Sleep(10 * time.Millisecond) {
			if time.Now().After(end) {
				t.Fatalf("timed out: %s", what)
			}
		}
	}
	lastDirect := func() string {
		mu.Lock()
		defer mu.Unlock()
		if len(direct) == 0 {
			return "<none>"
		}
		return strings.Join(direct[len(direct)-1], ",")
	}
	startCount := func() int {
		b, _ := os.ReadFile(starts)
		return len(b) / 2
	}
	mustReload(false, "")
	waitFor("cloudflared started", func() bool { return startCount() == 1 })
	conn, _, err := websocket.Dial(ctx, "ws://"+address, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	echo := func(msg string) {
		t.Helper()
		if err := conn.Write(ctx, websocket.MessageText, []byte(msg)); err != nil {
			t.Fatal(err)
		}
		if _, data, err := conn.Read(ctx); err != nil || string(data) != msg {
			t.Fatalf("WebSocket %q: %q, %v", msg, data, err)
		}
	}

	// External alone: no LAN addresses are told, the port is open.
	mustReload(false, "My.Example.org:8443")
	if l, _ := n.addr(); l != "0.0.0.0:"+port {
		t.Fatalf("listening on %s", l)
	}
	if got := n.external(); got != "my.example.org:8443" {
		t.Fatalf("external %q", got)
	}
	waitFor("external told", func() bool { return lastDirect() == "my.example.org:8443" })
	echo("external")
	// Beside the LAN: the LAN's first.
	mustReload(true, "my.example.org:8443")
	waitFor("both told", func() bool { return lastDirect() == "192.168.0.5:"+port+",my.example.org:8443" })
	// The LAN off: the external stays and the port stays open.
	mustReload(false, "my.example.org:8443")
	waitFor("external only", func() bool { return lastDirect() == "my.example.org:8443" })
	if l, _ := n.addr(); l != "0.0.0.0:"+port {
		t.Fatalf("listening on %s", l)
	}
	echo("lan off")
	// A bad address is refused and changes nothing.
	if err := reload(false, "https://my.example.org:8443"); err == nil {
		t.Fatal("a url was accepted")
	}
	if n.external() != "my.example.org:8443" {
		t.Fatal("a refused reload changed the address")
	}
	// Off again: back to loopback, nothing told.
	mustReload(false, "")
	waitFor("told none", func() bool { return lastDirect() == "" })
	if l, _ := n.addr(); l != address {
		t.Fatalf("listening on %s", l)
	}
	echo("off")
	time.Sleep(200 * time.Millisecond)
	if got := startCount(); got != 1 {
		t.Fatalf("cloudflared was started %d times; the external address must not restart it", got)
	}
	mu.Lock()
	if len(modes) != 1 || modes[0] != config.TunnelQuick {
		t.Fatalf("mode told %v", modes)
	}
	mu.Unlock()
	n.mu.Lock()
	if n.endTunnel != nil {
		n.endTunnel()
	}
	n.mu.Unlock()
}
