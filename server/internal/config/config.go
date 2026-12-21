// Package config loads sailboat's settings and resolves its on-disk locations.
package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// Tunnel modes.
const (
	TunnelQuick  = "quick"  // cloudflared quick tunnel (*.trycloudflare.com)
	TunnelNamed  = "named"  // cloudflared named tunnel with a fixed hostname
	TunnelDirect = "direct" // no tunnel, listen on ListenAddr directly
	TunnelNone   = "none"   // loopback only (development)
)

// Protocols cloudflared may use to reach Cloudflare; empty lets it choose
// (QUIC, falling back to HTTP/2 only when QUIC cannot connect at all).
const (
	ProtocolQUIC  = "quic"
	ProtocolHTTP2 = "http2"
)

type Config struct {
	claudeSeen atomic.Bool // Claude has found the executable before

	// ListenAddr is where the HTTP/WebSocket server listens. In every mode
	// but direct it should stay on loopback; the tunnel reaches it there.
	ListenAddr string `json:"listenAddr"`

	Tunnel Tunnel `json:"tunnel"`

	// ClaudePath is the claude executable; empty means look it up in PATH.
	ClaudePath string `json:"claudePath"`
	// ProjectsDir is where project.clone puts new repositories.
	ProjectsDir string `json:"projectsDir"`
	// ScratchRetentionDays is how long an exited scratch session's
	// directory is kept before it is deleted.
	ScratchRetentionDays int `json:"scratchRetentionDays"`
	// PermissionTimeoutSec is how long a PermissionRequest hook waits for a
	// client before handing the prompt back to the terminal UI; 0 waits
	// until someone answers (up to MaxPermissionWait).
	PermissionTimeoutSec int `json:"permissionTimeoutSec"`
	// AutoTrust answers Claude Code's "do you trust this folder" dialog
	// with yes. Registering a project already expresses that trust.
	AutoTrust bool `json:"autoTrust"`
	// PreviewLimitMB is the largest file, in MiB, the app opens in its own
	// preview; a larger one it offers to download instead. 0: no limit.
	PreviewLimitMB int `json:"previewLimitMB"`

	Rendezvous Rendezvous `json:"rendezvous"`
	APNs       APNs       `json:"apns"`
	// Docker tunes Docker mode, in which each session runs in a container
	// built from its project's Sailfile. The app turns the mode on and off.
	Docker Docker `json:"docker"`

	dataDir   string
	configDir string
}

type Tunnel struct {
	Mode string `json:"mode"`
	// CloudflaredPath is the cloudflared executable; empty means PATH, then
	// the copy install.sh puts in the data directory.
	CloudflaredPath string `json:"cloudflaredPath"`
	// Token is a named tunnel's token (cloudflared tunnel token <name>).
	Token string `json:"token"`
	// Hostname is the public hostname routed to a named tunnel, or the
	// address clients use in direct mode, e.g. "100.64.0.3:7878".
	Hostname string `json:"hostname"`
	// Protocol is how cloudflared connects to Cloudflare: quic, http2, or
	// empty for cloudflared's choice. http2 runs over TCP 443 and holds up
	// on networks that drop or throttle UDP.
	Protocol string `json:"protocol,omitempty"`
	// LAN also lets devices on this computer's network connect directly,
	// beside the tunnel (quick and named only; the other modes either have
	// no tunnel or already are the direct address). The server then listens
	// on every address, and the tunnel keeps reaching it on loopback.
	LAN bool `json:"lan,omitempty"`
	// External is an address ("host:port", e.g. "my.example.org:7878") that
	// reaches this server from outside through a port forward on the
	// router, told to the owner's devices as the LAN addresses are (quick
	// and named only). Empty means off. The outer port may differ from the
	// one the server listens on.
	External string `json:"external,omitempty"`
}

