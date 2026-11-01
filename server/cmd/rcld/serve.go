package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"remotecl/server/internal/api"
	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/push"
	"remotecl/server/internal/rendezvous"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
	"remotecl/server/internal/tunnel"
)

func runHook(event string) { hooks.RunHook(event) }
func runStatusline()       { hooks.RunStatusline() }

func serve(args []string) error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	if len(args) > 0 {
		return fmt.Errorf("serve takes no arguments; edit %s instead", cfg.Path())
	}
	if _, err := cfg.Claude(); err != nil {
		return fmt.Errorf("claude not found in PATH (install Claude Code, or set claudePath in %s)", cfg.Path())
	}
	if err := ipc.Call(cfg.SocketPath(), time.Second, ipc.Request{Op: ipc.OpInfo}, nil); err == nil {
		return errors.New("another rcld is already running")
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

	hub := &api.Hub{
		Key: kp, Pairer: secure.NewPairer(), Store: st, Version: version,
		ClaudeVersion: claudeVersion(cfg), ProjectsDir: cfg.ProjectsDir,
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

	go func() {
		err := ipc.Serve(ctx, cfg.SocketPath(), func(ctx context.Context, req ipc.Request) (any, error) {
			return control(ctx, req, cfg, hub, mgr)
		})
		if err != nil {
			log.Printf("control socket: %v", err)
			stop()
		}
	}()

	ln, err := net.Listen("tcp", cfg.ListenAddr)
	if err != nil {
		return err
	}
	srv := &http.Server{Handler: hub.Handler(), ReadHeaderTimeout: 10 * time.Second}
	go func() {
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Printf("http: %v", err)
			stop()
		}
	}()
	log.Printf("rcld %s listening on %s (server id %s, tunnel %s)", version, cfg.ListenAddr, hub.ServerID(), cfg.Tunnel.Mode)

	go mgr.RunCleanup(ctx)
	go mgr.RunJobs(ctx)
	go func() {
		err := tunnel.Run(ctx, cfg, func(u string) {
			hub.SetPublicURL(u)
			if cfg.Rendezvous.URL != "" {
				go func() {
					c, cancel := context.WithTimeout(ctx, 20*time.Second)
					defer cancel()
					if err := rendezvous.Publish(c, cfg.Rendezvous.URL, hub.ServerID(), secure.RendezvousSecret(kp), u); err != nil {
						log.Printf("rendezvous: %v", err)
					} else {
						log.Printf("rendezvous: published %s", u)
					}
				}()
			}
			if len(st.Devices()) == 0 {
				fmt.Println()
				fmt.Println("No devices are paired yet. Scan this with the remote-cl app:")
				printPairing(newPairing(cfg, hub))
			}
		})
		if err != nil {
			log.Printf("tunnel: %v", err)
			log.Printf("tunnel: clients can only reach %s", cfg.ListenAddr)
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
type pairing struct {
	URI     string    `json:"uri"`
	Code    string    `json:"code"`
	URL     string    `json:"url"`
	Expires time.Time `json:"expires"`
}

func newPairing(cfg *config.Config, hub *api.Hub) pairing {
	return newPairingFor(cfg, hub, secure.PairingTTL, 1)
}

func newPairingFor(cfg *config.Config, hub *api.Hub, ttl time.Duration, uses int) pairing {
	code, exp := hub.Pairer.NewCodeFor(ttl, uses)
	u := secure.PairURI{
		URL: hub.PublicURL(), PublicKey: hub.Key.Public, Code: code, Name: hub.Name(),
		ServerID: hub.ServerID(), Rendezvous: cfg.Rendezvous.URL,
	}
	return pairing{URI: u.String(), Code: code, URL: u.URL, Expires: exp}
}

type statusInfo struct {
	Version   string `json:"version"`
	ServerID  string `json:"serverId"`
	PublicURL string `json:"publicUrl"`
	Listen    string `json:"listen"`
	Tunnel    string `json:"tunnel"`
	Sessions  []struct {
		ID, Title, State, Cwd string
	} `json:"sessions"`
	Devices int `json:"devices"`
}

func control(ctx context.Context, req ipc.Request, cfg *config.Config, hub *api.Hub, mgr *session.Manager) (any, error) {
	switch req.Op {
	case ipc.OpHook, ipc.OpStatus:
		return mgr.HandleHook(ctx, req)
	case ipc.OpPair:
		if hub.PublicURL() == "" {
			return nil, errors.New("the tunnel has no public URL yet; try again in a few seconds")
		}
		ttl, uses := secure.PairingTTL, 1
		if req.Arg != "" {
			// "ttl,uses", from rcld pair -ttl/-uses.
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
		return newPairingFor(cfg, hub, ttl, uses), nil
	case ipc.OpDevices:
		return hub.Store.Devices(), nil
	case ipc.OpRevoke:
		if err := hub.Store.DeleteDevice(req.Arg); err != nil {
			return nil, fmt.Errorf("no device %q", req.Arg)
		}
		hub.DisconnectDevice(req.Arg)
		return struct{}{}, nil
	case ipc.OpInfo:
		s := statusInfo{Version: version, ServerID: hub.ServerID(), PublicURL: hub.PublicURL(), Listen: cfg.ListenAddr, Tunnel: cfg.Tunnel.Mode, Devices: len(hub.Store.Devices())}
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
