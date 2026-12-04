package sysstat

import (
	"bufio"
	"bytes"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func read(s *Stats, prev counters, now time.Time) counters {
	next := counters{rx: map[string]uint64{}, tx: map[string]uint64{}}
	s.Supported = true
	dt := now.Sub(prev.at)

	if busy, total, ok := cpuTimes(); ok {
		next.cpuBusy, next.cpuTotal = busy, total
		if !prev.at.IsZero() && total > prev.cpuTotal && busy >= prev.cpuBusy {
			s.CPU = 100 * float64(busy-prev.cpuBusy) / float64(total-prev.cpuTotal)
		}
	}
	readMem(s)
	if b, err := os.ReadFile("/proc/loadavg"); err == nil {
		f := strings.Fields(string(b))
		for _, f := range f[:min(3, len(f))] {
			v, _ := strconv.ParseFloat(f, 64)
			s.Load = append(s.Load, v)
		}
	}
	if b, err := os.ReadFile("/proc/uptime"); err == nil {
		if f := strings.Fields(string(b)); len(f) > 0 {
			s.Uptime, _ = strconv.ParseFloat(f[0], 64)
		}
	}
	readDisks(s)
	readTemps(s)
	readNet(s, prev, next, dt)
	return next
}

// cpuTimes is the first line of /proc/stat: all cores' jiffies, busy and
// in all (iowait counts as idle; guest time is in user already).
func cpuTimes() (busy, total uint64, ok bool) {
	b, err := os.ReadFile("/proc/stat")
	if err != nil {
		return 0, 0, false
	}
	line, _, _ := bytes.Cut(b, []byte("\n"))
	f := strings.Fields(string(line))
	if len(f) < 5 || f[0] != "cpu" {
		return 0, 0, false
	}
	for i, x := range f[1:] {
		if i >= 8 { // guest, guest_nice: counted in user and nice
			break
		}
		v, _ := strconv.ParseUint(x, 10, 64)
		total += v
		if i != 3 && i != 4 { // idle, iowait
			busy += v
		}
	}
	return busy, total, true
}

func readMem(s *Stats) {
	f, err := os.Open("/proc/meminfo")
	if err != nil {
		return
	}
	defer f.Close()
	m := map[string]uint64{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		k, v, ok := strings.Cut(sc.Text(), ":")
		if !ok {
			continue
		}
		n, _ := strconv.ParseUint(strings.TrimSuffix(strings.TrimSpace(v), " kB"), 10, 64)
		m[k] = n * 1024
	}
	s.MemTotal = m["MemTotal"]
	if avail, ok := m["MemAvailable"]; ok && avail <= s.MemTotal {
		s.MemUsed = s.MemTotal - avail
	} else if free := m["MemFree"] + m["Buffers"] + m["Cached"]; free <= s.MemTotal {
		s.MemUsed = s.MemTotal - free
	}
	s.SwapTotal = m["SwapTotal"]
	if m["SwapFree"] <= s.SwapTotal {
		s.SwapUsed = s.SwapTotal - m["SwapFree"]
	}
}

// cpuSensors are the hwmon drivers that measure the CPU package.
var cpuSensors = map[string]bool{"k10temp": true, "coretemp": true, "zenpower": true, "cpu_thermal": true, "cpu-thermal": true, "soc_thermal": true}

// readTemps reads the hwmon sensors: one entry a sensor, named by its
// driver and label.
func readTemps(s *Stats) {
	dirs, _ := filepath.Glob("/sys/class/hwmon/hwmon*")
	for _, d := range dirs {
		name := readLine(filepath.Join(d, "name"))
		inputs, _ := filepath.Glob(filepath.Join(d, "temp*_input"))
		sort.Strings(inputs)
		for _, in := range inputs {
			v, err := strconv.ParseFloat(readLine(in), 64)
			if err != nil || v <= 0 {
				continue
			}
			c := v / 1000
			label := readLine(strings.TrimSuffix(in, "_input") + "_label")
			full := name
			if label != "" {
				full += " " + label
			}
			s.Temps = append(s.Temps, Temp{Name: full, Celsius: c})
			if cpuSensors[name] && s.CPUTemp == 0 {
				s.CPUTemp = c // the first: Tctl, Package id 0
			}
		}
		if len(s.Temps) >= 16 {
			break
		}
	}
}

// readNet reads /proc/net/dev. The totals count the physical interfaces
// (bridges and veths carry the same traffic again), or, where there are
// none (a container), every one but loopback.
func readNet(s *Stats, prev, next counters, dt time.Duration) {
	b, err := os.ReadFile("/proc/net/dev")
	if err != nil {
		return
	}
	var all, physical []Iface
	for _, line := range strings.Split(string(b), "\n")[2:] {
		name, rest, ok := strings.Cut(line, ":")
		name = strings.TrimSpace(name)
		if !ok || name == "lo" {
			continue
		}
		f := strings.Fields(rest)
		if len(f) < 9 {
			continue
		}
		rx, _ := strconv.ParseUint(f[0], 10, 64)
		tx, _ := strconv.ParseUint(f[8], 10, 64)
		next.rx[name], next.tx[name] = rx, tx
		it := Iface{Name: name, Up: readLine("/sys/class/net/"+name+"/operstate") == "up"}
		if p, seen := prev.rx[name]; seen && !prev.at.IsZero() {
			it.RxRate = rate(p, rx, dt)
			it.TxRate = rate(prev.tx[name], tx, dt)
		}
		all = append(all, it)
		if _, err := os.Stat("/sys/class/net/" + name + "/device"); err == nil {
			physical = append(physical, it)
		}
	}
	counted := physical
	if len(counted) == 0 {
		counted = all
	}
	for _, it := range counted {
		s.RxRate += it.RxRate
		s.TxRate += it.TxRate
	}
	// The busiest first, up before down; a few, not every veth.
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

// diskFS are the filesystems that hold files on a disk, rather than in
// memory or in the kernel.
var diskFS = map[string]bool{
	"ext2": true, "ext3": true, "ext4": true, "xfs": true, "btrfs": true, "zfs": true, "f2fs": true,
	"vfat": true, "exfat": true, "ntfs": true, "ntfs3": true, "fuseblk": true, "jfs": true, "reiserfs": true,
	"bcachefs": true, "nfs": true, "nfs4": true, "cifs": true, "smb3": true, "9p": true, "virtiofs": true,
}

// readDisks reads the mounts: each device (or dataset) once, at its
// shortest mount point, the root first. Where nothing on a disk is
// mounted (a container on an overlay), the root alone.
func readDisks(s *Stats) {
	seen := map[string]int{}
	add := func(dev, mount, fs string) {
		var st syscall.Statfs_t
		if syscall.Statfs(mount, &st) != nil || st.Blocks == 0 {
			return
		}
		bs := uint64(st.Bsize)
		d := Disk{Mount: mount, FS: fs, Total: st.Blocks * bs, Used: (st.Blocks - st.Bfree) * bs}
		if i, ok := seen[dev]; ok {
			if mount == "/" || (s.Disks[i].Mount != "/" && len(mount) < len(s.Disks[i].Mount)) {
				s.Disks[i] = d
			}
			return
		}
		seen[dev] = len(s.Disks)
		s.Disks = append(s.Disks, d)
	}
	if b, err := os.ReadFile("/proc/mounts"); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			f := strings.Fields(line)
			if len(f) < 3 || !diskFS[f[2]] {
				continue
			}
			// Mount points escape spaces and the like as octal.
			mount, _ := strconv.Unquote(`"` + strings.ReplaceAll(f[1], `"`, `\"`) + `"`)
			if mount == "" {
				mount = f[1]
			}
			add(f[0], mount, f[2])
		}
	}
	if _, ok := seen["/"]; !ok && !hasMount(s.Disks, "/") {
		add("/", "/", "")
	}
	sort.SliceStable(s.Disks, func(i, j int) bool { return s.Disks[i].Mount == "/" && s.Disks[j].Mount != "/" })
	if len(s.Disks) > 12 {
		s.Disks = s.Disks[:12]
	}
	if len(s.Disks) > 0 && s.Disks[0].Mount == "/" {
		s.DiskUsed, s.DiskTotal = s.Disks[0].Used, s.Disks[0].Total
	}
}

func hasMount(disks []Disk, mount string) bool {
	for _, d := range disks {
		if d.Mount == mount {
			return true
		}
	}
	return false
}

func rootMount() string { return "/" }

func readLine(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}
