//go:build darwin || windows

package sysstat

import (
	"context"
	"net"
	"sort"
	"strings"
	"time"

	"github.com/shirou/gopsutil/v4/cpu"
	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/mem"
	psnet "github.com/shirou/gopsutil/v4/net"
	"github.com/shirou/gopsutil/v4/sensors"
)

// On macOS and Windows the machine is read through gopsutil (without cgo:
// libSystem through purego on macOS, the Win32 API and WMI on Windows);
// what differs between the two is in sysstat_darwin.go and
// sysstat_windows.go: which disks and interfaces count, what the sensors
// are called, and which of them is the CPU.

func read(s *Stats, prev counters, now time.Time) counters {
	next := counters{rx: map[string]uint64{}, tx: map[string]uint64{}}
	s.Supported = true
	dt := now.Sub(prev.at)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	if t, err := cpu.TimesWithContext(ctx, false); err == nil && len(t) > 0 {
		// In milliseconds, as counters keep whole numbers.
		total := t[0].Total()
		next.cpuTotal = uint64(total * 1000)
		next.cpuBusy = uint64((total - t[0].Idle - t[0].Iowait) * 1000)
		if !prev.at.IsZero() && next.cpuTotal > prev.cpuTotal && next.cpuBusy >= prev.cpuBusy {
			s.CPU = min(100, 100*float64(next.cpuBusy-prev.cpuBusy)/float64(next.cpuTotal-prev.cpuTotal))
		}
	}
	s.Load = loadAvg()
	if v, err := mem.VirtualMemoryWithContext(ctx); err == nil {
		s.MemTotal, s.MemUsed = v.Total, v.Used
	}
	if sw, err := mem.SwapMemoryWithContext(ctx); err == nil {
		s.SwapTotal, s.SwapUsed = sw.Total, sw.Used
	}
	if up, err := host.UptimeWithContext(ctx); err == nil {
		s.Uptime = float64(up)
	}
	readDisks(ctx, s)
	readTemps(s, now)
	readNet(ctx, s, prev, next, dt)
	return next
}

// The partitions change seldom, and listing them asks every drive (a
// slow one, on Windows): they are listed again only now and then.
var (
	parts   []disk.PartitionStat
	partsAt time.Time
)

func readDisks(ctx context.Context, s *Stats) {
	if partsAt.IsZero() || time.Since(partsAt) > time.Minute {
		if p, err := disk.PartitionsWithContext(ctx, false); err == nil {
			parts = p
		}
		partsAt = time.Now()
	}
	root := rootMount()
	seen := map[string]bool{}
	for _, p := range parts {
		if !diskCounts(p) || seen[p.Mountpoint] {
			continue
		}
		seen[p.Mountpoint] = true
		u, err := disk.UsageWithContext(ctx, p.Mountpoint)
		if err != nil || u.Total == 0 {
			continue
		}
		s.Disks = append(s.Disks, Disk{Mount: p.Mountpoint, FS: p.Fstype, Used: u.Used, Total: u.Total})
	}
	if !seen[root] {
		if u, err := disk.UsageWithContext(ctx, root); err == nil && u.Total > 0 {
			s.Disks = append(s.Disks, Disk{Mount: root, FS: u.Fstype, Used: u.Used, Total: u.Total})
		}
	}
	sort.SliceStable(s.Disks, func(i, j int) bool {
		return strings.EqualFold(s.Disks[i].Mount, root) && !strings.EqualFold(s.Disks[j].Mount, root)
	})
	if len(s.Disks) > 12 {
		s.Disks = s.Disks[:12]
	}
	if len(s.Disks) > 0 && strings.EqualFold(s.Disks[0].Mount, root) {
		s.DiskUsed, s.DiskTotal = s.Disks[0].Used, s.Disks[0].Total
	}
}

// Sensors are slow to read on some machines (WMI on Windows), and change
// slowly: they are read every [tempsEvery], and where they fail again and
// again, seldom.
const tempsEvery = 10 * time.Second

var (
	temps     []Temp
	cpuTemp   float64
	tempsAt   time.Time
	tempsFail int
)

func readTemps(s *Stats, now time.Time) {
	wait := tempsEvery
	if tempsFail >= 3 {
		wait = 5 * time.Minute
	}
	if tempsAt.IsZero() || now.Sub(tempsAt) >= wait {
		tempsAt = now
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		got, err := sensors.TemperaturesWithContext(ctx)
		cancel()
		var read []Temp
		for _, t := range got {
			// Unplugged sensors read 0, and broken ones absurdly.
			if t.Temperature <= 0 || t.Temperature > 150 {
				continue
			}
			read = append(read, Temp{Name: sensorName(t.SensorKey), Celsius: t.Temperature})
		}
		if len(read) == 0 && err != nil {
			tempsFail++
		} else {
			tempsFail = 0
		}
		temps, cpuTemp = tidyTemps(read, isCPUSensor)
	}
	s.Temps = append(s.Temps, temps...)
	s.CPUTemp = cpuTemp
}

// readNet counts the interfaces [ifaceCounts] takes for the machine's own
// (or, where it takes none, every one but loopback).
func readNet(ctx context.Context, s *Stats, prev, next counters, dt time.Duration) {
	io, err := psnet.IOCountersWithContext(ctx, true)
	if err != nil {
		return
	}
	up := map[string]bool{}
	loop := map[string]bool{}
	if ifs, err := net.Interfaces(); err == nil {
		for _, i := range ifs {
			up[i.Name] = i.Flags&net.FlagUp != 0 && i.Flags&net.FlagRunning != 0
			loop[i.Name] = i.Flags&net.FlagLoopback != 0
		}
	}
	var all, own []Iface
	for _, c := range io {
		if loop[c.Name] {
			continue
		}
		next.rx[c.Name], next.tx[c.Name] = c.BytesRecv, c.BytesSent
		it := Iface{Name: c.Name, Up: up[c.Name]}
		if p, seen := prev.rx[c.Name]; seen && !prev.at.IsZero() {
			it.RxRate = rate(p, c.BytesRecv, dt)
			it.TxRate = rate(prev.tx[c.Name], c.BytesSent, dt)
		}
		all = append(all, it)
		if ifaceCounts(c.Name) {
			own = append(own, it)
		}
	}
	counted := own
	if len(counted) == 0 {
		counted = all
	}
	for _, it := range counted {
		s.RxRate += it.RxRate
		s.TxRate += it.TxRate
	}
	sort.SliceStable(counted, func(i, j int) bool {
		if counted[i].Up != counted[j].Up {
			return counted[i].Up
		}
		return counted[i].RxRate+counted[i].TxRate > counted[j].RxRate+counted[j].TxRate
	})
	if len(counted) > 6 {
		counted = counted[:6]
	}
	s.Ifaces = append(s.Ifaces, counted...)
}
