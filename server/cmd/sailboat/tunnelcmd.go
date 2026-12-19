package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/lan"
	"remotecl/server/internal/tunnel"
)

const tunnelUsage = `Usage:
  sailboat tunnel                          show how devices reach this server
  sailboat tunnel named -hostname rcl.example.com [-token eyJ...] [-protocol http2]
                                           use your own domain through a Cloudflare tunnel
  sailboat tunnel quick [-protocol http2]  use a *.trycloudflare.com address (changes on restart)
  sailboat tunnel lan on|off               also accept devices on this network directly (with quick or named)
  sailboat tunnel external host:port|off   also accept devices from outside through a router's port forward
                                           (e.g. my.example.org:7878; with quick or named)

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
	if args[0] == "lan" {
		return lanCmd(cfg, args[1:])
	}
	if args[0] == "external" {
		return externalCmd(cfg, args[1:])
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

	t := cfg.Tunnel // the LAN option stays as it is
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

// lanCmd turns the direct LAN address beside the tunnel on or off, and
// applies it to the running server without a restart.
func lanCmd(cfg *config.Config, args []string) error {
	if len(args) != 1 || (args[0] != "on" && args[0] != "off") {
		return fmt.Errorf("usage: sailboat tunnel lan on|off\n\n%s", tunnelUsage)
	}
	on := args[0] == "on"
	if on && cfg.Tunnel.Mode != config.TunnelQuick && cfg.Tunnel.Mode != config.TunnelNamed {
		return fmt.Errorf("the LAN address goes with a quick or named tunnel (this one is %q); set one first: sailboat tunnel quick", cfg.Tunnel.Mode)
	}
	cfg.Tunnel.LAN = on
	if err := cfg.Save(); err != nil {
		return err
	}
	fmt.Printf("saved to %s\n", cfg.Path())
	err := call(ipc.OpReload, "", nil)
	if errors.Is(err, ipc.ErrNotRunning) || (err != nil && strings.Contains(err.Error(), "not running")) {
		fmt.Println("sailboat is not running; it applies with the next start.")
		return nil
	}
	if err != nil {
		return fmt.Errorf("applying it: %w", err)
	}
	var s statusInfo
	if err := call(ipc.OpInfo, "", &s); err != nil {
		return err
	}
	if on {
		fmt.Printf("applied. Devices on this network connect directly at: %s\n", orNone(strings.Join(s.Direct, ", ")))
	} else {
		fmt.Println("applied. Devices connect through the tunnel only.")
	}
	return nil
}

// externalCmd sets the address a router's port forward gives this server
// (or turns it off), and applies it to the running server without a
// restart: the tunnel and the connections stay as they are.
func externalCmd(cfg *config.Config, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("usage: sailboat tunnel external host:port|off\n\n%s", tunnelUsage)
	}
	addr := ""
	if args[0] != "off" {
		var err error
		if addr, err = config.ParseExternal(args[0]); err != nil {
			return err
		}
		if cfg.Tunnel.Mode != config.TunnelQuick && cfg.Tunnel.Mode != config.TunnelNamed {
			return fmt.Errorf("the external address goes with a quick or named tunnel (this one is %q); set one first: sailboat tunnel quick", cfg.Tunnel.Mode)
		}
	}
	cfg.Tunnel.External = addr
	if err := cfg.Save(); err != nil {
		return err
	}
	fmt.Printf("saved to %s\n", cfg.Path())
	err := call(ipc.OpReload, "", nil)
	if errors.Is(err, ipc.ErrNotRunning) || (err != nil && strings.Contains(err.Error(), "not running")) {
		fmt.Println("sailboat is not running; it applies with the next start.")
		if addr != "" {
			printExternalHelp(cfg, addr)
		}
		return nil
	}
	if err != nil {
		return fmt.Errorf("applying it: %w", err)
	}
	if addr == "" {
		fmt.Println("applied. The external address is no longer told to devices.")
		return nil
	}
	fmt.Printf("applied. Your devices try %s beside the other ways.\n", addr)
	printExternalHelp(cfg, addr)
	return nil
}

// printExternalHelp says what the router must do for addr to work, and
// what to check.
func printExternalHelp(cfg *config.Config, addr string) {
	host, outer, _ := net.SplitHostPort(addr)
	fmt.Printf(`
This only tells the apps the address. The router must forward it:
  TCP port %s on the router's internet side -> this computer, port %s
  (this computer's address on your network: %s)
Check:
  - from outside your network (phone on mobile data, not Wi-Fi):
      curl http://%s/healthz     (answers {"ok":true})
  - the forward targets a fixed address for this computer (a DHCP reservation)
  - the router's own address is a public one: a modem or ISP that shares one
    address between customers (CGNAT) cannot forward ports
  - the traffic is plain http, protected by the end-to-end encryption of the
    handshake; only paired devices get past it
`, outer, cfg.Port(), orNone(strings.Join(lanHosts(), ", ")), addr)
	for _, w := range externalWarnings(host, net.LookupHost) {
		fmt.Println("warning:", w)
	}
}

// lanHosts are this computer's LAN addresses, for the forward's target.
func lanHosts() []string {
	var out []string
	for _, a := range lan.Addresses(lan.Interfaces(), "0") {
		h, _, _ := net.SplitHostPort(a)
		out = append(out, h)
	}
	return out
}

// externalWarnings are what is wrong with a host that cannot work from
// outside: it does not resolve, or it is (or resolves to) an address that
// is private or the carrier-grade NAT range, which only reaches the
// router's own network.
func externalWarnings(host string, lookup func(string) ([]string, error)) []string {
	addrs := []string{host}
	if _, err := netip.ParseAddr(host); err != nil {
		var err error
		if addrs, err = lookup(host); err != nil || len(addrs) == 0 {
			return []string{fmt.Sprintf("%s does not resolve to an address (yet): check the DNS or dynamic DNS record", host)}
		}
	}
	var out []string
	for _, s := range addrs {
		a, err := netip.ParseAddr(s)
		if err != nil {
			continue
		}
		a = a.Unmap()
		if a.IsPrivate() || a.IsLinkLocalUnicast() || netip.MustParsePrefix("100.64.0.0/10").Contains(a) {
			out = append(out, fmt.Sprintf("%s is %s, a private or carrier-grade NAT address: it is not reachable from the internet", host, a))
		}
	}
	return out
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
func serviceAddr(cfg *config.Config) string { return cfg.ServiceAddr() }

func showTunnel(cfg *config.Config) error {
	t := cfg.Tunnel
	proto := t.Protocol
	if proto == "" {
		proto = "auto"
	}
	fmt.Printf("mode: %s\n", t.Mode)
	if cfg.LANEnabled() {
		fmt.Println("lan: on (direct on this network, beside the tunnel)")
	} else {
		fmt.Println("lan: off")
	}
	if x := cfg.ExternalAddr(); x != "" {
		fmt.Printf("external: %s (the router forwards its port to this computer's port %s)\n", x, cfg.Port())
	} else {
		fmt.Println("external: off")
	}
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
	if cfg.LANEnabled() || cfg.ExternalAddr() != "" {
		fmt.Printf("direct addresses: %s\n", orNone(strings.Join(s.Direct, ", ")))
	}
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