// ParseExternal checks an external address and returns it in its usual
// spelling: a host name or an IP address, and a port, without a scheme
// (an IPv6 address in brackets).
func ParseExternal(s string) (string, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return "", errors.New("empty address")
	}
	if strings.Contains(s, "://") || strings.ContainsAny(s, "/@ ?#") {
		return "", fmt.Errorf("%q: give host:port only, without http:// or a path", s)
	}
	host, port, err := net.SplitHostPort(s)
	if err != nil {
		return "", fmt.Errorf("%q is not host:port (an IPv6 address goes in brackets: [2001:db8::1]:7878)", s)
	}
	if n, err := strconv.Atoi(port); err != nil || n < 1 || n > 65535 || strconv.Itoa(n) != port {
		return "", fmt.Errorf("%q: the port must be 1-65535", port)
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		ip = ip.Unmap()
		if ip.IsUnspecified() || ip.IsLoopback() || ip.IsMulticast() || ip.Zone() != "" {
			return "", fmt.Errorf("%s cannot be reached from outside", host)
		}
		return net.JoinHostPort(ip.String(), port), nil
	}
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	if len(host) > 253 || host == "" {
		return "", fmt.Errorf("%q is not a host name", host)
	}
	for _, l := range strings.Split(host, ".") {
		if l == "" || len(l) > 63 || l[0] == '-' || l[len(l)-1] == '-' {
			return "", fmt.Errorf("%q is not a host name", host)
		}
		for _, r := range l {
			if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '-') {
				return "", fmt.Errorf("%q is not a host name", host)
			}
		}
	}
	return net.JoinHostPort(host, port), nil
}

// ExternalAddr is the external address, when it is on and valid: the
// option, in a mode where it applies. A value that does not parse is off.
func (c *Config) ExternalAddr() string {
	if c.Tunnel.External == "" || (c.Tunnel.Mode != TunnelQuick && c.Tunnel.Mode != TunnelNamed) {
		return ""
	}
	a, err := ParseExternal(c.Tunnel.External)
	if err != nil {
		return ""
	}
	return a
}

// LANEnabled says whether the direct LAN address is on: the option, in a
// mode where it applies.
func (c *Config) LANEnabled() bool {
	return c.Tunnel.LAN && (c.Tunnel.Mode == TunnelQuick || c.Tunnel.Mode == TunnelNamed)
}

// BindAddr is the address the HTTP server listens on: ListenAddr, or with
// the LAN or the external address on, the same port on every IPv4 address.
func (c *Config) BindAddr() string {
	if !c.LANEnabled() && c.ExternalAddr() == "" {
		return c.ListenAddr
	}
	_, port, err := net.SplitHostPort(c.ListenAddr)
	if err != nil {
		return c.ListenAddr
	}
	return net.JoinHostPort("0.0.0.0", port)
}

// ServiceAddr is the address cloudflared reaches the server at: always
// loopback, whatever the server listens on.
func (c *Config) ServiceAddr() string {
	host, port, err := net.SplitHostPort(c.ListenAddr)
	if err != nil {
		return c.ListenAddr
	}
	if ip := net.ParseIP(host); host == "" || (ip != nil && ip.IsUnspecified()) {
		host = "127.0.0.1"
	}
	return net.JoinHostPort(host, port)
}

// Port is the port the server listens on.
func (c *Config) Port() string {
	_, port, _ := net.SplitHostPort(c.ListenAddr)
	return port
}

// Docker is how sessions' containers are made in Docker mode.
type Docker struct {
	// Path is the docker executable; empty means
	// "docker" in PATH.
	Path string `json:"path,omitempty"`
	// Network is the containers' network; empty means "host" on Linux, so
	// that the servers a session starts listen on the machine's own ports
	// and the app's port forwarding reaches them, and docker's default
	// elsewhere (macOS, where the host is docker's virtual machine).
	Network string `json:"network,omitempty"`
	// HookHost is the name containers reach this machine by where they
	// cannot share its sockets (macOS); empty means host.docker.internal.
	HookHost string `json:"hookHost,omitempty"`
	// RunArgs are added to docker create: more mounts ("-v", "~/.ssh:..."),
	// "--gpus", limits.
	RunArgs []string `json:"runArgs,omitempty"`
}

