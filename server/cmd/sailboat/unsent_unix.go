//go:build linux || darwin

package main

import (
	"net"

	"golang.org/x/sys/unix"
)

// limitUnsent keeps what the kernel holds unsent for a connection from
// another machine to a little. Without it a slow or lossy link gathers
// hundreds of KB there, and a key's echo, the answer to a request or a
// ping waits behind all of it: seconds, on such a link. Held back here
// instead, terminal output is taken from the scrollback when the link has
// room (see api's terminal.go), together with what came in the meantime.
// The tunnel's cloudflared, on this machine, needs no such limit.
func limitUnsent(c net.Conn) {
	tc, ok := c.(*net.TCPConn)
	if !ok {
		return
	}
	if a, ok := tc.RemoteAddr().(*net.TCPAddr); ok && a.IP.IsLoopback() {
		return
	}
	raw, err := tc.SyscallConn()
	if err != nil {
		return
	}
	_ = raw.Control(func(fd uintptr) {
		_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_NOTSENT_LOWAT, unsentLimit)
	})
}
