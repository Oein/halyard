package claude

import "remotecl/server/internal/proto"

// Rewinding (Esc Esc in Claude Code) does not remove anything from the
// transcript: the next message is written as a child of the entry before
// the message rewound to, and the conversation goes on from there. The
// transcript is a tree; the conversation is the path from its newest
// entry back to the start.

// BeforeStart is the leaf of a conversation rewound to its first message.
const BeforeStart = "^"

// Active is the conversation as Claude Code sees it now: evs without the
// branches rewound away. leaf is where the conversation ends, "" for the
// newest event; sailboat gives the point it rewound to until the next message
// is written.
//
// Only what branches off at a prompt is dropped: a prompt off the path
// that starts at an entry on it, and everything after that prompt. Any
// chain this cannot follow (an unknown parent, entries without ids, a
// second start of the conversation) stays as it is.
func Active(evs []proto.Event, leaf string) (active []proto.Event, branches int) {
	parent := map[string]string{}
	prompt := map[string]bool{}
	for _, e := range evs {
		if e.UUID == "" || e.Sidechain {
			continue
		}
		parent[e.UUID] = e.Parent
		if e.Kind == proto.KindUser {
			prompt[e.UUID] = true
		}
	}
	// Rewound to the first message: nothing before it is left.
	fromStart := leaf == BeforeStart
	if leaf == "" {
		for i := len(evs) - 1; i >= 0; i-- {
			if evs[i].UUID != "" && !evs[i].Sidechain {
				leaf = evs[i].UUID
				break
			}
		}
	}
	path := map[string]bool{}
	for u := leaf; u != "" && u != "?" && !path[u]; u = parent[u] {
		// Rewound to the first message, and gone on from there (pi).
		fromStart = fromStart || u == BeforeStart
		if _, ok := parent[u]; !ok {
			break
		}
		path[u] = true
	}
	// gone: whether an entry is on a branch rewound away.
	memo := map[string]bool{}
	var gone func(u string, depth int) bool
	gone = func(u string, depth int) bool {
		if u == "" || u == "?" || path[u] || depth > len(parent) {
			return false
		}
		if v, ok := memo[u]; ok {
			return v
		}
		up, ok := parent[u]
		v := false
		switch {
		case !ok:
		case prompt[u] && (path[up] || (up == "" && fromStart)):
			v = true // where a rewound branch starts
		default:
			v = gone(up, depth+1)
		}
		memo[u] = v
		return v
	}
	active = make([]proto.Event, 0, len(evs))
	starts := map[string]bool{}
	for _, e := range evs {
		if e.UUID != "" && !e.Sidechain && gone(e.UUID, 0) {
			if up := parent[e.UUID]; prompt[e.UUID] && (path[up] || (up == "" && fromStart)) {
				starts[e.UUID] = true
			}
			continue
		}
		active = append(active, e)
	}
	return active, len(starts)
}
