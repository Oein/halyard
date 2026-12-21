package main

import "net"

// unsentLimit is how much a connection from another machine may have
// waiting in the kernel, not yet sent (see limitUnsent).
const unsentLimit = 16 << 10

// unsentLimited is a listener whose connections get limitUnsent.
type unsentLimited struct{ net.Listener }

func (l unsentLimited) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err == nil {
		limitUnsent(c)
	}
	return c, err
}
