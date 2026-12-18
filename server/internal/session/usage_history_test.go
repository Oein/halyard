package session

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/proto"
)

func histManager(t *testing.T) (*Manager, string) {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("RCLD_DATA_DIR", dir)
	t.Setenv("RCLD_CONFIG_DIR", t.TempDir())
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	return &Manager{cfg: cfg}, filepath.Join(dir, "usage-history.jsonl")
}

func use(minutes int, p float64) proto.AgentUsage {
	return proto.AgentUsage{Windows: []proto.UsageWindow{{Minutes: minutes, UsedPercent: p, ResetsAt: time.Unix(1_800_000_000, 0)}}}
}

func series(m *Manager, agent, account string) []proto.UsagePoint {
	h := m.UsageHistory(proto.UsageHistoryParams{Agent: agent, Account: account})
	if len(h.Windows) == 0 {
		return nil
	}
	return h.Windows[0].Points
}

func TestHistoryRules(t *testing.T) {
	m, _ := histManager(t)
	t0 := time.Now().Add(-10 * time.Hour)
	at := func(d time.Duration, p float64) { m.recordUsageAt("codex", use(300, p), t0.Add(d)) }
	at(0, 10)
	at(time.Minute, 10)                                                       // unchanged: skipped
	at(2*time.Minute, 11)                                                     // small change too soon: skipped
	at(6*time.Minute, 12)                                                     // kept
	at(20*time.Minute, 12)                                                    // unchanged, within 30 min: skipped
	at(40*time.Minute, 12)                                                    // unchanged for 30 min: kept
	at(41*time.Minute, 3)                                                     // a reset: kept at once
	m.recordUsageAt("codex", proto.AgentUsage{Error: "x"}, t0.Add(time.Hour)) // failed: ignored
	pts := series(m, "codex", "")
	var got []float64
	for _, p := range pts {
		got = append(got, p.P)
	}
	want := []float64{10, 12, 12, 3}
	if len(got) != len(want) {
		t.Fatalf("got %v want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("got %v want %v", got, want)
		}
	}
}

func TestHistoryPruneAndAccounts(t *testing.T) {
	m, _ := histManager(t)
	now := time.Now()
	m.recordUsageAt("claude", use(300, 5), now.Add(-31*24*time.Hour))
	m.recordUsageAt("claude", use(300, 50), now)
	if pts := series(m, "claude", "main"); len(pts) != 1 || pts[0].P != 50 {
		t.Fatalf("old point kept: %+v", pts)
	}
	m.recordUsageAt("claude@a1", use(300, 70), now)
	if pts := series(m, "claude", "a1"); len(pts) != 1 || pts[0].P != 70 {
		t.Fatalf("account series: %+v", pts)
	}
	if pts := series(m, "claude", ""); len(pts) != 1 || pts[0].P != 50 {
		t.Fatalf("main mixed up: %+v", pts)
	}
	m.forgetUsageHistory("a1")
	if pts := series(m, "claude", "a1"); len(pts) != 0 {
		t.Fatalf("not removed: %+v", pts)
	}
	if pts := series(m, "claude", ""); len(pts) != 1 {
		t.Fatal("main removed too")
	}
}

func TestHistoryPersists(t *testing.T) {
	m, path := histManager(t)
	now := time.Now()
	m.recordUsageAt("codex", use(300, 20), now.Add(-time.Hour))
	m.recordUsageAt("codex", use(300, 25), now)
	m.histWrite()
	// A torn tail and garbage lines are skipped.
	f, _ := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	f.WriteString("garbage\n{\"k\":\"codex\",\"m\":300,\"t\":17")
	f.Close()
	m2 := &Manager{cfg: m.cfg}
	if pts := series(m2, "codex", ""); len(pts) != 2 || pts[1].P != 25 {
		t.Fatalf("after restart: %+v", pts)
	}
	if b, _ := os.ReadFile(path); len(b) == 0 {
		t.Fatal("empty file")
	}
}

// A month of points is cut down without holes the app would take for time
// not measured (two hours), and with every reset.
func TestHistoryThin(t *testing.T) {
	now := time.Now()
	var pts []histPoint
	resets := 0
	for i := 30 * 24 * 12; i >= 0; i-- { // every 5 minutes, reset every 5 hours
		p := histPoint{T: now.Add(-time.Duration(i) * 5 * time.Minute).Unix(), P: float64(60 - i%60)}
		if n := len(pts); n > 0 && p.P < pts[n-1].P {
			resets++
		}
		pts = append(pts, p)
	}
	out := thinPoints(pts, now)
	if len(out) > 1600 || len(out) < 800 {
		t.Fatalf("%d points of %d", len(out), len(pts))
	}
	drops, day := 0, 0
	for i := 1; i < len(out); i++ {
		if out[i].P < out[i-1].P {
			drops++
		}
		if out[i].T-out[i-1].T >= 2*3600 {
			t.Fatalf("a hole of %ds", out[i].T-out[i-1].T)
		}
		if now.Unix()-out[i].T <= 24*3600 {
			day++
		}
	}
	if drops != resets || day < 288 {
		t.Fatalf("drops %d of %d, %d points of the last day", drops, resets, day)
	}
}
