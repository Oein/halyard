package sail

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"sync"
	"time"
)

// A container that does not share the machine's network (docker's default,
// and all there is on macOS) keeps its ports to itself. sailboat reaches a
// server in one the way it runs everything else there: docker exec, of
// "sailboat dial <port>", whose input and output are the connection.

// DialCommand is the argument that makes sailboat a connection to a port
// of the container it runs in (DialMain).
const DialCommand = "dial"

// dialReady is what DialMain says first, once it is connected.
const dialReady = "ok\n"

// DialMain connects to port on the loopback and relays its input and
// output, or, with "probe" after the port, only reports whether something
// listens there. It returns the exit code.
func DialMain(args []string) int {
	if len(args) == 0 {
		return 2
	}
	var conn net.Conn
	var err error
	for _, host := range []string{"127.0.0.1", "::1"} {
		if conn, err = net.DialTimeout("tcp", net.JoinHostPort(host, args[0]), 3*time.Second); err == nil {
			break
		}
	}
	if err != nil {
		return 1
	}
	defer conn.Close()
	if len(args) > 1 && args[1] == "probe" {
		return 0
	}
	if _, err := io.WriteString(os.Stdout, dialReady); err != nil {
		return 1
	}
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(conn, os.Stdin)
		// The caller is done sending; the server may still be answering.
		if tcp, ok := conn.(*net.TCPConn); ok {
			_ = tcp.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(os.Stdout, conn)
		done <- struct{}{}
	}()
	<-done
	select {
	case <-done:
	case <-time.After(2 * time.Second):
	}
	return 0
}

// Listening reports whether something takes connections on port inside
// container name. self is sailboat's path there.
func Listening(docker, name, self string, port int) bool {
	_, err := run(docker, 10*time.Second, "exec", name, self, DialCommand, strconv.Itoa(port), "probe")
	return err == nil
}

// DialIn connects to port inside container name.
func DialIn(docker, name, self string, port int) (net.Conn, error) {
	cmd := exec.Command(docker, "exec", "-i", name, self, DialCommand, strconv.Itoa(port))
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	c := &execConn{cmd: cmd, in: stdin, out: bufio.NewReaderSize(stdout, 64<<10), port: port}
	ready := make(chan error, 1)
	go func() {
		line, err := c.out.ReadString('\n')
		if err == nil && line != dialReady {
			err = errors.New("unexpected answer")
		}
		ready <- err
	}()
	select {
	case err = <-ready:
	case <-time.After(15 * time.Second):
		err = errors.New("timed out")
	}
	if err != nil {
		c.Close()
		return nil, fmt.Errorf("nothing is listening on port %d in %s", port, name)
	}
	return c, nil
}

// execConn is a connection carried by a docker exec.
type execConn struct {
	cmd  *exec.Cmd
	in   io.WriteCloser
	out  *bufio.Reader
	port int
	once sync.Once
}

func (c *execConn) Read(b []byte) (int, error)  { return c.out.Read(b) }
func (c *execConn) Write(b []byte) (int, error) { return c.in.Write(b) }

func (c *execConn) Close() error {
	c.once.Do(func() {
		_ = c.in.Close()
		if c.cmd.Process != nil {
			_ = c.cmd.Process.Kill()
		}
		go func() { _ = c.cmd.Wait() }()
	})
	return nil
}

func (c *execConn) LocalAddr() net.Addr                { return execAddr(0) }
func (c *execConn) RemoteAddr() net.Addr               { return execAddr(c.port) }
func (c *execConn) SetDeadline(time.Time) error        { return nil }
func (c *execConn) SetReadDeadline(time.Time) error    { return nil }
func (c *execConn) SetWriteDeadline(t time.Time) error { return nil }

type execAddr int

func (execAddr) Network() string  { return "docker" }
func (a execAddr) String() string { return "container:" + strconv.Itoa(int(a)) }
