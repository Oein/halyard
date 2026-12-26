package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/api"
	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/mcp"
	"remotecl/server/internal/plugins"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/push"
	"remotecl/server/internal/rendezvous"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
)

func runHook(event string, link []string) { hooks.RunHook(event, link...) }

// runMCP serves the session's MCP server on stdio for Claude Code.
func runMCP(link []string) {
	if len(link) != 3 {
		fatal("usage: sailboat mcp <socket> <session> <token>")
	}
	if err := mcp.Run(link[0], link[1], link[2], version); err != nil {
		fatal(err.Error())
	}
}
func runStatusline(link []string) { hooks.RunStatusline(link...) }

func serve(args []string) error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	if len(args) > 0 {
		return fmt.Errorf("serve takes no arguments; edit %s instead", cfg.Path())
	}
	// The desktop apps start sailboat detached, where Windows has no shell to
	// send its log to a file: they name the file instead.
	if path := os.Getenv("RCLD_LOG_FILE"); path != "" {
		if f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
			log.SetOutput(f)
		}
	}
	// No agent is needed to start: the app pairs, shows what is installed
	// (agent.list) and runs the agents that are. A session of one that is
	// missing says so when it starts.
	if _, err := cfg.Claude(); err != nil {
		log.Printf("claude not found in PATH: Claude Code sessions will not start until it is installed (or claudePath is set in %s)", cfg.Path())
	}
	if err := ipc.Call(cfg.SocketPath(), time.Second, ipc.Request{Op: ipc.OpInfo}, nil); err == nil {
		return errors.New("another sailboat is already running")
	}
	st, err := store.Open(cfg.StatePath())
	if err != nil {
		return err
	}
	kp, err := secure.LoadOrCreateKey(cfg.KeyPath())
	if err != nil {
		return err
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	if real, err := filepath.EvalSymlinks(self); err == nil {
		self = real
	}

	loaded := plugins.Load(filepath.Join(cfg.DataDir(), "plugins"))
	agents.RegisterPlugins(loaded)
	hub := &api.Hub{
		Plugins: loaded,
		Key:     kp, Pairer: secure.NewPairer(), Store: st, Version: version,
		ClaudeVersion: claudeVersion(cfg), ProjectsDir: cfg.ProjectsDir, WebDir: os.Getenv("RCLD_WEB_DIR"),
		PreviewLimitMB: cfg.PreviewLimitMB,
	}
	if p, err := push.New(cfg.APNs); err != nil {
		log.Printf("push notifications disabled: %v", err)
	} else if p != nil {
		hub.Push = p
		log.Printf("push notifications enabled (APNs, topic %s)", cfg.APNs.BundleID)
	}
	mgr := session.New(cfg, st, self, hub)
	hub.SetManager(mgr)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	// The port may be open to the internet (tunnel.lan, tunnel.external):
	// a connection must send its request quickly, in a small header, and
	// an idle one is closed.
	srv := &http.Server{
		Handler: hub.Handler(), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: time.Minute,
		MaxHeaderBytes: 32 << 10, ConnState: hub.ConnState,
	}
	hub.SetTunnelMode(cfg.Tunnel.Mode)
	nw := &network{ctx: ctx, stop: stop, cfg: cfg, srv: srv, onMode: hub.SetTunnelMode}
	nw.clearURL = func(r string) { hub.SetPublicEndpoint("", r) }
	nw.onDirect = func(addrs []string) {
		hub.SetDirect(addrs)
		if len(addrs) > 0 {
			log.Printf("direct: reachable at %s", strings.Join(addrs, ", "))
		}
	}
	nw.onURL = func(tunnelCtx context.Context, r, u string) {
		hub.SetPublicEndpoint(u, r)
		if r != "" && u != "" {
			go func() {
				c, cancel := context.WithTimeout(tunnelCtx, 20*time.Second)
				defer cancel()
				if err := rendezvous.Publish(c, r, hub.ServerID(), secure.RendezvousSecret(kp), u); err != nil {
					log.Printf("rendezvous: %v", err)
				} else {
					log.Printf("rendezvous: published %s", u)
				}
			}()
		}
		if len(st.Devices()) == 0 {
			fmt.Println()
			fmt.Println("No devices are paired yet. Scan this with the remote-cl app:")
			if p, err := hub.NewPairing(0, 1); err == nil {
				printPairing(p)
			}
		}
	}
	if err := nw.listen(cfg.BindAddr()); err != nil {
		return err
	}
	log.Printf("sailboat %s listening on %s (server id %s, tunnel %s)", version, cfg.BindAddr(), hub.ServerID(), cfg.Tunnel.Mode)

	go mgr.RunCleanup(ctx)
	// What a session in a container may ask: its hooks, no more. Each
	// request proves itself with its session's token.
	containerHooks := func(ctx context.Context, req ipc.Request) (any, error) {
		switch req.Op {
		case ipc.OpHook, ipc.OpStatus:
			return mgr.HandleHook(ctx, req)
		case ipc.OpMCP:
			return mgr.HandleMCP(req)
		case ipc.OpSail:
			return mgr.HandleSail(req)
		}
		return nil, fmt.Errorf("unknown op %q", req.Op)
	}
	mgr.Version = version
	if runtime.GOOS != "linux" {
		// Docker runs a Linux virtual machine here: its containers share
		// neither this machine's sockets (they reach this port on it
		// instead) nor its executables.
		if port, err := ipc.ServeTCP(ctx, "127.0.0.1:0", containerHooks); err != nil {
			log.Printf("hook port: %v", err)
		} else {
			mgr.SetForeign(port, true)
		}
	}
	go mgr.StopContainers()
	go func() {
		if err := ipc.Serve(ctx, cfg.HookSocketPath(), containerHooks); err != nil {
			log.Printf("hook socket: %v", err)
		}
	}()
	go mgr.RunJobs(ctx)
	nw.startTunnel()
	go func() {
		err := ipc.Serve(ctx, cfg.SocketPath(), func(ctx context.Context, req ipc.Request) (any, error) {
			return control(ctx, req, nw, hub, mgr)
		})
		if err != nil {
			log.Printf("control socket: %v", err)
			stop()
		}
	}()

	<-ctx.Done()
	log.Printf("shutting down")
	sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = srv.Shutdown(sctx)
	mgr.Shutdown()
	return nil
}

