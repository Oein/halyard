package claude

import (
	"bytes"
	"strings"

	"remotecl/server/internal/vt10x"
)

// vt10x keeps no "dim" attribute (SGR 2), and dim is how Claude Code
// draws a prompt suggestion in its input box. DimMarker rewrites dim to
// blink (SGR 5), which vt10x does keep and Claude Code does not use, for
// the terminal sailboat reads the screen from; clients get the output as it
// is.
type DimMarker struct {
	carry []byte // an escape sequence cut off at the end of the last chunk
}

// AttrDim is the cell mode a dim glyph ends up with (vt10x's blink).
const AttrDim = 1 << 5

func (d *DimMarker) Rewrite(b []byte) []byte {
	if len(d.carry) > 0 {
		b = append(d.carry, b...)
		d.carry = nil
	}
	if !bytes.Contains(b, []byte("\x1b[")) {
		return b
	}
	out := make([]byte, 0, len(b))
	for i := 0; i < len(b); {
		if b[i] != 0x1b || i+1 >= len(b) || b[i+1] != '[' {
			if b[i] == 0x1b && i+1 >= len(b) {
				d.carry = append([]byte(nil), b[i:]...)
				break
			}
			out = append(out, b[i])
			i++
			continue
		}
		// A CSI: parameters, then a final byte.
		j := i + 2
		for j < len(b) && (b[j] >= 0x30 && b[j] <= 0x3f) {
			j++
		}
		if j >= len(b) {
			if len(b)-i < 64 {
				d.carry = append([]byte(nil), b[i:]...)
			} else {
				out = append(out, b[i:]...)
			}
			break
		}
		if b[j] == 'm' {
			out = append(out, "\x1b["...)
			out = append(out, rewriteSGR(string(b[i+2:j]))...)
			out = append(out, 'm')
		} else {
			out = append(out, b[i:j+1]...)
		}
		i = j + 1
	}
	return out
}

func rewriteSGR(params string) string {
	if params == "" {
		return params
	}
	ps := strings.Split(params, ";")
	for k := 0; k < len(ps); k++ {
		switch ps[k] {
		case "38", "48", "58":
			// A color: 5;n or 2;r;g;b follow, and are not attributes.
			if k+1 < len(ps) {
				if ps[k+1] == "5" {
					k += 2
				} else if ps[k+1] == "2" {
					k += 4
				}
			}
		case "2":
			ps[k] = "5"
		case "22":
			// Normal intensity ends dim (and bold, which it still does).
			ps[k] = "22;25"
		}
	}
	return strings.Join(ps, ";")
}

// Suggestion is the prompt Claude Code suggests in its empty input box,
// drawn dim (see DimMarker), or "" when there is none: the box holds what
// the user typed, or one of Claude Code's standing hints.
func Suggestion(term interface {
	String() string
	Cell(x, y int) vt10x.Glyph
	Size() (int, int)
}) string {
	lines := strings.Split(term.String(), "\n")
	cols, rows := term.Size()
	lines = lines[:min(len(lines), rows)] // not the end of the last line
	box := -1
	for y := len(lines) - 1; y > 0; y-- {
		if strings.HasPrefix(lines[y], "❯") && boxRule(lines[y-1]) {
			box = y
			break
		}
	}
	if box < 0 {
		return ""
	}
	var parts []string
	for y := box; y < len(lines) && (y == box || !boxRule(lines[y])); y++ {
		var b strings.Builder
		start := 0
		if y == box {
			start = 2 // past "❯ "
		}
		for x := start; x < cols; x++ {
			g := term.Cell(x, y)
			if g.WideTail() {
				continue // the right half of the character before
			}
			if g.Char == ' ' || g.Char == 0 || g.Char == ' ' {
				b.WriteRune(' ')
				continue
			}
			if g.Mode&AttrDim == 0 {
				return "" // typed text
			}
			b.WriteRune(g.Char)
		}
		if t := strings.TrimSpace(b.String()); t != "" {
			parts = append(parts, t)
		}
	}
	s := strings.Join(parts, " ")
	for _, hint := range []string{`Try "`, "Press up to edit", "Press ", "! for bash mode"} {
		if strings.HasPrefix(s, hint) {
			return ""
		}
	}
	return s
}
