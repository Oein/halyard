package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os/exec"
	"sync"

	"remotecl/server/internal/config"
	"remotecl/server/internal/tunnel"
)

// How devices reach sailboat: the address it listens on and the tunnel in
// front of it. The desktop app switches these (this computer only, on
// its network, over the internet) and asks for a reload, which applies
// them without a restart: sessions keep running and connections made
// before stay up (a WebSocket outlives the listener that accepted it).
type network struct {
	ctx   context.Context
	stop  func()
	cfg   *config.Config
	srv   *http.Server
	onURL func(context.Context, string, string)
	// clearURL forgets the address of a tunnel left, until the new one
	// names its own.
	clearURL func(string)

	mu        sync.Mutex
	ln        net.Listener
	listenOn  string
	mode      string
	endTunnel context.CancelFunc
}

func (n *network) addr() (string, string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.listenOn, n.mode
}

// listen serves on addr, in place of the address served until now.
func (n *network) listen(addr string) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.listenLocked(addr)
}

func (n *network) listenLocked(addr string) error {
	old, oldAddr := n.ln, n.listenOn
	if old != nil {
		// Closed first: 0.0.0.0:p cannot be bound beside 127.0.0.1:p.
		n.ln = nil
		_ = old.Close()
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		if old != nil {
			if back, err2 := net.Listen("tcp", oldAddr); err2 == nil {
				n.serveLocked(back, oldAddr)
			} else {
				log.Printf("listen: %s back: %v", oldAddr, err2)
			}
		}
		return err
	}
	n.serveLocked(ln, addr)
	return nil
}

func (n *network) serveLocked(ln net.Listener, addr string) {
	n.ln, n.listenOn = ln, addr
	go func() {
		err := n.srv.Serve(ln)
		if err == nil || errors.Is(err, http.ErrServerClosed) {
			return
		}
		n.mu.Lock()
		replaced := n.ln != ln
		n.mu.Unlock()
		if replaced {
			return // closed for another address
		}
		log.Printf("http: %v", err)
		n.stop()
	}()
}

// startTunnel runs the configured tunnel until the next reload.
func (n *network) startTunnel() {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.startTunnelLocked(n.cfg)
}

// startTunnelLocked runs the tunnel cfg names; cfg is not changed after.
func (n *network) startTunnelLocked(cfg *config.Config) {
	if n.endTunnel != nil {
		n.endTunnel()
	}
	ctx, cancel := context.WithCancel(n.ctx)
	n.endTunnel = cancel
	if n.clearURL != nil {
		n.clearURL(cfg.Rendezvous.URL)
	}
	n.mode = cfg.Tunnel.Mode
	go func() {
		err := tunnel.Run(ctx, cfg, func(u string) {
			n.mu.Lock()
			defer n.mu.Unlock()
			if ctx.Err() == nil {
				n.onURL(ctx, cfg.Rendezvous.URL, u)
			}
		})
		if err != nil && ctx.Err() == nil {
			log.Printf("tunnel: %v", err)
			log.Printf("tunnel: clients can only reach %s", cfg.ListenAddr)
		}
	}()
}

// reload rereads the config file and applies its listen address, tunnel
// and rendezvous.
func (n *network) reload() error {
	n.mu.Lock()
	defer n.mu.Unlock()
	fresh, err := config.Load()
	if err != nil {
		return err
	}
	listenChanged := fresh.ListenAddr != n.listenOn
	tunnelChanged := fresh.Tunnel != n.cfg.Tunnel || fresh.Rendezvous != n.cfg.Rendezvous || listenChanged
	if !tunnelChanged {
		return nil
	}
	switch fresh.Tunnel.Mode {
	case config.TunnelNone, config.TunnelDirect, "":
	case config.TunnelQuick, config.TunnelNamed:
		bin, err := fresh.Cloudflared()
		if err != nil {
			return err
		}
		if _, err := exec.LookPath(bin); err != nil {
			return fmt.Errorf("cloudflared: %w", err)
		}
		if fresh.Tunnel.Mode == config.TunnelNamed && (fresh.Tunnel.Hostname == "" || fresh.Tunnel.Token == "") {
			return errors.New("named tunnel needs tunnel.token and tunnel.hostname")
		}
	default:
		return fmt.Errorf("unknown tunnel mode %q", fresh.Tunnel.Mode)
	}
	if listenChanged {
		if err := n.listenLocked(fresh.ListenAddr); err != nil {
			return err
		}
	}
	n.cfg = fresh
	n.startTunnelLocked(fresh)
	log.Printf("reloaded: listening on %s, tunnel %s", n.listenOn, n.mode)
	return nil
}
