package claude

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// Claude Code's workflow runs (its Workflow tool) keep their state next to
// the session's transcript, <session>/:
//
//	workflows/scripts/<name>-<runId>.js    the script (meta: name, phases)
//	workflows/<runId>.json                 written once the run has ended
//	subagents/workflows/<runId>/journal.jsonl   agents started, results
//	subagents/workflows/<runId>/agent-<id>.jsonl (.meta.json)
//
// The terminal counts a run's agents as returned/started, its time from
// launch, and its tokens as the sum of each agent's latest context size.

// WorkflowLink ties a run to the session's timeline: the Workflow call that
// launched it, its task id, and how it ended, from the notification.
type WorkflowLink struct {
	ToolUseID, TaskID, Status string
	LaunchedAt, EndedAt       time.Time
}

var (
	wfRunID  = regexp.MustCompile(`Run ID: (wf_[A-Za-z0-9_-]+)`)
	wfTaskID = regexp.MustCompile(`Task ID: (\S+)`)
)

// WorkflowLinks reads the runs' launches and ends off a timeline.
func WorkflowLinks(events []proto.Event) map[string]WorkflowLink {
	uses := map[string]bool{}
	links := map[string]WorkflowLink{}
	byTask := map[string]string{}
	for _, e := range events {
		switch e.Kind {
		case proto.KindToolUse:
			if e.ToolName == "Workflow" {
				uses[e.ToolUseID] = true
			}
		case proto.KindToolResult:
			if !uses[e.ToolUseID] {
				continue
			}
			m := wfRunID.FindStringSubmatch(e.Text)
			if m == nil {
				continue
			}
			// A resumed run keeps its id: its last launch is what counts,
			// not how an earlier one ended.
			l := WorkflowLink{ToolUseID: e.ToolUseID, LaunchedAt: e.Time}
			if t := wfTaskID.FindStringSubmatch(e.Text); t != nil {
				l.TaskID = t[1]
				byTask[t[1]] = m[1]
			}
			links[m[1]] = l
		case proto.KindTask:
			var n proto.TaskNote
			if json.Unmarshal(e.Input, &n) != nil || n.Status == "" {
				continue
			}
			if run, ok := byTask[n.TaskID]; ok {
				l := links[run]
				l.Status, l.EndedAt = n.Status, e.Time
				links[run] = l
			}
		}
	}
	return links
}

// WorkflowCache lists a session's workflow runs, reading an agent's
// transcript again only when it has grown. Not safe for concurrent use.
type WorkflowCache struct {
	agents map[string]*wfAgent
	ended  map[string]wfEndCache
}

// wfAgent sums up a run agent's transcript as it grows: off is how far it
// has been read, p the parser that read it.
type wfAgent struct {
	size int64
	mod  time.Time
	off  int64
	p    *Parser
	info proto.AgentInfo
}

// wfEndCache is a run's end record, read once: it is written once.
type wfEndCache struct {
	mod time.Time
	run proto.WorkflowRun
}

// List returns the runs of the session whose transcript is at path, oldest
// first.
func (c *WorkflowCache) List(transcript string, links map[string]WorkflowLink) []proto.WorkflowRun {
	if transcript == "" {
		return nil
	}
	sess := strings.TrimSuffix(transcript, ".jsonl")
	ids := map[string]bool{}
	dirs, _ := filepath.Glob(filepath.Join(sess, "subagents", "workflows", "wf_*"))
	for _, d := range dirs {
		ids[filepath.Base(d)] = true
	}
	ends, _ := filepath.Glob(filepath.Join(sess, "workflows", "wf_*.json"))
	for _, f := range ends {
		ids[strings.TrimSuffix(filepath.Base(f), ".json")] = true
	}
	if len(ids) == 0 {
		return nil
	}
	if c.agents == nil {
		c.agents = map[string]*wfAgent{}
		c.ended = map[string]wfEndCache{}
	}
	var out []proto.WorkflowRun
	for id := range ids {
		if !agentID.MatchString(id) {
			continue
		}
		if r, ok := c.run(sess, id, links[id]); ok {
			out = append(out, r)
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].StartedAt.Before(out[j].StartedAt) })
	return out
}

