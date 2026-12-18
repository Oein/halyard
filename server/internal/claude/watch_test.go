//go:build !windows

package claude

import (
	"strings"
	"testing"
	"time"
)

// What the process wrote before anyone watched comes first, and nothing
// after it is lost or out of order.
func TestWatchFromTheStart(t *testing.T) {
	p, err := Start(Spec{Path: "/bin/sh", Args: []string{"-c", "echo early; read x; seq 1 2000; echo late"}})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Stop()
	for end := time.Now().Add(10 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		p.mu.Lock()
		n := len(p.buf)
		p.mu.Unlock()
		if n > 0 {
			break
		}
		if time.Now().After(end) {
			t.Fatal("no output")
		}
	}
	// Read once the process is done: all of it has been handed on by then.
	var got strings.Builder
	p.Watch(func(b []byte) { got.Write(b) })
	if err := p.Write([]byte("\r")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-p.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("still running")
	}
	out := strings.ReplaceAll(got.String(), "\r", "")
	if !strings.HasPrefix(out, "early\n") || !strings.HasSuffix(out, "1999\n2000\nlate\n") || strings.Count(out, "\n1000\n") != 1 {
		t.Fatalf("got %d bytes: %.60q … %.60q", len(out), out, out[max(0, len(out)-60):])
	}
}
