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
	go func() {
		<-ctx.Done()
		ln.Close()
	}()
	for {
		c, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				_ = os.Remove(path)
				return nil
			}
			return err
		}
		go serveConn(ctx, c, h)
	}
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
	c, err := net.DialTimeout("unix", path, 2*time.Second)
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
