package claude

import (
	"bytes"
	"strconv"
	"strings"
)

// trackedModes are the DEC private modes a terminal needs from the start
// of the output to show it right and to send what the program asks for.
var trackedModes = []int{
	1049, 1047, 47, // alternate screen
	1, 25, 7, // cursor keys, cursor shown, wrap
	1000, 1002, 1003, 1005, 1006, 1015, // mouse reporting
	1004, // focus reports
	2004, // bracketed paste
}

// modes records the DEC private modes set (h) or reset (l) in output.
type modes map[int]bool

// scan follows the mode changes in b ("ESC [ ? n ; m h", "… l").
func (m *modes) scan(b []byte) {
	for {
		i := bytes.Index(b, []byte("\x1b[?"))
		if i < 0 {
			return
		}
		b = b[i+3:]
		j := 0
		for j < len(b) && (b[j] >= '0' && b[j] <= '9' || b[j] == ';') {
			j++
		}
		if j == len(b) {
			return
		}
		if c := b[j]; c == 'h' || c == 'l' {
			for _, f := range strings.Split(string(b[:j]), ";") {
				if n, err := strconv.Atoi(f); err == nil {
					if *m == nil {
						*m = modes{}
					}
					(*m)[n] = c == 'h'
				}
			}
		}
		b = b[j:]
	}
}

// sequence sets the tracked modes that differ from a fresh terminal's.
func (m modes) sequence() []byte {
	var out []byte
	for _, n := range trackedModes {
		on, ok := m[n]
		if !ok {
			continue
		}
		// A fresh terminal shows the cursor and wraps; everything else
		// starts off.
		if def := n == 25 || n == 7; on != def {
			c := byte('l')
			if on {
				c = 'h'
			}
			out = append(out, "\x1b[?"+strconv.Itoa(n)...)
			out = append(out, c)
		}
	}
	return out
}

// restore takes a terminal in any state to the one where output with these
// modes starts, its screen and scrollback empty.
func (m modes) restore() []byte {
	var out []byte
	for _, n := range trackedModes {
		c := byte('l')
		if n == 25 || n == 7 {
			c = 'h'
		}
		out = append(out, "\x1b[?"+strconv.Itoa(n)...)
		out = append(out, c)
	}
	out = append(out, m.sequence()...)
	// Plain text and character set, the whole screen scrolling, all clear.
	return append(out, "\x1b[0m\x1b(B\x0f\x1b[r\x1b[H\x1b[2J\x1b[3J"...)
}
