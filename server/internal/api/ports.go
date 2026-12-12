package api

import (
	"bufio"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// Port forwarding: the app opens a TCP connection to a port on this
// machine's loopback through its encrypted connection, so it can show a dev
// server running here, the way `ssh -L` would.

const portChunk = 32 << 10

func (c *client) portOpen(p proto.PortOpenParams) (proto.PortOpenResult, error) {
	if p.Port <= 0 || p.Port > 65535 {
		return proto.PortOpenResult{}, bad("port must be 1-65535")
	}
	var conn net.Conn
	var err error
	for _, host := range []string{"127.0.0.1", "::1"} {
		conn, err = net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(p.Port)), 5*time.Second)
		if err == nil {
			break
		}
	}
	if err != nil && c.hub.mgr != nil {
		// In a Docker mode session's container, when that has ports of its
		// own (macOS, or a network that is not the machine's).
		conn, err = c.hub.mgr.DialContainer(p.Port)
	}
	if err != nil {
		return proto.PortOpenResult{}, &proto.Error{Code: proto.ErrNotFound, Message: fmt.Sprintf("nothing is listening on port %d", p.Port)}
	}
	c.mu.Lock()
	c.nextStream++
	id := "p" + strconv.Itoa(c.nextStream)
	c.ports[id] = conn
	c.mu.Unlock()
	go c.portRead(id, conn)
	return proto.PortOpenResult{Stream: id}, nil
}

// portRead relays what the server sends until either side closes. It
// queues behind everything else the app is sent and waits for room, so a
// large download neither delays session updates nor overruns the queue.
func (c *client) portRead(id string, conn net.Conn) {
	buf := make([]byte, portChunk)
	var rerr error
	for {
		n, err := conn.Read(buf)
		if n > 0 {
			b, merr := jsonPush(proto.PushPortData, proto.PortData{Stream: id, Data: buf[:n]})
			if merr != nil {
				rerr = merr
				break
			}
			select {
			case c.bulk <- b:
			case <-c.ctx.Done():
				conn.Close()
				return
			}
		}
		if err != nil {
			rerr = err
			break
		}
	}
	c.mu.Lock()
	_, open := c.ports[id]
	delete(c.ports, id)
	c.mu.Unlock()
	conn.Close()
	if !open {
		return // the app closed it
	}
	msg := ""
	if rerr != nil && !errors.Is(rerr, net.ErrClosed) && rerr.Error() != "EOF" {
		msg = rerr.Error()
	}
	b, err := jsonPush(proto.PushPortClosed, proto.PortClosed{Stream: id, Error: msg})
	if err == nil {
		select {
		case c.bulk <- b:
		case <-c.ctx.Done():
		}
	}
}

func (c *client) port(id string) (net.Conn, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	conn := c.ports[id]
	if conn == nil {
		return nil, &proto.Error{Code: proto.ErrNotFound, Message: "no such stream"}
	}
	return conn, nil
}

func (c *client) portWrite(p proto.PortWriteParams) error {
	conn, err := c.port(p.Stream)
	if err != nil {
		return err
	}
	// Writes run in order on the read loop; a server that stops reading
	// must not hold up everything else for long.
	_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	if _, err := conn.Write(p.Data); err != nil {
		c.portClose(p.Stream)
		return err
	}
	return nil
}

func (c *client) portClose(id string) {
	c.mu.Lock()
	conn := c.ports[id]
	delete(c.ports, id)
	c.mu.Unlock()
	if conn != nil {
		conn.Close()
	}
}

func (c *client) closePorts() {
	c.mu.Lock()
	defer c.mu.Unlock()
	for id, conn := range c.ports {
		conn.Close()
		delete(c.ports, id)
	}
}

// ListeningPorts lists the TCP ports listening on this machine that can be
// reached on loopback.
func ListeningPorts() ([]proto.ListeningPort, error) {
	var out []proto.ListeningPort
	var err error
	if runtime.GOOS == "linux" {
		out, err = linuxPorts()
	} else {
		out, err = lsofPorts()
	}
	if err != nil {
		return nil, err
	}
	seen := map[int]bool{}
	res := out[:0]
	for _, p := range out {
		if seen[p.Port] {
			continue
		}
		seen[p.Port] = true
		res = append(res, p)
	}
	sort.Slice(res, func(i, j int) bool { return res[i].Port < res[j].Port })
	return res, nil
}

