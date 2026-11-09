//go:build windows

package claude

import (
	"context"
	"fmt"
	"sync"
	"time"

	"github.com/UserExistsError/conpty"
	"golang.org/x/sys/windows"
)

// winTTY runs claude in a pseudoconsole. A pseudoconsole keeps its output
// pipe open after the process exits, so it is closed once the process is
// gone (and its last output had a moment to come through): that is what
// ends a read.
type winTTY struct {
	*conpty.ConPty
	exited  chan struct{}
	code    uint32
	waitErr error
	close   sync.Once
}

func startTTY(path string, args []string, dir string, env []string, cols, rows int) (tty, error) {
	if !conpty.IsConPtyAvailable() {
		return nil, fmt.Errorf("this Windows has no pseudoconsole (ConPTY needs Windows 10 1809 or later)")
	}
	line := windows.ComposeCommandLine(append([]string{path}, args...))
	c, err := conpty.Start(line, conpty.ConPtyDimensions(cols, rows), conpty.ConPtyWorkDir(dir), conpty.ConPtyEnv(env))
	if err != nil {
		return nil, err
	}
	t := &winTTY{ConPty: c, exited: make(chan struct{})}
	go func() {
		t.code, t.waitErr = c.Wait(context.Background())
		close(t.exited)
		time.Sleep(300 * time.Millisecond)
		_ = t.Close()
	}()
	return t, nil
}

func (t *winTTY) Close() error {
	var err error
	t.close.Do(func() { err = t.ConPty.Close() })
	return err
}

func (t *winTTY) Wait() error {
	<-t.exited
	if t.waitErr != nil {
		return t.waitErr
	}
	if t.code != 0 {
		return fmt.Errorf("exit status %d", t.code)
	}
	return nil
}

// Windows has no hangup to send a console program: it is ended outright.
func (t *winTTY) Hangup() error { return t.Kill() }

func (t *winTTY) Kill() error {
	h, err := windows.OpenProcess(windows.PROCESS_TERMINATE, false, uint32(t.Pid()))
	if err != nil {
		return err
	}
	defer windows.CloseHandle(h)
	return windows.TerminateProcess(h, 1)
}

// processGone reports whether no process has the given id.
func processGone(pid int) bool {
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return err == windows.ERROR_INVALID_PARAMETER
	}
	defer windows.CloseHandle(h)
	var code uint32
	if windows.GetExitCodeProcess(h, &code) != nil {
		return false
	}
	return code != 259 // STILL_ACTIVE
}
