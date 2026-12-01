package main

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"sync"

	"remotecl/server/internal/config"
	"remotecl/server/internal/tunnel"
)

// How devices reach rcld: the address it listens on and the tunnel in
// front of it. The desktop app switches these (this computer only, on
// its network, over the internet) and asks for a reload, which applies
// them without a restart: sessions keep running and connections made
// before stay up (a WebSocket outlives the listener that accepted it).
type network struct {
	ctx   context.Context
	stop  func()
	cfg   *config.Config
	srv   *http.Server
	onURL func(string)
	// clearURL forgets the address of a tunnel left, until the new one
	// names its own.
	clearURL func()

	mu        sync.Mutex
	ln        net.Listener
	listenOn  string
	mode      string
	endTunnel context.CancelFunc
}

// The running server's network, for the control socket.
var (
	current *network
	reload  func() error
)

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
	if n.mode != "" && cfg.Tunnel.Mode != n.mode && n.clearURL != nil {
		n.clearURL()
	}
	n.mode = cfg.Tunnel.Mode
	go func() {
		err := tunnel.Run(ctx, cfg, func(u string) {
			if ctx.Err() == nil {
				n.onURL(u)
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
	fresh, err := config.Load()
	if err != nil {
		return err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	listenChanged := fresh.ListenAddr != n.listenOn
	tunnelChanged := fresh.Tunnel != n.cfg.Tunnel || fresh.Rendezvous != n.cfg.Rendezvous || listenChanged
	if listenChanged {
		if err := n.listenLocked(fresh.ListenAddr); err != nil {
			return err
		}
		n.cfg.ListenAddr = fresh.ListenAddr
	}
	if tunnelChanged {
		n.cfg.Tunnel, n.cfg.Rendezvous = fresh.Tunnel, fresh.Rendezvous
		n.startTunnelLocked(fresh)
	}
	log.Printf("reloaded: listening on %s, tunnel %s", n.listenOn, n.cfg.Tunnel.Mode)
	return nil
}
