package sysstat

import (
	"runtime"
	"testing"
	"time"
)

func TestGet(t *testing.T) {
	s := Get()
	switch runtime.GOOS {
	case "linux", "darwin", "windows":
	default:
		return
	}
	if !s.Supported || len(s.Disks) == 0 || s.Disks[0].Mount != rootMount() || s.DiskTotal == 0 || s.MemTotal == 0 || s.MemUsed > s.MemTotal || s.Cores == 0 {
		t.Fatalf("first reading: %+v", s)
	}
	if again := Get(); again.Uptime != s.Uptime {
		t.Fatalf("a reading within a second is not the cached one")
	}
	time.Sleep(minGap + 50*time.Millisecond)
	s = Get()
	if s.CPU < 0 || s.CPU > 100 {
		t.Fatalf("cpu %v", s.CPU)
	}
	t.Logf("%+v", s)
}

func TestTidyTemps(t *testing.T) {
	isCPU := func(n string) bool { return n == "pACC MTR Temp Sensor0" || n == "PMU tdie1" }
	got, cpu := tidyTemps([]Temp{
		{"NAND CH0 temp", 40},
		{"pACC MTR Temp Sensor0", 55},
		{"PMU tdie1", 61},
		{"NAND CH0 temp", 42},
		{"gas gauge battery", 30},
	}, isCPU)
	if cpu != 61 {
		t.Fatalf("cpu %v", cpu)
	}
	want := []Temp{{"PMU tdie1", 61}, {"pACC MTR Temp Sensor0", 55}, {"NAND CH0 temp", 42}, {"gas gauge battery", 30}}
	if len(got) != len(want) {
		t.Fatalf("got %v", got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("got %v", got)
		}
	}
}

func TestAppleSensorName(t *testing.T) {
	for key, want := range map[string]string{
		"pACC MTR Temp Sensor0":     "CPU performance core 1",
		"eACC MTR Temp Sensor3":     "CPU efficiency core 4",
		"GPU MTR Temp Sensor1":      "GPU core 2",
		"PMGR SOC Die Temp Sensor2": "Power manager die 3",
		"PMU tdie8":                 "Power management unit die 9",
		"PMU tdie13":                "Power management unit die 14",
		"PMU tdev1":                 "Power management unit dev 2",
		"PMU tcal":                  "Power management unit calibration",
		"NAND CH0 temp":             "Disk 1",
		"gas gauge battery":         "Battery",
		// Not ours to name: as they come.
		"PMU TP3w":      "PMU TP3w",
		"NAND CH0 volt": "NAND CH0 volt",
		"PMU tdie":      "PMU tdie",
		"TC0P":          "TC0P",
	} {
		if got := appleSensorName(key); got != want {
			t.Errorf("%q: got %q, want %q", key, got, want)
		}
	}
	// The dies are the CPU's reading where the clusters have no sensors;
	// the unit's other readings are not.
	for name, want := range map[string]bool{
		appleSensorName("pACC MTR Temp Sensor0"): true,
		appleSensorName("PMU tdie8"):             true,
		"CPU die":                                true,
		appleSensorName("PMU tdev1"):             false,
		appleSensorName("PMU tcal"):              false,
		appleSensorName("GPU MTR Temp Sensor1"):  false,
		"Battery":                                false,
	} {
		if got := isAppleCPUSensor(name); got != want {
			t.Errorf("isAppleCPUSensor(%q) = %v", name, got)
		}
	}
}
