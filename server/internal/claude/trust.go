package claude

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// configFile is Claude Code's global config, which records the folders
// whose trust dialog was accepted.
func configFile() string {
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		return filepath.Join(d, ".claude.json")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".claude.json")
}

// Trusted reports whether Claude Code trusts dir, directly or through a
// parent folder.
func Trusted(dir string) bool {
	b, err := os.ReadFile(configFile())
	if err != nil {
		return false
	}
	var cfg struct {
		Projects map[string]struct {
			HasTrustDialogAccepted bool `json:"hasTrustDialogAccepted"`
		} `json:"projects"`
	}
	if json.Unmarshal(b, &cfg) != nil {
		return false
	}
	for d := filepath.Clean(dir); ; d = filepath.Dir(d) {
		if cfg.Projects[d].HasTrustDialogAccepted {
			return true
		}
		if d == filepath.Dir(d) {
			return false
		}
	}
}

// AcceptTrust moves the trust dialog's cursor to "Yes" and confirms. The
// dialog ignores keys while it is still being drawn, so each step waits,
// and Enter is only pressed once selected() sees "Yes" chosen: Enter on
// the default option would exit claude.
func (p *Process) AcceptTrust(selected func() bool) bool {
	time.Sleep(700 * time.Millisecond)
	for attempt := 0; attempt < 5; attempt++ {
		if selected() {
			time.Sleep(150 * time.Millisecond)
			return p.Key("enter") == nil
		}
		if p.Key("down") != nil {
			return false
		}
		time.Sleep(500 * time.Millisecond)
	}
	return false
}

// EnsureTrusted makes Claude Code trust dir, by running it there once and
// accepting the trust dialog. claude -w refuses to start in a folder that
// was never trusted.
func EnsureTrusted(claudePath, dir string, env []string) error {
	if Trusted(dir) {
		return nil
	}
	proc, err := Start(Spec{Path: claudePath, Dir: dir, Env: env})
	if err != nil {
		return err
	}
	defer proc.Stop()
	var mu sync.Mutex
	var scr Screen
	dialog := make(chan struct{}, 1)
	proc.Subscribe(func(b []byte) {
		mu.Lock()
		hit := scr.Feed(b)
		mu.Unlock()
		if hit {
			select {
			case dialog <- struct{}{}:
			default:
			}
		}
	})
	deadline := time.After(45 * time.Second)
	tick := time.NewTicker(300 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-dialog:
			proc.AcceptTrust(func() bool {
				mu.Lock()
				defer mu.Unlock()
				return scr.TrustYesSelected()
			})
		case <-tick.C:
			if Trusted(dir) {
				return nil
			}
		case <-proc.Done():
			if Trusted(dir) {
				return nil
			}
			return errors.New("claude exited before the folder was trusted")
		case <-deadline:
			return errors.New("timed out waiting for the folder trust dialog")
		}
	}
}
