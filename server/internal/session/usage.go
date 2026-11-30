package session

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sync"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
)

// Subscription usage, as Orca reads it: Claude Code reports its limits in
// the statusline payload (rate_limits, since 2.1.80), and Codex answers
// account/rateLimits/read on its app-server.

type usage struct {
	mu        sync.Mutex
	byAgent   map[string]proto.AgentUsage
	codexBusy bool
}

// codexUsageEvery is how often Codex is asked, at most.
const codexUsageEvery = 10 * time.Minute

// Usage is the agents' usage known, Claude Code first. It asks Codex
// again when its answer is old.
func (m *Manager) Usage() []proto.AgentUsage {
	m.usage.mu.Lock()
	codex, ok := m.usage.byAgent["codex"]
	m.usage.mu.Unlock()
	if !ok || time.Since(codex.UpdatedAt) > codexUsageEvery {
		go m.refreshCodexUsage()
	}
	return m.usageList()
}

func (m *Manager) usageList() []proto.AgentUsage {
	m.usage.mu.Lock()
	defer m.usage.mu.Unlock()
	var out []proto.AgentUsage
	for _, a := range agents.Catalog {
		if u, ok := m.usage.byAgent[a.ID]; ok {
			out = append(out, u)
		}
	}
	return out
}

func (m *Manager) setUsage(u proto.AgentUsage) {
	m.usage.mu.Lock()
	if m.usage.byAgent == nil {
		m.usage.byAgent = map[string]proto.AgentUsage{}
	}
	old := m.usage.byAgent[u.Agent]
	m.usage.byAgent[u.Agent] = u
	m.usage.mu.Unlock()
	old.UpdatedAt, u.UpdatedAt = time.Time{}, time.Time{}
	if !reflect.DeepEqual(old, u) {
		m.n.UsageChanged(m.usageList())
	}
}

// claudeStatusUsage takes Claude Code's limits from a statusline payload.
func (m *Manager) claudeStatusUsage(raw json.RawMessage) {
	var p struct {
		RateLimits map[string]struct {
			UsedPercentage *float64 `json:"used_percentage"`
			ResetsAt       float64  `json:"resets_at"`
		} `json:"rate_limits"`
	}
	if json.Unmarshal(raw, &p) != nil || len(p.RateLimits) == 0 {
		return
	}
	u := proto.AgentUsage{Agent: agents.Claude, UpdatedAt: time.Now()}
	for _, w := range []struct {
		key     string
		minutes int
	}{{"five_hour", 300}, {"seven_day", 10080}} {
		r, ok := p.RateLimits[w.key]
		if !ok || r.UsedPercentage == nil {
			continue
		}
		u.Windows = append(u.Windows, proto.UsageWindow{Minutes: w.minutes, UsedPercent: clampPercent(*r.UsedPercentage), ResetsAt: epoch(r.ResetsAt)})
	}
	if len(u.Windows) > 0 {
		m.setUsage(u)
	}
}

// refreshCodexUsage asks Codex's app-server for the account's limits.
func (m *Manager) refreshCodexUsage() {
	a, _ := agents.Find("codex")
	path := a.Path()
	if path == "" {
		return
	}
	home := os.Getenv("CODEX_HOME")
	if home == "" {
		h, _ := os.UserHomeDir()
		home = filepath.Join(h, ".codex")
	}
	if _, err := os.Stat(filepath.Join(home, "auth.json")); err != nil {
		m.setUsage(proto.AgentUsage{Agent: "codex", UpdatedAt: time.Now(), Error: "not signed in"})
		return
	}
	m.usage.mu.Lock()
	if m.usage.codexBusy {
		m.usage.mu.Unlock()
		return
	}
	m.usage.codexBusy = true
	m.usage.mu.Unlock()
	defer func() {
		m.usage.mu.Lock()
		m.usage.codexBusy = false
		m.usage.mu.Unlock()
	}()
	u, err := codexRateLimits(path)
	if err != nil {
		u = proto.AgentUsage{Agent: "codex", Error: err.Error()}
	}
	u.UpdatedAt = time.Now()
	m.setUsage(u)
}

