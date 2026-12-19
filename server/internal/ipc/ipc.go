// Package ipc is sailboat's local control channel: a unix socket, readable only
// by the user running sailboat, that carries one JSON request and one JSON
// response per connection. Hooks use it, and so do the sailboat subcommands
// that manage a running daemon (pair, devices, status).
package ipc

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"strings"
	"time"
)

const (
	OpHook    = "hook"
	OpStatus  = "statusline"
	OpPair    = "pair"
	OpDevices = "devices"
	OpRevoke  = "revoke"
	OpInfo    = "info"
	OpReload  = "reload" // reread the config: listen address, tunnel, rendezvous
	OpMCP     = "mcp" // a tool call to the session's MCP server: Event names the tool
	OpSail    = "sail" // a Docker mode session's progress: Event names the phase
)

type Request struct {
	Op      string          `json:"op"`
	Session string          `json:"session,omitempty"`
	Token   string          `json:"token,omitempty"`
	Event   string          `json:"event,omitempty"`
	Payload json.RawMessage `json:"payload,omitempty"`
	Arg     string          `json:"arg,omitempty"`
}

type Response struct {
	Result json.RawMessage `json:"result,omitempty"`
	Error  string          `json:"error,omitempty"`
}

// HookResult is the result of OpHook: what the hook prints.
type HookResult struct {
	Output json.RawMessage `json:"output,omitempty"`
}

// Handler serves one request. ctx is cancelled when the caller hangs up,
// which for a PermissionRequest hook means Claude Code gave up on it.
type Handler func(ctx context.Context, req Request) (any, error)

// Serve listens on path until ctx ends.
func Serve(ctx context.Context, path string, h Handler) error {
	_ = os.Remove(path)
	ln, err := net.Listen("unix", path)
	if err != nil {
		return err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		ln.Close()
		return err
	}
	err = accept(ctx, ln, h)
	if err == nil {
		_ = os.Remove(path)
	}
	return err
}

// accept serves ln's connections until ctx ends.
func accept(ctx context.Context, ln net.Listener, h Handler) error {
	go func() {
		<-ctx.Done()
		ln.Close()
	}()
	for {
		c, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		go serveConn(ctx, c, h)
	}
}

// TCPPrefix marks an address Call dials over TCP, "tcp:host:port", in
// place of a socket's path: how a container on a machine whose sockets it
// cannot share (Docker on macOS) reaches sailboat.
const TCPPrefix = "tcp:"

// ServeTCP listens on addr (a loopback address; port 0 picks one) until
// ctx ends, in the background, and returns the port. Unlike a socket no
// file permission guards it: h must trust nothing but what a request
// proves (a session's token).
func ServeTCP(ctx context.Context, addr string, h Handler) (int, error) {
	// Sailboat may listen on the LAN for the app; nothing here may.
	if host, _, err := net.SplitHostPort(addr); err != nil {
		return 0, err
	} else if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return 0, fmt.Errorf("ipc: %s is not a loopback address", addr)
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return 0, err
	}
	go func() {
		if err := accept(ctx, ln, h); err != nil {
			log.Printf("ipc: %s: %v", addr, err)
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port, nil
}

func serveConn(ctx context.Context, c net.Conn, h Handler) {
	defer c.Close()
	r := bufio.NewReaderSize(c, 1<<20)
	ln, err := r.ReadBytes('\n')
	if err != nil {
		return
	}
	var req Request
	if err := json.Unmarshal(ln, &req); err != nil {
		writeResp(c, Response{Error: "bad request"})
		return
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	// The caller sends nothing more; a read returning means it hung up.
	go func() {
		_, _ = r.ReadByte()
		cancel()
	}()
	res, err := h(ctx, req)
	if err != nil {
		writeResp(c, Response{Error: err.Error()})
		return
	}
	b, err := json.Marshal(res)
	if err != nil {
		log.Printf("ipc: marshal %s result: %v", req.Op, err)
		writeResp(c, Response{Error: "internal error"})
		return
	}
	writeResp(c, Response{Result: b})
}

func writeResp(c net.Conn, r Response) {
	b, _ := json.Marshal(r)
	_ = c.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, _ = c.Write(append(b, '\n'))
}

// ErrNotRunning means nothing is listening on the socket.
var ErrNotRunning = errors.New("sailboat is not running")

// Call sends req and decodes the result into out (which may be nil).
func Call(path string, timeout time.Duration, req Request, out any) error {
	network, addr := "unix", path
	if rest, ok := strings.CutPrefix(path, TCPPrefix); ok {
		network, addr = "tcp", rest
	}
	c, err := net.DialTimeout(network, addr, 2*time.Second)
	if err != nil {
		return ErrNotRunning
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(timeout))
	b, _ := json.Marshal(req)
	if _, err := c.Write(append(b, '\n')); err != nil {
		return err
	}
	ln, err := bufio.NewReaderSize(c, 1<<20).ReadBytes('\n')
	if err != nil {
		return err
	}
	var resp Response
	if err := json.Unmarshal(ln, &resp); err != nil {
		return err
	}
	if resp.Error != "" {
		return fmt.Errorf("%s", resp.Error)
	}
	if out != nil && len(resp.Result) > 0 {
		return json.Unmarshal(resp.Result, out)
	}
	return nil
}