// wfEnd is the part of workflows/<runId>.json we read.
type wfEnd struct {
	Timestamp    time.Time `json:"timestamp"` // when the run ended
	WorkflowName string    `json:"workflowName"`
	Summary      string    `json:"summary"`
	Status       string    `json:"status"`
	StartTime    int64     `json:"startTime"`
	DurationMs   int64     `json:"durationMs"`
	TotalTokens  int64     `json:"totalTokens"`
	Phases       []struct {
		Title string `json:"title"`
	} `json:"phases"`
	Progress []struct {
		Type       string `json:"type"`
		Label      string `json:"label"`
		PhaseTitle string `json:"phaseTitle"`
		AgentID    string `json:"agentId"`
		Model      string `json:"model"`
		State      string `json:"state"`
		StartedAt  int64  `json:"startedAt"`
		DurationMs int64  `json:"durationMs"`
		Tokens     int64  `json:"tokens"`
		ToolCalls  int    `json:"toolCalls"`
		LastTool   string `json:"lastToolSummary"`
	} `json:"workflowProgress"`
}

func (c *WorkflowCache) run(sess, id string, link WorkflowLink) (proto.WorkflowRun, bool) {
	r := proto.WorkflowRun{ID: id, ToolUseID: link.ToolUseID, TaskID: link.TaskID}
	// An ended run: its own account of it, unless it is from before the
	// run was launched again (resumed, under the same id).
	endPath := filepath.Join(sess, "workflows", id+".json")
	if fi, err := os.Stat(endPath); err == nil {
		if e, ok := c.ended[id]; ok && e.mod.Equal(fi.ModTime()) {
			if !e.run.EndedAt.Before(link.LaunchedAt) || link.LaunchedAt.IsZero() {
				out := e.run
				out.ToolUseID, out.TaskID = link.ToolUseID, link.TaskID
				return out, true
			}
		} else if ended, ok := readEnd(endPath, id); ok {
			c.ended[id] = wfEndCache{mod: fi.ModTime(), run: ended}
			if !ended.EndedAt.Before(link.LaunchedAt) || link.LaunchedAt.IsZero() {
				ended.ToolUseID, ended.TaskID = link.ToolUseID, link.TaskID
				return ended, true
			}
		}
	}
	// A run under way: its script, journal and agents' transcripts.
	if scripts, _ := filepath.Glob(filepath.Join(sess, "workflows", "scripts", "*-"+id+".js")); len(scripts) > 0 {
		if b, err := os.ReadFile(scripts[0]); err == nil {
			r.Name, r.Description, r.Phases = workflowMeta(string(b))
		}
		if fi, err := os.Stat(scripts[0]); err == nil {
			r.StartedAt, r.UpdatedAt = fi.ModTime(), fi.ModTime()
		}
	}
	dir := filepath.Join(sess, "subagents", "workflows", id)
	journal := filepath.Join(dir, "journal.jsonl")
	if fi, err := os.Stat(journal); err == nil {
		if r.StartedAt.IsZero() {
			r.StartedAt = fi.ModTime()
		}
		if fi.ModTime().After(r.UpdatedAt) {
			r.UpdatedAt = fi.ModTime()
		}
	}
	for _, j := range readJournal(journal) {
		a := c.agent(dir, j.agentID)
		a.Description, a.Phase, a.Running = j.label, j.phase, !j.done
		a.Type = "workflow"
		r.Agents = append(r.Agents, a)
		r.Total++
		if j.done {
			r.Done++
		}
		r.Tokens += a.Tokens
		r.Phase = j.phase
		if a.UpdatedAt.After(r.UpdatedAt) {
			r.UpdatedAt = a.UpdatedAt
		}
	}
	if r.Name == "" {
		r.Name = id
	}
	r.Status = link.Status
	r.Running = link.Status == ""
	if !r.Running {
		r.EndedAt = link.EndedAt
		for i := range r.Agents {
			r.Agents[i].Unfinished = r.Agents[i].Running
			r.Agents[i].Running = false
		}
	}
	return r, true
}

type journalAgent struct {
	agentID, label, phase string
	done                  bool
}

