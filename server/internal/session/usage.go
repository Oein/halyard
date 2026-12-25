package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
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
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Subscription usage: Claude Code reports its limits in the statusline
// payload of a running session (rate_limits, since 2.1.80) and, for each
// of its accounts, answers "claude -p /usage" (no model turn) when no
// session is open; Codex answers account/rateLimits/read on its
// app-server, and Antigravity prints its quota for "agy -p /usage
// --output-format json" (no model turn either).

type usage struct {
	mu      sync.Mutex
	byAgent map[string]proto.AgentUsage
	busy    map[string]bool // an agent (or Claude account) being asked
	// Of Claude accounts, by claudeUsageKey: when each was last asked, and
	// why the last answer failed (nothing after a good one).
	tried map[string]time.Time
	errs  map[string]string

	// Those being asked (asking, asked) end with the manager: closeUsage
	// cancels ctx and waits for them.
	ctx     context.Context
	cancel  context.CancelFunc
	running sync.WaitGroup
	closed  bool
}

// usageEvery is how often an agent (a Claude account, each) is asked
// again, at most; after a failure too.
const usageEvery = 10 * time.Minute

// polled are the agents asked for their usage, and how.
var polled = map[string]func(*Manager){
	"codex":       (*Manager).refreshCodexUsage,
	"antigravity": (*Manager).refreshAgyUsage,
}

// claudeUsageAccounts are the Claude accounts (as the store has them, ""
// for the machine's own) whose usage is asked for: the ones in use.
func (m *Manager) claudeUsageAccounts() []string {
	var out []string
	for _, id := range m.accountIDs() {
		if a, _ := m.store.Account(id); !a.Disabled {
			out = append(out, storeAccount(id))
		}
	}
	return out
}

// claudeUsageOld reports whether a Claude account has not been asked for its
// usage lately. What its sessions report does not count: the limits per
// model are not in it.
func (m *Manager) claudeUsageOld(account string) bool {
	m.usage.mu.Lock()
	defer m.usage.mu.Unlock()
	return time.Since(m.usage.tried[claudeUsageKey(account)]) > usageEvery
}

