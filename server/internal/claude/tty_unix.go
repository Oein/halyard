//go:build !windows

package claude

import (
	"os"
	"os/exec"
	"syscall"

	"github.com/creack/pty"
)

type unixTTY struct {
	*os.File
	cmd *exec.Cmd
}

func startTTY(path string, args []string, dir string, env []string, cols, rows int) (tty, error) {
	cmd := exec.Command(path, args...)
	cmd.Dir = dir
	cmd.Env = env
	f, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	if err != nil {
		return nil, err
	}
	return &unixTTY{File: f, cmd: cmd}, nil
}

func (t *unixTTY) Resize(cols, rows int) error {
	return pty.Setsize(t.File, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
}

func (t *unixTTY) Wait() error   { return t.cmd.Wait() }
func (t *unixTTY) Pid() int      { return t.cmd.Process.Pid }
func (t *unixTTY) Hangup() error { return t.cmd.Process.Signal(syscall.SIGHUP) }
func (t *unixTTY) Kill() error   { return t.cmd.Process.Kill() }

// processGone reports whether no process has the given id.
func processGone(pid int) bool {
	return syscall.Kill(pid, 0) == syscall.ESRCH
}
