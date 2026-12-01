package agents

import (
	"encoding/json"
	"strconv"
	"strings"
)

// jsLiteral reads the JavaScript literal at the start of src (after
// spaces) as Codex's exec scripts write tool arguments: objects with bare
// or quoted keys, arrays, strings in "", ” or “ (no substitutions),
// numbers, true, false, null and trailing commas. It returns the value as
// JSON and the bytes of src it took; ok false for anything else (a
// variable, a call, an expression).
func jsLiteral(src string) (out json.RawMessage, n int, ok bool) {
	return jsRead(jsParser{s: src})
}

// jsLiteralLoose reads like jsLiteral, but takes what is not a literal
// inside an object or array (a variable, a call: {session_id: id}) as
// null, so that the literal parts of an argument still read.
func jsLiteralLoose(src string) (out json.RawMessage, n int, ok bool) {
	return jsRead(jsParser{s: src, loose: true})
}

func jsRead(p jsParser) (out json.RawMessage, n int, ok bool) {
	v, ok := p.value(0)
	if !ok {
		return nil, 0, false
	}
	b, err := json.Marshal(v)
	if err != nil {
		return nil, 0, false
	}
	return b, p.i, true
}

type jsParser struct {
	s     string
	i     int
	loose bool
}

// skip passes over the expression at p.i, up to a ',' or the closer at
// its depth (left unread); false when the text ends first.
func (p *jsParser) skip(closer byte) bool {
	depth := 0
	for p.i < len(p.s) {
		switch c := p.s[p.i]; c {
		case '"', '\'', '`':
			q := c
			for p.i++; p.i < len(p.s) && p.s[p.i] != q; p.i++ {
				if p.s[p.i] == '\\' {
					p.i++
				}
			}
		case '(', '[', '{':
			depth++
		case ')', ']', '}':
			if depth == 0 {
				return c == closer
			}
			depth--
		case ',':
			if depth == 0 {
				return true
			}
		}
		p.i++
	}
	return false
}

// member reads an object's or array's value; loose, what is no literal
// is skipped as null.
func (p *jsParser) member(depth int, closer byte) (any, bool) {
	start := p.i
	v, ok := p.value(depth + 1)
	if ok || !p.loose {
		return v, ok
	}
	p.i = start
	return nil, p.skip(closer)
}

func (p *jsParser) space() {
	for p.i < len(p.s) {
		switch c := p.s[p.i]; {
		case c == ' ' || c == '\t' || c == '\n' || c == '\r':
			p.i++
		case strings.HasPrefix(p.s[p.i:], "//"):
			if j := strings.IndexByte(p.s[p.i:], '\n'); j >= 0 {
				p.i += j + 1
			} else {
				p.i = len(p.s)
			}
		case strings.HasPrefix(p.s[p.i:], "/*"):
			j := strings.Index(p.s[p.i+2:], "*/")
			if j < 0 {
				p.i = len(p.s)
				return
			}
			p.i += j + 4
		default:
			return
		}
	}
}

func (p *jsParser) value(depth int) (any, bool) {
	if depth > 64 {
		return nil, false
	}
	p.space()
	if p.i >= len(p.s) {
		return nil, false
	}
	switch c := p.s[p.i]; {
	case c == '{':
		return p.object(depth)
	case c == '[':
		return p.array(depth)
	case c == '"' || c == '\'' || c == '`':
		return p.str()
	case c == '-' || c == '+' || c == '.' || c >= '0' && c <= '9':
		j := p.i + 1
		for j < len(p.s) && strings.IndexByte("0123456789.eE+-_xXabcdefABCDEF", p.s[j]) >= 0 {
			j++
		}
		lit := strings.ReplaceAll(p.s[p.i:j], "_", "")
		f, err := strconv.ParseFloat(strings.TrimPrefix(lit, "+"), 64)
		if err != nil {
			return nil, false
		}
		p.i = j
		return f, true
	default:
		id := p.ident()
		switch id {
		case "true":
			return true, true
		case "false":
			return false, true
		case "null", "undefined":
			return nil, true
		}
		return nil, false
	}
}

func (p *jsParser) ident() string {
	j := p.i
	for j < len(p.s) {
		c := p.s[j]
		if c == '_' || c == '$' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || j > p.i && c >= '0' && c <= '9' {
			j++
			continue
		}
		break
	}
	id := p.s[p.i:j]
	p.i = j
	return id
}

func (p *jsParser) str() (any, bool) {
	q := p.s[p.i]
	for j := p.i + 1; j < len(p.s); j++ {
		switch p.s[j] {
		case '\\':
			j++
		case '$':
			if q == '`' && j+1 < len(p.s) && p.s[j+1] == '{' {
				return nil, false // a substitution: not a literal
			}
		case '\n':
			if q != '`' {
				return nil, false
			}
		case q:
			s, ok := jsString(p.s[p.i : j+1])
			p.i = j + 1
			return s, ok
		}
	}
	return nil, false
}

func (p *jsParser) object(depth int) (any, bool) {
	p.i++ // {
	out := map[string]any{}
	for {
		p.space()
		if p.i >= len(p.s) {
			return nil, false
		}
		if p.s[p.i] == '}' {
			p.i++
			return out, true
		}
		var key string
		switch c := p.s[p.i]; {
		case c == '"' || c == '\'' || c == '`':
			k, ok := p.str()
			if !ok {
				return nil, false
			}
			key = k.(string)
		default:
			key = p.ident()
			if key == "" {
				return nil, false
			}
		}
		p.space()
		if p.loose && p.i < len(p.s) && (p.s[p.i] == ',' || p.s[p.i] == '}') {
			out[key] = nil // shorthand {plan}: a variable
			if p.s[p.i] == ',' {
				p.i++
			}
			continue
		}
		if p.i >= len(p.s) || p.s[p.i] != ':' {
			return nil, false // shorthand {plan}: a variable
		}
		p.i++
		v, ok := p.member(depth, '}')
		if !ok {
			return nil, false
		}
		out[key] = v
		p.space()
		if p.i < len(p.s) && p.s[p.i] == ',' {
			p.i++
		} else if p.i >= len(p.s) || p.s[p.i] != '}' {
			return nil, false
		}
	}
}

func (p *jsParser) array(depth int) (any, bool) {
	p.i++ // [
	out := []any{}
	for {
		p.space()
		if p.i >= len(p.s) {
			return nil, false
		}
		if p.s[p.i] == ']' {
			p.i++
			return out, true
		}
		v, ok := p.member(depth, ']')
		if !ok {
			return nil, false
		}
		out = append(out, v)
		p.space()
		if p.i < len(p.s) && p.s[p.i] == ',' {
			p.i++
		} else if p.i >= len(p.s) || p.s[p.i] != ']' {
			return nil, false
		}
	}
}
