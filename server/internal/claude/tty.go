package claude

import "io"

// tty is the terminal claude runs in: a pseudo-terminal on Unix, a
// pseudoconsole (ConPTY) on Windows.
type tty interface {
	io.ReadWriteCloser
	Resize(cols, rows int) error
	// Wait waits for the process to exit; Read fails once it has and its
	// output is drained.
	Wait() error
	Pid() int
	// Hangup asks the process to exit; Kill makes it.
	Hangup() error
	Kill() error
}
