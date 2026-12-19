package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"remotecl/server/internal/agents"
	"text/tabwriter"
	"time"

	"github.com/mdp/qrterminal/v3"

	"remotecl/server/internal/config"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
	"remotecl/server/internal/store"
)

var protoListAll = proto.SessionListParams{Archived: true}

func socket() (string, error) {
	cfg, err := config.Load()
	if err != nil {
		return "", err
	}
	return cfg.SocketPath(), nil
}

func call(op, arg string, out any) error {
	sock, err := socket()
	if err != nil {
		return err
	}
	err = ipc.Call(sock, 10*time.Second, ipc.Request{Op: op, Arg: arg}, out)
	if errors.Is(err, ipc.ErrNotRunning) {
		return errors.New("sailboat is not running (start it with: sailboat serve, or systemctl --user start sailboat)")
	}
	return err
}

func pair(args []string) error {
	fs := flag.NewFlagSet("pair", flag.ExitOnError)
	ttl := fs.Duration("ttl", secure.PairingTTL, "how long the code stays valid (max 24h)")
	uses := fs.Int("uses", 1, "how many devices the code may pair (max 20)")
	link := fs.Bool("link", false, "print only the rcl:// link (for the app's local server)")
	fs.Parse(args)
	arg := ""
	if *ttl != secure.PairingTTL || *uses != 1 {
		arg = fmt.Sprintf("%s,%d", *ttl, *uses)
	}
	var p pairing
	if err := call(ipc.OpPair, arg, &p); err != nil {
		return err
	}
	if *link {
		fmt.Println(p.URI)
		return nil
	}
	printPairing(p)
	return nil
}

func printPairing(p pairing) {
	qrterminal.GenerateWithConfig(p.URI, qrterminal.Config{
		Level: qrterminal.L, Writer: os.Stdout, HalfBlocks: true,
		BlackChar: qrterminal.BLACK_BLACK, WhiteChar: qrterminal.WHITE_WHITE,
		BlackWhiteChar: qrterminal.BLACK_WHITE, WhiteBlackChar: qrterminal.WHITE_BLACK, QuietZone: 2,
	})
	fmt.Printf("\nOr paste this link into the app:\n%s\n\n", p.URI)
	fmt.Printf("Server URL: %s\nCode %s expires at %s.\n", p.URL, p.Code, p.Expires.Format("15:04:05"))
}

func devices(args []string) error {
	if len(args) == 2 && args[0] == "revoke" {
		if err := call(ipc.OpRevoke, args[1], nil); err != nil {
			return err
		}
		fmt.Println("revoked", args[1])
		return nil
	}
	if len(args) != 0 {
		return errors.New("usage: sailboat devices [revoke ID]")
	}
	var ds []store.Device
	if err := call(ipc.OpDevices, "", &ds); err != nil {
		return err
	}
	if len(ds) == 0 {
		fmt.Println("No paired devices. Pair one with: sailboat pair")
		return nil
	}
	w := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "ID\tNAME\tPAIRED\tLAST SEEN\tPUSH")
	for _, d := range ds {
		push := ""
		if d.APNsToken != "" {
			push = "yes"
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\n", d.ID, d.Name, d.CreatedAt.Format(time.DateOnly), d.LastSeen.Format(time.DateTime), push)
	}
	return w.Flush()
}

func status() error {
	var s statusInfo
	if err := call(ipc.OpInfo, "", &s); err != nil {
		return err
	}
	fmt.Printf("sailboat %s, server id %s\n", s.Version, s.ServerID)
	fmt.Printf("listening on %s, tunnel %s, public URL %s\n", s.Listen, s.Tunnel, orNone(s.PublicURL))
	if len(s.Direct) > 0 {
		fmt.Printf("direct (this network, outside): %s\n", strings.Join(s.Direct, ", "))
	}
	if s.External != "" {
		fmt.Printf("external: %s (router port forward)\n", s.External)
	}
	fmt.Printf("%d paired device(s), %d running session(s)\n", s.Devices, len(s.Sessions))
	for _, x := range s.Sessions {
		fmt.Printf("  %s  %-8s %s  (%s)\n", x.ID[:8], x.State, x.Title, x.Cwd)
	}
	return nil
}

func orNone(s string) string {
	if s == "" {
		return "(none yet)"
	}
	return s
}