// readJournal lists a run's agents in the order they started, and which
// have returned. A half-written last line is skipped.
func readJournal(path string) []journalAgent {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	var out []journalAgent
	at := map[string]int{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 64<<20)
	for sc.Scan() {
		var e struct {
			Type    string `json:"type"`
			AgentID string `json:"agentId"`
			Key     string `json:"key"`
			Label   string `json:"label"`
			Phase   string `json:"phase"`
		}
		if json.Unmarshal(sc.Bytes(), &e) != nil || e.AgentID == "" || !agentID.MatchString(e.AgentID) {
			continue
		}
		// One slot per agent() call (its key), as Claude Code keeps the
		// journal: a call run again after a resume is the same agent.
		slot := e.Key
		if slot == "" {
			slot = e.AgentID
		}
		switch e.Type {
		case "started":
			if i, ok := at[slot]; ok {
				if !out[i].done {
					out[i].agentID, out[i].label, out[i].phase = e.AgentID, e.Label, e.Phase
				}
			} else {
				at[slot] = len(out)
				out = append(out, journalAgent{agentID: e.AgentID, label: e.Label, phase: e.Phase})
			}
		case "result":
			if i, ok := at[slot]; ok {
				out[i].done = true
			} else {
				at[slot] = len(out)
				out = append(out, journalAgent{agentID: e.AgentID, label: e.Label, phase: e.Phase, done: true})
			}
		}
	}
	return out
}

// agent sums up one run agent from its transcript, reading only what was
// appended since the last time.
func (c *WorkflowCache) agent(dir, id string) proto.AgentInfo {
	path := filepath.Join(dir, "agent-"+id+".jsonl")
	fi, err := os.Stat(path)
	if err != nil {
		return proto.AgentInfo{ID: id}
	}
	e := c.agents[path]
	if e != nil && e.size == fi.Size() && e.mod.Equal(fi.ModTime()) {
		return e.info
	}
	if e == nil || fi.Size() < e.off {
		e = &wfAgent{p: &Parser{}, info: proto.AgentInfo{ID: id}}
		c.agents[path] = e
	}
	if f, err := os.Open(path); err == nil {
		if _, err := f.Seek(e.off, io.SeekStart); err == nil {
			b, _ := io.ReadAll(f)
			// A half-written last line waits for the next look.
			if n := bytes.LastIndexByte(b, '\n'); n >= 0 {
				b = b[:n+1]
				e.off += int64(len(b))
				for _, ln := range bytes.Split(b, []byte("\n")) {
					if len(bytes.TrimSpace(ln)) == 0 {
						continue
					}
					for _, ev := range e.p.Parse(ln) {
						if e.info.StartedAt.IsZero() && !ev.Time.IsZero() {
							e.info.StartedAt = ev.Time
						}
						switch ev.Kind {
						case proto.KindToolUse:
							e.info.Tools++
							e.info.Activity = describeCall(ev.ToolName, ev.Input)
						case proto.KindAssistantText:
							if t := strings.TrimSpace(ev.Text); t != "" {
								e.info.Activity = firstLine(t, 120)
							}
						}
					}
				}
			}
		}
		f.Close()
	}
	e.size, e.mod = fi.Size(), fi.ModTime()
	e.info.UpdatedAt = fi.ModTime()
	if t := latestContext(path); t > 0 {
		e.info.Tokens = t
	}
	if m := latestModel(path); m != "" {
		e.info.Model = m
	}
	return e.info
}

// latestContext is an agent's context size as of its last reply: input,
// cache creation and cache reads of the newest usage in its transcript.
func latestContext(path string) (tokens int64) {
	lastReply(path, func(r reply) bool {
		tokens = r.Usage.Input + r.Usage.CacheCreation + r.Usage.CacheRead
		return true
	})
	return tokens
}

// latestModel is the id of the model that wrote an agent's last reply, ""
// before its first. Replies Claude Code writes itself (an API error, say)
// name "<synthetic>" and are passed over.
func latestModel(path string) (model string) {
	lastReply(path, func(r reply) bool {
		if r.Model != "<synthetic>" {
			model = r.Model
		}
		return model != ""
	})
	return model
}

// reply is the part of an assistant line's message we read here.
type reply struct {
	Model string `json:"model"`
	Usage struct {
		Input         int64 `json:"input_tokens"`
		CacheCreation int64 `json:"cache_creation_input_tokens"`
		CacheRead     int64 `json:"cache_read_input_tokens"`
	} `json:"usage"`
}

