//go:build unix

package sail

import (
	"os"
	"os/signal"
	"syscall"
)

// Idle is a container's first process: it does nothing until the
// container is stopped, and reaps what the commands run in it leave
// behind.
func Idle() {
	sig := make(chan os.Signal, 16)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT, syscall.SIGCHLD)
	for s := range sig {
		if s != syscall.SIGCHLD {
			return
		}
		for {
			if pid, err := syscall.Wait4(-1, nil, syscall.WNOHANG, nil); pid <= 0 || err != nil {
				break
			}
		}
	}
}
