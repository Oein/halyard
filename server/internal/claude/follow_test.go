package claude

import (
	"bytes"
	"fmt"
	"strings"
	"testing"
	"time"
)

// playing is a process whose output the test writes.
type playing struct {
	tty
	out chan []byte
}

func (p playing) Read(b []byte) (int, error) {
	o, ok := <-p.out
	if !ok {
		return 0, ErrExited
	}
	return copy(b, o), nil
}
func (p playing) Wait() error  { return nil }
func (p playing) Close() error { return nil }

func play() (*Process, chan []byte) {
	out := make(chan []byte)
	p := &Process{pty: playing{out: out}, subs: map[int]func([]byte){}, followers: map[*Follower]func(){}, done: make(chan struct{})}
	go p.readLoop()
	return p, out
}

// A follower gets the scrollback, then every byte after it in order,
// however it reads.
func TestFollow(t *testing.T) {
	p, out := play()
	out <- []byte("before ")
	woken := make(chan struct{}, 1)
	f := p.Follow(func() {
		select {
		case woken <- struct{}{}:
		default:
		}
	})
	out <- []byte("and ") // the read of "before " is over
	first, replay := f.Next(1)
	if !replay || !strings.HasPrefix(string(first), "before ") {
		t.Fatalf("first %q, replay %v", first, replay)
	}
	got, want := append([]byte(nil), first...), []byte("before and ")
	go func() {
		for i := range 5000 {
			out <- fmt.Appendf(nil, "line %d\n", i)
		}
		close(out)
	}()
	for i := range 5000 {
		want = fmt.Appendf(want, "line %d\n", i)
	}
	for n := 0; len(got) < len(want); n++ {
		b, replay := f.Next(1 + n%700)
		if replay {
			t.Fatal("replayed, with all of it kept")
		}
		got = append(got, b...)
		if len(b) == 0 {
			select {
			case <-woken:
			case <-time.After(5 * time.Second):
				t.Fatalf("not told of more after %d of %d bytes", len(got), len(want))
			}
		}
	}
	if !bytes.Equal(got, want) {
		t.Fatal("not the output")
	}
	<-p.Done()
}

// Being behind by less than is kept loses nothing.
func TestFollowBurst(t *testing.T) {
	p, out := play()
	f := p.Follow(func() {})
	f.Next(10)
	var want, got []byte
	for i := 0; len(want) < kept-100; i++ {
		b := fmt.Appendf(nil, "%d %s\n", i, strings.Repeat("x", 500))
		out <- b
		want = append(want, b...)
	}
	out <- nil
	for {
		b, replay := f.Next(64 << 10)
		if replay {
			t.Fatal("replayed")
		}
		if len(b) == 0 {
			break
		}
		got = append(got, b...)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("got %d of %d bytes", len(got), len(want))
	}
	close(out)
}

// One that falls behind what is kept skips to it, on a terminal put back
// to a known state, and goes on from there without a gap. Nobody waits.
func TestFollowFallsBehind(t *testing.T) {
	p, out := play()
	f := p.Follow(func() {})
	f.Next(10)
	line := strings.Repeat("x", 1000)
	last := 0
	for ; last < 2000; last++ {
		out <- fmt.Appendf(nil, "\x1b[m%d %s\r\n", last, line)
	}
	out <- []byte("\x1b[?1000h")
	out <- nil // the read before is over
	b, replay := f.Next(10)
	if !replay || len(b) > scrollback+200 {
		t.Fatalf("replay %v of %d bytes", replay, len(b))
	}
	if !bytes.HasPrefix(b, modes{}.restore()) || !bytes.Contains(b, fmt.Appendf(nil, "\x1b[m%d ", last-1)) {
		t.Fatalf("replay %q…", b[:200])
	}
	go func() { out <- []byte("next") }()
	for n, _ := f.Pending(); n == 0; n, _ = f.Pending() {
		time.Sleep(time.Millisecond)
	}
	if b, replay := f.Next(10); replay || string(b) != "next" {
		t.Fatalf("then %q, replay %v", b, replay)
	}
	close(out)
}

