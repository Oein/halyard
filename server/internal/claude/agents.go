package claude

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// AgentsDir is where Claude Code keeps the subagents of the transcript at
// path: agent-<id>.jsonl, their own transcripts, and agent-<id>.meta.json.
func AgentsDir(transcript string) string {
	return filepath.Join(strings.TrimSuffix(transcript, ".jsonl"), "subagents")
}

// agentMeta is the part of agent-<id>.meta.json we read. Finished appears
// once the agent is done.
type agentMeta struct {
	AgentType    string `json:"agentType"`
	Description  string `json:"description"`
	ToolUseID    string `json:"toolUseId"`
	RequestShape string `json:"requestShape"`
	Model        string `json:"model"` // an id or an alias ("opus")
	Finished     bool   `json:"finished"`
}

var agentID = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

// AgentCache lists a transcript's subagents, parsing each agent's
// transcript again only when it has grown. Not safe for concurrent use.
type AgentCache struct {
	seen map[string]agentEntry
}

type agentEntry struct {
	size int64
	mod  time.Time
	info proto.AgentInfo
}

// AgentEnd is how a subagent ended, as the session's events tell.
type AgentEnd struct {
	Status string // completed, failed, killed, stopped
	At     time.Time
}

// AgentEnds tells which subagents of a session ended, from its events:
// Claude Code's task notification (a user line or one delivered in the
// middle of a turn), a TaskStop that succeeded, or an Agent call that
// failed or was interrupted. (One that returned may have gone on in the
// background; an agent that is done says so in its meta.json.) A
// SendMessage to an agent starts it again, so what counts is the last of
// these in the order of the events. The map is keyed by agent id, and by
// the Agent call's tool use id for failed calls.
func AgentEnds(events []proto.Event) map[string]AgentEnd {
	ends := map[string]AgentEnd{}
	stops := map[string]string{} // TaskStop tool use id → task id
	sends := map[string]string{} // SendMessage tool use id → agent id
	calls := map[string]bool{}   // Agent tool use ids
	for _, e := range events {
		if e.Sidechain {
			continue
		}
		switch e.Kind {
		case proto.KindToolUse:
			var in struct {
				TaskID  string `json:"task_id"`
				ShellID string `json:"shell_id"`
				To      string `json:"to"`
			}
			switch e.ToolName {
			case "TaskStop", "KillShell", "KillBash":
				_ = json.Unmarshal(e.Input, &in)
				stops[e.ToolUseID] = in.TaskID + in.ShellID
			case "SendMessage":
				_ = json.Unmarshal(e.Input, &in)
				sends[e.ToolUseID] = in.To
			case "Task", "Agent":
				calls[e.ToolUseID] = true
			}
		case proto.KindToolResult:
			if id, ok := stops[e.ToolUseID]; ok {
				if !e.IsError {
					ends[id] = AgentEnd{"stopped", e.Time}
				}
			} else if id, ok := sends[e.ToolUseID]; ok {
				// The agent may be named in the call; the result has its id.
				sent := struct {
					Success bool `json:"success"`
					Pin     struct {
						ID string `json:"id"`
					} `json:"pin"`
				}{Success: true}
				_ = json.Unmarshal([]byte(e.Text), &sent)
				if !e.IsError && sent.Success {
					delete(ends, id)
					delete(ends, sent.Pin.ID)
				}
			} else if calls[e.ToolUseID] && e.IsError {
				st := "failed"
				if strings.Contains(e.Text, "interrupted by user") || strings.Contains(e.Text, "doesn't want to proceed") {
					st = "stopped"
				}
				ends[e.ToolUseID] = AgentEnd{st, e.Time}
			}
		case proto.KindTask:
			var n proto.TaskNote
			if json.Unmarshal(e.Input, &n) == nil && n.Status != "" {
				ends[n.TaskID] = AgentEnd{n.Status, e.Time}
			}
		}
	}
	return ends
}

// List returns the subagents of the transcript at path, oldest first, those
// in ends (see AgentEnds) ended.
func (c *AgentCache) List(transcript string, ends map[string]AgentEnd) []proto.AgentInfo {
	dir := AgentsDir(transcript)
	names, _ := filepath.Glob(filepath.Join(dir, "agent-*.meta.json"))
	if c.seen == nil {
		c.seen = map[string]agentEntry{}
	}
	var out []proto.AgentInfo
	for _, n := range names {
		id := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(n), "agent-"), ".meta.json")
		var m agentMeta
		b, err := os.ReadFile(n)
		if err != nil || json.Unmarshal(b, &m) != nil {
			continue
		}
		fi, err := os.Stat(filepath.Join(dir, "agent-"+id+".jsonl"))
		e, ok := c.seen[id]
		if err == nil && (!ok || fi.Size() != e.size || !fi.ModTime().Equal(e.mod)) {
			info, _, _ := readAgent(dir, id, ReadAll)
			e = agentEntry{size: fi.Size(), mod: fi.ModTime(), info: info}
			c.seen[id] = e
		}
		info := e.info
		info.ID, info.Type, info.Description, info.ToolUseID = id, m.AgentType, m.Description, m.ToolUseID
		if info.Model == "" {
			info.Model = m.Model
		}
		info.Background = m.RequestShape == "background"
		info.Running = !m.Finished
		applyEnd(&info, ends)
		out = append(out, info)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].StartedAt.Before(out[j].StartedAt) })
	return out
}

