package api

import (
	"context"
	"log"
	"strings"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Terminal output does not go through a client's queue: the write loop
// takes it from the process's scrollback when the connection is ready for
// more (claude.Follower). What comes while a message is being sent goes
// together in the next, and a client too slow for a flood of output skips
// to the latest of it instead of falling ever further behind.
const (
	// terminalChunk is the most output in a message, other than a replay:
	// replies and other pushes go between two of them.
	terminalChunk = 64 << 10
	// terminalEvery is the least time between two messages of a terminal.
	// The first output after a pause, such as a key's echo, goes at once;
	// what a program writes in many small pieces goes in a few messages.
	terminalEvery = 5 * time.Millisecond
	// terminalWindow is how much output may be on its way to an app, which
	// says what it has taken (proto.MsgTerminalAck; see ask for one that
	// does not). More would wait in the buffers of the network, where
	// nothing can overtake it or skip it.
	// It is enough for 1.25 MB a second at 200 ms, more than a terminal
	// writes; on a slow link it is how far the screen may lag behind.
	terminalWindow = 256 << 10
	// askEvery is how much output goes between two pings (see ask).
	askEvery = 32 << 10
)

// term is a terminal a client is attached to.
type term struct {
	out    *claude.Follower
	next   time.Time // no output is sent before
	replay []byte    // remaining bytes of a screen reset
}

func (c *client) attach(p proto.TerminalAttachParams) error {
	proc, err := c.hub.mgr.Process(p.ID)
	if err != nil {
		return err
	}
	c.mu.Lock()
	if t := c.terms[p.ID]; t != nil {
		t.out.Close()
	}
	if !c.resumeTerminal {
		p.Generation = ""
	}
	follow := proc.FollowFrom
	if p.Recent {
		follow = proc.FollowRecent
	}
	follower, resumed := follow(c.wakeWriter, p.Generation, p.Offset)
	c.terms[p.ID] = &term{out: follower}
	c.mu.Unlock()
	c.wakeWriter()
	if p.Cols > 0 && p.Rows > 0 {
		_ = proc.Resize(p.Cols, p.Rows)
	}
	// A shell already has scrollback and a real size on attach. Nudging
	// its size can race the first command and make it see temporary rows.
	if !resumed && !strings.HasPrefix(p.ID, "shell:") {
		go proc.Redraw()
	} else if resumed && p.Redraw {
		go proc.Repaint()
	}
	return nil
}

func (c *client) detach(id string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if t := c.terms[id]; t != nil {
		t.out.Close()
		delete(c.terms, id)
	}
}

func (c *client) closeTerms() {
	c.mu.Lock()
	defer c.mu.Unlock()
	for id, t := range c.terms {
		t.out.Close()
		delete(c.terms, id)
	}
}

// wakeWriter has the write loop look for terminal output.
func (c *client) wakeWriter() {
	select {
	case c.wake <- struct{}{}:
	default: // it is about to
	}
}

// terminalTaken notes that the app took n more bytes of output.
func (c *client) terminalTaken(n int) {
	c.mu.Lock()
	c.inFlight = max(c.inFlight-n, 0)
	c.mu.Unlock()
	c.wakeWriter()
}

// ask finds out what an app from before acks has taken of the terminal
// output just sent: the answer to a ping comes after all sent before it.
func (c *client) ask() {
	if c.stream || c.ping == nil {
		return
	}
	c.mu.Lock()
	n := c.unasked
	if n < askEvery {
		c.mu.Unlock()
		return
	}
	c.unasked = 0
	c.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(c.ctx, 30*time.Second)
		defer cancel()
		// No answer (a large message may be holding up the ping) is not for
		// this to judge: keepalive ends a connection that is gone.
		_ = c.ping(ctx)
		c.terminalTaken(n)
	}()
}

// terminalMessage returns terminal output to send now, or nil and, when
// there is some to send later, how long until then.
func (c *client) terminalMessage() (msg []byte, wait time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	window := terminalWindow
	chunk := terminalChunk
	if c.resumeTerminal {
		window = 64 << 10
		chunk = min(16<<10, window-c.inFlight)
	}
	if c.inFlight >= window {
		return nil, 0 // until the app has taken some
	}
	now := time.Now()
	// In no order, which takes no terminal before another each time.
	for id, t := range c.terms {
		n, replay := t.out.Pending()
		if len(t.replay) > 0 {
			n, replay = len(t.replay), false
		}
		if n == 0 && !replay {
			continue
		}
		if d := t.next.Sub(now); d > 0 && n < chunk {
			if wait == 0 || d < wait {
				wait = d
			}
			continue
		}
		d := proto.TerminalData{SessionID: id}
		if len(t.replay) == 0 {
			d.Data, d.Reset = t.out.Next(chunk)
		} else {
			d.Replay = true
			d.Data = t.replay
			t.replay = nil
		}
		if c.resumeTerminal {
			if len(d.Data) > chunk {
				t.replay = d.Data[chunk:]
				d.Data = d.Data[:chunk]
			} else {
				d.Generation, d.Offset = t.out.Cursor()
			}
		}
		t.next = now.Add(terminalEvery)
		if c.stream && len(id) <= 255 {
			c.inFlight += len(d.Data)
			return proto.EncodeTerminalData(d), 0
		}
		if !c.stream && c.ping != nil {
			c.inFlight += len(d.Data)
			c.unasked += len(d.Data)
		}
		b, err := jsonPush(proto.PushTerminalData, d)
		if err != nil {
			log.Printf("api: marshal %s: %v", proto.PushTerminalData, err)
			continue
		}
		return b, 0
	}
	return nil, wait
}
