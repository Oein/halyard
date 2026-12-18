package e2e

import (
	"context"
	"fmt"
	"regexp"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/client"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// A burst of output over a slow connection arrives whole and in order, and
// a flood of it leaves the connection up and ends at the latest: both for
// an app that reads terminal messages and for one from before them.
func TestTerminalFlood(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	for _, stream := range []bool{true, false} {
		t.Run(fmt.Sprintf("stream=%v", stream), func(t *testing.T) {
			e := start(t)
			link := newSlowLink(t, e.url, 40*time.Millisecond, 300<<10)
			kp, _ := secure.Suite.GenerateKeypair(nil)
			code, _ := e.hub.Pairer.NewCode()
			c, err := client.Dial(context.Background(), link.url, kp, e.hub.Key.Public,
				secure.Hello{Name: "slow", Pair: code, TerminalStream: stream})
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			if c.Welcome.TerminalStream != stream {
				t.Fatalf("welcome %+v", c.Welcome)
			}
			sh := call[proto.ShellInfo](t, c, "shell.open", proto.ShellOpenParams{Cwd: t.TempDir()})
			id := "shell:" + sh.ID
			out := watchTerminal(c)
			call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: id, Cols: 100, Rows: 30})
			run := func(cmd, end string) (text string, resets int) {
				t.Helper()
				call[struct{}](t, c, "terminal.input", proto.TerminalInputParams{ID: id, Data: []byte(cmd + "\r")})
				timeout := time.After(30 * time.Second)
				var b strings.Builder
				tail := ""
				for {
					select {
					case d, ok := <-out:
						if !ok {
							t.Fatal("cut off")
						}
						if d.Reset {
							resets++
							b.Reset()
						}
						b.Write(d.Data)
						if tail += string(d.Data); strings.Contains(tail, end) {
							return b.String(), resets
						}
						tail = tail[max(0, len(tail)-len(end)):]
					case <-timeout:
						t.Fatalf("no %q", end)
					}
				}
			}
			line := regexp.MustCompile(`(?m)^n(\d{6})n\r$`)
			inOrder := func(text string, from, to int) {
				t.Helper()
				got := line.FindAllStringSubmatch(text, -1)
				if from < 0 {
					from = to - len(got) + 1
				}
				if len(got) != to-from+1 {
					t.Fatalf("%d lines of %d", len(got), to-from+1)
				}
				for i, m := range got {
					if m[1] != fmt.Sprintf("%06d", from+i) {
						t.Fatalf("line %d is %s", from+i, m[1])
					}
				}
			}
			// 800 KB, many times what the link takes at once.
			text, _ := run("seq -f n%06gn 80000; echo END-$((40+2))", "END-42")
			inOrder(text, 1, 80000)
			// 9 MB: the end of it, without a gap.
			text, resets := run("seq -f n%06gn 900000; echo END-$((40+3))", "END-43")
			if resets == 0 {
				t.Log("nothing skipped")
			}
			inOrder(text, -1, 900000)
		})
	}
}