// Usage is the agents' usage known, Claude Code first. It asks the
// polled agents, and each Claude account, again when their answers are old;
// the Claude accounts only while the owner leaves that on.
func (m *Manager) Usage() []proto.AgentUsage {
	if m.store.ClaudeUsageAuto() {
		for _, account := range m.claudeUsageAccounts() {
			if m.claudeUsageOld(account) {
				go m.refreshClaudeUsage(account)
			}
		}
	}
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

// SetClaudeUsageAuto turns asking claude for its accounts' usage, with
// nobody asking for it, on or off. Off, RefreshUsage still asks, and what
// running sessions report still counts: that takes no request.
func (m *Manager) SetClaudeUsageAuto(on bool) error {
	if err := m.store.SetClaudeUsageAuto(on); err != nil {
		return err
	}
	if on {
		m.Usage() // its figures may be old by now
	}
	return nil
}

// asking marks agent id as being asked, until asked, and returns the
// context to ask in; false when it already is, or at shutdown.
func (m *Manager) asking(id string) (context.Context, bool) {
	m.usage.mu.Lock()
	defer m.usage.mu.Unlock()
	if m.usage.busy[id] || m.usage.closed {
		return nil, false
	}
	if m.usage.busy == nil {
		m.usage.busy = map[string]bool{}
		m.usage.ctx, m.usage.cancel = context.WithCancel(context.Background())
	}
	m.usage.busy[id] = true
	m.usage.running.Add(1)
	return m.usage.ctx, true
}

func (m *Manager) asked(id string) {
	m.usage.mu.Lock()
	delete(m.usage.busy, id)
	m.usage.mu.Unlock()
	m.usage.running.Done()
}

// closeUsage stops asking, and waits for what is being asked to end.
func (m *Manager) closeUsage() {
	m.usage.mu.Lock()
	m.usage.closed = true
	if m.usage.cancel != nil {
		m.usage.cancel()
	}
	m.usage.mu.Unlock()
	m.usage.running.Wait()
}

func (m *Manager) usageList() []proto.AgentUsage {
	m.usage.mu.Lock()
	defer m.usage.mu.Unlock()
	var out []proto.AgentUsage
	for _, a := range agents.Catalog {
		id := a.ID
		if id == agents.Claude {
			// Of its accounts, the one new sessions run on.
			id = claudeUsageKey(m.store.DefaultAccount())
		}
		u, ok := m.usage.byAgent[id]
		if e := m.usage.errs[id]; e != "" {
			// The figures known stay, with why they are not newer.
			u.Agent, u.Error = agents.Claude, e
			if !ok {
				u.UpdatedAt = m.usage.tried[id]
			}
			ok = true
		}
		if ok {
			out = append(out, u)
		}
	}
	return out
}

func (m *Manager) setUsage(u proto.AgentUsage) {
	if m.putUsage(u.Agent, u) {
		m.n.UsageChanged(m.usageList())
	}
}

// putUsage keeps u under key, and reports whether it says anything new.
func (m *Manager) putUsage(key string, u proto.AgentUsage) bool {
	m.recordUsage(key, u)
	m.usage.mu.Lock()
	if m.usage.byAgent == nil {
		m.usage.byAgent = map[string]proto.AgentUsage{}
	}
	old := m.usage.byAgent[key]
	m.usage.byAgent[key] = u
	m.usage.mu.Unlock()
	old.UpdatedAt, u.UpdatedAt = time.Time{}, time.Time{}
	return !reflect.DeepEqual(old, u)
}

// claudeUsageKey is where byAgent has the usage of a Claude account
// (store.Session.Account).
func claudeUsageKey(account string) string {
	if account == "" {
		return agents.Claude
	}
	return agents.Claude + "@" + account
}

// claudeStatusUsage takes Claude Code's limits from a statusline payload
// of a session on account.
func (m *Manager) claudeStatusUsage(account string, raw json.RawMessage) {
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
	if len(u.Windows) == 0 {
		return
	}
	// It has no limit per model: those from the last fetch stay.
	key := claudeUsageKey(account)
	m.usage.mu.Lock()
	u.Windows = keepLabelled(m.usage.byAgent[key].Windows, u.Windows, time.Now())
	failed := m.usage.errs[key] != ""
	delete(m.usage.errs, key) // newer figures than the fetch that failed
	m.usage.mu.Unlock()
	if m.putUsage(key, u) || failed {
		m.claudeUsageChanged(account)
	}
}

// keepLabelled adds to the windows now the limits per model that old has,
// unless their reset is past.
func keepLabelled(old, now []proto.UsageWindow, at time.Time) []proto.UsageWindow {
	out := append([]proto.UsageWindow(nil), now...)
	for _, w := range old {
		if w.Label != "" && (w.ResetsAt.IsZero() || w.ResetsAt.After(at)) {
			out = append(out, w)
		}
	}
	return out
}

// claudeUsageChanged tells the apps that the usage of a Claude account
// changed.
func (m *Manager) claudeUsageChanged(account string) {
	if account == m.store.DefaultAccount() {
		m.n.UsageChanged(m.usageList())
	}
	m.accountsChanged()
}

// forgetClaudeUsage drops what is known of a Claude account's usage.
func (m *Manager) forgetClaudeUsage(account string) {
	key := claudeUsageKey(account)
	m.usage.mu.Lock()
	delete(m.usage.byAgent, key)
	delete(m.usage.tried, key)
	delete(m.usage.errs, key)
	m.usage.mu.Unlock()
}

// claudeUsageError is why the last fetch of a Claude account's usage
// failed; empty when it did not.
func (m *Manager) claudeUsageError(account string) string {
	m.usage.mu.Lock()
	defer m.usage.mu.Unlock()
	return m.usage.errs[claudeUsageKey(account)]
}

// refreshClaudeUsage asks claude for the usage of an account, with no
// session open.
func (m *Manager) refreshClaudeUsage(account string) {
	key := claudeUsageKey(account)
	ctx, ok := m.asking(key)
	if !ok {
		return
	}
	defer m.asked(key)
	path, err := m.cfg.Claude()
	if err != nil {
		return // not installed: nothing to show
	}
	id := protoAccount(account)
	m.accounts.mu.Lock()
	old := time.Since(m.accounts.status[id].at) > statusEvery
	m.accounts.mu.Unlock()
	if old && m.checkAccount(ctx, id) {
		m.accountsChanged()
	}
	var windows []proto.UsageWindow
	switch info := m.accountInfo(id); {
	case info.State == proto.AccountSignedOut:
		err = errors.New("not signed in")
	case info.State != proto.AccountOK:
		err = errors.New("the login could not be checked")
	case info.AuthMethod != "":
		err = errors.New("not a claude.ai login")
	default:
		windows, err = m.fetchClaudeUsage(ctx, path, account)
	}
	if ctx.Err() != nil {
		return // shutting down
	}
	m.accounts.files.RLock()
	defer m.accounts.files.RUnlock()
	m.mu.Lock()
	gone := m.accounts.removing[id]
	m.mu.Unlock()
	if _, ok := m.store.Account(id); (!ok && id != proto.MainAccount) || gone {
		return // removed meanwhile: its usage stays gone
	}
	changed := false
	m.usage.mu.Lock()
	if m.usage.tried == nil {
		m.usage.tried, m.usage.errs = map[string]time.Time{}, map[string]string{}
	}
	m.usage.tried[key] = time.Now()
	msg := ""
	if err != nil {
		msg = err.Error()
	}
	changed = m.usage.errs[key] != msg
	m.usage.errs[key] = msg
	m.usage.mu.Unlock()
	if err == nil {
		if m.putUsage(key, proto.AgentUsage{Agent: agents.Claude, Windows: windows, UpdatedAt: time.Now()}) {
			changed = true
		}
	}
	if changed {
		m.claudeUsageChanged(account)
	}
}

// fetchClaudeUsage runs "claude -p /usage" on an account. That is a local
// command: no model turn, and so no cost, which is why this is not the
// "claude -p" that sailboat otherwise avoids. The flags keep the user's
// hooks, MCP servers, settings and statusline out of it, leave no session
// behind, and name a model that does not exist, so that a Claude Code
// which did not know /usage here would fail instead of sending a prompt.
func (m *Manager) fetchClaudeUsage(ctx context.Context, path, account string) ([]proto.UsageWindow, error) {
	m.accounts.files.RLock()
	defer m.accounts.files.RUnlock()
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "-p", "/usage", "--output-format", "stream-json", "--verbose",
		"--no-session-persistence", "--safe-mode", "--setting-sources", "", "--strict-mcp-config",
		"--max-turns", "1", "--model", "sailboat-usage-only")
	cmd.Dir = os.TempDir()
	cmd.Env = claude.Environ(m.accountDir(account))
	cmd.WaitDelay = 2 * time.Second
	out, err := cmd.Output()
	windows, perr := parseClaudeUsage(out)
	switch {
	case perr == nil:
		return windows, nil
	case ctx.Err() != nil:
		return nil, errors.New("claude did not answer")
	case err != nil:
		return nil, errors.New("claude -p /usage: " + err.Error() + " (is Claude Code up to date?)")
	}
	return nil, perr
}

