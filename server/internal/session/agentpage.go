package session

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"hash"
	"sort"
	"strconv"
	"strings"

	"remotecl/server/internal/proto"
)

// AgentPage returns one of a session's subagents with the part of its
// timeline p asks for: all of it without a Limit.
func (m *Manager) AgentPage(p proto.SessionAgentParams) (proto.SessionAgentResult, error) {
	r, err := m.Agent(p.ID, p.AgentID)
	if err != nil || p.Limit <= 0 {
		return r, err
	}
	evs := r.Events
	if p.Mark != "" {
		// What the app has must still be how the timeline begins: it may
		// have been rewritten, or turns of it rolled back.
		at, _, _ := strings.Cut(p.Mark, "-")
		seq, _ := strconv.ParseInt(at, 10, 64)
		n := sort.Search(len(evs), func(i int) bool { return evs[i].Seq > seq })
		switch {
		case agentMark(evs[:n]) != p.Mark:
			r.Reset, p.BeforeSeq = true, 0
		case p.BeforeSeq <= 0:
			r.Events, r.Mark = evs[n:], agentMark(evs)
			return r, nil
		}
	}
	if p.BeforeSeq > 0 {
		evs = evs[:sort.Search(len(evs), func(i int) bool { return evs[i].Seq >= p.BeforeSeq })]
	}
	r.Events = newest(evs, p.Limit)
	r.HasOlder = len(r.Events) < len(evs)
	r.Mark = agentMark(evs)
	return r, nil
}

// agentMark names the timeline evs: its last seq, and a hash of the events.
// It is made of them alone, so it holds across restarts of the server.
func agentMark(evs []proto.Event) string {
	var last int64
	h := sha256.New()
	for _, e := range evs {
		last = e.Seq
		hashNumber(h, e.Seq)
		hashNumber(h, e.Time.UnixNano())
		for _, s := range []string{e.Kind, e.UUID, e.ToolUseID, e.ToolName, e.Text, string(e.Input), strconv.FormatBool(e.IsError)} {
			hashNumber(h, int64(len(s)))
			_, _ = h.Write([]byte(s))
		}
	}
	return strconv.FormatInt(last, 10) + "-" + hex.EncodeToString(h.Sum(nil)[:12])
}

func hashNumber(h hash.Hash, n int64) {
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], uint64(n))
	_, _ = h.Write(b[:])
}