// codexRateLimits runs "codex app-server" and reads the account's limits
// over its JSON-RPC (newline-delimited, on stdio).
func codexRateLimits(path string) (proto.AgentUsage, error) {
	cmd := exec.Command(path, "-c", "approval_policy=never", "-c", "features.plugins=false", "app-server")
	in, err := cmd.StdinPipe()
	if err != nil {
		return proto.AgentUsage{}, err
	}
	outPipe, err := cmd.StdoutPipe()
	if err != nil {
		return proto.AgentUsage{}, err
	}
	if err := cmd.Start(); err != nil {
		return proto.AgentUsage{}, err
	}
	defer func() {
		_ = in.Close()
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	}()
	type resp struct {
		ID     int             `json:"id"`
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	answers := make(chan resp, 4)
	go func() {
		sc := bufio.NewScanner(outPipe)
		sc.Buffer(make([]byte, 64<<10), 8<<20)
		for sc.Scan() {
			var r resp
			if json.Unmarshal(sc.Bytes(), &r) == nil && r.ID != 0 {
				answers <- r
			}
		}
		close(answers)
	}()
	send := func(s string) { _, _ = io.WriteString(in, s+"\n") }
	wait := func(id int, d time.Duration) (resp, error) {
		timeout := time.After(d)
		for {
			select {
			case r, ok := <-answers:
				if !ok {
					return resp{}, errors.New("codex app-server ended")
				}
				if r.ID == id {
					if r.Error != nil {
						return r, errors.New(r.Error.Message)
					}
					return r, nil
				}
			case <-timeout:
				return resp{}, errors.New("codex app-server did not answer")
			}
		}
	}
	send(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"halyard","version":"1.0.0"}}}`)
	if _, err := wait(1, 30*time.Second); err != nil {
		return proto.AgentUsage{}, err
	}
	send(`{"jsonrpc":"2.0","method":"initialized"}`)
	send(`{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}`)
	r, err := wait(2, 15*time.Second)
	if err != nil {
		return proto.AgentUsage{}, err
	}
	return parseCodexRateLimits(r.Result)
}

type codexWindow struct {
	UsedPercent        float64 `json:"usedPercent"`
	WindowDurationMins int     `json:"windowDurationMins"`
	ResetsAt           float64 `json:"resetsAt"`
}

func parseCodexRateLimits(raw json.RawMessage) (proto.AgentUsage, error) {
	var res struct {
		RateLimits struct {
			Primary   *codexWindow `json:"primary"`
			Secondary *codexWindow `json:"secondary"`
			PlanType  string       `json:"planType"`
		} `json:"rateLimits"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return proto.AgentUsage{}, err
	}
	u := proto.AgentUsage{Agent: "codex", Plan: res.RateLimits.PlanType}
	for _, w := range []*codexWindow{res.RateLimits.Primary, res.RateLimits.Secondary} {
		if w != nil {
			u.Windows = append(u.Windows, proto.UsageWindow{Minutes: w.WindowDurationMins, UsedPercent: clampPercent(w.UsedPercent), ResetsAt: epoch(w.ResetsAt)})
		}
	}
	return u, nil
}

func clampPercent(v float64) float64 {
	if math.IsNaN(v) {
		return 0
	}
	return math.Max(0, math.Min(100, v))
}

// epoch reads a time in epoch seconds (or milliseconds, past 1e10).
func epoch(v float64) time.Time {
	switch {
	case v <= 0:
		return time.Time{}
	case v > 1e10:
		return time.UnixMilli(int64(v))
	default:
		return time.Unix(int64(v), 0)
	}
}

// RefreshUsage asks again now, however recent the last answer (the app's
// refresh button); the answers come as usage.changed.
func (m *Manager) RefreshUsage() { m.refreshCodexUsage() }