func linuxPorts() ([]proto.ListeningPort, error) {
	inodes := map[string]int{} // socket inode → port
	var ports []proto.ListeningPort
	for _, f := range []string{"/proc/net/tcp", "/proc/net/tcp6"} {
		fh, err := os.Open(f)
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(fh)
		sc.Scan() // header
		for sc.Scan() {
			fields := strings.Fields(sc.Text())
			if len(fields) < 10 || fields[3] != "0A" { // LISTEN
				continue
			}
			addr, portHex, ok := strings.Cut(fields[1], ":")
			if !ok || !reachable(addr) {
				continue
			}
			port, err := strconv.ParseInt(portHex, 16, 32)
			if err != nil {
				continue
			}
			inodes[fields[9]] = len(ports)
			ports = append(ports, proto.ListeningPort{Port: int(port)})
		}
		fh.Close()
	}
	// Which process holds each socket.
	procs, _ := filepath.Glob("/proc/[0-9]*/fd/*")
	for _, fd := range procs {
		link, err := os.Readlink(fd)
		if err != nil || !strings.HasPrefix(link, "socket:[") {
			continue
		}
		i, ok := inodes[strings.TrimSuffix(strings.TrimPrefix(link, "socket:["), "]")]
		if !ok || ports[i].PID != 0 {
			continue
		}
		dir := filepath.Dir(filepath.Dir(fd))
		pid, _ := strconv.Atoi(filepath.Base(dir))
		ports[i].PID = pid
		comm, _ := os.ReadFile(filepath.Join(dir, "comm"))
		ports[i].Process = strings.TrimSpace(string(comm))
		if cmd, err := os.ReadFile(filepath.Join(dir, "cmdline")); err == nil {
			ports[i].Command = strings.TrimSpace(strings.ReplaceAll(string(cmd), "\x00", " "))
		}
		ports[i].Cwd, _ = os.Readlink(filepath.Join(dir, "cwd"))
	}
	return ports, nil
}

// reachable tells whether a /proc/net/tcp{,6} address (hex, in host
// order per 32-bit word) can be reached on loopback: any address or a
// loopback one.
func reachable(hex string) bool {
	switch hex {
	case "00000000", "00000000000000000000000000000000", // 0.0.0.0, ::
		"00000000000000000000000001000000": // ::1
		return true
	}
	if len(hex) == 8 {
		return strings.HasSuffix(hex, "7F") // 127.x.x.x
	}
	// ::ffff:0.0.0.0 and ::ffff:127.x.x.x
	return len(hex) == 32 && hex[:24] == "0000000000000000FFFF0000" && (hex[24:] == "00000000" || strings.HasSuffix(hex, "7F"))
}

func lsofPorts() ([]proto.ListeningPort, error) {
	out, err := exec.Command("lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn").Output()
	if err != nil && len(out) == 0 {
		return nil, err
	}
	var ports []proto.ListeningPort
	var pid int
	var cmd string
	for _, l := range strings.Split(string(out), "\n") {
		if l == "" {
			continue
		}
		switch l[0] {
		case 'p':
			pid, _ = strconv.Atoi(l[1:])
		case 'c':
			cmd = l[1:]
		case 'n':
			host, port, err := net.SplitHostPort(l[1:])
			if err != nil {
				continue
			}
			if host != "*" && host != "localhost" {
				ip := net.ParseIP(strings.Trim(host, "[]"))
				if ip == nil || !(ip.IsLoopback() || ip.IsUnspecified()) {
					continue
				}
			}
			n, err := strconv.Atoi(port)
			if err != nil {
				continue
			}
			ports = append(ports, proto.ListeningPort{Port: n, PID: pid, Process: cmd})
		}
	}
	return ports, nil
}
