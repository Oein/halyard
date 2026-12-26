package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
)

// pipe is a link to an app that takes a message when the test says so.
type pipe struct {
	down chan []byte
	up   chan []byte
}

func (p pipe) Send(ctx context.Context, b []byte) error {
	select {
	case p.down <- b:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (p pipe) Recv(ctx context.Context) ([]byte, error) {
	select {
	case b := <-p.up:
		return b, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (p pipe) Close() error { return nil }

// terminalClient is a client attached to a shell that runs script, then
// waits.
func terminalClient(t *testing.T, stream bool, script string) (*client, pipe, string) {
	t.Helper()
	if _, err := os.Stat("/bin/sh"); err != nil {
		t.Skip("no /bin/sh")
	}
	dir := t.TempDir()
	t.Setenv("RCLD_CONFIG_DIR", filepath.Join(dir, "cfg"))
	t.Setenv("RCLD_DATA_DIR", filepath.Join(dir, "data"))
	t.Setenv("SHELL", "/bin/sh")
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	h := &Hub{Store: st}
	m := session.New(cfg, st, "", h)
	h.SetManager(m)
	t.Cleanup(m.CloseShells)
	sh, err := m.OpenShell(proto.ShellOpenParams{Cwd: dir})
	if err != nil {
		t.Fatal(err)
	}
	id := "shell:" + sh.ID
	p := pipe{down: make(chan []byte), up: make(chan []byte)}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	c := h.newClient(ctx, cancel, p, store.Device{ID: "d", Name: "app"})
	c.stream = stream
	c.ports = map[string]net.Conn{}
	t.Cleanup(c.closeTerms)
	proc, err := m.Process(id)
	if err != nil {
		t.Fatal(err)
	}
	if err := proc.Write([]byte(script + "\r")); err != nil {
		t.Fatal(err)
	}
	return c, p, id
}

// next is the next message to the app, and its terminal output if it is
// that.
func (p pipe) next(wait time.Duration) (msg []byte, d proto.TerminalData, err error) {
	select {
	case msg = <-p.down:
	case <-time.After(wait):
		return nil, d, errors.New("no message")
	}
	if d, err := proto.DecodeTerminalData(msg); err == nil {
		return msg, d, nil
	}
	var push struct {
		Event string
		Data  proto.TerminalData
	}
	if json.Unmarshal(msg, &push) == nil && push.Event == proto.PushTerminalData {
		return msg, push.Data, nil
	}
	return msg, d, nil
}

const flood = "while :; do echo 0123456789012345678901234567890123456789012345678901234567890123456789; done"

// An app that says what it takes is sent no more than the window ahead of
// that, is not cut off for being slow, and gets replies meanwhile.
func TestTerminalWindow(t *testing.T) {
	c, p, id := terminalClient(t, true, flood)
	go c.writeLoop()
	go c.readLoop()
	if err := c.attach(proto.TerminalAttachParams{ID: id}); err != nil {
		t.Fatal(err)
	}
	got, msgs := 0, 0
	drain := func() {
		for {
			msg, d, err := p.next(300 * time.Millisecond)
			if err != nil {
				return
			}
			if msg[0] != proto.MsgTerminalData || d.SessionID != id {
				t.Fatalf("message %q", msg[:min(len(msg), 80)])
			}
			if first := msgs == 0; first && !d.Reset {
				t.Fatal("the first output is not a replay")
			}
			got, msgs = got+len(d.Data), msgs+1
		}
	}
	drain()
	// A message may start below the window and end past it; a replay is
	// the longest there is.
	if got < terminalWindow || got > terminalWindow+(600<<10) {
		t.Fatalf("%d bytes on their way", got)
	}
	// Replies still go.
	p.up <- []byte(`{"id":7,"method":"nope"}`)
	if msg, _, err := p.next(5 * time.Second); err != nil || !bytes.Contains(msg, []byte(`"id":7`)) {
		t.Fatalf("reply %q, %v", msg, err)
	}
	before := got
	p.up <- proto.EncodeTerminalAck(got)
	drain()
	if got == before {
		t.Fatal("nothing more after it was taken")
	}
	if c.ctx.Err() != nil {
		t.Fatal("cut off")
	}
}

// An app from before gets the same as JSON, with no window, and replies in
// turn with the output.
func TestTerminalJSON(t *testing.T) {
	c, p, id := terminalClient(t, false, flood)
	go c.writeLoop()
	if err := c.attach(proto.TerminalAttachParams{ID: id}); err != nil {
		t.Fatal(err)
	}
	for got, first := 0, true; got < 2*terminalWindow; first = false {
		msg, d, err := p.next(5 * time.Second)
		if err != nil {
			t.Fatal(err)
		}
		if msg[0] != '{' || d.SessionID != id || first && !d.Reset {
			t.Fatalf("message %q", msg[:min(len(msg), 80)])
		}
		got += len(d.Data)
	}
	for range 50 { // which wait, with the output taking turns
		c.push("x", nil)
		if _, _, err := p.next(5 * time.Second); err != nil {
			t.Fatal(err)
		}
	}
	c.push("last", nil)
	for n := 0; ; n++ {
		msg, _, err := p.next(5 * time.Second)
		if err != nil {
			t.Fatal(err)
		}
		if bytes.Contains(msg, []byte(`"last"`)) {
			break
		}
		if n > 500 {
			t.Fatal("a push waits behind the output for good")
		}
	}
	c.detach(id)
	for range 3 { // what was being sent
		if _, d, err := p.next(200 * time.Millisecond); err != nil {
			return
		} else if len(d.Data) == 0 {
			continue
		}
	}
	if _, d, err := p.next(200 * time.Millisecond); err == nil && len(d.Data) > 0 {
		t.Fatal("output after detaching")
	}
}

// Small writes in a row go together; one after a pause goes at once.
func TestTerminalCoalesces(t *testing.T) {
	c, p, id := terminalClient(t, true, "i=0; while [ $i -lt 2000 ]; do echo $i; i=$((i+1)); done; echo en''d")
	go c.writeLoop()
	if err := c.attach(proto.TerminalAttachParams{ID: id}); err != nil {
		t.Fatal(err)
	}
	var all []byte
	msgs := 0
	for !bytes.Contains(all, []byte("1999\r\nend")) {
		_, d, err := p.next(5 * time.Second)
		if err != nil {
			t.Fatalf("%v after %d messages", err, msgs)
		}
		all, msgs = append(all, d.Data...), msgs+1
	}
	if msgs > 500 {
		t.Errorf("%d messages for 2000 lines", msgs)
	}
}

// An app from before acks is sent no more than the window either: the
// answers to pings tell what it has.
func TestTerminalWindowByPing(t *testing.T) {
	c, p, id := terminalClient(t, false, flood)
	pongs := make(chan struct{})
	c.ping = func(ctx context.Context) error {
		select {
		case <-pongs:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	go c.writeLoop()
	if err := c.attach(proto.TerminalAttachParams{ID: id}); err != nil {
		t.Fatal(err)
	}
	got := 0
	drain := func() {
		for {
			_, d, err := p.next(300 * time.Millisecond)
			if err != nil {
				return
			}
			got += len(d.Data)
		}
	}
	drain()
	if got < terminalWindow || got > terminalWindow+(600<<10) {
		t.Fatalf("%d bytes on their way", got)
	}
	before := got
	close(pongs)
	for got < before+2*terminalWindow {
		_, d, err := p.next(5 * time.Second)
		if err != nil {
			t.Fatalf("stopped %d bytes after the answers", got-before)
		}
		got += len(d.Data)
	}
}

// Even with a full buffer the app should see the latest prompt before
// the first window of output needs an ACK from the other end.
func TestTerminalRecentWindow(t *testing.T) {
	c, _, id := terminalClient(t, true, "printf '%0600000d' 0; echo READY-$$")
	c.resumeTerminal = true
	proc, err := c.hub.mgr.Process(id)
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		snapshot, cancel := proc.Subscribe(func([]byte) {})
		cancel()
		if len(snapshot) > 500000 && bytes.Contains(snapshot, []byte("READY-")) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("shell did not finish producing output")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := c.attach(proto.TerminalAttachParams{ID: id, Recent: true}); err != nil {
		t.Fatal(err)
	}
	var got []byte
	for {
		msg, wait := c.terminalMessage()
		if wait > 0 {
			time.Sleep(wait)
			continue
		}
		if msg == nil {
			t.Fatal("replay stalled waiting for ACK")
		}
		d, err := proto.DecodeTerminalData(msg)
		if err != nil {
			t.Fatal(err)
		}
		if d.Reset != (len(got) == 0) || d.Replay != (len(got) > 0) {
			t.Fatal("wrong replay flags")
		}
		got = append(got, d.Data...)
		if d.Generation != "" {
			if len(got) > 64<<10 || !bytes.Contains(got, []byte("READY-")) || d.Offset < 600000 {
				t.Fatalf("bad replay: %d bytes, offset %d", len(got), d.Offset)
			}
			break
		}
	}
}
