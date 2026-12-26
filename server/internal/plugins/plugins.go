// Package plugins loads trusted, administrator-installed server extensions.
// Clients receive declarative views and public agent metadata only.
package plugins

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

type Agent struct {
	ID       string   `json:"id"`
	Name     string   `json:"name"`
	Replaces string   `json:"replaces,omitempty"`
	Command  string   `json:"command"`
	Args     []string `json:"args"`
	Resume   []string `json:"resume"`
	Paste    bool     `json:"paste"`
}

type Plugin struct {
	APIVersion  int               `json:"apiVersion"`
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	Version     string            `json:"version"`
	Description string            `json:"description"`
	Agents      []Agent           `json:"agents"`
	Views       []map[string]any  `json:"views"`
	Actions     map[string]string `json:"actions"`
	Digest      string            `json:"-"`
	dir         string
}

var identifier = regexp.MustCompile(`^[a-z][a-z0-9_-]*(\.[a-z0-9_-]+)*$`)

func valid(s string) bool { return len(s) <= 96 && identifier.MatchString(s) }

// Read fingerprints the entire package so changing a helper also invalidates consent.
func Read(dir string) (Plugin, error) {
	var p Plugin
	root, err := filepath.Abs(dir)
	if err != nil {
		return p, err
	}
	hash := sha256.New()
	remaining := int64(16 << 20)
	entries := 0
	err = filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		entries++
		if entries > 512 {
			return errors.New("too many plugin files")
		}
		if d.IsDir() {
			return nil
		}
		if !d.Type().IsRegular() {
			return errors.New("only regular plugin files supported")
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		defer f.Close()
		data, err := io.ReadAll(io.LimitReader(f, remaining+1))
		if err != nil {
			return err
		}
		remaining -= int64(len(data))
		if remaining < 0 {
			return errors.New("package exceeds 16 MiB")
		}
		fmt.Fprintf(hash, "%q %x\n", filepath.ToSlash(rel), sha256.Sum256(data))
		if rel == "plugin.json" {
			if len(data) > 64<<10 {
				return errors.New("manifest exceeds 64 KiB")
			}
			if err := json.Unmarshal(data, &p); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return p, err
	}
	if p.APIVersion != 1 || !valid(p.ID) || p.Name == "" || p.Version == "" {
		return p, errors.New("expected apiVersion 1, valid id, name and version")
	}
	p.dir = root
	p.Digest = fmt.Sprintf("%x", hash.Sum(nil))
	seen := map[string]bool{}
	for i, a := range p.Agents {
		local, ok := strings.CutPrefix(a.ID, p.ID+".")
		if !ok || !valid(a.ID) || strings.Contains(local, ".") || seen[a.ID] || a.Name == "" || a.Command == "" || strings.Contains(a.Replaces, ".") {
			return p, fmt.Errorf("invalid plugin agent %q", a.ID)
		}
		seen[a.ID] = true
		if strings.HasPrefix(a.Command, "./") {
			cmd, err := p.executable(a.Command)
			if err != nil {
				return p, err
			}
			p.Agents[i].Command = cmd
		} else if strings.ContainsAny(a.Command, `/\`) {
			return p, errors.New("agent command must be a CLI name or ./file")
		}
	}
	for name, path := range p.Actions {
		if !valid(name) {
			return p, errors.New("invalid action name")
		}
		if _, err := p.executable(path); err != nil {
			return p, err
		}
	}
	return p, nil
}

func (p Plugin) executable(path string) (string, error) {
	if !filepath.IsLocal(path) {
		return "", errors.New("expected package-local executable")
	}
	full := filepath.Join(p.dir, path)
	return exec.LookPath(full)
}

func Load(dir string) []Plugin {
	entries, err := os.ReadDir(dir)
	if err != nil && !os.IsNotExist(err) {
		log.Printf("plugins: %v", err)
	}
	var out []Plugin
	for _, e := range entries {
		if !e.IsDir() || strings.HasPrefix(e.Name(), ".") {
			continue
		}
		p, err := Read(filepath.Join(dir, e.Name()))
		if err != nil {
			log.Printf("plugin %s: %v", e.Name(), err)
			continue
		}
		if p.ID != e.Name() {
			log.Printf("plugin %s: directory must match id", e.Name())
			continue
		}
		out = append(out, p)
	}
	return out
}

func (p Plugin) Public(installed func(string) bool) map[string]any {
	agents := []map[string]any{}
	for _, a := range p.Agents {
		agents = append(agents, map[string]any{"id": a.ID, "name": a.Name, "replaces": a.Replaces, "installed": installed(a.ID)})
	}
	actions := []string{}
	for k := range p.Actions {
		actions = append(actions, k)
	}
	slices.Sort(actions)
	views := p.Views
	if views == nil {
		views = []map[string]any{}
	}
	return map[string]any{"id": p.ID, "version": p.Version, "name": p.Name, "description": p.Description, "digest": p.Digest, "agents": agents, "views": views, "actions": actions, "apiVersion": 1}
}

type Request struct {
	ID     string         `json:"id"`
	Digest string         `json:"digest"`
	Action string         `json:"action"`
	Input  map[string]any `json:"input"`
}

type output struct{ bytes.Buffer }

func (o *output) Write(b []byte) (int, error) {
	if o.Len()+len(b) > 256<<10 {
		return 0, errors.New("plugin response exceeds 256 KiB")
	}
	return o.Buffer.Write(b)
}

var slots = make(chan struct{}, 4)

func Call(ctx context.Context, list []Plugin, r Request) (map[string]any, error) {
	for _, p := range list {
		if p.ID != r.ID || p.Digest != r.Digest {
			continue
		}
		file, ok := p.Actions[r.Action]
		if !ok {
			break
		}
		select {
		case slots <- struct{}{}:
			defer func() { <-slots }()
		default:
			return nil, errors.New("plugin server busy")
		}
		if err := p.Check(); err != nil {
			return nil, err
		}
		path, err := p.executable(file)
		if err != nil {
			return nil, err
		}
		data, err := json.Marshal(r.Input)
		if err != nil {
			return nil, err
		}
		ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, path)
		cmd.Dir = p.dir
		cmd.WaitDelay = time.Second
		cmd.Stdin = bytes.NewReader(data)
		var out output
		cmd.Stdout = &out
		if err := cmd.Run(); err != nil {
			return nil, fmt.Errorf("plugin action failed: %w", err)
		}
		var result map[string]any
		if json.Unmarshal(out.Bytes(), &result) != nil || result == nil {
			return nil, errors.New("expected plugin JSON object")
		}
		return result, nil
	}
	return nil, errors.New("unknown plugin, digest or action")
}

func (p Plugin) Check() error {
	current, err := Read(p.dir)
	if err != nil || current.Digest != p.Digest {
		return errors.New("plugin changed, restart server")
	}
	return nil
}