// A subscriber that takes its time holds back no follower, and has had all
// the output when the process is done.
func TestSlowSubscriber(t *testing.T) {
	p, out := play()
	hold := make(chan struct{})
	var seen []byte
	p.Subscribe(func(b []byte) { <-hold; seen = append(seen, b...) })
	f := p.Follow(func() {})
	f.Next(10)
	out <- []byte("one ")
	out <- []byte("two")
	out <- nil
	if b, _ := f.Next(100); string(b) != "one two" {
		t.Fatalf("follower got %q", b)
	}
	close(out)
	select {
	case <-p.Done():
		t.Fatal("done before its output was handled")
	case <-time.After(50 * time.Millisecond):
	}
	close(hold)
	<-p.Done()
	if string(seen) != "one two" {
		t.Fatalf("subscriber got %q", seen)
	}
}

func TestRestore(t *testing.T) {
	m := modes{1049: true, 25: false, 2004: false}
	s := string(m.restore())
	// All back to a fresh terminal's first, then what is set.
	for _, off := range []string{"\x1b[?1049l", "\x1b[?25h", "\x1b[?1003l", "\x1b[?2004l"} {
		if i := strings.Index(s, off); i < 0 || i > strings.LastIndex(s, "\x1b[?1049h") {
			t.Errorf("%q not before the modes set in %q", off, s)
		}
	}
	if !strings.Contains(s, "\x1b[?25l") || strings.Contains(s, "\x1b[?2004h") || !strings.HasSuffix(s, "\x1b[2J\x1b[3J") {
		t.Errorf("%q", s)
	}
}

func TestFollowFromCheckpoint(t *testing.T) {
	p := &Process{buf: []byte("kept output"), start: 100, followers: map[*Follower]func(){}}
	original := p.Follow(func() {})
	defer original.Close()
	original.Next(1)
	generation, end := original.Cursor()

	resumed, ok := p.FollowFrom(func() {}, generation, end-6)
	defer resumed.Close()
	if b, replay := resumed.Next(16); !ok || replay || string(b) != "output" {
		t.Fatalf("resume = %v, replay = %v, output = %q", ok, replay, b)
	}

	for _, tc := range []struct {
		generation string
		offset     int64
	}{{generation, 99}, {generation, end + 1}, {"previous process", end}} {
		f, ok := p.FollowFrom(func() {}, tc.generation, tc.offset)
		b, replay := f.Next(16)
		f.Close()
		if ok || !replay || !bytes.HasSuffix(b, p.buf) {
			t.Fatalf("stale checkpoint %+v: resume = %v, replay = %v, output = %q", tc, ok, replay, b)
		}
	}
}

func TestRecentReplay(t *testing.T) {
	p := &Process{followers: map[*Follower]func(){}, buf: []byte("\x1b[?2004h")}
	p.buf = append(p.buf, bytes.Repeat([]byte("output\r\n"), kept/8)...)
	check := func(offset int64) {
		f, resumed := p.FollowRecent(func() {}, p.generation, offset)
		defer f.Close()
		data, reset := f.Next(16 << 10)
		if resumed || !reset || len(data) > 64<<10 || !bytes.HasPrefix(data, []byte("\x1b[?2004h")) || !bytes.HasSuffix(data, p.buf[len(p.buf)-recentReplay:]) {
			t.Fatalf("resume %v, reset %v, replay bytes %d", resumed, reset, len(data))
		}
		if _, pos := f.Cursor(); pos != int64(len(p.buf)) {
			t.Fatalf("cursor %d", pos)
		}
	}
	check(0) // first attach
	check(1) // valid checkpoint far behind
	f, resumed := p.FollowRecent(func() {}, p.generation, int64(len(p.buf))-8)
	defer f.Close()
	if data, reset := f.Next(16); !resumed || reset || string(data) != "output\r\n" {
		t.Fatal("small gap did not resume")
	}
	p.buf = append(p.buf, bytes.Repeat([]byte("x"), recentLag+1)...)
	if n, reset := f.Pending(); n != recentReplay || !reset {
		t.Fatal("lag did not trigger recent replay")
	}
	if data, reset := f.Next(16); !reset || len(data) > 64<<10 {
		t.Fatal("live reset exceeded window")
	}
	p.buf = append(p.buf, "next"...)
	if data, reset := f.Next(16); reset || string(data) != "next" {
		t.Fatal("lost output after reset")
	}
}
