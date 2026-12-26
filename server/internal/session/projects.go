package session

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

func (m *Manager) Projects() []proto.Project {
	running := m.Running()
	ps := m.store.Projects()
	out := make([]proto.Project, 0, len(ps))
	for _, p := range ps {
		out = append(out, m.projectInfo(p, running))
	}
	return out
}

// AddProject registers a directory as a project.
func (m *Manager) AddProject(p proto.ProjectAddParams) (proto.Project, error) {
	path := strings.TrimSpace(p.Path)
	if path == "" {
		return proto.Project{}, errors.New("path is empty")
	}
	path, err := filepath.Abs(expandHome(path))
	if err != nil {
		return proto.Project{}, err
	}
	fi, err := os.Stat(path)
	switch {
	case errors.Is(err, os.ErrNotExist) && p.Create:
		if err := os.MkdirAll(path, 0o755); err != nil {
			return proto.Project{}, err
		}
	case err != nil:
		return proto.Project{}, err
	case !fi.IsDir():
		return proto.Project{}, fmt.Errorf("%s is not a directory", path)
	}
	if real, err := filepath.EvalSymlinks(path); err == nil {
		path = real
	}
	if existing, ok := m.store.ProjectByPath(path); ok {
		return m.project(existing), nil
	}
	name := strings.TrimSpace(p.Name)
	if name == "" {
		name = filepath.Base(path)
	}
	proj := store.Project{ID: uuid.NewString(), Name: name, Path: path, CreatedAt: time.Now()}
	if err := m.store.PutProject(proj); err != nil {
		return proto.Project{}, err
	}
	m.n.ProjectsChanged()
	return m.project(proj), nil
}

func (m *Manager) project(p store.Project) proto.Project {
	return m.projectInfo(p, m.Running())
}

func (m *Manager) projectInfo(p store.Project, running map[string]int) proto.Project {
	_, err := os.Stat(filepath.Join(p.Path, ".git"))
	return proto.Project{
		ID: p.ID, Name: p.Name, Path: p.Path, CreatedAt: p.CreatedAt, Running: running[p.ID],
		Git: err == nil, AlwaysWorktree: p.AlwaysWorktree, DoNotDisturb: p.DoNotDisturb, MuteUntil: p.NotificationMute(),
	}
}

// UpdateProject changes an existing project's settings.
func (m *Manager) UpdateProject(u proto.ProjectUpdateParams) (proto.Project, error) {
	var name string
	if u.Name != nil {
		name = strings.TrimSpace(*u.Name)
		if name == "" {
			return proto.Project{}, errors.New("name is empty")
		}
	}
	p, err := m.store.UpdateProject(u.ID, func(p *store.Project) {
		if u.Name != nil {
			p.Name = name
		}
		if u.AlwaysWorktree != nil {
			p.AlwaysWorktree = *u.AlwaysWorktree
		}
		if u.DoNotDisturb != nil {
			p.DoNotDisturb = *u.DoNotDisturb
			p.MuteUntil = 0
		}
	})
	if err != nil {
		return proto.Project{}, err
	}
	m.n.ProjectsChanged()
	return m.project(p), nil
}

