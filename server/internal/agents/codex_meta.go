package agents

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// A Codex thread is kept in rollout files under $CODEX_HOME/sessions,
// one per day folder, each starting with a session_meta line:
//
//   - the thread's own, rollout-<time>-<thread>.jsonl;
//   - its subagents', in the same folder and for the same cwd, with ids of
//     their own: their session_meta names the parent (parent_thread_id,
//     source {subagent: {thread_spawn: …}}) and where their own history
//     starts (subagent_history_start_ordinal: what comes before is a copy
//     of the parent's);
//   - a rewind's (Esc Esc, ↵) segments, rollout-<time>-<thread>_<segment>.jsonl:
//     their session_meta has the thread's id and a history_base, the file
//     (thread_id: the thread's, or an earlier segment's) and the byte
//     offset the history goes on from. The thread's history is then the
//     base's bytes up to there, then the segment.
//
// Every line has an "ordinal", continuous across a thread's segments.

// ConvertedOriginator is the originator of a rollout sailboat wrote from
// another agent's conversation (package convert): not a thread a running
// Codex began.
const ConvertedOriginator = "sailboat_convert"

// CodexMeta is what a rollout's session_meta tells.
type CodexMeta struct {
	ID             string
	SessionID      string // the root thread's, for a subagent
	Cwd            string
	ThreadSource   string // "user", "subagent"
	ParentThreadID string
	Originator     string
	// Subagent: a thread a subagent runs in.
	Subagent bool
	// HistoryBase is a rewind segment's base; nil for a thread's first
	// file.
	HistoryBase *CodexHistoryBase
	// HistoryStart is the first ordinal of a subagent's own history.
	HistoryStart int64
	// A subagent's nickname ("Banach"), path ("/root/counter") and role.
	Nickname, AgentPath, Role string
	HistoryMode               string // "paginated", "legacy"
}

// CodexHistoryBase is where a segment's history goes on from: the file
// of ThreadID (a thread's, or a segment's), its lines before EndOrdinal,
// EndByte bytes of it.
type CodexHistoryBase struct {
	ThreadID   string
	EndOrdinal int64
	EndByte    int64
}

// ReadCodexMeta reads a rollout's session_meta (its first line).
func ReadCodexMeta(path string) (CodexMeta, bool) {
	var l struct {
		Type    string `json:"type"`
		Payload struct {
			ID             string          `json:"id"`
			SessionID      string          `json:"session_id"`
			Cwd            string          `json:"cwd"`
			Source         json.RawMessage `json:"source"` // "cli", or {"subagent": …}
			ThreadSource   string          `json:"thread_source"`
			Originator     string          `json:"originator"`
			ParentThreadID string          `json:"parent_thread_id"`
			Nickname       string          `json:"agent_nickname"`
			AgentPath      string          `json:"agent_path"`
			Role           *string         `json:"agent_role"`
			HistoryMode    string          `json:"history_mode"`
			HistoryStart   int64           `json:"subagent_history_start_ordinal"`
			HistoryBase    *struct {
				ThreadID   string `json:"thread_id"`
				EndOrdinal int64  `json:"end_ordinal_exclusive"`
				EndByte    int64  `json:"end_byte_offset"`
			} `json:"history_base"`
		} `json:"payload"`
	}
	if json.Unmarshal(firstLine(path), &l) != nil || l.Type != "session_meta" {
		return CodexMeta{}, false
	}
	p := l.Payload
	m := CodexMeta{
		ID: p.ID, SessionID: p.SessionID, Cwd: p.Cwd, ThreadSource: p.ThreadSource, ParentThreadID: p.ParentThreadID, Originator: p.Originator,
		HistoryStart: p.HistoryStart, Nickname: p.Nickname, AgentPath: p.AgentPath, HistoryMode: p.HistoryMode,
	}
	if m.ID == "" {
		m.ID = p.SessionID
	}
	if p.Role != nil {
		m.Role = *p.Role
	}
	var src map[string]json.RawMessage
	if json.Unmarshal(p.Source, &src) == nil {
		if raw, ok := src["subagent"]; ok {
			m.Subagent = true
			var sa struct {
				Spawn *struct {
					Parent    string  `json:"parent_thread_id"`
					AgentPath string  `json:"agent_path"`
					Nickname  string  `json:"agent_nickname"`
					Role      *string `json:"agent_role"`
				} `json:"thread_spawn"`
			}
			if json.Unmarshal(raw, &sa) == nil && sa.Spawn != nil {
				if m.ParentThreadID == "" {
					m.ParentThreadID = sa.Spawn.Parent
				}
				if m.AgentPath == "" {
					m.AgentPath = sa.Spawn.AgentPath
				}
				if m.Nickname == "" {
					m.Nickname = sa.Spawn.Nickname
				}
				if m.Role == "" && sa.Spawn.Role != nil {
					m.Role = *sa.Spawn.Role
				}
			}
		}
	}
	if m.ThreadSource == "subagent" || m.ParentThreadID != "" {
		m.Subagent = true
	}
	if b := p.HistoryBase; b != nil {
		m.HistoryBase = &CodexHistoryBase{ThreadID: b.ThreadID, EndOrdinal: b.EndOrdinal, EndByte: b.EndByte}
	}
	return m, true
}

