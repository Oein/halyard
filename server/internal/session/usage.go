package session

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
)

// Subscription usage, as Orca reads it: Claude Code reports its limits in
// the statusline payload (rate_limits, since 2.1.80), Codex answers
// account/rateLimits/read on its app-server, and Antigravity prints its
// quota for "agy -p /usage --output-format json" (no model turn).

type usage struct {
	mu      sync.Mutex
	byAgent map[string]proto.AgentUsage
	busy    map[string]bool // an agent being asked
}

// usageEvery is how often Codex and Antigravity are asked, at most.
const usageEvery = 10 * time.Minute

// polled are the agents asked for their usage, and how.
var polled = map[string]func(*Manager){
	"codex":       (*Manager).refreshCodexUsage,
	"antigravity": (*Manager).refreshAgyUsage,
}

// Usage is the agents' usage known, Claude Code first. It asks the
// polled agents again when their answers are old.
func (m *Manager) Usage() []proto.AgentUsage {
	for id, refresh := range polled {
		m.usage.mu.Lock()
		u, ok := m.usage.byAgent[id]
		m.usage.mu.Unlock()
		if !ok || time.Since(u.UpdatedAt) > usageEvery {
			go refresh(m)
		}
	}
	return m.usageList()
}

// asking marks agent id as being asked; false when it already is.
func (m *Manager) asking(id string) bool {
	m.usage.mu.Lock()
	defer m.usage.mu.Unlock()
	if m.usage.busy[id] {
		return false
	}
	if m.usage.busy == nil {
		m.usage.busy = map[string]bool{}
	}
	m.usage.busy[id] = true
	return true
}

func (m *Manager) asked(id string) {
	m.usage.mu.Lock()
	delete(m.usage.busy, id)
	m.usage.mu.Unlock()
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
	if !m.asking("codex") {
		return
	}
	defer m.asked("codex")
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

// RefreshUsage asks again now, however recent the last answers (the
// app's refresh button); the answers come as usage.changed.
func (m *Manager) RefreshUsage() {
	for _, refresh := range polled {
		go refresh(m)
	}
}

// refreshAgyUsage asks Antigravity's CLI for the account's quota.
func (m *Manager) refreshAgyUsage() {
	a, _ := agents.Find("antigravity")
	path := a.Path()
	if path == "" {
		return
	}
	// Signed out, agy prints a sign-in link and waits: not asked then.
	home, _ := os.UserHomeDir()
	if _, err := os.Stat(filepath.Join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token")); err != nil {
		m.setUsage(proto.AgentUsage{Agent: "antigravity", UpdatedAt: time.Now(), Error: "not signed in"})
		return
	}
	if !m.asking("antigravity") {
		return
	}
	defer m.asked("antigravity")
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "-p", "/usage", "--output-format", "json")
	cmd.Dir = os.TempDir()
	// With an API key it has no account quota to show.
	for _, e := range os.Environ() {
		if !strings.HasPrefix(e, "GEMINI_API_KEY=") && !strings.HasPrefix(e, "GOOGLE_API_KEY=") {
			cmd.Env = append(cmd.Env, e)
		}
	}
	out, err := cmd.Output()
	u, perr := parseAgyUsage(out)
	switch {
	case perr == nil:
	case ctx.Err() != nil:
		u = proto.AgentUsage{Agent: "antigravity", Error: "agy did not answer"}
	case err != nil:
		u = proto.AgentUsage{Agent: "antigravity", Error: err.Error()}
	default:
		u = proto.AgentUsage{Agent: "antigravity", Error: perr.Error()}
	}
	u.UpdatedAt = time.Now()
	m.setUsage(u)
}

// parseAgyUsage reads "agy -p /usage --output-format json": groups of
// models, each with its buckets (a window, the fraction left, the reset).
func parseAgyUsage(raw []byte) (proto.AgentUsage, error) {
	var res struct {
		Status  string `json:"status"`
		Error   string `json:"error"`
		Command struct {
			Data struct {
				Groups []struct {
					Name    string `json:"name"`
					Buckets []struct {
						Window string `json:"window"`
						// Left out when nothing is left (protobuf JSON drops zeros).
						RemainingFraction *float64 `json:"remaining_fraction"`
						ResetTime         string   `json:"reset_time"`
					} `json:"buckets"`
				} `json:"groups"`
			} `json:"data"`
		} `json:"command"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return proto.AgentUsage{}, errors.New("agy: no usage in its answer")
	}
	if res.Status != "SUCCESS" {
		if res.Error == "" {
			res.Error = "agy: " + strings.ToLower(res.Status)
		}
		return proto.AgentUsage{}, errors.New(res.Error)
	}
	u := proto.AgentUsage{Agent: "antigravity"}
	for _, g := range res.Command.Data.Groups {
		for _, b := range g.Buckets {
			minutes := agyWindow(b.Window)
			if minutes == 0 {
				continue
			}
			left := 0.0
			if b.RemainingFraction != nil {
				left = *b.RemainingFraction
			}
			w := proto.UsageWindow{Minutes: minutes, UsedPercent: clampPercent((1 - left) * 100), Label: agyGroup(g.Name)}
			// 1970: the window has not started (nothing used yet).
			if t, err := time.Parse(time.RFC3339, b.ResetTime); err == nil && t.Year() > 1970 {
				w.ResetsAt = t
			}
			u.Windows = append(u.Windows, w)
		}
	}
	return u, nil
}

// agyWindow is a bucket's window in minutes: "5h", "weekly", "daily".
func agyWindow(s string) int {
	switch s {
	case "weekly":
		return 10080
	case "daily":
		return 1440
	case "monthly":
		return 43200
	}
	if len(s) < 2 {
		return 0
	}
	n, err := strconv.Atoi(s[:len(s)-1])
	if err != nil || n <= 0 {
		return 0
	}
	switch s[len(s)-1] {
	case 'm':
		return n
	case 'h':
		return n * 60
	case 'd':
		return n * 1440
	}
	return 0
}

// agyGroup shortens a group's name: "Gemini Models" is "Gemini", "Claude
// and GPT models" is "Claude·GPT".
func agyGroup(s string) string {
	s = strings.TrimSpace(s)
	for _, suffix := range []string{" Models", " models"} {
		s = strings.TrimSuffix(s, suffix)
	}
	return strings.ReplaceAll(s, " and ", "·")
}
