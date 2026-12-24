package claude

import (
	"slices"
	"sync"
	"testing"
	"time"
)

// sized is a terminal that notes the sizes it is given.
type sized struct {
	tty
	mu   sync.Mutex
	rows []int
}

func (s *sized) Resize(_, rows int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.rows = append(s.rows, rows)
	return nil
}

func (s *sized) got() []int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.rows)
}

// A full-screen program that may have missed a size which came back at once
// is made to repaint; one change alone, or a shell, needs no more.
func TestResizeBurstRepaints(t *testing.T) {
	for _, c := range []struct {
		name  string
		out   string
		sizes []int
		want  []int
	}{
		{"burst", "\x1b[?1049h", []int{5, 48}, []int{5, 48, 47, 48}},
		{"one change", "\x1b[?1049h", []int{50}, []int{50}},
		{"shell", "$ ", []int{5, 48}, []int{5, 48}},
		{"left the screen", "\x1b[?1049h\x1b[?1049l", []int{5, 48}, []int{5, 48}},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			s := &sized{}
			p := &Process{pty: s, cols: 108, rows: 48, buf: []byte(c.out)}
			for _, r := range c.sizes {
				_ = p.Resize(108, r)
			}
			time.Sleep(resizeSettle + 300*time.Millisecond)
			if got := s.got(); !slices.Equal(got, c.want) {
				t.Fatalf("sizes %v, want %v", got, c.want)
			}
		})
	}
}

// A size asked for during a redraw is the one that stays.
func TestRedrawKeepsNewSize(t *testing.T) {
	s := &sized{}
	p := &Process{pty: s, cols: 108, rows: 5}
	done := make(chan struct{})
	go func() { p.Redraw(); close(done) }()
	for len(s.got()) == 0 {
		time.Sleep(time.Millisecond)
	}
	_ = p.Resize(108, 48)
	<-done
	if got := s.got(); got[len(got)-1] != 48 {
		t.Fatalf("sizes %v: the old size came back", got)
	}
}
