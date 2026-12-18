package session

import (
	"bufio"
	"bytes"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/config"
	"remotecl/server/internal/proto"
)

// The usage over time, for the app's graph: a few points per window of
// each usage key (claude, claude@<account>, codex, antigravity), kept in
// usage-history.jsonl in the data dir. Only times, percentages and reset
// times: no account details.

const (
	histKeep     = 30 * 24 * time.Hour // how far back
	histBeat     = 25 * time.Minute    // an unchanged figure is noted this often: at each usageTick
	histMinStep  = 5 * time.Minute     // a changed one, at most this often
	histFlush    = 5 * time.Minute     // the file is written this often, at most
	histMaxLines = 200000              // what is read back, at most
	// usageTick is how often the agents are asked with nobody connected.
	usageTick = 30 * time.Minute
)

type histPoint struct {
	T int64   `json:"t"` // unix seconds
	P float64 `json:"p"` // percent used
	R int64   `json:"r,omitempty"`
}

type histWindow struct {
	Minutes int
	Label   string
}

type histLine struct {
	K string  `json:"k"`
	M int     `json:"m"`
	L string  `json:"l,omitempty"`
	T int64   `json:"t"`
	P float64 `json:"p"`
	R int64   `json:"r,omitempty"`
}

type usageHistory struct {
	mu      sync.Mutex
	loaded  bool
	series  map[string]map[histWindow][]histPoint
	dirty   bool
	pending bool // a write is scheduled
}

// histPath is the file, empty when there is no data dir.
func (m *Manager) histPath() string {
	if m.cfg == nil || m.cfg.DataDir() == "" {
		return ""
	}
	return filepath.Join(m.cfg.DataDir(), "usage-history.jsonl")
}

// load reads the file once; the caller holds h.mu.
func (m *Manager) histLoad() {
	h := &m.hist
	if h.loaded {
		return
	}
	h.loaded = true
	h.series = map[string]map[histWindow][]histPoint{}
	path := m.histPath()
	if path == "" {
		return
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return
	}
	cut := time.Now().Add(-histKeep).Unix()
	sc := bufio.NewScanner(bytes.NewReader(b))
	sc.Buffer(make([]byte, 0, 4096), 1<<20)
	for n := 0; sc.Scan() && n < histMaxLines; n++ {
		var l histLine
		// A line that does not read (a torn tail) is left out.
		if json.Unmarshal(sc.Bytes(), &l) != nil || l.K == "" || l.T < cut {
			continue
		}
		h.add(l.K, histWindow{l.M, l.L}, histPoint{l.T, clampPercent(l.P), l.R})
	}
}

func (h *usageHistory) add(key string, w histWindow, p histPoint) {
	if h.series[key] == nil {
		h.series[key] = map[histWindow][]histPoint{}
	}
	h.series[key][w] = append(h.series[key][w], p)
}

// recordUsage notes u, the usage of key, in the history.
func (m *Manager) recordUsage(key string, u proto.AgentUsage) {
	m.recordUsageAt(key, u, time.Now())
}

func (m *Manager) recordUsageAt(key string, u proto.AgentUsage, now time.Time) {
	// A failed answer says nothing of the usage.
	if len(u.Windows) == 0 {
		return
	}
	h := &m.hist
	h.mu.Lock()
	defer h.mu.Unlock()
	m.histLoad()
	for _, w := range u.Windows {
		id := histWindow{w.Minutes, w.Label}
		pts := h.series[key][id]
		p := histPoint{T: now.Unix(), P: clampPercent(w.UsedPercent)}
		if !w.ResetsAt.IsZero() {
			p.R = w.ResetsAt.Unix()
		}
		if n := len(pts); n > 0 {
			last := pts[n-1]
			age := now.Sub(time.Unix(last.T, 0))
			switch {
			case p.P < last.P: // a reset: always
			case p.P == last.P && age < histBeat:
				continue
			case p.P != last.P && age < histMinStep:
				continue
			}
		}
		h.add(key, id, p)
		h.dirty = true
		// Old points go when they are far past.
		cut := now.Add(-histKeep).Unix()
		pts = h.series[key][id]
		if pts[0].T < cut {
			i := sort.Search(len(pts), func(i int) bool { return pts[i].T >= cut })
			h.series[key][id] = append([]histPoint(nil), pts[i:]...)
		}
	}
	m.histSchedule()
}

