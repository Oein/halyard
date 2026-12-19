package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/config"
	"remotecl/server/internal/proto"
)

// The models Claude Code offers come from its "initialize" control request
// (no prompt, no model turn). Asking takes seconds, and much longer on a
// busy machine, so the answer is kept per account: given at once, refreshed
// in the background when old or from another claude, kept when a refresh
// fails, and saved to the data dir so a restart does not lose it.

const (
	modelsOld     = 6 * time.Hour
	modelsTimeout = 60 * time.Second
)

type modelEntry struct {
	At     time.Time           `json:"at"`
	By     string              `json:"by"` // the claude asked (claudeStamp)
	Models []proto.ModelChoice `json:"models"`
}

type claudeModelCache struct {
	mu      sync.Mutex
	loaded  bool
	entries map[string]modelEntry   // by account (as in the protocol)
	flights map[string]*modelFlight // fetches under way, by account
	ctx     context.Context
	cancel  context.CancelFunc
	wg      sync.WaitGroup
	closed  bool
	// fetch asks claude; tests replace it.
	fetch func(ctx context.Context, path, account string) ([]proto.ModelChoice, error)
}

type modelFlight struct {
	done chan struct{}
	err  error
}

func (m *Manager) closeModels() {
	c := &m.models
	c.mu.Lock()
	c.closed = true
	if c.cancel != nil {
		c.cancel()
	}
	c.mu.Unlock()
	c.wg.Wait()
}

// claudeStamp tells one claude from another: its path and, as a version,
// its size and mtime.
func claudeStamp(path string) string {
	key := path
	if fi, err := os.Stat(path); err == nil {
		key += fmt.Sprintf("|%d|%d", fi.Size(), fi.ModTime().Unix())
	}
	return key
}

func (m *Manager) modelsFile() string { return filepath.Join(m.cfg.DataDir(), "claude-models.json") }

// loadModels reads the saved lists once; c.mu is held.
func (m *Manager) loadModels() {
	c := &m.models
	if c.loaded {
		return
	}
	c.loaded = true
	c.entries = map[string]modelEntry{}
	if b, err := os.ReadFile(m.modelsFile()); err == nil {
		_ = json.Unmarshal(b, &c.entries)
		if c.entries == nil {
			c.entries = map[string]modelEntry{}
		}
	}
}

func (m *Manager) saveModels(entries map[string]modelEntry) {
	b, err := json.Marshal(entries)
	if err != nil {
		return
	}
	if err := config.WriteFileAtomic(m.modelsFile(), b, 0o600); err != nil {
		log.Printf("claude models: %v", err)
	}
}