func codexSessions() string { return filepath.Join(homeDir("CODEX_HOME", ".codex"), "sessions") }

// codexThreadFiles are thread id's files, its first then its segments,
// oldest first (their names start with the time).
func codexThreadFiles(id string) []string {
	if id == "" || strings.ContainsAny(id, `/\*?[`) {
		return nil
	}
	root := codexSessions()
	a, _ := filepath.Glob(filepath.Join(root, "*", "*", "*", "rollout-*-"+id+".jsonl"))
	b, _ := filepath.Glob(filepath.Join(root, "*", "*", "*", "rollout-*-"+id+"_*.jsonl"))
	all := append(a, b...)
	sort.Slice(all, func(i, j int) bool { return filepath.Base(all[i]) < filepath.Base(all[j]) })
	return all
}

// codexBase is the file a segment's history goes on from: the one its
// history_base names (a segment's by its segment id, the thread's first
// by the thread's), or else the thread's file before it.
func codexBase(path string, m CodexMeta) string {
	files := codexThreadFiles(m.ID)
	if t := m.HistoryBase.ThreadID; t != "" {
		for _, f := range files {
			b := filepath.Base(f)
			if f != path && (strings.HasSuffix(b, "_"+t+".jsonl") || t == m.ID && strings.HasSuffix(b, "-"+t+".jsonl")) {
				return f
			}
		}
	}
	name := filepath.Base(path)
	prev := ""
	for _, f := range files {
		if filepath.Base(f) < name {
			prev = f
		}
	}
	return prev
}

// CodexPrefix is the history a rewind segment goes on from: its base's
// lines before the segment's start (their own base's first, for a
// segment of a segment). nil for a thread's first file.
func CodexPrefix(path string) ([]byte, error) { return codexPrefix(path, 0) }

func codexPrefix(path string, depth int) ([]byte, error) {
	m, ok := ReadCodexMeta(path)
	if !ok || m.HistoryBase == nil {
		return nil, nil
	}
	if depth > 100 {
		return nil, errors.New("codex: history bases loop")
	}
	base := codexBase(path, m)
	if base == "" {
		return nil, fmt.Errorf("codex: the history base of %s is not found", filepath.Base(path))
	}
	pre, err := codexPrefix(base, depth+1)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(base)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, max(m.HistoryBase.EndByte, 0)))
	if err != nil {
		return nil, err
	}
	// Whole lines only.
	if len(b) > 0 && b[len(b)-1] != '\n' {
		b = b[:bytes.LastIndexByte(b, '\n')+1]
	}
	return append(pre, b...), nil
}

// ReadCodexAll parses a Codex thread's file, with the history it goes on
// from when it is a rewind's segment.
func ReadCodexAll(path string) ([]proto.Event, CodexState, error) {
	p := &CodexParser{}
	evs, err := ReadCodexWith(path, p)
	return evs, p.State(), err
}

// ReadCodexWith is ReadCodexAll with parser p (a subagent's, say, which
// starts past its copy of the parent's history).
func ReadCodexWith(path string, p *CodexParser) ([]proto.Event, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	prefix, err := CodexPrefix(path)
	if err != nil {
		return nil, err
	}
	return claude.ReadEvents(io.MultiReader(bytes.NewReader(prefix), f), p)
}

// CodexIndexPath is where Codex names its threads.
func CodexIndexPath() string {
	return filepath.Join(homeDir("CODEX_HOME", ".codex"), "session_index.jsonl")
}

// codexNames reads Codex's names for its threads (session_index.jsonl,
// a line each time one is named; the last one counts).
func codexNames() map[string]string {
	f, err := os.Open(CodexIndexPath())
	if err != nil {
		return nil
	}
	defer f.Close()
	out := map[string]string{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 4<<20)
	for sc.Scan() {
		var l struct {
			ID   string `json:"id"`
			Name string `json:"thread_name"`
		}
		if json.Unmarshal(sc.Bytes(), &l) == nil && l.ID != "" && l.Name != "" {
			out[l.ID] = l.Name
		}
	}
	return out
}

