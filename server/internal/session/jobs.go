package session

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/exec"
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
// daemon, not sailboat. sailboat lists them, and opens one in a terminal with
// `claude attach`, under the terminal id "job:<short id>".

const jobPrefix = "job:"

// jobs holds what sailboat knows of the background sessions.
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
		m.jobs.list = claude.ListJobs(m.accountDirs()...)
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
		list := claude.ListJobs(m.accountDirs()...)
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
	account, ok := m.jobAccount(id)
	if !ok {
		return nil, ErrNotFound
	}
	path, err := m.cfg.Claude()
	if err != nil {
		return nil, err
	}
	// claude attach wakes a sleeping session in its folder, and gives up
	// with a terse error if it cannot reach or trust it; say why first.
	if j, ok := m.job(id); ok && j.Cwd != "" {
		switch j.CwdProblem {
		case "missing":
			return nil, fmt.Errorf("%w: this background session's folder %s no longer exists; remove the session", ErrStopped, j.Cwd)
		case "denied":
			return nil, fmt.Errorf("%w: the system does not let sailboat open %s. On macOS, allow Halyard in System Settings → Privacy & Security → Files and Folders (or Full Disk Access), then try again", ErrStopped, j.Cwd)
		}
		if m.cfg.AutoTrust {
			trust := func() error { return claude.EnsureTrusted(path, j.Cwd, nil) }
			if account != "" {
				trust = func() error { return claude.SyncAccountConfig(account, j.Cwd) }
			}
			if err := trust(); err != nil {
				log.Printf("job %s: trusting %s: %v", id, j.Cwd, err)
			}
		}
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
	home, _ := os.UserHomeDir()
	p, err := claude.Start(claude.Spec{Path: path, Args: []string{"attach", id}, Dir: home, Cols: 120, Rows: 40, Account: account})
	if err != nil {
		return nil, err
	}
	if m.jobs.procs == nil {
		m.jobs.procs = map[string]*claude.Process{}
	}
	m.jobs.procs[id] = p
	return p, nil
}

// jobAccount is the config dir of the account background session id is
// on ("": the machine's own).
func (m *Manager) jobAccount(id string) (dir string, ok bool) {
	for _, dir := range append([]string{""}, m.accountDirs()...) {
		if _, err := os.Stat(filepath.Join(claude.AccountJobsDir(dir), id)); err == nil {
			return dir, true
		}
	}
	return "", false
}

func (m *Manager) job(id string) (proto.BackgroundJob, bool) {
	for _, j := range m.Jobs() {
		if j.ID == id {
			return j, true
		}
	}
	return proto.BackgroundJob{}, false
}

// RemoveJob removes background session id with `claude rm`, closing its
// attach terminal.
func (m *Manager) RemoveJob(id string) error {
	if !claude.ValidJobID(id) {
		return ErrNotFound
	}
	account, ok := m.jobAccount(id)
	if !ok {
		return ErrNotFound
	}
	path, err := m.cfg.Claude()
	if err != nil {
		return err
	}
	m.jobs.mu.Lock()
	p := m.jobs.procs[id]
	delete(m.jobs.procs, id)
	m.jobs.mu.Unlock()
	if p != nil {
		p.Stop()
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "rm", id)
	cmd.Dir, _ = os.UserHomeDir()
	if account != "" {
		cmd.Env = claude.Environ(account)
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		// Claude Code cannot remove a session its daemon lost track of;
		// nothing runs it, so its files can go.
		j, _ := m.job(id)
		if claude.AccountJobLive(account, id, j.SessionID) {
			return fmt.Errorf("claude rm %s: %v: %s", id, err, strings.TrimSpace(string(out)))
		}
		log.Printf("job %s: claude rm failed (%s); no daemon runs it, removing its files", id, strings.TrimSpace(string(out)))
		if err := os.RemoveAll(filepath.Join(claude.AccountJobsDir(account), id)); err != nil {
			return err
		}
	}
	list := claude.ListJobs(m.accountDirs()...)
	m.jobs.mu.Lock()
	m.jobs.list = list
	m.jobs.mu.Unlock()
	m.n.JobsChanged(list)
	return nil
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
