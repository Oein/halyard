// Package sysstat reads how busy the server's machine is: CPU, memory,
// disk, temperatures and network, for the clients' footer.
package sysstat

import (
	"os"
	"runtime"
	"sort"
	"sync"
	"time"
)

// Stats is one reading. Fields a platform cannot read are left zero (and
// the lists empty); Supported is false where nothing can be read.
type Stats struct {
	Supported bool      `json:"supported"`
	Host      string    `json:"host,omitempty"`
	OS        string    `json:"os"`
	Cores     int       `json:"cores"`
	CPU       float64   `json:"cpu"` // percent of all cores, since the last reading
	Load      []float64 `json:"load,omitempty"`
	MemUsed   uint64    `json:"memUsed"`
	MemTotal  uint64    `json:"memTotal"`
	SwapUsed  uint64    `json:"swapUsed"`
	SwapTotal uint64    `json:"swapTotal"`
	DiskUsed  uint64    `json:"diskUsed"`
	DiskTotal uint64    `json:"diskTotal"`
	// Every disk mounted, the root's first; DiskUsed and DiskTotal are the
	// root's.
	Disks  []Disk  `json:"disks"`
	Uptime float64 `json:"uptime"` // seconds
	// The CPU's temperature where a sensor is known to be it, in °C.
	CPUTemp float64 `json:"cpuTemp,omitempty"`
	Temps   []Temp  `json:"temps"`
	// Bytes a second, in and out, over the machine's own interfaces.
	RxRate float64 `json:"rxRate"`
	TxRate float64 `json:"txRate"`
	Ifaces []Iface `json:"ifaces"`
}

type Disk struct {
	Mount string `json:"mount"`
	FS    string `json:"fs"`
	Used  uint64 `json:"used"`
	Total uint64 `json:"total"`
}

type Temp struct {
	Name    string  `json:"name"`
	Celsius float64 `json:"c"`
}

type Iface struct {
	Name   string  `json:"name"`
	Up     bool    `json:"up"`
	RxRate float64 `json:"rxRate"`
	TxRate float64 `json:"txRate"`
}

// counters are what rates are worked out from: the previous reading's.
type counters struct {
	at       time.Time
	cpuBusy  uint64
	cpuTotal uint64
	rx, tx   map[string]uint64
}

var (
	mu     sync.Mutex
	last   counters
	cached Stats
	readAt time.Time
)

// minGap is the least time between readings: clients asking together
// share one, and rates over a shorter span would jump about.
const minGap = time.Second

// Get reads the machine now, or returns the reading of under [minGap] ago.
func Get() Stats {
	mu.Lock()
	defer mu.Unlock()
	now := time.Now()
	if !readAt.IsZero() && now.Sub(readAt) < minGap {
		return cached
	}
	s := Stats{OS: runtime.GOOS, Cores: runtime.NumCPU(), Temps: []Temp{}, Ifaces: []Iface{}, Disks: []Disk{}}
	s.Host, _ = os.Hostname()
	next := read(&s, last, now)
	next.at = now
	last, cached, readAt = next, s, now
	return s
}

// rate is how fast a counter went from a to b over dt, or 0 when it went
// back (reset, or wrapped).
func rate(a, b uint64, dt time.Duration) float64 {
	if b < a || dt <= 0 {
		return 0
	}
	return float64(b-a) / dt.Seconds()
}

// tidyTemps keeps one reading a name (the hottest), the hottest first and
// at most 16, and picks the CPU's: the hottest of the sensors [isCPU]
// takes for its.
func tidyTemps(read []Temp, isCPU func(name string) bool) ([]Temp, float64) {
	byName := map[string]int{}
	var out []Temp
	var cpu float64
	for _, t := range read {
		if isCPU(t.Name) && t.Celsius > cpu {
			cpu = t.Celsius
		}
		if i, ok := byName[t.Name]; ok {
			out[i].Celsius = max(out[i].Celsius, t.Celsius)
			continue
		}
		byName[t.Name] = len(out)
		out = append(out, t)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Celsius > out[j].Celsius })
	if len(out) > 16 {
		out = out[:16]
	}
	return out, cpu
}