// Rendezvous publishes the server's current URL so that clients can find
// it after a quick tunnel restarts on a new address.
type Rendezvous struct {
	URL string `json:"url"` // e.g. https://rcl-rendezvous.example.workers.dev
}

type APNs struct {
	KeyPath  string `json:"keyPath"` // AuthKey_XXXX.p8
	KeyID    string `json:"keyId"`
	TeamID   string `json:"teamId"`
	BundleID string `json:"bundleId"`
	Sandbox  bool   `json:"sandbox"`
}

func (a APNs) Enabled() bool {
	return a.KeyPath != "" && a.KeyID != "" && a.TeamID != "" && a.BundleID != ""
}

// DefaultPreviewLimitMB is previewLimitMB where config.json does not set
// it, or sets it below 0.
const DefaultPreviewLimitMB = 32

func defaults() Config {
	home, _ := os.UserHomeDir()
	return Config{
		ListenAddr:           "127.0.0.1:7878",
		Tunnel:               Tunnel{Mode: TunnelQuick},
		ProjectsDir:          filepath.Join(home, "projects"),
		ScratchRetentionDays: 7,
		AutoTrust:            true,
		PreviewLimitMB:       DefaultPreviewLimitMB,
	}
}

// ConfigDir is $XDG_CONFIG_HOME/rcld, overridable with RCLD_CONFIG_DIR.
func ConfigDir() string {
	if d := os.Getenv("RCLD_CONFIG_DIR"); d != "" {
		return d
	}
	if d := os.Getenv("XDG_CONFIG_HOME"); d != "" {
		return filepath.Join(d, "rcld")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "rcld")
}

// DataDir is $XDG_DATA_HOME/rcld, overridable with RCLD_DATA_DIR.
func DataDir() string {
	if d := os.Getenv("RCLD_DATA_DIR"); d != "" {
		return d
	}
	if d := os.Getenv("XDG_DATA_HOME"); d != "" {
		return filepath.Join(d, "rcld")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local", "share", "rcld")
}

// Load reads config.json, writing the defaults there on first run.
func Load() (*Config, error) {
	c := defaults()
	c.configDir = ConfigDir()
	c.dataDir = DataDir()
	path := filepath.Join(c.configDir, "config.json")
	b, err := os.ReadFile(path)
	switch {
	case errors.Is(err, os.ErrNotExist):
		if err := c.Save(); err != nil {
			return nil, err
		}
	case err != nil:
		return nil, err
	default:
		if err := json.Unmarshal(b, &c); err != nil {
			return nil, fmt.Errorf("%s: %w", path, err)
		}
		// 600 was the default written into every config file; it handed
		// requests to the terminal while the app was closed, where the app
		// could no longer answer them.
		if c.PermissionTimeoutSec == 600 {
			c.PermissionTimeoutSec = 0
		}
		if c.PreviewLimitMB < 0 {
			c.PreviewLimitMB = DefaultPreviewLimitMB
		}
	}
	for _, d := range []string{c.dataDir, c.ScratchDir(), c.SessionsDir(), c.UploadsDir(), filepath.Dir(c.HookSocketPath())} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return nil, err
		}
	}
	return &c, nil
}

func (c *Config) Save() error {
	if err := os.MkdirAll(c.configDir, 0o700); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(c, "", "  ")
	return WriteFileAtomic(filepath.Join(c.configDir, "config.json"), append(b, '\n'), 0o600)
}

func (c *Config) Path() string        { return filepath.Join(c.configDir, "config.json") }
func (c *Config) DataDir() string     { return c.dataDir }
func (c *Config) ScratchDir() string  { return filepath.Join(c.dataDir, "scratch") }
func (c *Config) SessionsDir() string { return filepath.Join(c.dataDir, "sessions") }
func (c *Config) UploadsDir() string  { return filepath.Join(c.dataDir, "uploads") }
func (c *Config) AccountsDir() string { return filepath.Join(c.dataDir, "accounts") }
func (c *Config) SocketPath() string  { return filepath.Join(c.dataDir, "rcld.sock") }

