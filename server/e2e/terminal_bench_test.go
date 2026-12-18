package e2e

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"remotecl/server/internal/client"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// slowLink is a proxy to addr that behaves like a network: each direction
// has half of rtt, carries rate bytes a second (0: as many as it gets), and
// holds at most queue bytes on their way through the bottleneck.
type slowLink struct {
	url      string
	down, up atomic.Int64
}

const linkQueue = 256 << 10

func newSlowLink(t *testing.T, target string, rtt time.Duration, rate int) *slowLink {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	l := &slowLink{url: "http://" + ln.Addr().String()}
	addr := strings.TrimPrefix(target, "http://")
	go func() {
		for {
			a, err := ln.Accept()
			if err != nil {
				return
			}
			b, err := net.Dial("tcp", addr)
			if err != nil {
				a.Close()
				return
			}
			go l.carry(b, a, rtt/2, rate, &l.down)
			go l.carry(a, b, rtt/2, rate, &l.up)
		}
	}()
	return l
}

func (l *slowLink) carry(from, to net.Conn, delay time.Duration, rate int, count *atomic.Int64) {
	const piece = 4 << 10
	type packet struct {
		b  []byte
		at time.Time
	}
	queue := make(chan []byte, linkQueue/piece)
	wire := make(chan packet, 1<<16)
	go func() {
		defer close(queue)
		for {
			b := make([]byte, piece)
			n, err := from.Read(b)
			if n > 0 {
				count.Add(int64(n))
				queue <- b[:n]
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		defer close(wire)
		free := time.Now()
		for b := range queue {
			if now := time.Now(); free.Before(now) {
				free = now
			}
			if rate > 0 {
				free = free.Add(time.Duration(len(b)) * time.Second / time.Duration(rate))
				time.Sleep(time.Until(free))
			}
			wire <- packet{b, time.Now().Add(delay)}
		}
	}()
	for p := range wire {
		time.Sleep(time.Until(p.at))
		if _, err := to.Write(p.b); err != nil {
			break
		}
	}
	to.Close()
	from.Close()
	_, _ = io.Copy(io.Discard, from)
	for range wire {
	}
}

// watchTerminal reads c's pushes to the end and passes on terminal output.
func watchTerminal(c *client.Client) <-chan proto.TerminalData {
	out := make(chan proto.TerminalData, 1<<16)
	go func() {
		defer close(out)
		for p := range c.Pushes {
			if p.Event != proto.PushTerminalData {
				continue
			}
			var d proto.TerminalData
			_ = json.Unmarshal(p.Data, &d)
			out <- d
		}
	}()
	return out
}

// TestTerminalBench measures the terminal over simulated links:
//
//	TERMINAL_BENCH=<a file of terminal output, some MB> go test ./e2e -run TerminalBench -v
//
// TERMINAL_BENCH_JSON=1 measures an app from before terminal messages.
func TestTerminalBench(t *testing.T) {
	sample := os.Getenv("TERMINAL_BENCH")
	if sample == "" {
		t.Skip("set TERMINAL_BENCH to a file of terminal output")
	}
	sample, _ = filepath.Abs(sample)
	// A byte the output has none of: a longer marker's echo can be split
	// by it.
	text, err := os.ReadFile(sample)
	if err != nil {
		t.Fatal(err)
	}
	marker := ""
	for _, b := range "~`^@%Q#" {
		if !strings.ContainsRune(string(text[:30000]), b) {
			marker = string(b)
		}
	}
	if marker == "" {
		t.Fatal("no marker")
	}
	for _, l := range []struct {
		rtt  time.Duration
		rate int
	}{{0, 0}, {50 * time.Millisecond, 5 << 20}, {100 * time.Millisecond, 1 << 20}, {200 * time.Millisecond, 300 << 10}} {
		t.Run(fmt.Sprintf("rtt=%s,rate=%dKBps", l.rtt, l.rate>>10), func(t *testing.T) {
			t.Setenv("SHELL", "/bin/sh")
			e := start(t)
			link := newSlowLink(t, e.url, l.rtt, l.rate)
			kp, _ := secure.Suite.GenerateKeypair(nil)
			code, _ := e.hub.Pairer.NewCodeFor(time.Hour, 20)
			dial := func() *client.Client {
				c, err := client.Dial(context.Background(), link.url, kp, e.hub.Key.Public,
					secure.Hello{Name: "bench", Pair: code, TerminalStream: os.Getenv("TERMINAL_BENCH_JSON") == ""})
				if err != nil {
					t.Fatal(err)
				}
				return c
			}
			c := dial()
			dir := t.TempDir()
			sh := call[proto.ShellInfo](t, c, "shell.open", proto.ShellOpenParams{Cwd: dir})
			id := "shell:" + sh.ID
			ctx := context.Background()
			type result struct {
				took         time.Duration
				msgs, resets int
				raw, wire    int64
				gone, lost   bool
			}
			// until reads output until want shows, or the connection ends, or
			// it is taking so long that want must have been skipped.
			until := func(out <-chan proto.TerminalData, since time.Time, want string) (r result) {
				before, tail := link.down.Load(), ""
				limit := time.After(20 * time.Second)
				for {
					select {
					case d, ok := <-out:
						if !ok {
							r.took, r.wire, r.gone = time.Since(since), link.down.Load()-before, true
							return r
						}
						r.msgs++
						r.raw += int64(len(d.Data))
						if d.Reset {
							r.resets++
						}
						tail += string(d.Data)
						if strings.Contains(tail, want) {
							r.took, r.wire = time.Since(since), link.down.Load()-before
							return r
						}
						tail = tail[max(0, len(tail)-200):]
					case <-limit:
						r.took, r.wire, r.lost = time.Since(since), link.down.Load()-before, true
						return r
					}
				}
			}
			// send types without waiting for the reply.
			send := func(c *client.Client, s string) {
				go c.Call(ctx, "terminal.input", proto.TerminalInputParams{ID: id, Data: []byte(s)}, nil)
			}
			attach := func(c *client.Client) (<-chan proto.TerminalData, result) {
				out := watchTerminal(c)
				before, t0 := link.down.Load(), time.Now()
				go c.Call(ctx, "terminal.attach", proto.TerminalAttachParams{ID: id, Cols: 120, Rows: 40}, nil)
				d := <-out
				return out, result{took: time.Since(t0), raw: int64(len(d.Data)), wire: link.down.Load() - before}
			}
			report := func(what string, r result) {
				s := fmt.Sprintf("%-28s %8.1f ms  %5d msgs  raw %7d KB  wire %7d KB", what, float64(r.took.Microseconds())/1000, r.msgs, r.raw>>10, r.wire>>10)
				if r.resets > 0 {
					s += fmt.Sprintf("  %d resets", r.resets)
				}
				if r.gone {
					s += "  DISCONNECTED"
				}
				if r.lost {
					s += "  NOT SEEN"
				}
				t.Log(s)
			}
			out, _ := attach(c)
			send(c, "stty -echoctl; PS1='$ '\r")
			until(out, time.Now(), "PS1='$ '\r\n")
			time.Sleep(200 * time.Millisecond)

			var echo []time.Duration
			for i := range 30 {
				k := string(rune('a' + i%26))
				t0 := time.Now()
				send(c, k)
				echo = append(echo, until(out, t0, k).took)
				time.Sleep(20 * time.Millisecond)
			}
			slices.Sort(echo)
			report("keystroke echo, p50", result{took: echo[len(echo)/2]})
			report("keystroke echo, max", result{took: echo[len(echo)-1]})
			// reconnect is what the app does when it is cut off.
			reconnect := func(r result) result {
				if !r.gone {
					return r
				}
				c.Close()
				c = dial()
				out, _ = attach(c)
				return r
			}
			// Typing while a program writes about 1.2 MB a second.
			send(c, "\x15while :; do head -c 30000 "+sample+"; sleep 0.02; done &\r")
			time.Sleep(time.Second)
			echo = echo[:0]
			busy, before := result{}, link.down.Load()
			for range 30 {
				k := marker
				t0 := time.Now()
				send(c, k)
				r := until(out, t0, k)
				busy.raw, busy.msgs, busy.resets = busy.raw+r.raw, busy.msgs+r.msgs, busy.resets+r.resets
				echo = append(echo, r.took)
				if busy.gone, busy.lost = r.gone, r.lost; r.gone || r.lost {
					reconnect(r)
					break
				}
				time.Sleep(50 * time.Millisecond)
			}
			slices.Sort(echo)
			report("echo in steady output, p50", result{took: echo[len(echo)/2]})
			busy.took, busy.wire = echo[len(echo)-1], link.down.Load()-before
			report("echo in steady output, max", busy)
			send(c, "\x15kill %1; wait; echo QUIET-$((40+2))\r")
			reconnect(until(out, time.Now(), "QUIET-42"))

			t0 := time.Now()
			send(c, "cat "+sample+"; echo END-$((40+2))\r")
			report("cat of the sample", reconnect(until(out, t0, "END-42")))

			send(c, "while :; do cat "+sample+"; done\r")
			flood := time.After(3 * time.Second)
			gone := false
		drain:
			for {
				select {
				case _, ok := <-out:
					if !ok {
						gone = true
						reconnect(result{gone: true})
					}
				case <-flood:
					break drain
				}
			}
			t0 = time.Now()
			send(c, "\x03echo STOP-$((40+2))\r")
			r := reconnect(until(out, t0, "STOP-42"))
			r.gone = r.gone || gone
			report("ctrl-c in a flood", r)

			var attaches []result
			for range 7 {
				c2 := dial()
				time.Sleep(300*time.Millisecond + l.rtt) // past the pushes on connecting
				_, r := attach(c2)
				attaches = append(attaches, r)
				c2.Close()
			}
			slices.SortFunc(attaches, func(a, b result) int { return int(a.took - b.took) })
			report("attach, p50 of 7", attaches[len(attaches)/2])
			c.Close()
		})
	}
}
