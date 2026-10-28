// Package tunnel exposes the local server to clients without port
// forwarding, by running cloudflared, which only makes outbound
// connections.
package tunnel

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"log"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"remotecl/server/internal/config"
)

var quickURL = regexp.MustCompile(`https://[a-z0-9-]+\.trycloudflare\.com`)

// Run keeps the configured tunnel up until ctx ends, calling onURL with
// the public URL each time it becomes known (a quick tunnel gets a new
// one on every start). For direct and none modes it reports the address
// once and returns.
func Run(ctx context.Context, cfg *config.Config, onURL func(string)) error {
	t := cfg.Tunnel
	switch t.Mode {
	case config.TunnelNone, "":
		onURL("http://" + cfg.ListenAddr)
		return nil
	case config.TunnelDirect:
		host := t.Hostname
		if host == "" {
			host = cfg.ListenAddr
		}
		if !strings.Contains(host, "://") {
			host = "http://" + host
		}
		onURL(host)
		return nil
	case config.TunnelQuick, config.TunnelNamed:
	default:
		return fmt.Errorf("unknown tunnel mode %q", t.Mode)
	}
	bin, err := cfg.Cloudflared()
	if err != nil {
		return err
	}
	if t.Mode == config.TunnelNamed {
		if t.Token == "" || t.Hostname == "" {
			return fmt.Errorf("named tunnel needs tunnel.token and tunnel.hostname in %s", cfg.Path())
		}
		u := t.Hostname
		if !strings.Contains(u, "://") {
			u = "https://" + u
		}
		onURL(strings.TrimRight(u, "/"))
	}
	backoff := time.Second
	for ctx.Err() == nil {
		start := time.Now()
		err := runOnce(ctx, bin, cfg, onURL)
		if ctx.Err() != nil {
			return nil
		}
		if time.Since(start) > time.Minute {
			backoff = time.Second
		}
		log.Printf("tunnel: cloudflared exited (%v); restarting in %s", err, backoff)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(backoff):
		}
		if backoff < time.Minute {
			backoff *= 2
		}
	}
	return nil
}

func runOnce(ctx context.Context, bin string, cfg *config.Config, onURL func(string)) error {
	args := []string{"tunnel", "--no-autoupdate"}
	if cfg.Tunnel.Mode == config.TunnelQuick {
		args = append(args, "--url", "http://"+cfg.ListenAddr)
	} else {
		args = append(args, "run", "--token", cfg.Tunnel.Token)
	}
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.WaitDelay = 5 * time.Second
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return err
	}
	cmd.Stdout = io.Discard
	if err := cmd.Start(); err != nil {
		return err
	}
	log.Printf("tunnel: cloudflared started (%s mode)", cfg.Tunnel.Mode)
	sc := bufio.NewScanner(stderr)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for sc.Scan() {
		line := sc.Text()
		if cfg.Tunnel.Mode == config.TunnelQuick {
			if u := quickURL.FindString(line); u != "" && u != "https://api.trycloudflare.com" {
				log.Printf("tunnel: public URL %s", u)
				onURL(u)
			}
		}
		if strings.Contains(line, " ERR ") {
			log.Printf("tunnel: %s", line)
		}
	}
	return cmd.Wait()
}
