package session

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Claude Code's background sessions (`claude agents`) run under its own
// daemon, not rcld. rcld lists them, and opens one in a terminal with
// `claude attach`, under the terminal id "job:<short id>".

const jobPrefix = "job:"

// jobs holds what rcld knows of the background sessions.
type jobs struct {
	mu    sync.Mutex
	list  []proto.BackgroundJob
	procs map[string]*claude.Process // attach terminals by short id
}

// Jobs lists Claude Code's background sessions, most recent first.
func (m *Manager) Jobs() []proto.BackgroundJob {
	m.jobs.mu.Lock()
	defer m.jobs.mu.Unlock()
	if m.jobs.list == nil {
		m.jobs.list = claude.ListJobs()
	}
	return m.jobs.list
}

// RunJobs follows the background sessions until ctx ends, telling clients
// when they change.
func (m *Manager) RunJobs(ctx context.Context) {
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		list := claude.ListJobs()
		m.jobs.mu.Lock()
		changed := !reflect.DeepEqual(list, m.jobs.list)
		m.jobs.list = list
		// A removed session's attach terminal has nothing left to show.
		var stale []*claude.Process
		for id, p := range m.jobs.procs {
			if !slices.ContainsFunc(list, func(j proto.BackgroundJob) bool { return j.ID == id }) {
				stale = append(stale, p)
				delete(m.jobs.procs, id)
			}
		}
		m.jobs.mu.Unlock()
		for _, p := range stale {
			p.Stop()
		}
		if changed {
			m.n.JobsChanged(list)
		}
	}
}

// jobProcess is the `claude attach` terminal of background session id,
// started on first use.
func (m *Manager) jobProcess(id string) (*claude.Process, error) {
	if !claude.ValidJobID(id) {
		return nil, ErrNotFound
	}
	if _, err := os.Stat(filepath.Join(claude.JobsDir(), id)); err != nil {
		return nil, ErrNotFound
	}
	m.jobs.mu.Lock()
	defer m.jobs.mu.Unlock()
	if p := m.jobs.procs[id]; p != nil {
		select {
		case <-p.Done():
		default:
			return p, nil
		}
	}
	path, err := m.cfg.Claude()
	if err != nil {
		return nil, err
	}
	home, _ := os.UserHomeDir()
	p, err := claude.Start(claude.Spec{Path: path, Args: []string{"attach", id}, Dir: home, Cols: 120, Rows: 40})
	if err != nil {
		return nil, err
	}
	if m.jobs.procs == nil {
		m.jobs.procs = map[string]*claude.Process{}
	}
	m.jobs.procs[id] = p
	return p, nil
}

func (m *Manager) stopJobProcesses() {
	m.jobs.mu.Lock()
	ps := m.jobs.procs
	m.jobs.procs = nil
	m.jobs.mu.Unlock()
	for _, p := range ps {
		p.Stop()
	}
}

// jobID returns the background session id in a terminal id, if it is one.
func jobID(id string) (string, bool) { return strings.CutPrefix(id, jobPrefix) }