// lastReply hands the replies of the transcript at path to take, newest
// first, until it returns true. Only the end of the file is read, further
// back as needed (take may then see the newest ones again).
func lastReply(path string, take func(reply) bool) {
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return
	}
	// Further back each time, for a last line longer than the window.
	for tail := int64(512 << 10); ; tail *= 4 {
		off := max(fi.Size()-tail, 0)
		if _, err := f.Seek(off, io.SeekStart); err != nil {
			return
		}
		b, _ := io.ReadAll(io.LimitReader(f, fi.Size()-off))
		lines := bytes.Split(b, []byte("\n"))
		for i := len(lines) - 1; i >= 0; i-- {
			ln := lines[i]
			if !bytes.Contains(ln, []byte(`"usage"`)) {
				continue
			}
			var l struct {
				Type    string `json:"type"`
				Message reply  `json:"message"`
			}
			if json.Unmarshal(ln, &l) != nil || l.Type != "assistant" {
				continue
			}
			if take(l.Message) {
				return
			}
		}
		if off == 0 {
			return
		}
	}
}

var (
	metaName  = regexp.MustCompile(`\bname\s*:\s*(?:'([^']*)'|"([^"]*)"|` + "`([^`]*)`" + `)`)
	metaDesc  = regexp.MustCompile(`\bdescription\s*:\s*(?:'([^']*)'|"([^"]*)"|` + "`([^`]*)`" + `)`)
	metaTitle = regexp.MustCompile(`\btitle\s*:\s*(?:'([^']*)'|"([^"]*)"|` + "`([^`]*)`" + `)`)
)

func firstGroup(m []string) string {
	for _, g := range m[1:] {
		if g != "" {
			return g
		}
	}
	return ""
}

// workflowMeta reads name, description and the phases' titles from a
// workflow script's "export const meta = {...}" (a JS literal; never run).
func workflowMeta(script string) (name, description string, phases []string) {
	i := strings.Index(script, "export const meta")
	if i < 0 {
		return "", "", nil
	}
	meta := script[i:]
	// The literal ends where its braces balance.
	depth, end := 0, len(meta)
	for j, ch := range meta {
		if ch == '{' {
			depth++
		} else if ch == '}' {
			depth--
			if depth == 0 {
				end = j + 1
				break
			}
		}
	}
	meta = meta[:end]
	if m := metaName.FindStringSubmatch(meta); m != nil {
		name = firstGroup(m)
	}
	if m := metaDesc.FindStringSubmatch(meta); m != nil {
		description = firstGroup(m)
	}
	if k := strings.Index(meta, "phases"); k >= 0 {
		for _, m := range metaTitle.FindAllStringSubmatch(meta[k:], -1) {
			phases = append(phases, firstGroup(m))
		}
	}
	return name, description, phases
}

// workflowAgentDir finds the run folder of workflow agent id, if it is one.
func workflowAgentDir(transcript, id string) string {
	m, _ := filepath.Glob(filepath.Join(AgentsDir(transcript), "workflows", "wf_*", "agent-"+id+".jsonl"))
	if len(m) == 0 {
		return ""
	}
	return filepath.Dir(m[0])
}

// readEnd reads a run's end record.
func readEnd(path, id string) (proto.WorkflowRun, bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return proto.WorkflowRun{}, false
	}
	var e wfEnd
	if json.Unmarshal(b, &e) != nil {
		return proto.WorkflowRun{}, false
	}
	r := proto.WorkflowRun{ID: id}
	r.Name, r.Description, r.Status, r.Tokens = e.WorkflowName, e.Summary, e.Status, e.TotalTokens
	for _, p := range e.Phases {
		r.Phases = append(r.Phases, p.Title)
	}
	if e.StartTime > 0 {
		r.StartedAt = time.UnixMilli(e.StartTime)
		r.EndedAt = r.StartedAt.Add(time.Duration(e.DurationMs) * time.Millisecond)
	}
	if !e.Timestamp.IsZero() {
		r.EndedAt = e.Timestamp
	}
	r.UpdatedAt = r.EndedAt
	for _, p := range e.Progress {
		if p.Type != "workflow_agent" {
			continue
		}
		a := proto.AgentInfo{
			ID: p.AgentID, Type: "workflow", Description: p.Label, Phase: p.PhaseTitle, Model: p.Model,
			Tokens: p.Tokens, Tools: p.ToolCalls, Activity: p.LastTool, Unfinished: p.State != "done",
		}
		if p.StartedAt > 0 {
			a.StartedAt = time.UnixMilli(p.StartedAt)
			a.UpdatedAt = a.StartedAt.Add(time.Duration(p.DurationMs) * time.Millisecond)
		}
		r.Agents = append(r.Agents, a)
		r.Total++
		if p.State == "done" {
			r.Done++
		}
		r.Phase = p.PhaseTitle
	}
	if r.Status == "" {
		r.Status = "completed"
	}
	return r, true
}