// HookSocketPath is the socket sessions in containers reach sailboat by. It
// serves hooks only, none of the control socket's administration, and has
// a folder of its own to mount into them.
func (c *Config) HookSocketPath() string { return filepath.Join(c.dataDir, "hook", "rcld.sock") }

// DockerPath is the docker executable's name or path.
func (c *Config) DockerPath() string {
	if c.Docker.Path != "" {
		return c.Docker.Path
	}
	if _, err := exec.LookPath("docker"); err == nil {
		return "docker"
	}
	// Where the macOS docker apps put it, which a server started from the
	// desktop does not have in PATH.
	dirs := []string{"/usr/local/bin", "/opt/homebrew/bin", "/Applications/Docker.app/Contents/Resources/bin"}
	if home, err := os.UserHomeDir(); err == nil {
		dirs = append(dirs, filepath.Join(home, ".docker", "bin"), filepath.Join(home, ".orbstack", "bin"))
	}
	for _, dir := range dirs {
		path := filepath.Join(dir, "docker")
		if fi, err := os.Stat(path); err == nil && !fi.IsDir() {
			return path
		}
	}
	return "docker"
}
func (c *Config) StatePath() string { return filepath.Join(c.dataDir, "state.json") }
func (c *Config) KeyPath() string   { return filepath.Join(c.configDir, "server_key.json") }

// MaxPermissionWait bounds the PermissionRequest hook's timeout: Claude
// Code runs it on a Node timer, which fires at once past about 24 days.
const MaxPermissionWait = 7 * 24 * time.Hour

func (c *Config) PermissionTimeout() time.Duration {
	d := time.Duration(c.PermissionTimeoutSec) * time.Second
	if d <= 0 || d > MaxPermissionWait {
		return MaxPermissionWait
	}
	return d
}

// claudeUpdateWait bounds how long Claude waits for an executable that has
// gone missing. It stays under the app's 60 second request timeout.
var claudeUpdateWait = 45 * time.Second

// Claude resolves the claude executable. Claude Code updates itself in the
// background, and an npm install leaves no claude on disk for tens of
// seconds; once claude has been seen, a missing one is waited for rather
// than reported, so a session started meanwhile comes up after the update.
func (c *Config) Claude() (string, error) {
	name := c.ClaudePath
	if name == "" {
		name = "claude"
	}
	p, err := exec.LookPath(name)
	if err == nil {
		c.claudeSeen.Store(true)
		return p, nil
	}
	if !c.claudeSeen.Load() {
		return "", err
	}
	log.Printf("claude is missing, probably updating; waiting up to %s", claudeUpdateWait)
	for deadline := time.Now().Add(claudeUpdateWait); time.Now().Before(deadline); {
		time.Sleep(250 * time.Millisecond)
		if p, err := exec.LookPath(name); err == nil {
			return p, nil
		}
	}
	return "", fmt.Errorf("claude를 찾을 수 없습니다. 업데이트 중이라면 잠시 후 다시 시도하세요: %w", err)
}

// Cloudflared resolves the cloudflared executable.
func (c *Config) Cloudflared() (string, error) {
	if c.Tunnel.CloudflaredPath != "" {
		return c.Tunnel.CloudflaredPath, nil
	}
	if p, err := exec.LookPath("cloudflared"); err == nil {
		return p, nil
	}
	p := filepath.Join(c.dataDir, "bin", "cloudflared")
	if _, err := os.Stat(p); err == nil {
		return p, nil
	}
	return "", errors.New("cloudflared not found; install it or set tunnel.cloudflaredPath")
}

// WriteFileAtomic writes via a temporary file and rename so readers never
// see a partial file.
func WriteFileAtomic(path string, data []byte, perm os.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