func doctor() error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	ok := true
	check := func(good bool, what, detail string) {
		mark := "✓"
		if !good {
			mark, ok = "✗", false
		}
		fmt.Printf("%s %s", mark, what)
		if detail != "" {
			fmt.Printf(" — %s", detail)
		}
		fmt.Println()
	}
	fmt.Printf("config: %s\ndata:   %s\n\n", cfg.Path(), cfg.DataDir())

	// Any one agent will do: Claude Code is not required.
	var installed []string
	for _, a := range agents.Catalog {
		if a.ID != agents.Claude && a.Path() != "" {
			installed = append(installed, a.Name)
		}
	}
	claude, err := cfg.Claude()
	switch {
	case err == nil:
		check(true, "claude is installed", claude)
	case len(installed) > 0:
		fmt.Println("  -  claude is not installed (Claude Code sessions will not start)")
	}
	if len(installed) > 0 {
		check(true, "other agents installed", strings.Join(installed, ", "))
	}
	if err != nil && len(installed) == 0 {
		check(false, "a coding agent is installed", "install Claude Code, Codex or another agent")
	}
	if err == nil {
		v := claudeVersion(cfg)
		check(v != "", "claude runs", "version "+v)
		home, _ := os.UserHomeDir()
		_, e1 := os.Stat(filepath.Join(home, ".claude", ".credentials.json"))
		_, e2 := os.Stat(filepath.Join(home, ".claude.json"))
		check(e1 == nil || e2 == nil || os.Getenv("ANTHROPIC_API_KEY") != "", "claude has been set up",
			"if sessions ask you to log in, run claude once here and log in")
	}
	_, gitErr := exec.LookPath("git")
	check(gitErr == nil, "git is installed", "needed for cloning projects")

	switch cfg.Tunnel.Mode {
	case config.TunnelQuick, config.TunnelNamed:
		cf, err := cfg.Cloudflared()
		detail := cf
		if err != nil {
			detail = "run: sailboat install-cloudflared"
		}
		check(err == nil, "cloudflared is available ("+cfg.Tunnel.Mode+" tunnel)", detail)
		if cfg.Tunnel.Mode == config.TunnelNamed {
			check(cfg.Tunnel.Token != "" && cfg.Tunnel.Hostname != "", "named tunnel is configured", "tunnel.token and tunnel.hostname")
		} else {
			fmt.Println("  note: a quick tunnel gets a new URL on every restart and some networks block trycloudflare.com;")
			fmt.Println("        for your own domain, run: sailboat tunnel named -hostname rcl.example.com")
		}
	case config.TunnelDirect:
		check(true, "direct mode", "clients connect to "+cfg.Tunnel.Hostname)
	default:
		check(true, "no tunnel", "reachable on "+cfg.ListenAddr+" only")
	}
	if cfg.APNs.Enabled() {
		fmt.Println("✓ push notifications — APNs configured")
	} else {
		fmt.Println("· push notifications — not configured (optional, see docs/SETUP.md)")
	}

	var s statusInfo
	err = ipc.Call(cfg.SocketPath(), time.Second, ipc.Request{Op: ipc.OpInfo}, &s)
	check(err == nil, "sailboat is running", map[bool]string{true: "", false: "start it with: sailboat serve"}[err == nil])
	if err == nil && cfg.Tunnel.Mode == config.TunnelNamed && s.PublicURL != "" {
		err := probe(s.PublicURL, s.ServerID)
		detail := s.PublicURL
		if err != nil {
			detail = fmt.Sprintf("%v; its service in the Cloudflare dashboard should be http://%s", err, serviceAddr(cfg))
		}
		check(err == nil, "the public hostname reaches this server", detail)
	}
	if !ok {
		return errors.New("some checks failed")
	}
	return nil
}

const unit = `[Unit]
Description=Sailboat server for Halyard
After=network-online.target
Wants=network-online.target

[Service]
%sExecStart=%s serve
Restart=on-failure
RestartSec=5
Environment=PATH=%s

[Install]
WantedBy=%s
`

// service writes a systemd unit: a user unit by default, or with
// --system a system unit that runs sailboat as the current user (for hosts
// without a user session bus, such as a root shell on a server).
func service(args []string) error {
	system := len(args) == 2 && args[1] == "--system"
	if len(args) < 1 || args[0] != "install" || (len(args) == 2 && !system) || len(args) > 2 {
		return errors.New("usage: sailboat service install [--system]")
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	self, _ = filepath.EvalSymlinks(self)
	if runtime.GOOS == "windows" {
		if system {
			return errors.New("on Windows, sailboat service install registers a task for this user; there is no --system")
		}
		return installWindowsTask(self)
	}
	user := os.Getenv("USER")
	if user == "" {
		user = "root"
	}
	// claude and its tools need the user's PATH, not systemd's minimal one.
	path := os.Getenv("PATH")
	if system {
		home, _ := os.UserHomeDir()
		dest := "/etc/systemd/system/sailboat.service"
		header := fmt.Sprintf("User=%s\nEnvironment=HOME=%s\n", user, home)
		if err := os.WriteFile(dest, []byte(fmt.Sprintf(unit, header, self, path, "multi-user.target")), 0o644); err != nil {
			return fmt.Errorf("%w (system units need root)", err)
		}
		fmt.Printf("wrote %s\n\nStart it now and on every boot:\n  systemctl daemon-reload\n  systemctl enable --now sailboat\n\nThen pair a device:\n  sailboat pair\n", dest)
		return nil
	}
	dir := filepath.Join(os.Getenv("HOME"), ".config", "systemd", "user")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	dest := filepath.Join(dir, "sailboat.service")
	if err := os.WriteFile(dest, []byte(fmt.Sprintf(unit, "", self, path, "default.target")), 0o644); err != nil {
		return err
	}
	fmt.Printf("wrote %s\n\nStart it now and on every boot:\n  systemctl --user daemon-reload\n  systemctl --user enable --now sailboat\n  loginctl enable-linger %s   # keep it running while you are logged out\n\nThen pair a device:\n  sailboat pair\n", dest, user)
	return nil
}

func installCloudflared() error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	arch := runtime.GOARCH
	switch arch {
	case "amd64", "arm64", "arm", "386":
	default:
		return fmt.Errorf("no cloudflared build for %s; install it yourself", arch)
	}
	url := "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-" + arch
	name := "cloudflared"
	if runtime.GOOS == "windows" {
		url = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-" + arch + ".exe"
		name += ".exe"
	}
	dir := filepath.Join(cfg.DataDir(), "bin")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	fmt.Println("downloading", url)
	resp, err := http.Get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("download: %s", resp.Status)
	}
	tmp, err := os.CreateTemp(dir, ".cloudflared-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := io.Copy(tmp, resp.Body); err != nil {
		tmp.Close()
		return err
	}
	tmp.Chmod(0o755)
	tmp.Close()
	dest := filepath.Join(dir, name)
	if err := os.Rename(tmp.Name(), dest); err != nil {
		return err
	}
	out, _ := exec.Command(dest, "--version").Output()
	fmt.Printf("installed %s (%s)\n", dest, strings.TrimSpace(string(out)))
	return nil
}
