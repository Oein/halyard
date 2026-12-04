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
