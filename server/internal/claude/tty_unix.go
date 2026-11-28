//go:build !windows

package claude

import (
	"os"
	"os/exec"
	"strconv"
	"strings"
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

// Kill ends claude and everything it started: claude leads its own
// session (the pty's), and an MCP server or a background shell in another
// process group of that session would outlive it otherwise.
func (t *unixTTY) Kill() error {
	pid := t.cmd.Process.Pid
	_ = syscall.Kill(-pid, syscall.SIGKILL)
	killSession(pid)
	return t.cmd.Process.Kill()
}

// killSession kills the processes whose session id is sid (Linux; a no-op
// where /proc has no such files).
func killSession(sid int) {
	dirs, _ := os.ReadDir("/proc")
	for _, d := range dirs {
		pid, err := strconv.Atoi(d.Name())
		if err != nil || pid == sid {
			continue
		}
		b, err := os.ReadFile("/proc/" + d.Name() + "/stat")
		if err != nil {
			continue
		}
		// pid (comm) state ppid pgrp session …; comm may hold spaces.
		s := string(b)
		i := strings.LastIndexByte(s, ')')
		if i < 0 {
			continue
		}
		f := strings.Fields(s[i+1:])
		if len(f) > 3 {
			if n, _ := strconv.Atoi(f[3]); n == sid {
				_ = syscall.Kill(pid, syscall.SIGKILL)
			}
		}
	}
}

// processGone reports whether no process has the given id.
func processGone(pid int) bool {
	return syscall.Kill(pid, 0) == syscall.ESRCH
}