// CloneProject clones a repository into projectsDir and registers it:
// a GitHub "owner/name" through the server's gh login, or any git URL.
func (m *Manager) CloneProject(ctx context.Context, p proto.ProjectCloneParams) (proto.Project, error) {
	repo, url := strings.TrimSpace(p.Repo), strings.TrimSpace(p.URL)
	switch {
	case repo != "":
		if !ghRepoName.MatchString(repo) {
			return proto.Project{}, errors.New("repo must look like owner/name")
		}
	case url == "" || strings.HasPrefix(url, "-"):
		return proto.Project{}, errors.New("invalid repository url")
	}
	name := strings.TrimSpace(p.Name)
	if name == "" {
		src := url
		if repo != "" {
			src = repo
		}
		name = strings.TrimSuffix(filepath.Base(strings.TrimRight(src, "/")), ".git")
	}
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\`) {
		return proto.Project{}, errors.New("invalid project name")
	}
	dest := filepath.Join(m.ProjectsDir(), name)
	if _, err := os.Stat(dest); err == nil {
		return proto.Project{}, fmt.Errorf("%s already exists", dest)
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		return proto.Project{}, err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	var cmd *exec.Cmd
	if repo != "" {
		cmd = exec.CommandContext(ctx, "gh", "repo", "clone", repo, dest)
	} else {
		cmd = exec.CommandContext(ctx, "git", "clone", "--", url, dest)
	}
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	if out, err := cmd.CombinedOutput(); err != nil {
		return proto.Project{}, fmt.Errorf("clone: %v: %s", err, strings.TrimSpace(string(out)))
	}
	return m.AddProject(proto.ProjectAddParams{Path: dest, Name: name})
}

func (m *Manager) RenameProject(id, name string) (proto.Project, error) {
	p, err := m.store.Project(id)
	if err != nil {
		return proto.Project{}, err
	}
	name = strings.TrimSpace(name)
	if name == "" {
		return proto.Project{}, errors.New("name is empty")
	}
	p.Name = name
	if err := m.store.PutProject(p); err != nil {
		return proto.Project{}, err
	}
	m.n.ProjectsChanged()
	return m.project(p), nil
}

// RemoveProject stops a project's sessions, unregisters it and forgets
// them. Nothing on disk is deleted: the directory and Claude Code's
// transcripts stay.
func (m *Manager) RemoveProject(id string) error {
	if _, err := m.store.Project(id); err != nil {
		return err
	}
	for _, s := range m.store.Sessions() {
		if s.ProjectID == id {
			_ = m.Kill(s.ID) // archived ones may still run, out of sight
		}
	}
	var containers []string
	for _, s := range m.store.Sessions() {
		if s.ProjectID == id {
			if s.Docker {
				containers = append(containers, s.ID)
			}
			_ = m.store.DeleteSession(s.ID)
			_ = os.RemoveAll(filepath.Join(m.cfg.SessionsDir(), s.ID))
			_ = os.RemoveAll(filepath.Join(m.cfg.UploadsDir(), s.ID))
			m.n.SessionRemoved(s.ID)
		}
	}
	if err := m.store.DeleteProject(id); err != nil {
		return err
	}
	go m.removeProjectImage(id, containers)
	m.n.ProjectsChanged()
	return nil
}

// FSList lists a directory so a client can pick a project folder.
func FSList(p proto.FSListParams) (proto.FSListResult, error) {
	path := strings.TrimSpace(p.Path)
	if path == "" {
		path = "~"
	}
	path, err := filepath.Abs(expandHome(path))
	if err != nil {
		return proto.FSListResult{}, err
	}
	ents, err := os.ReadDir(path)
	if err != nil {
		return proto.FSListResult{}, err
	}
	res := proto.FSListResult{Path: path, Entries: []proto.FSEntry{}}
	if parent := filepath.Dir(path); parent != path {
		res.Parent = parent
	}
	for _, e := range ents {
		name := e.Name()
		if !p.ShowHidden && strings.HasPrefix(name, ".") {
			continue
		}
		isDir := e.IsDir()
		if e.Type()&os.ModeSymlink != 0 {
			if fi, err := os.Stat(filepath.Join(path, name)); err == nil {
				isDir = fi.IsDir()
			}
		}
		if p.DirsOnly && !isDir {
			continue
		}
		ent := proto.FSEntry{Name: name, Dir: isDir}
		if isDir {
			if _, err := os.Stat(filepath.Join(path, name, ".git")); err == nil {
				ent.Git = true
			}
		} else if fi, err := e.Info(); err == nil {
			ent.Size = fi.Size()
		}
		res.Entries = append(res.Entries, ent)
	}
	sort.Slice(res.Entries, func(i, j int) bool {
		a, b := res.Entries[i], res.Entries[j]
		if a.Dir != b.Dir {
			return a.Dir
		}
		return strings.ToLower(a.Name) < strings.ToLower(b.Name)
	})
	return res, nil
}
