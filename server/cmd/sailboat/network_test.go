package main

import (
	"context"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"github.com/coder/websocket"

	"remotecl/server/internal/config"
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
