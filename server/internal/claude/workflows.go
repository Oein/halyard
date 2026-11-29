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
	EndedAt                   time.Time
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
			l := links[m[1]]
			l.ToolUseID = e.ToolUseID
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
	agents map[string]wfAgent
}

type wfAgent struct {
	size   int64
	mod    time.Time
	info   proto.AgentInfo
	tokens int64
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
		c.agents = map[string]wfAgent{}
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
	WorkflowName string `json:"workflowName"`
	Summary      string `json:"summary"`
	Status       string `json:"status"`
	StartTime    int64  `json:"startTime"`
	DurationMs   int64  `json:"durationMs"`
	TotalTokens  int64  `json:"totalTokens"`
	Phases       []struct {
		Title string `json:"title"`
	} `json:"phases"`
	Progress []struct {
		Type       string `json:"type"`
		Label      string `json:"label"`
		PhaseTitle string `json:"phaseTitle"`
		AgentID    string `json:"agentId"`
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
	// An ended run: its own account of it.
	if b, err := os.ReadFile(filepath.Join(sess, "workflows", id+".json")); err == nil {
		var e wfEnd
		if json.Unmarshal(b, &e) == nil {
			r.Name, r.Description, r.Status, r.Tokens = e.WorkflowName, e.Summary, e.Status, e.TotalTokens
			for _, p := range e.Phases {
				r.Phases = append(r.Phases, p.Title)
			}
			if e.StartTime > 0 {
				r.StartedAt = time.UnixMilli(e.StartTime)
				r.EndedAt = r.StartedAt.Add(time.Duration(e.DurationMs) * time.Millisecond)
				r.UpdatedAt = r.EndedAt
			}
			for _, p := range e.Progress {
				if p.Type != "workflow_agent" {
					continue
				}
				a := proto.AgentInfo{
					ID: p.AgentID, Type: "workflow", Description: p.Label, Phase: p.PhaseTitle,
					Running: false, Tokens: p.Tokens, Tools: p.ToolCalls, Activity: p.LastTool,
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
		switch e.Type {
		case "started":
			if _, ok := at[e.AgentID]; !ok {
				at[e.AgentID] = len(out)
				out = append(out, journalAgent{agentID: e.AgentID, label: e.Label, phase: e.Phase})
			}
		case "result":
			if i, ok := at[e.AgentID]; ok {
				out[i].done = true
			} else {
				at[e.AgentID] = len(out)
				out = append(out, journalAgent{agentID: e.AgentID, label: e.Label, phase: e.Phase, done: true})
			}
		}
	}
	return out
}

// agent sums up one run agent from its transcript, again only when the
// file changed.
func (c *WorkflowCache) agent(dir, id string) proto.AgentInfo {
	path := filepath.Join(dir, "agent-"+id+".jsonl")
	fi, err := os.Stat(path)
	if err != nil {
		return proto.AgentInfo{ID: id}
	}
	key := path
	if e, ok := c.agents[key]; ok && e.size == fi.Size() && e.mod.Equal(fi.ModTime()) {
		return e.info
	}
	info, _, _ := readAgent(dir, id)
	info.ID = id
	info.Tokens = latestContext(path)
	c.agents[key] = wfAgent{size: fi.Size(), mod: fi.ModTime(), info: info}
	return info
}

// latestContext is an agent's context size as of its last reply: input,
// cache creation and cache reads of the newest usage in its transcript.
// Only the end of the file is read.
func latestContext(path string) int64 {
	f, err := os.Open(path)
	if err != nil {
		return 0
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return 0
	}
	const tail = 512 << 10
	off := max(fi.Size()-tail, 0)
	if _, err := f.Seek(off, io.SeekStart); err != nil {
		return 0
	}
	b, _ := io.ReadAll(f)
	lines := bytes.Split(b, []byte("\n"))
	for i := len(lines) - 1; i >= 0; i-- {
		ln := lines[i]
		if !bytes.Contains(ln, []byte(`"usage"`)) {
			continue
		}
		var l struct {
			Type    string `json:"type"`
			Message struct {
				Usage struct {
					Input         int64 `json:"input_tokens"`
					CacheCreation int64 `json:"cache_creation_input_tokens"`
					CacheRead     int64 `json:"cache_read_input_tokens"`
				} `json:"usage"`
			} `json:"message"`
		}
		if json.Unmarshal(ln, &l) != nil || l.Type != "assistant" {
			continue
		}
		u := l.Message.Usage
		return u.Input + u.CacheCreation + u.CacheRead
	}
	return 0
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
