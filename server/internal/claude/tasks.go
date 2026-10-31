package claude

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"remotecl/server/internal/proto"
)

var (
	// Bash with run_in_background, or one moved there after its timeout.
	bgStarted = regexp.MustCompile(`(?:running in background with ID|moved to the background \(ID): ([A-Za-z0-9_-]+)\)?\. Output is being written to: (\S+?)\.?(?:\s|$)`)
	// "Monitor started (task b1vvtl1jn, expires in 1m …"
	monitorStarted = regexp.MustCompile(`^Monitor started \(task ([A-Za-z0-9_-]+)`)
)

// Tasks lists the background shells and monitors in a session's events,
// oldest first: started by a Bash or Monitor call's result, ended by Claude
// Code's task notification or a TaskStop call.
func Tasks(events []proto.Event) []proto.TaskInfo {
	uses := map[string]proto.Event{}
	var out []proto.TaskInfo
	index := map[string]int{}    // task id → out index
	stops := map[string]string{} // TaskStop tool use id → task id
	for _, e := range events {
		if e.Sidechain {
			continue
		}
		switch e.Kind {
		case proto.KindToolUse:
			uses[e.ToolUseID] = e
			if e.ToolName == "TaskStop" || e.ToolName == "KillShell" || e.ToolName == "KillBash" {
				var in struct {
					TaskID  string `json:"task_id"`
					ShellID string `json:"shell_id"`
				}
				_ = json.Unmarshal(e.Input, &in)
				stops[e.ToolUseID] = in.TaskID + in.ShellID
			}
		case proto.KindToolResult:
			if id, ok := stops[e.ToolUseID]; ok {
				if i, ok := index[id]; ok && !e.IsError && out[i].Running {
					out[i].Running, out[i].Status, out[i].EndedAt = false, "stopped", e.Time
				}
				continue
			}
			use, ok := uses[e.ToolUseID]
			if !ok || e.IsError {
				continue
			}
			var in struct {
				Command     string `json:"command"`
				Description string `json:"description"`
			}
			_ = json.Unmarshal(use.Input, &in)
			t := proto.TaskInfo{Command: in.Command, Description: in.Description, ToolUseID: use.ToolUseID, Running: true, StartedAt: e.Time}
			switch use.ToolName {
			case "Bash":
				m := bgStarted.FindStringSubmatch(e.Text)
				if m == nil {
					continue
				}
				t.ID, t.Kind, t.OutputFile = m[1], "shell", m[2]
			case "Monitor":
				m := monitorStarted.FindStringSubmatch(strings.TrimSpace(e.Text))
				if m == nil {
					continue
				}
				t.ID, t.Kind = m[1], "monitor"
			default:
				continue
			}
			index[t.ID] = len(out)
			out = append(out, t)
		case proto.KindTask:
			var n proto.TaskNote
			_ = json.Unmarshal(e.Input, &n)
			i, ok := index[n.TaskID]
			if !ok {
				continue // an agent's, or a task from before the transcript
			}
			t := &out[i]
			if n.OutputFile != "" {
				t.OutputFile = n.OutputFile
			}
			if n.Status == "" {
				t.Events++
				t.LastEvent = firstLine(n.Event, 200)
				continue
			}
			t.Running, t.Status, t.EndedAt = false, n.Status, e.Time
			t.Summary = e.Text
		}
	}
	return out
}

// TaskOutputPath is where Claude Code writes a background task's output:
// /tmp/claude-<uid>/<project key>/<session id>/tasks/<id>.output, the
// project key and session id being those of the transcript.
func TaskOutputPath(transcript, id string) string {
	dir, file := filepath.Split(transcript)
	return filepath.Join(os.TempDir(), "claude-"+strconv.Itoa(os.Getuid()), filepath.Base(filepath.Clean(dir)),
		strings.TrimSuffix(file, ".jsonl"), "tasks", id+".output")
}
