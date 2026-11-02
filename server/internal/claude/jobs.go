package claude

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"

	"remotecl/server/internal/proto"
)

// Background sessions: the ones `claude --bg`, /background or an "&"
// prompt start, which `claude agents` lists and `claude attach` opens.
// Claude Code's daemon keeps each in jobs/<short id>/state.json.

// JobsDir is where Claude Code keeps its background sessions.
func JobsDir() string { return filepath.Join(ConfigDir(), "jobs") }

var jobShort = regexp.MustCompile(`^[a-f0-9]{8}$`)

// ValidJobID reports whether id looks like a background session's short id.
func ValidJobID(id string) bool { return jobShort.MatchString(id) }

// jobState is the part of a job's state.json we read.
type jobState struct {
	State     string            `json:"state"`
	Detail    string            `json:"detail"`
	Tempo     string            `json:"tempo"`
	NeedsYou  bool              `json:"needs_you"`
	Needs     string            `json:"needs"`
	Intent    string            `json:"intent"`
	Name      string            `json:"name"`
	SessionID string            `json:"sessionId"`
	Cwd       string            `json:"cwd"`
	Output    map[string]string `json:"output"`
	CreatedAt time.Time         `json:"createdAt"`
	UpdatedAt time.Time         `json:"updatedAt"`
}

// ListJobs returns the background sessions, most recently updated first.
func ListJobs() []proto.BackgroundJob {
	dirs, _ := os.ReadDir(JobsDir())
	var out []proto.BackgroundJob
	for _, d := range dirs {
		if !d.IsDir() || !ValidJobID(d.Name()) {
			continue
		}
		b, err := os.ReadFile(filepath.Join(JobsDir(), d.Name(), "state.json"))
		if err != nil {
			continue
		}
		var s jobState
		if json.Unmarshal(b, &s) != nil {
			continue
		}
		out = append(out, proto.BackgroundJob{
			ID: d.Name(), SessionID: s.SessionID, Name: s.Name, Intent: s.Intent,
			State: s.State, Detail: s.Detail, Tempo: s.Tempo, NeedsYou: needsYou(s), Needs: s.Needs,
			Result: s.Output["result"], Cwd: s.Cwd, CwdProblem: CwdProblem(s.Cwd), CreatedAt: s.CreatedAt, UpdatedAt: s.UpdatedAt,
		})
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].UpdatedAt.After(out[j].UpdatedAt) })
	return out
}

// needsYou reports whether a background session waits for its user: Claude
// Code marks it blocked, saying what it needs (a question, a permission).
func needsYou(s jobState) bool {
	if s.State == "done" {
		return false
	}
	return s.NeedsYou || (s.Tempo == "blocked" && s.Needs != "")
}

// CwdProblem says why dir cannot be used: "missing", "denied", or "" when
// it is a folder rcld can open.
func CwdProblem(dir string) string {
	if dir == "" {
		return ""
	}
	f, err := os.Open(dir)
	switch {
	case err == nil:
		f.Close()
		return ""
	case errors.Is(err, fs.ErrNotExist):
		return "missing"
	case errors.Is(err, fs.ErrPermission):
		return "denied"
	}
	return ""
}

// JobLive reports whether Claude Code's daemon runs background session id
// (sessionID is its full session id): the daemon is up and its roster
// names the session. A session the daemon lost (it crashed, or the machine
// slept through it) keeps a "working" state.json that `claude rm` and
// `claude stop` refuse to touch.
func JobLive(id, sessionID string) bool {
	b, err := os.ReadFile(filepath.Join(ConfigDir(), "daemon", "roster.json"))
	if err != nil {
		return false
	}
	var r struct {
		SupervisorPid int             `json:"supervisorPid"`
		Workers       json.RawMessage `json:"workers"`
	}
	if json.Unmarshal(b, &r) != nil {
		return true // unknown shape: assume it might be
	}
	if r.SupervisorPid <= 0 || syscall.Kill(r.SupervisorPid, 0) == syscall.ESRCH {
		return false
	}
	w := string(r.Workers)
	return strings.Contains(w, id) || (sessionID != "" && strings.Contains(w, sessionID))
}
