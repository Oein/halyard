package sysstat

import (
	"strconv"
	"strings"
)

// Apple silicon's sensors come named by the chip's own parts ("pACC MTR
// Temp Sensor0", "PMU tdie8"). These are the names the Stats app gives
// them (exelban/stats, MIT: Modules/Sensors/values.swift, HIDSensorsList),
// numbered from 1 as it numbers them. A name is the sensor's without its
// number: what stands before the number, and after it.
var appleSensors = []struct{ before, after, name string }{
	{"pACC MTR Temp Sensor", "", "CPU performance core"},
	{"eACC MTR Temp Sensor", "", "CPU efficiency core"},
	{"GPU MTR Temp Sensor", "", "GPU core"},
	{"SOC MTR Temp Sensor", "", "SOC core"},
	{"ANE MTR Temp Sensor", "", "Neural engine"},
	{"ISP MTR Temp Sensor", "", "Image signal processor"},
	{"PMGR SOC Die Temp Sensor", "", "Power manager die"},
	{"PMU tdev", "", "Power management unit dev"},
	{"PMU tdie", "", "Power management unit die"},
	{"NAND CH", " temp", "Disk"},
}

// The ones without a number. Stats leaves the unit's calibration reading
// unnamed.
var appleSensorsAlone = map[string]string{
	"gas gauge battery": "Battery",
	"PMU tcal":          "Power management unit calibration",
}

// appleSensorName is what a person calls one of Apple silicon's sensors,
// or the sensor's own name where it is not one we know.
func appleSensorName(key string) string {
	if n, ok := appleSensorsAlone[key]; ok {
		return n
	}
	for _, s := range appleSensors {
		rest, ok := strings.CutPrefix(key, s.before)
		if !ok {
			continue
		}
		if rest, ok = strings.CutSuffix(rest, s.after); !ok {
			continue
		}
		if i, err := strconv.Atoi(rest); err == nil && i >= 0 {
			return s.name + " " + strconv.Itoa(i+1)
		}
	}
	return key
}

// isAppleCPUSensor: the CPU's clusters, and the dies the power unit
// measures, which are all a chip without the clusters' sensors has.
func isAppleCPUSensor(name string) bool {
	return strings.HasPrefix(name, "CPU ") || strings.HasPrefix(name, "Power management unit die ")
}
