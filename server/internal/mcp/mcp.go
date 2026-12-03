// Package mcp is the MCP server sailboat gives each Claude session ("halyard"):
// tools for reaching the user's Halyard app, such as showing them a port
// Claude has a server on. Claude Code runs it as "sailboat mcp <socket>
// <session> <token>" and speaks JSON-RPC to it over stdio, one message a
// line; each tool call goes on to sailboat over its socket.
package mcp

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"time"

	"remotecl/server/internal/ipc"
)

// Run serves the MCP server on stdio, sending each tool call on to the
// sailboat at sock for session; what "sailboat mcp" runs.
func Run(sock, session, token, version string) error {
	return Serve(os.Stdin, os.Stdout, version, func(tool string, args json.RawMessage) (string, error) {
		var out string
		err := ipc.Call(sock, 10*time.Second, ipc.Request{Op: ipc.OpMCP, Session: session, Token: token, Event: tool, Payload: args}, &out)
		return out, err
	})
}

// Name is the server's name in Claude Code: its tools are mcp__halyard__*.
const Name = "halyard"

// Tool is one tool the server offers.
type Tool struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
}

// Tools are the tools sailboat's MCP server offers.
var Tools = []Tool{
	{
		Name: "share_port",
		Description: "Show the user a port listening on this machine, such as a dev server or a preview you started, " +
			"in their Halyard app: they can open it there (from their phone or laptop) without any setup. " +
			"Start the server first; the port must be listening. " +
			"It stays shared until you unshare it or this session ends.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"port":  map[string]any{"type": "integer", "description": "The TCP port on localhost.", "minimum": 1, "maximum": 65535},
				"label": map[string]any{"type": "string", "description": "What it is, in a few words (\"Vite dev server\")."},
				"path":  map[string]any{"type": "string", "description": "The page to open first, such as /docs. Default /."},
			},
			"required": []string{"port"},
		},
	},
	{
		Name:        "unshare_port",
		Description: "Stop showing a port in the user's Halyard app (once its server is stopped, say).",
		InputSchema: map[string]any{
			"type":       "object",
			"properties": map[string]any{"port": map[string]any{"type": "integer"}},
			"required":   []string{"port"},
		},
	},
	{
		Name:        "list_shared_ports",
		Description: "List the ports this session shows in the user's Halyard app.",
		InputSchema: map[string]any{"type": "object", "properties": map[string]any{}},
	},
}

// Call runs a tool and returns what to tell Claude; an error is reported
// to Claude as the tool's failure.
type Call func(tool string, args json.RawMessage) (string, error)

type message struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// Serve answers requests from r on w until r ends.
func Serve(r io.Reader, w io.Writer, version string, call Call) error {
	in := bufio.NewScanner(r)
	in.Buffer(make([]byte, 64<<10), 8<<20)
	enc := json.NewEncoder(w)
	for in.Scan() {
		var m message
		if json.Unmarshal(in.Bytes(), &m) != nil || m.Method == "" {
			continue
		}
		if len(m.ID) == 0 {
			continue // a notification (initialized, cancelled): nothing to answer
		}
		res, err := handle(m, version, call)
		out := message{JSONRPC: "2.0", ID: m.ID, Result: res, Error: err}
		if err == nil && res == nil {
			out.Result = struct{}{}
		}
		if e := enc.Encode(out); e != nil {
			return e
		}
	}
	return in.Err()
}

func handle(m message, version string, call Call) (any, *rpcError) {
	switch m.Method {
	case "initialize":
		var p struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		_ = json.Unmarshal(m.Params, &p)
		v := p.ProtocolVersion
		if v == "" {
			v = "2025-06-18"
		}
		return map[string]any{
			"protocolVersion": v,
			"capabilities":    map[string]any{"tools": map[string]any{}},
			"serverInfo":      map[string]any{"name": Name, "version": version},
			"instructions": "Tools for the user's Halyard app, through which they run this session. " +
				"When you start a server they would want to look at (a web app, docs, a preview), share its port.",
		}, nil
	case "ping":
		return nil, nil
	case "tools/list":
		return map[string]any{"tools": Tools}, nil
	case "tools/call":
		var p struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if err := json.Unmarshal(m.Params, &p); err != nil {
			return nil, &rpcError{Code: -32602, Message: "bad params"}
		}
		if len(p.Arguments) == 0 {
			p.Arguments = json.RawMessage("{}")
		}
		text, err := call(p.Name, p.Arguments)
		if err != nil {
			return map[string]any{"content": []any{map[string]any{"type": "text", "text": err.Error()}}, "isError": true}, nil
		}
		return map[string]any{"content": []any{map[string]any{"type": "text", "text": text}}}, nil
	}
	return nil, &rpcError{Code: -32601, Message: "method not found: " + m.Method}
}
