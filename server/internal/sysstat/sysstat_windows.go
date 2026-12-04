package sysstat

import (
	"os"
	"strings"

	"github.com/shirou/gopsutil/v4/disk"
)

// Windows keeps no load average.
func loadAvg() []float64 { return nil }

func rootMount() string {
	if d := os.Getenv("SystemDrive"); d != "" {
		return strings.ToUpper(d)
	}
	return "C:"
}

// diskCounts: gopsutil lists the local drives (not a network drive, which
// may take long to answer); of those, a disc in a drive is always full
// and not storage to watch.
func diskCounts(p disk.PartitionStat) bool {
	switch strings.ToUpper(p.Fstype) {
	case "CDFS", "UDF":
		return false
	}
	return p.Mountpoint != ""
}

// virtualIfaces are adapters that carry the machine's traffic again, or
// a VM's: not counted in its own.
var virtualIfaces = []string{
	"vethernet", "loopback", "isatap", "teredo", "6to4", "virtualbox", "vmware", "hyper-v",
	"wsl", "npcap", "tailscale", "zerotier", "wireguard", "openvpn", "tap-", "vpn", "bluetooth",
}

func ifaceCounts(name string) bool {
	n := strings.ToLower(name)
	for _, v := range virtualIfaces {
		if strings.Contains(n, v) {
			return false
		}
	}
	return true
}

// The ACPI thermal zones ("ACPI\ThermalZone\TZ00_0"), by their zone.
func sensorName(key string) string {
	k := key
	if i := strings.LastIndex(k, `\`); i >= 0 {
		k = k[i+1:]
	}
	k = strings.TrimSuffix(k, "_0")
	if k == "" {
		return key
	}
	return "Thermal zone " + k
}

// isCPUSensor: Windows tells the zones' places only by their firmware's
// names; a CPU's is commonly CPUZ or one with "CPU" in it.
func isCPUSensor(name string) bool {
	return strings.Contains(strings.ToUpper(name), "CPU")
}
