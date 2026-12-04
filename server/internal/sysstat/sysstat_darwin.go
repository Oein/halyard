package sysstat

import (
	"strings"

	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/load"
)

func loadAvg() []float64 {
	if a, err := load.Avg(); err == nil {
		return []float64{a.Load1, a.Load5, a.Load15}
	}
	return nil
}

func rootMount() string { return "/" }

// diskCounts keeps the disks a person sees: the startup disk at /, and
// what is mounted under /Volumes. The startup disk's other volumes (Data,
// Preboot, VM...) share its container, whose use / already shows.
func diskCounts(p disk.PartitionStat) bool {
	switch p.Fstype {
	case "devfs", "autofs", "nullfs", "lifs", "":
		return false
	}
	m := p.Mountpoint
	return m == "/" || (strings.HasPrefix(m, "/Volumes/") && !strings.HasPrefix(m, "/Volumes/com.apple."))
}

// ifaceCounts: en0, en1... are the Mac's own Ethernet and Wi-Fi; utun
// (VPNs), awdl, llw, bridge and the like carry their traffic again.
func ifaceCounts(name string) bool { return strings.HasPrefix(name, "en") }

// Intel Macs' SMC keys, by what they measure; Apple silicon's sensors
// come named already.
var smcNames = map[string]string{
	"TA0P": "Ambient", "TA1P": "Ambient 2",
	"TC0D": "CPU die", "TC0E": "CPU die (virtual)", "TC0F": "CPU die (filtered)",
	"TC0H": "CPU heatsink", "TC0P": "CPU proximity",
	"TB0T": "Enclosure base", "TB1T": "Enclosure base 2", "TB2T": "Enclosure base 3", "TB3T": "Enclosure base 4",
	"TG0D": "GPU die", "TG0H": "GPU heatsink", "TG0P": "GPU proximity",
	"TH0P": "Drive bay", "TL0P": "LCD", "TM0S": "Memory slot", "TM0P": "Memory",
	"TN0H": "Northbridge heatsink", "TN0D": "Northbridge die", "TN0P": "Northbridge proximity",
	"TI0P": "Thunderbolt", "TI1P": "Thunderbolt 2", "TW0P": "Wireless", "Ts0P": "Palm rest",
	"TPCD": "Platform controller hub",
}

func sensorName(key string) string {
	if n, ok := smcNames[key]; ok {
		return n
	}
	return key
}

// isCPUSensor: on Intel the SMC's CPU keys; on Apple silicon the CPU
// clusters' ("pACC MTR Temp Sensor0", "eACC ...") and the dies' ("PMU tdie1").
func isCPUSensor(name string) bool {
	return strings.HasPrefix(name, "CPU ") || strings.Contains(name, "ACC MTR") || strings.Contains(name, "tdie")
}