// parseClaudeUsage reads the stream of "claude -p /usage --output-format
// stream-json --verbose": the usage_report in it has the limits, and the
// result says that no turn was taken.
func parseClaudeUsage(raw []byte) ([]proto.UsageWindow, error) {
	var report *struct {
		RateLimits struct {
			Limits []struct {
				Kind     string   `json:"kind"`
				Percent  *float64 `json:"percent"`
				ResetsAt string   `json:"resets_at"`
				Scope    *struct {
					Model struct {
						DisplayName string `json:"display_name"`
					} `json:"model"`
				} `json:"scope"`
			} `json:"limits"`
		} `json:"rate_limits"`
	}
	for _, line := range bytes.Split(raw, []byte("\n")) {
		var l struct {
			Type         string          `json:"type"`
			NumTurns     *int            `json:"num_turns"`
			LocalCommand string          `json:"local_command"`
			UsageReport  json.RawMessage `json:"usage_report"`
		}
		if len(line) == 0 || json.Unmarshal(line, &l) != nil {
			continue
		}
		if l.Type == "result" && (l.NumTurns == nil || *l.NumTurns != 0 || l.LocalCommand != "usage") {
			return nil, errors.New("claude answered with a turn, not its usage")
		}
		if len(l.UsageReport) > 0 {
			report = nil
			if json.Unmarshal(l.UsageReport, &report) != nil {
				return nil, errors.New("claude: unreadable usage report")
			}
		}
	}
	if report == nil {
		return nil, errors.New("claude: no usage report in its answer (is Claude Code up to date?)")
	}
	var windows, scoped []proto.UsageWindow
	for _, l := range report.RateLimits.Limits {
		if l.Percent == nil {
			continue
		}
		w := proto.UsageWindow{UsedPercent: clampPercent(*l.Percent)}
		if t, err := time.Parse(time.RFC3339, l.ResetsAt); err == nil {
			w.ResetsAt = t
		}
		switch {
		case l.Kind == "session":
			w.Minutes = 300
			windows = append(windows, w)
		case l.Kind == "weekly_all":
			w.Minutes = 10080
			windows = append(windows, w)
		case l.Kind == "weekly_scoped" && l.Scope != nil && l.Scope.Model.DisplayName != "":
			w.Minutes, w.Label = 10080, l.Scope.Model.DisplayName
			scoped = append(scoped, w)
		}
	}
	windows = append(windows, scoped...)
	if len(windows) == 0 {
		return nil, errors.New("claude: no limits in its usage report")
	}
	return windows, nil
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
	ctx, ok := m.asking("codex")
	if !ok {
		return
	}
	defer m.asked("codex")
	u, err := codexRateLimits(ctx, path)
	if err != nil {
		u = proto.AgentUsage{Agent: "codex", Error: err.Error()}
	}
	u.UpdatedAt = time.Now()
	m.setUsage(u)
}

// codexRateLimits runs "codex app-server" and reads the account's limits
// over its JSON-RPC (newline-delimited, on stdio).
func codexRateLimits(ctx context.Context, path string) (proto.AgentUsage, error) {
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	result, err := codexAppRequest(ctx, path, "", "account/rateLimits/read", nil, "-c", "features.plugins=false")
	if err != nil {
		return proto.AgentUsage{}, err
	}
	return parseCodexRateLimits(result)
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
	for _, account := range m.claudeUsageAccounts() {
		go m.refreshClaudeUsage(account)
	}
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
	ctx, ok := m.asking("antigravity")
	if !ok {
		return
	}
	defer m.asked("antigravity")
	ctx, cancel := context.WithTimeout(ctx, 40*time.Second)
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
