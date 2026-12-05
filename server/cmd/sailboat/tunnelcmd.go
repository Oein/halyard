package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/tunnel"
)

const tunnelUsage = `Usage:
  sailboat tunnel                          show how devices reach this server
  sailboat tunnel named -hostname rcl.example.com [-token eyJ...] [-protocol http2]
                                           use your own domain through a Cloudflare tunnel
  sailboat tunnel quick [-protocol http2]  use a *.trycloudflare.com address (changes on restart)

-token takes the token, or the whole "cloudflared service install eyJ..."
line the Cloudflare dashboard shows; without it, the token saved before is
kept, or else read from standard input. -protocol is quic, http2 or auto (cloudflared's choice);
http2 runs over TCP 443 and holds up on networks that drop UDP.
`

// tunnelCmd shows or changes the tunnel in the config file, and applies a
// change to the running server.
func tunnelCmd(args []string) error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	if len(args) == 0 {
		return showTunnel(cfg)
	}
	mode, rest := args[0], args[1:]
	fs := flag.NewFlagSet("tunnel "+mode, flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(os.Stderr, tunnelUsage) }
	protocol := fs.String("protocol", "", "quic, http2 or auto")
	var hostname, token *string
	switch mode {
	case config.TunnelNamed:
		hostname = fs.String("hostname", "", "the public hostname routed to the tunnel")
		token = fs.String("token", "", "the tunnel token")
	case config.TunnelQuick:
	case "help", "-h", "--help":
		fmt.Print(tunnelUsage)
		return nil
	default:
		return fmt.Errorf("unknown tunnel mode %q\n\n%s", mode, tunnelUsage)
	}
	if err := fs.Parse(rest); err != nil {
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected %q\n\n%s", fs.Arg(0), tunnelUsage)
	}

	t := cfg.Tunnel
	t.Mode = mode
	switch *protocol {
	case "":
	case "auto":
		t.Protocol = ""
	case config.ProtocolQUIC, config.ProtocolHTTP2:
		t.Protocol = *protocol
	default:
		return fmt.Errorf("-protocol is quic, http2 or auto, not %q", *protocol)
	}
	if mode == config.TunnelNamed {
		h := *hostname
		if h == "" {
			h = t.Hostname
		}
		if h == "" {
			return errors.New("give the tunnel's public hostname: sailboat tunnel named -hostname rcl.example.com")
		}
		if t.Hostname, err = tunnel.Hostname(h); err != nil {
			return err
		}
		tok := *token
		if tok == "" {
			tok = t.Token // the tunnel set up before
		}
		if tok == "" {
			if tok, err = readToken(cfg); err != nil {
				return err
			}
		}
		if t.Token, err = tunnel.ParseToken(tok); err != nil {
			return err
		}
	}
	if _, err := cfg.Cloudflared(); err != nil {
		return fmt.Errorf("%w (or run: sailboat install-cloudflared)", err)
	}
	cfg.Tunnel = t
	if err := cfg.Save(); err != nil {
		return err
	}
	fmt.Printf("saved to %s\n", cfg.Path())

	err = call(ipc.OpReload, "", nil)
	if errors.Is(err, ipc.ErrNotRunning) || (err != nil && strings.Contains(err.Error(), "not running")) {
		fmt.Println("sailboat is not running; the tunnel starts with it.")
		return nil
	}
	if err != nil {
		return fmt.Errorf("applying it: %w", err)
	}
	if mode == config.TunnelQuick {
		fmt.Println("applied. Paired devices find the new address through rendezvous, or pair them again.")
		return nil
	}
	var s statusInfo
	if err := call(ipc.OpInfo, "", &s); err != nil {
		return err
	}
	return verifyPublic(cfg, "https://"+t.Hostname, s.ServerID)
}

func readToken(cfg *config.Config) (string, error) {
	fmt.Println("In the Cloudflare dashboard: Zero Trust → Networks → Tunnels → Create a tunnel (Cloudflared).")
	fmt.Printf("Give it a public hostname whose service is http://%s.\n", serviceAddr(cfg))
	fmt.Print("Paste the token, or the install command that contains it: ")
	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if strings.TrimSpace(line) == "" {
		if err == nil {
			err = errors.New("no token given")
		}
		return "", err
	}
	return line, nil
}

// serviceAddr is the address a tunnel's public hostname should point at.
func serviceAddr(cfg *config.Config) string {
	if rest, ok := strings.CutPrefix(cfg.ListenAddr, "0.0.0.0:"); ok {
		return "127.0.0.1:" + rest
	}
	return cfg.ListenAddr
}

func showTunnel(cfg *config.Config) error {
	t := cfg.Tunnel
	proto := t.Protocol
	if proto == "" {
		proto = "auto"
	}
	fmt.Printf("mode: %s\n", t.Mode)
	switch t.Mode {
	case config.TunnelNamed:
		fmt.Printf("hostname: %s\nprotocol: %s\nservice to route it to: http://%s\n", t.Hostname, proto, serviceAddr(cfg))
	case config.TunnelQuick:
		fmt.Printf("protocol: %s\n", proto)
	case config.TunnelDirect:
		fmt.Printf("clients connect to: %s\n", t.Hostname)
	}
	var s statusInfo
	if err := call(ipc.OpInfo, "", &s); err != nil {
		fmt.Println("sailboat is not running")
		return nil
	}
	fmt.Printf("public URL: %s\n", orNone(s.PublicURL))
	if t.Mode == config.TunnelNamed && s.PublicURL != "" {
		return verifyPublic(cfg, s.PublicURL, s.ServerID)
	}
	return nil
}

// verifyPublic waits until url serves this server, which takes a few
// seconds after cloudflared starts, and explains what is wrong if it does
// not.
func verifyPublic(cfg *config.Config, url, serverID string) error {
	fmt.Printf("checking %s … ", url)
	deadline := time.Now().Add(30 * time.Second)
	var err error
	for {
		if err = probe(url, serverID); err == nil {
			fmt.Println("reaches this server.")
			return nil
		}
		if time.Now().After(deadline) {
			break
		}
		time.Sleep(2 * time.Second)
	}
	fmt.Println("not yet.")
	return fmt.Errorf("%v\n  The public hostname's service in the Cloudflare dashboard should be http://%s, "+
		"and no Access policy may cover it. cloudflared's own errors are in sailboat's log.\n"+
		"  sailboat keeps the tunnel running; check again with: sailboat tunnel", err, serviceAddr(cfg))
}

// probe asks url's /healthz which server answers it.
func probe(url, serverID string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(url, "/")+"/healthz", nil)
	if err != nil {
		return err
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("it answered %s", res.Status)
	}
	var h struct {
		ServerID string `json:"serverId"`
	}
	if err := json.NewDecoder(res.Body).Decode(&h); err != nil || h.ServerID == "" {
		return errors.New("something other than sailboat answers it")
	}
	if h.ServerID != serverID {
		return fmt.Errorf("another sailboat (server id %s) answers it", h.ServerID)
	}
	return nil
}