// histSchedule writes the file soon, once for the changes meanwhile; the
// caller holds h.mu.
func (m *Manager) histSchedule() {
	h := &m.hist
	if h.pending || !h.dirty || m.histPath() == "" {
		return
	}
	h.pending = true
	time.AfterFunc(histFlush, func() {
		m.hist.mu.Lock()
		m.hist.pending = false
		m.hist.mu.Unlock()
		m.histWrite()
	})
}

// histWrite writes the file whole, atomically.
func (m *Manager) histWrite() {
	path := m.histPath()
	h := &m.hist
	h.mu.Lock()
	if path == "" || !h.dirty {
		h.mu.Unlock()
		return
	}
	var buf bytes.Buffer
	keys := make([]string, 0, len(h.series))
	for k := range h.series {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		for w, pts := range h.series[k] {
			for _, p := range pts {
				b, _ := json.Marshal(histLine{k, w.Minutes, w.Label, p.T, p.P, p.R})
				buf.Write(b)
				buf.WriteByte('\n')
			}
		}
	}
	h.dirty = false
	h.mu.Unlock()
	if err := config.WriteFileAtomic(path, buf.Bytes(), 0o600); err != nil {
		log.Printf("usage history: %v", err)
		h.mu.Lock()
		h.dirty = true
		h.mu.Unlock()
	}
}

// forgetUsageHistory drops the history of a Claude account.
func (m *Manager) forgetUsageHistory(account string) {
	m.hist.mu.Lock()
	m.histLoad()
	delete(m.hist.series, claudeUsageKey(account))
	m.hist.dirty = true
	m.hist.mu.Unlock()
	m.histWrite()
}

// UsageHistory is the series of an agent's usage (usage.history); account
// is a Claude account's id, "main" or empty for the server's own.
func (m *Manager) UsageHistory(p proto.UsageHistoryParams) proto.UsageHistory {
	key := p.Agent
	if key == agents.Claude {
		acc := p.Account
		if acc == proto.MainAccount {
			acc = ""
		}
		key = claudeUsageKey(acc)
	}
	m.hist.mu.Lock()
	m.histLoad()
	out := proto.UsageHistory{Windows: []proto.UsageSeries{}}
	for w, pts := range m.hist.series[key] {
		s := proto.UsageSeries{Minutes: w.Minutes, Label: w.Label, Points: []proto.UsagePoint{}}
		for _, p := range thinPoints(pts, time.Now()) {
			s.Points = append(s.Points, proto.UsagePoint{T: p.T, P: p.P})
		}
		out.Windows = append(out.Windows, s)
	}
	m.hist.mu.Unlock()
	sort.Slice(out.Windows, func(i, j int) bool {
		a, b := out.Windows[i], out.Windows[j]
		if a.Minutes != b.Minutes {
			return a.Minutes < b.Minutes
		}
		return a.Label < b.Label
	})
	return out
}

// thinPoints cuts pts down for the app's graph, which shows a day, a week
// or a month: all of the last day, one for each half hour of the week, one
// for each hour before. (The app takes two hours with none for a hole.)
// What is kept is the last of each such stretch, and every drop (a reset)
// as it was.
func thinPoints(pts []histPoint, now time.Time) []histPoint {
	slot := func(t int64) int64 {
		switch age := now.Unix() - t; {
		case age <= 24*3600:
			return t
		case age <= 7*24*3600:
			return t / 1800
		default:
			return t / 3600
		}
	}
	var out []histPoint
	for i, p := range pts {
		drop := i > 0 && p.P < pts[i-1].P
		// The point before a drop is the top of the climb.
		beforeDrop := i+1 < len(pts) && pts[i+1].P < p.P
		if drop || beforeDrop || i == len(pts)-1 || slot(pts[i+1].T) != slot(p.T) {
			out = append(out, p)
		}
	}
	return out
}

// watchUsage asks the agents on a ticker, so the history has no holes
// while no app is connected, until the manager is shut down.
func (m *Manager) watchUsage() {
	t := time.NewTicker(usageTick)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			m.Usage()
		case <-m.stop:
			return
		}
	}
}
