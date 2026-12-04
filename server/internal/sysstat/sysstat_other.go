//go:build !linux && !darwin && !windows

package sysstat

import "time"

func read(s *Stats, prev counters, now time.Time) counters { return prev }
