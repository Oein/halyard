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
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/lan"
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
	// onDirect is told the addresses this server has on its own networks
	// (none when the LAN option is off), each time they change.
	onDirect func([]string)
	// onMode is told the tunnel mode in force, each time it is set.
	onMode func(string)
	// interfaces reads the machine's interfaces; a test replaces it.
	interfaces func() []lan.Iface

	mu        sync.Mutex
	ln        net.Listener
	listenOn  string
	mode      string
	endTunnel context.CancelFunc
	endLAN    context.CancelFunc
	lanAddrs  []string // what the LAN watch found last
}

// external is the external address in force, or "".
func (n *network) external() string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.cfg.ExternalAddr()
}

// publishDirectLocked tells the addresses on the server's own networks:
// the LAN's, then the external one.
func (n *network) publishDirectLocked() {
	if n.onDirect == nil {
		return
	}
	var all []string
	all = append(all, n.lanAddrs...)
	if x := n.cfg.ExternalAddr(); x != "" {
		all = append(all, x)
	}
	n.onDirect(all)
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
	ln = unsentLimited{ln}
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
	n.watchLANLocked(n.cfg)
	n.startTunnelLocked(n.cfg)
}

// watchLANLocked follows the addresses cfg's LAN option offers, or tells
// there are none when it is off.
func (n *network) watchLANLocked(cfg *config.Config) {
	if n.endLAN != nil {
		n.endLAN()
		n.endLAN = nil
	}
	if !cfg.LANEnabled() {
		n.lanAddrs = nil
		n.publishDirectLocked()
		return
	}
	ctx, cancel := context.WithCancel(n.ctx)
	n.endLAN = cancel
	read := n.interfaces
	if read == nil {
		read = lan.Interfaces
	}
	go lan.Watch(ctx, cfg.Port(), 10*time.Second, read, func(addrs []string) {
		// Locked, so that one being ended says nothing after the next.
		n.mu.Lock()
		defer n.mu.Unlock()
		if ctx.Err() == nil {
			n.lanAddrs = addrs
			n.publishDirectLocked()
		}
	})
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
	if n.onMode != nil {
		n.onMode(n.mode)
	}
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
			log.Printf("tunnel: clients can only reach %s", cfg.BindAddr())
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
	listenChanged := fresh.BindAddr() != n.listenOn
	// The LAN and external options alone do not restart the tunnel: a quick
	// tunnel would come back on a new address.
	a, b := fresh.Tunnel, n.cfg.Tunnel
	a.LAN, b.LAN = false, false
	a.External, b.External = "", ""
	tunnelChanged := a != b || fresh.Rendezvous != n.cfg.Rendezvous || fresh.ListenAddr != n.cfg.ListenAddr
	lanChanged := fresh.LANEnabled() != n.cfg.LANEnabled()
	if fresh.Tunnel.External != "" {
		if _, err := config.ParseExternal(fresh.Tunnel.External); err != nil {
			return fmt.Errorf("tunnel.external: %w", err)
		}
	}
	externalChanged := fresh.ExternalAddr() != n.cfg.ExternalAddr()
	if !tunnelChanged && !listenChanged && !lanChanged && !externalChanged {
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
		if err := n.listenLocked(fresh.BindAddr()); err != nil {
			return err
		}
	}
	n.cfg = fresh
	if tunnelChanged {
		n.startTunnelLocked(fresh)
	}
	n.watchLANLocked(fresh)
	log.Printf("reloaded: listening on %s, tunnel %s", n.listenOn, n.mode)
	return nil
}
