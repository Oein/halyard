package session

import (
	"errors"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// Plain shells, for a terminal in a project's folder next to its Claude
// sessions. Each runs in a PTY like claude does; its terminal is reached
// as the session "shell:<id>", so the terminal RPCs serve it as they are.

const shellPrefix = "shell:"

type shells struct {
	mu   sync.Mutex
	open map[string]*openShell
}

type openShell struct {
	info proto.ShellInfo
	proc *claude.Process
}

// userShell is the shell to run: the user's login shell where there is
// one, as a login shell so its profile (PATH and the like) is read.
func userShell() (string, []string) {
	if runtime.GOOS == "windows" {
		if p, err := exec.LookPath("pwsh.exe"); err == nil {
			return p, []string{"-NoLogo"}
		}
		return "powershell.exe", []string{"-NoLogo"}
	}
	sh := os.Getenv("SHELL")
	if sh == "" {
		for _, c := range []string{"/bin/bash", "/bin/zsh", "/bin/sh"} {
			if _, err := os.Stat(c); err == nil {
				sh = c
				break
			}
		}
	}
	return sh, []string{"-l"}
}

// OpenShell starts a shell in a project's folder (or cwd).
func (m *Manager) OpenShell(p proto.ShellOpenParams) (proto.ShellInfo, error) {
	dir := p.Cwd
	if p.ProjectID != "" {
		proj, err := m.store.Project(p.ProjectID)
		if err != nil {
			return proto.ShellInfo{}, err
		}
		dir = proj.Path
	}
	if dir == "" {
		return proto.ShellInfo{}, errors.New("no folder for the shell")
	}
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return proto.ShellInfo{}, errors.New("the folder is not there: " + dir)
	}
	path, args := userShell()
	if path == "" {
		return proto.ShellInfo{}, errors.New("no shell found")
	}
	id := randHex(8)
	spec, name := claude.Spec{Path: path, Args: args, Dir: dir}, filepath.Base(path)
	docker := false
	if p.ProjectID != "" && m.DockerMode() && hasSailfile(dir) {
		// The project's tools are in its image, not on this machine.
		proj, err := m.store.Project(p.ProjectID)
		if err != nil {
			return proto.ShellInfo{}, err
		}
		if spec, err = m.sailShell(id, proj); err != nil {
			return proto.ShellInfo{}, err
		}
		docker, name = true, "docker"
	}
	proc, err := claude.Start(spec)
	if err != nil {
		return proto.ShellInfo{}, err
	}
	info := proto.ShellInfo{
		ID: id, ProjectID: p.ProjectID, Cwd: dir,
		Shell: name, StartedAt: time.Now(),
	}
	m.shells.mu.Lock()
	if m.shells.open == nil {
		m.shells.open = map[string]*openShell{}
	}
	m.shells.open[info.ID] = &openShell{info: info, proc: proc}
	m.shells.mu.Unlock()
	log.Printf("shell %s: %s started in %s", info.ID, info.Shell, dir)
	go func() {
		<-proc.Done()
		m.shells.mu.Lock()
		delete(m.shells.open, info.ID)
		m.shells.mu.Unlock()
		log.Printf("shell %s: exited", info.ID)
		if docker {
			m.removeContainer("shell-" + info.ID)
			_ = os.RemoveAll(filepath.Join(m.cfg.SessionsDir(), "shell-"+info.ID))
		}
		m.n.ShellsChanged(m.Shells())
	}()
	m.n.ShellsChanged(m.Shells())
	return info, nil
}

// Shells lists the shells running, oldest first.
func (m *Manager) Shells() []proto.ShellInfo {
	m.shells.mu.Lock()
	defer m.shells.mu.Unlock()
	out := make([]proto.ShellInfo, 0, len(m.shells.open))
	for _, s := range m.shells.open {
		out = append(out, s.info)
	}
	slices.SortFunc(out, func(a, b proto.ShellInfo) int { return a.StartedAt.Compare(b.StartedAt) })
	return out
}

// CloseShell ends a shell and what runs in it.
func (m *Manager) CloseShell(id string) error {
	p, err := m.shellProcess(strings.TrimPrefix(id, shellPrefix))
	if err != nil {
		return err
	}
	p.Stop()
	return nil
}

func (m *Manager) shellProcess(id string) (*claude.Process, error) {
	m.shells.mu.Lock()
	defer m.shells.mu.Unlock()
	s := m.shells.open[id]
	if s == nil {
		return nil, ErrStopped
	}
	return s.proc, nil
}

// CloseShells ends every shell, when sailboat stops.
func (m *Manager) CloseShells() {
	m.shells.mu.Lock()
	open := make([]*claude.Process, 0, len(m.shells.open))
	for _, s := range m.shells.open {
		open = append(open, s.proc)
	}
	m.shells.mu.Unlock()
	for _, p := range open {
		p.Stop()
	}
}
