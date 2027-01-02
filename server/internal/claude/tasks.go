package claude

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

var (
	// Bash with run_in_background, or one moved there after its timeout: for
	// a result without a structured toolUseResult.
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
				var bg bgTask
				_ = json.Unmarshal(e.Input, &bg)
				if bg.ID == "" {
					m := bgStarted.FindStringSubmatch(e.Text)
					if m == nil {
						continue
					}
					bg.ID, bg.OutputFile = m[1], m[2]
				}
				t.ID, t.Kind, t.OutputFile = bg.ID, "shell", bg.OutputFile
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

var (
	exitedLine = regexp.MustCompile(`\[exited with code (-?\d+)\]\s*$`)
	// A task stopped (TaskStop, or its claude going away) ends with this.
	killedLine = regexp.MustCompile(`\[killed\]\s*$`)
)

// TaskEnded reads how a background task ended from its output file:
// Claude Code ends the file with "[exited with code N]" when the command
// exits, and "[killed]" when it was stopped (killed is then true). Its task
// notification may never reach the transcript (Claude does not take
// another turn), so the file is the surer sign.
func TaskEnded(outputFile string) (code int, at time.Time, ok bool) {
	code, at, _, ok = taskEnded(outputFile)
	return code, at, ok
}

func taskEnded(outputFile string) (code int, at time.Time, killed, ok bool) {
	f, err := os.Open(outputFile)
	if err != nil {
		return 0, time.Time{}, false, false
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return 0, time.Time{}, false, false
	}
	const tail = 256
	if fi.Size() > tail {
		if _, err := f.Seek(-tail, io.SeekEnd); err != nil {
			return 0, time.Time{}, false, false
		}
	}
	b, _ := io.ReadAll(io.LimitReader(f, tail))
	if killedLine.Match(b) {
		return 0, fi.ModTime(), true, true
	}
	m := exitedLine.FindSubmatch(b)
	if m == nil {
		return 0, time.Time{}, false, false
	}
	code, _ = strconv.Atoi(string(m[1]))
	return code, fi.ModTime(), false, true
}

// EndFromOutput marks a running background shell or monitor ended when its
// output file says so, and reports whether it changed t.
func EndFromOutput(t *proto.TaskInfo) bool {
	if !t.Running || t.OutputFile == "" || (t.Kind != "shell" && t.Kind != "monitor") {
		return false
	}
	code, at, killed, ok := taskEnded(t.OutputFile)
	if !ok {
		return false
	}
	t.Running, t.EndedAt, t.Status = false, at, "completed"
	switch {
	case killed:
		t.Status = "killed"
	case code != 0:
		t.Status = "failed"
	}
	return true
}