// readFunc parses the transcript at path: ReadAll, or a cache before it.
type readFunc = func(path string) ([]proto.Event, error)

// Agent reads one subagent of the transcript at path, with its timeline,
// parsing the agent's own transcript with read.
func Agent(transcript, id string, ends map[string]AgentEnd, read readFunc) (proto.AgentInfo, []proto.Event, error) {
	if !agentID.MatchString(id) {
		return proto.AgentInfo{}, nil, os.ErrNotExist
	}
	dir := AgentsDir(transcript)
	var m agentMeta
	b, err := os.ReadFile(filepath.Join(dir, "agent-"+id+".meta.json"))
	if err != nil {
		// An agent of a workflow run: in that run's folder.
		if wdir := workflowAgentDir(transcript, id); wdir != "" {
			return workflowAgent(wdir, id, read)
		}
		return proto.AgentInfo{}, nil, err
	}
	_ = json.Unmarshal(b, &m)
	info, evs, err := readAgent(dir, id, read)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return proto.AgentInfo{}, nil, err
	}
	info.ID, info.Type, info.Description, info.ToolUseID = id, m.AgentType, m.Description, m.ToolUseID
	if info.Model == "" {
		info.Model = m.Model
	}
	info.Background = m.RequestShape == "background"
	info.Running = !m.Finished
	applyEnd(&info, ends)
	return info, evs, nil
}

// applyEnd ends info when the session's events say its agent ended.
func applyEnd(info *proto.AgentInfo, ends map[string]AgentEnd) {
	end, ok := ends[info.ID]
	if e, found := ends[info.ToolUseID]; found && info.ToolUseID != "" && (!ok || e.At.After(end.At)) {
		end, ok = e, true
	}
	if ok {
		info.Running, info.Status = false, end.Status
	}
}

// readAgent parses an agent's transcript and sums it up.
func readAgent(dir, id string, read readFunc) (proto.AgentInfo, []proto.Event, error) {
	path := filepath.Join(dir, "agent-"+id+".jsonl")
	var info proto.AgentInfo
	if fi, err := os.Stat(path); err == nil {
		info.UpdatedAt = fi.ModTime()
	}
	info.Model = latestModel(path)
	evs, err := read(path)
	for _, e := range evs {
		if info.StartedAt.IsZero() && !e.Time.IsZero() {
			info.StartedAt = e.Time
		}
		switch e.Kind {
		case proto.KindToolUse:
			info.Tools++
			info.Activity = describeCall(e.ToolName, e.Input)
		case proto.KindAssistantText:
			if t := strings.TrimSpace(e.Text); t != "" {
				info.Activity = firstLine(t, 120)
			}
		}
	}
	return info, evs, err
}

// describeCall names a tool call by its main argument: "Read f1.txt".
func describeCall(name string, input json.RawMessage) string {
	var in map[string]any
	_ = json.Unmarshal(input, &in)
	for _, k := range []string{"command", "file_path", "path", "pattern", "url", "query", "description"} {
		if s, ok := in[k].(string); ok && s != "" {
			if k == "file_path" || k == "path" {
				s = filepath.Base(s)
			}
			return name + " " + firstLine(s, 100)
		}
	}
	return name
}

func firstLine(s string, n int) string {
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		s = s[:i]
	}
	if len(s) > n {
		return cut(s, n) + "…"
	}
	return s
}

// workflowAgent reads an agent of a workflow run, running until the run's
// journal has its result.
func workflowAgent(dir, id string, read readFunc) (proto.AgentInfo, []proto.Event, error) {
	var m struct {
		Description   string `json:"description"`
		WorkflowPhase string `json:"workflowPhase"`
		Model         string `json:"model"`
	}
	if b, err := os.ReadFile(filepath.Join(dir, "agent-"+id+".meta.json")); err == nil {
		_ = json.Unmarshal(b, &m)
	}
	info, evs, err := readAgent(dir, id, read)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return proto.AgentInfo{}, nil, err
	}
	info.ID, info.Type, info.Description, info.Phase = id, "workflow", m.Description, m.WorkflowPhase
	if info.Model == "" {
		info.Model = m.Model
	}
	info.Running = true
	for _, j := range readJournal(filepath.Join(dir, "journal.jsonl")) {
		if j.agentID == id && j.done {
			info.Running = false
		}
	}
	info.Tokens = latestContext(filepath.Join(dir, "agent-"+id+".jsonl"))
	return info, evs, nil
}