// pairing is what OpPair returns.
type pairing = proto.Pairing

type statusInfo struct {
	Version   string `json:"version"`
	ServerID  string `json:"serverId"`
	PublicURL string `json:"publicUrl"`
	// Direct are the addresses on the server's own network (LAN option).
	Direct []string `json:"direct,omitempty"`
	// External is the address told for the router's port forward.
	External string `json:"external,omitempty"`
	Listen   string `json:"listen"`
	Tunnel   string `json:"tunnel"`
	Sessions []struct {
		ID, Title, State, Cwd string
	} `json:"sessions"`
	Devices int `json:"devices"`
}

func control(ctx context.Context, req ipc.Request, nw *network, hub *api.Hub, mgr *session.Manager) (any, error) {
	switch req.Op {
	case ipc.OpHook, ipc.OpStatus:
		return mgr.HandleHook(ctx, req)
	case ipc.OpMCP:
		return mgr.HandleMCP(req)
	case ipc.OpSail:
		return mgr.HandleSail(req)
	case ipc.OpPair:
		ttl, uses := secure.PairingTTL, 1
		if req.Arg != "" {
			// "ttl,uses", from sailboat pair -ttl/-uses.
			var t string
			if _, err := fmt.Sscanf(strings.Replace(req.Arg, ",", " ", 1), "%s %d", &t, &uses); err != nil {
				return nil, fmt.Errorf("bad pairing options %q", req.Arg)
			}
			d, err := time.ParseDuration(t)
			if err != nil || d <= 0 || d > 24*time.Hour || uses < 1 || uses > 20 {
				return nil, errors.New("pairing codes may last up to 24h and pair up to 20 devices")
			}
			ttl = d
		}
		return hub.NewPairing(ttl, uses)
	case ipc.OpDevices:
		return hub.Store.Devices(), nil
	case ipc.OpRevoke:
		if err := hub.Store.DeleteDevice(req.Arg); err != nil {
			return nil, fmt.Errorf("no device %q", req.Arg)
		}
		hub.DisconnectDevice(req.Arg)
		return struct{}{}, nil
	case ipc.OpReload:
		return struct{}{}, nw.reload()
	case ipc.OpInfo:
		listen, mode := nw.addr()
		s := statusInfo{Version: version, ServerID: hub.ServerID(), PublicURL: hub.PublicURL(), Direct: hub.Direct(), External: nw.external(), Listen: listen, Tunnel: mode, Devices: len(hub.Store.Devices())}
		for _, x := range mgr.List(protoListAll) {
			if x.State != "exited" {
				s.Sessions = append(s.Sessions, struct{ ID, Title, State, Cwd string }{x.ID, x.Title, x.State, x.Cwd})
			}
		}
		return s, nil
	}
	return nil, fmt.Errorf("unknown op %q", req.Op)
}

func claudeVersion(cfg *config.Config) string {
	path, err := cfg.Claude()
	if err != nil {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, path, "--version").Output()
	if err != nil {
		return ""
	}
	v, _, _ := strings.Cut(strings.TrimSpace(string(out)), " ")
	return v
}