// CodexThreadName is the name Codex gave thread id, or "".
func CodexThreadName(id string) string { return codexNames()[id] }

// CodexSummary is a Codex thread as session.history lists it.
type CodexSummary struct {
	ID          string
	Path        string // its newest file
	Title       string
	FirstPrompt string
	ModTime     time.Time
	Size        int64
}

// codexFirstPrompt is the first thing the user asked in the rollout at
// path, read from its first 256KB at most.
func codexFirstPrompt(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	p := &CodexParser{}
	r := bufio.NewReaderSize(io.LimitReader(f, 256<<10), 1<<20)
	for {
		ln, err := r.ReadBytes('\n')
		if err != nil {
			return "" // a line cut short is no line
		}
		for _, e := range p.Parse(ln) {
			if e.Kind == proto.KindUser {
				return e.Text
			}
		}
	}
}

// CodexHistory lists the Codex threads begun in cwd, newest first: not
// subagents', one entry per thread (its rewinds' segments are its own).
// Each rollout's first line is read once.
func CodexHistory(cwd string) []CodexSummary {
	files, _ := filepath.Glob(filepath.Join(codexSessions(), "*", "*", "*", "rollout-*.jsonl"))
	type thread struct {
		first, newest string
		meta          CodexMeta
	}
	byID := map[string]*thread{}
	var order []string
	for _, f := range files {
		m, ok := ReadCodexMeta(f)
		if !ok || m.ID == "" || m.Subagent {
			continue
		}
		t := byID[m.ID]
		if t == nil {
			t = &thread{}
			byID[m.ID] = t
			order = append(order, m.ID)
		}
		if m.HistoryBase == nil && (t.first == "" || filepath.Base(f) < filepath.Base(t.first)) {
			t.first, t.meta = f, m
		}
		if t.newest == "" || filepath.Base(f) > filepath.Base(t.newest) {
			t.newest = f
		}
	}
	names := codexNames()
	cwd = filepath.Clean(cwd)
	var out []CodexSummary
	for _, id := range order {
		t := byID[id]
		if t.first == "" || filepath.Clean(t.meta.Cwd) != cwd {
			continue
		}
		s := CodexSummary{ID: id, Path: t.newest, Title: names[id], FirstPrompt: codexFirstPrompt(t.first)}
		if fi, err := os.Stat(s.Path); err == nil {
			s.ModTime, s.Size = fi.ModTime(), fi.Size()
		}
		out = append(out, s)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].ModTime.After(out[j].ModTime) })
	return out
}

// CodexNewerFile is thread id's newest file when its name sorts after
// cur's (a rewind's segment written since), else "". It looks only in the
// day folders from cur's on, where a segment written after cur is: it is
// called every second while Codex runs.
func CodexNewerFile(id, cur string) string {
	if id == "" || strings.ContainsAny(id, `/\*?[`) {
		return ""
	}
	root := codexSessions()
	from, err := filepath.Rel(root, filepath.Dir(cur))
	if err != nil || strings.HasPrefix(from, "..") || strings.Count(from, string(filepath.Separator)) != 2 {
		// Not in a day folder of Codex's: look everywhere.
		if p := TranscriptPath("codex", id); p != "" && filepath.Base(p) > filepath.Base(cur) {
			return p
		}
		return ""
	}
	days, _ := filepath.Glob(filepath.Join(root, "*", "*", "*"))
	best := ""
	for _, d := range days {
		if rel, err := filepath.Rel(root, d); err != nil || rel < from {
			continue
		}
		a, _ := filepath.Glob(filepath.Join(d, "rollout-*-"+id+".jsonl"))
		b, _ := filepath.Glob(filepath.Join(d, "rollout-*-"+id+"_*.jsonl"))
		for _, f := range append(a, b...) {
			if n := filepath.Base(f); n > filepath.Base(cur) && (best == "" || n > filepath.Base(best)) {
				best = f
			}
		}
	}
	return best
}

// codexOrdinal reads a rollout line's ordinal, written near its start.
var codexOrdinal = regexp.MustCompile(`"ordinal":(\d+)`)

func lineOrdinal(raw []byte) (int64, bool) {
	head := raw
	if len(head) > 256 {
		head = head[:256]
	}
	m := codexOrdinal.FindSubmatch(head)
	if m == nil {
		return 0, false
	}
	var n int64
	for _, c := range m[1] {
		n = n*10 + int64(c-'0')
	}
	return n, true
}
