// Package client is a Go client for sailboat, used by "sailboat dev chat" and the
// end-to-end tests. The Flutter app implements the same protocol in Dart.
package client

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/coder/websocket"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

type Client struct {
	conn    *secure.Conn
	Welcome secure.Welcome
	nextID  atomic.Int64

	mu      sync.Mutex
	waiting map[int64]chan proto.Response
	closed  error

	// Pushes delivers server pushes; it is closed when the connection ends.
	Pushes chan Push
	done   chan struct{}
}

type Push struct {
	Event string
	Data  json.RawMessage
}

// WSURL turns a server base URL into its WebSocket endpoint.
func WSURL(base string) string {
	u := strings.TrimRight(base, "/")
	switch {
	case strings.HasPrefix(u, "https://"):
		u = "wss://" + strings.TrimPrefix(u, "https://")
	case strings.HasPrefix(u, "http://"):
		u = "ws://" + strings.TrimPrefix(u, "http://")
	}
	return u + "/ws"
}

// Dial connects and completes the handshake.
func Dial(ctx context.Context, baseURL string, kp secure.Keypair, serverKey []byte, hello secure.Hello) (*Client, error) {
	ws, _, err := websocket.Dial(ctx, WSURL(baseURL), &websocket.DialOptions{HTTPClient: http.DefaultClient})
	if err != nil {
		return nil, err
	}
	ws.SetReadLimit(256 << 10)
	if hello.Protocol == 0 {
		hello.Protocol = proto.ProtocolVersion
	}
	conn, w, err := secure.Dial(ctx, secure.WS{C: ws}, kp, serverKey, hello)
	if err != nil {
		ws.Close(websocket.StatusNormalClosure, "")
		return nil, err
	}
	c := &Client{conn: conn, Welcome: w, waiting: map[int64]chan proto.Response{}, Pushes: make(chan Push, 4096), done: make(chan struct{})}
	go c.readLoop()
	return c, nil
}

// ackEvery is how much terminal output is taken before the server is told.
const ackEvery = 32 << 10

func (c *Client) deliver(p Push) {
	select {
	case c.Pushes <- p:
	default: // nobody is reading; drop
	}
}

func (c *Client) readLoop() {
	defer close(c.done)
	defer close(c.Pushes)
	var err error
	taken := 0 // terminal output not yet told the server of
	for {
		var b []byte
		b, err = c.conn.Recv(context.Background())
		if err != nil {
			break
		}
		if d, err := proto.DecodeTerminalData(b); err == nil && c.Welcome.TerminalStream {
			raw, _ := json.Marshal(d)
			c.deliver(Push{Event: proto.PushTerminalData, Data: raw})
			if taken += len(d.Data); taken >= ackEvery {
				_ = c.conn.Send(context.Background(), proto.EncodeTerminalAck(taken))
				taken = 0
			}
			continue
		}
		var probe struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
			ID    int64           `json:"id"`
		}
		if json.Unmarshal(b, &probe) != nil {
			continue
		}
		if probe.Event != "" {
			c.deliver(Push{Event: probe.Event, Data: probe.Data})
			continue
		}
		var resp struct {
			ID     int64           `json:"id"`
			Result json.RawMessage `json:"result"`
			Error  *proto.Error    `json:"error"`
		}
		if json.Unmarshal(b, &resp) != nil {
			continue
		}
		c.mu.Lock()
		ch := c.waiting[resp.ID]
		delete(c.waiting, resp.ID)
		c.mu.Unlock()
		if ch != nil {
			ch <- proto.Response{ID: resp.ID, Result: resp.Result, Error: resp.Error}
		}
	}
	c.mu.Lock()
	c.closed = err
	for id, ch := range c.waiting {
		close(ch)
		delete(c.waiting, id)
	}
	c.mu.Unlock()
}

// Call sends a request and decodes its result into out (may be nil).
func (c *Client) Call(ctx context.Context, method string, params, out any) error {
	id := c.nextID.Add(1)
	var raw json.RawMessage
	if params != nil {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		raw = b
	}
	b, _ := json.Marshal(proto.Request{ID: id, Method: method, Params: raw})
	ch := make(chan proto.Response, 1)
	c.mu.Lock()
	if c.closed != nil {
		c.mu.Unlock()
		return fmt.Errorf("connection closed: %w", c.closed)
	}
	c.waiting[id] = ch
	c.mu.Unlock()
	if err := c.conn.Send(ctx, b); err != nil {
		return err
	}
	select {
	case resp, ok := <-ch:
		if !ok {
			return errors.New("connection closed")
		}
		if resp.Error != nil {
			return resp.Error
		}
		if out != nil {
			raw, _ := resp.Result.(json.RawMessage)
			if len(raw) == 0 {
				return nil
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.waiting, id)
		c.mu.Unlock()
		return ctx.Err()
	}
}

func (c *Client) Done() <-chan struct{} { return c.done }

func (c *Client) Close() error { return c.conn.Close() }
