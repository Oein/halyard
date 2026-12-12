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

// ContainerConfig is the config file of the Claude Code that runs in a
// Docker mode container. There CLAUDE_CONFIG_DIR is ConfigDir, mounted
// from this machine, so the file is inside it; the machine's own, when it
// is another file (next to the folder), is copied there the first time:
// without the login and onboarding it records, claude would start by
// asking for them.
func ContainerConfig() (string, error) {
	path := filepath.Join(ConfigDir(), ".claude.json")
	if _, err := os.Stat(path); err == nil || path == configFile() {
		return path, nil
	}
	b, err := os.ReadFile(configFile())
	if errors.Is(err, os.ErrNotExist) {
		return path, nil
	}
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return "", err
	}
	return path, os.WriteFile(path, b, 0o600)
}

// TrustIn records, in the Claude Code config file at path, that dir's
// trust dialog was accepted. The rest of the file stays as it is.
func TrustIn(path, dir string) error {
	cfg := map[string]json.RawMessage{}
	if b, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(b, &cfg); err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	projects := map[string]map[string]json.RawMessage{}
	if raw, ok := cfg["projects"]; ok {
		if err := json.Unmarshal(raw, &projects); err != nil {
			return err
		}
	}
	dir = filepath.Clean(dir)
	if string(projects[dir]["hasTrustDialogAccepted"]) == "true" {
		return nil
	}
	if projects[dir] == nil {
		projects[dir] = map[string]json.RawMessage{}
	}
	projects[dir]["hasTrustDialogAccepted"] = json.RawMessage("true")
	cfg["projects"], _ = json.Marshal(projects)
	b, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".sailboat-tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