// claudeModelList is the list for account (as the store has it): the cached
// one at once, refreshed behind when old; with none cached, it waits for
// the fetch (shared by whoever asks) until ctx ends.
func (m *Manager) claudeModelList(ctx context.Context, path, account string) ([]proto.ModelChoice, error) {
	c := &m.models
	key, by := protoAccount(account), claudeStamp(path)
	c.mu.Lock()
	m.loadModels()
	e, have := c.entries[key]
	fl := m.startModelFetch(key, by, path, account, !have || e.By != by || time.Since(e.At) > modelsOld)
	c.mu.Unlock()
	if have {
		return e.Models, nil
	}
	if fl == nil {
		return nil, errors.New("the server is shutting down")
	}
	select {
	case <-fl.done:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if fl.err != nil {
		return nil, fl.err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.entries[key].Models, nil
}

// startModelFetch returns the fetch of key under way, starting one when
// want; c.mu is held. Nil: none, or the manager is closed.
func (m *Manager) startModelFetch(key, by, path, account string, want bool) *modelFlight {
	c := &m.models
	if fl := c.flights[key]; fl != nil {
		return fl
	}
	if !want || c.closed {
		return nil
	}
	if c.flights == nil {
		c.flights = map[string]*modelFlight{}
		c.ctx, c.cancel = context.WithCancel(context.Background())
	}
	fl := &modelFlight{done: make(chan struct{})}
	c.flights[key] = fl
	c.wg.Add(1)
	go func() {
		defer c.wg.Done()
		fetch := c.fetch
		if fetch == nil {
			fetch = m.fetchClaudeModels
		}
		ctx, cancel := context.WithTimeout(c.ctx, modelsTimeout)
		list, err := fetch(ctx, path, account)
		cancel()
		c.mu.Lock()
		defer c.mu.Unlock()
		delete(c.flights, key)
		fl.err = err
		if err == nil && len(list) > 0 {
			c.entries[key] = modelEntry{At: time.Now(), By: by, Models: list}
			if !c.closed {
				m.saveModels(c.entries)
			}
		} else if err != nil && c.ctx.Err() == nil {
			log.Printf("claude models (account %q): %v", protoAccount(account), err)
		}
		close(fl.done)
	}()
	return fl
}

func (m *Manager) ClaudeModels(ctx context.Context, id string) ([]proto.ModelChoice, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return nil, ErrNotFound
	}
	if s.Agent != "" && s.Agent != agents.Claude {
		return nil, errors.New("this session does not use Claude Code")
	}
	path, err := m.cfg.Claude()
	if err != nil {
		return nil, err
	}
	account := s.Account
	if a, _ := m.store.Account(protoAccount(account)); a.Disabled {
		account = m.store.DefaultAccount() // as enabledAccount would, without changing the session
	}
	// A Docker session's claude is the image's; the host's list for the
	// same account is taken as its answer (the same account offers the same
	// models, give or take a version).
	return m.claudeModelList(ctx, path, account)
}

var secretText = regexp.MustCompile(`(sk-ant-|eyJ)[A-Za-z0-9_.\-]+`)

// tailBuffer keeps the last bytes written.
type tailBuffer struct{ b []byte }

func (t *tailBuffer) Write(p []byte) (int, error) {
	t.b = append(t.b, p...)
	if len(t.b) > 2048 {
		t.b = t.b[len(t.b)-2048:]
	}
	return len(p), nil
}

func (m *Manager) fetchClaudeModels(ctx context.Context, path, account string) ([]proto.ModelChoice, error) {
	cmd := exec.CommandContext(ctx, path, "-p", "--input-format", "stream-json",
		"--output-format", "stream-json", "--verbose", "--no-session-persistence",
		"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
		"--settings", `{"disableAllHooks":true}`)
	if dir := m.accountDir(account); dir != "" {
		cmd.Env = claude.Environ(dir)
	}
	cmd.Dir = m.cfg.DataDir()
	cmd.WaitDelay = 2 * time.Second
	// Initialize the SDK session and close stdin without sending a prompt.
	cmd.Stdin = strings.NewReader(`{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}` + "\n")
	var out bytes.Buffer
	var errTail tailBuffer
	cmd.Stdout, cmd.Stderr = &out, &errTail
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			err = fmt.Errorf("%w (%v)", ctx.Err(), err)
		}
		tail := strings.TrimSpace(secretText.ReplaceAllString(string(errTail.b), "[redacted]"))
		return nil, fmt.Errorf("claude initialize: %v; stderr: %s", err, tail)
	}
	return parseClaudeModels(out.Bytes())
}

func parseClaudeModels(out []byte) ([]proto.ModelChoice, error) {
	for _, line := range bytes.Split(out, []byte("\n")) {
		var msg struct {
			Type     string `json:"type"`
			Response struct {
				ID      string `json:"request_id"`
				Subtype string `json:"subtype"`
				Data    struct {
					Models []struct {
						Value       string   `json:"value"`
						DisplayName string   `json:"displayName"`
						Description string   `json:"description"`
						Efforts     []string `json:"supportedEffortLevels"`
						Resolved    string   `json:"resolvedModel"`
						Overflow    bool     `json:"overflow"`
					} `json:"models"`
				} `json:"response"`
			} `json:"response"`
		}
		if json.Unmarshal(line, &msg) != nil || msg.Type != "control_response" ||
			msg.Response.ID != "models" || msg.Response.Subtype != "success" {
			continue
		}
		var choices []proto.ModelChoice
		for _, model := range msg.Response.Data.Models {
			if model.Value != "" {
				choices = append(choices, proto.ModelChoice{
					ID: model.Value, Name: model.DisplayName, Description: model.Description, Efforts: model.Efforts,
					ResolvedModel: model.Resolved, Overflow: model.Overflow,
				})
			}
		}
		if len(choices) > 0 {
			return choices, nil
		}
	}
	return nil, errors.New("Claude Code returned no models")
}
