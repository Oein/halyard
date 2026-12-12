package session

import (
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
	"remotecl/server/internal/store"
)

// Docker mode: a session made while it is on runs in a container of its
// own (package sail), built from its project's Sailfile. Only the files
// are the machine's: the project's folder, mounted where it is, and
// Claude Code's own folder, for the login and the transcript sailboat
// follows. The session keeps its container, and its way of running, when
// the mode is turned off again.

// dockerCheck remembers whether docker answered, for a little while: every
// ServerInfo asks.
type dockerCheck struct {
	mu   sync.Mutex
	at   time.Time
	prob string
}

// DockerMode reports whether new sessions run in containers.
func (m *Manager) DockerMode() bool { return m.store.DockerMode() }

// DockerProblem is why Docker mode cannot be used on this server; empty
// when it can.
func (m *Manager) DockerProblem() string {
	if m.cfg == nil {
		return ""
	}
	c := &m.docker
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.at.IsZero() && time.Since(c.at) < 30*time.Second {
		return c.prob
	}
	c.prob = ""
	if err := sail.Check(m.cfg.DockerPath()); err != nil {
		c.prob = err.Error()
	}
	c.at = time.Now()
	return c.prob
}

// SetDockerMode turns Docker mode on or off for the sessions made from
// now on.
func (m *Manager) SetDockerMode(on bool) error {
	if on {
		m.docker.mu.Lock()
		m.docker.at = time.Time{} // ask again: it may just have been installed
		m.docker.mu.Unlock()
		if prob := m.DockerProblem(); prob != "" {
			return errors.New(prob)
		}
	}
	return m.store.SetDockerMode(on)
}

// errSailfileMissing tells the app to offer the project a Sailfile.
func errSailfileMissing(project string) error {
	return &proto.Error{Code: proto.ErrSailfileMissing, Message: project + " 프로젝트에 " + sail.FileName + "이 없습니다"}
}

func hasSailfile(dir string) bool {
	fi, err := os.Stat(filepath.Join(dir, sail.FileName))
	return err == nil && fi.Mode().IsRegular()
}

// SailTemplates are the Sailfiles to start a project's from.
func (m *Manager) SailTemplates() []proto.SailTemplate {
	out := make([]proto.SailTemplate, 0, len(sail.Templates))
	for _, t := range sail.Templates {
		out = append(out, proto.SailTemplate{ID: t.ID, Name: t.Name, Description: t.Description, Content: t.Content})
	}
	return out
}

// Sailfile reads a project's Sailfile.
func (m *Manager) Sailfile(projectID string) (proto.Sailfile, error) {
	proj, err := m.store.Project(projectID)
	if err != nil {
		return proto.Sailfile{}, err
	}
	out := proto.Sailfile{Path: filepath.Join(proj.Path, sail.FileName)}
	b, err := os.ReadFile(out.Path)
	if errors.Is(err, os.ErrNotExist) {
		return out, nil
	}
	if err != nil {
		return out, err
	}
	out.Exists, out.Content = true, string(b)
	return out, nil
}

// PutSailfile writes a project's Sailfile. Its sessions' containers are
// made again from it the next time they start.
func (m *Manager) PutSailfile(p proto.SailfilePutParams) (proto.Sailfile, error) {
	proj, err := m.store.Project(p.ProjectID)
	if err != nil {
		return proto.Sailfile{}, err
	}
	if !sail.Valid(p.Content) {
		return proto.Sailfile{}, errors.New(sail.FileName + "에 FROM 줄이 있어야 합니다")
	}
	content := p.Content
	if !strings.HasSuffix(content, "\n") {
		content += "\n"
	}
	path := filepath.Join(proj.Path, sail.FileName)
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		return proto.Sailfile{}, err
	}
	return proto.Sailfile{Path: path, Exists: true, Content: content}, nil
}

// checkDocker is what Create asks before making a Docker mode session: a
// project needs its Sailfile first (a scratch session runs in the default
// one). Any agent runs in a container: Claude Code and Codex with this
// machine's executable and login (sailSession, sailCodex), the others as
// sailAgent finds them.
func (m *Manager) checkDocker(projectID string) error {
	if prob := m.DockerProblem(); prob != "" {
		return errors.New(prob)
	}
	if projectID == "" {
		return nil
	}
	proj, err := m.store.Project(projectID)
	if err != nil {
		return fmt.Errorf("project: %w", err)
	}
	if !hasSailfile(proj.Path) {
		return errSailfileMissing(proj.Name)
	}
	return nil
}

// sailRoot is the folder a session's container holds: its project's, or a
// scratch session's own.
func (m *Manager) sailRoot(s store.Session) string {
	if s.ProjectID != "" {
		if proj, err := m.store.Project(s.ProjectID); err == nil {
			return proj.Path
		}
	}
	return s.Cwd
}

// sailImage fills in what spec's image is built from, for the project or
// scratch folder root: its Sailfile, or the default one where a scratch
// session has none.
func sailImage(spec *sail.Spec, root, projectID, sessionID string) {
	switch {
	case projectID != "":
		spec.Image = projectImage(projectID)
	case hasSailfile(root):
		spec.Image = "sailboat-env:s-" + strings.ToLower(sessionID)
	default:
		spec.Image, spec.Builtin = "sailboat-env:default", sail.Default()
		return
	}
	spec.Sailfile, spec.Context = filepath.Join(root, sail.FileName), root
}

// projectImage is the tag a project's image is built as.
func projectImage(projectID string) string {
	return "sailboat-env:p-" + strings.ToLower(projectID)
}

// same mounts a path of this machine at the same path in the container.
func same(path string, readOnly bool) sail.Mount {
	return sail.Mount{Src: path, Dst: path, ReadOnly: readOnly}
}

// isELF reports whether path is a native executable, which can run in a
// container as it is (a script would need its interpreter there).
func isELF(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	magic := make([]byte, 4)
	_, err = f.Read(magic)
	return err == nil && string(magic) == "\x7fELF"
}

// sailBase is the container spec common to sessions and shells.
func (m *Manager) sailBase(id, root string) sail.Spec {
	network := m.cfg.Docker.Network
	if network == "" {
		network = "host"
	}
	return sail.Spec{
		Docker: m.cfg.DockerPath(), Name: sail.ContainerName(id),
		Network: network, RunArgs: m.cfg.Docker.RunArgs, Self: m.self,
		Labels: map[string]string{sail.LabelData: m.cfg.DataDir(), sail.LabelSession: id},
		Mounts: []sail.Mount{same(root, false), same(m.self, true)},
	}
}

// gitConfig writes the git configuration of a session's container, as its
// system-wide one: this machine's identity and settings underneath what
// the container and the repository set themselves, and no complaint about
// a mounted folder owned by another user.
func gitConfig(dir string) (path string, mounts []sail.Mount, err error) {
	path = filepath.Join(dir, "gitconfig")
	content := "[safe]\n\tdirectory = *\n"
	if home, herr := os.UserHomeDir(); herr == nil {
		host := filepath.Join(home, ".gitconfig")
		if fi, serr := os.Stat(host); serr == nil && fi.Mode().IsRegular() {
			content += "[include]\n\tpath = " + host + "\n"
			mounts = append(mounts, same(host, true))
		}
	}
	return path, mounts, os.WriteFile(path, []byte(content), 0o644)
}

// sailSession turns the launch of claude for session s (the executable at
// claudePath with args and env) into a terminal that runs it in the
// session's container. dir is the session's folder of settings; link its
// way back to sailboat, over the hook socket.
func (m *Manager) sailSession(s store.Session, dir string, link hooks.Link, claudePath string, args, env []string) (claude.Spec, error) {
	configDir := claude.ConfigDir()
	if err := os.MkdirAll(configDir, 0o700); err != nil {
		return claude.Spec{}, err
	}
	run := sailRun{
		dir: s.Cwd, mounts: []sail.Mount{same(configDir, false)},
		env: append([]string{
			// Claude Code refuses bypass mode as root unless told it is in a
			// sandbox, and the container's user usually is root.
			"IS_SANDBOX=1",
			"CLAUDE_CONFIG_DIR=" + configDir,
			// Its executable is this machine's, updated here.
			"DISABLE_AUTOUPDATER=1",
		}, env...),
	}
	// This machine's Claude Code, in its folder so that the mount outlives
	// an update, when it is an executable that runs anywhere glibc is;
	// otherwise the image has to bring its own.
	command := "claude"
	if real, err := filepath.EvalSymlinks(claudePath); err == nil && isELF(real) {
		run.mounts = append(run.mounts, same(filepath.Dir(real), true))
		command = real
	}
	run.cmd = append([]string{command}, args...)
	return m.sailRun(s, dir, link, run)
}

// codexNative is the Codex executable behind path, with the folder to
// mount for it. The npm package's "codex" is a Node script that only
// starts the native one it ships (statically linked: it runs in any
// image), next to the tools Codex looks for beside it (its sandbox's
// bwrap, rg).
func codexNative(path string) (exe, folder string, err error) {
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", "", err
	}
	if isELF(real) {
		return real, filepath.Dir(real), nil
	}
	// <package>/bin/codex.js: the native one is in the package's vendor
	// folder, or in its platform package's.
	pkg := filepath.Dir(filepath.Dir(real))
	for _, pattern := range []string{
		filepath.Join(pkg, "node_modules", "@openai", "codex-*", "vendor", "*", "bin", "codex"),
		filepath.Join(pkg, "vendor", "*", "bin", "codex"),
		filepath.Join(pkg, "vendor", "*", "codex", "codex"),
	} {
		found, _ := filepath.Glob(pattern)
		for _, exe := range found {
			if isELF(exe) {
				return exe, filepath.Dir(filepath.Dir(exe)), nil
			}
		}
	}
	return "", "", errors.New("서버의 Codex에서 컨테이너에 넣을 실행 파일을 찾지 못했습니다")
}

// codexHome is Codex's folder: its login, settings and conversations.
func codexHome() string {
	if d := os.Getenv("CODEX_HOME"); d != "" {
		return d
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".codex")
}

// sailCodex is sailSession for a Codex session: this machine's Codex, in
// the session's container, with its folder mounted where it is.
func (m *Manager) sailCodex(s store.Session, cwd string, link hooks.Link, codexPath string, args []string) (claude.Spec, error) {
	exe, folder, err := codexNative(codexPath)
	if err != nil {
		return claude.Spec{}, err
	}
	home := codexHome()
	if err := os.MkdirAll(home, 0o700); err != nil {
		return claude.Spec{}, err
	}
	dir := filepath.Join(m.cfg.SessionsDir(), s.ID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return claude.Spec{}, err
	}
	mounts := []sail.Mount{same(home, false), same(folder, true)}
	// The executable is this machine's, mounted read-only: Codex cannot
	// update itself in the container, so it does not stop at its start to
	// offer to.
	cmd := append([]string{exe, "-c", "check_for_update_on_startup=false"}, args...)
	// Codex trusts the system's certificate authorities, which a bare
	// image does not have (it then fails to sign in): this machine's
	// stand in where the image has none of its own.
	for _, ca := range []string{"/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/cert.pem"} {
		if fi, err := os.Stat(ca); err == nil && fi.Mode().IsRegular() {
			mounts = append(mounts, sail.Mount{Src: ca, Dst: hostCA, ReadOnly: true})
			cmd = append([]string{"sh", "-c", caScript, "sh"}, cmd...)
			break
		}
	}
	return m.sailRun(s, dir, link, sailRun{
		dir: cwd, cmd: cmd,
		mounts: mounts,
		env: []string{
			"CODEX_HOME=" + home,
			// As its npm launcher says: updates are this machine's.
			"CODEX_MANAGED_BY_NPM=1",
		},
		// Codex runs commands in a sandbox of its own (bwrap), which makes
		// namespaces: docker's default seccomp profile forbids that.
		runArgs: []string{"--security-opt", "seccomp=unconfined"},
	})
}

// hostCA is where this machine's certificate authorities are mounted in a
// Codex session's container; caScript runs its arguments with them, unless
// the image has its own.
const (
	hostCA   = "/run/sailboat/ca-certificates.crt"
	caScript = `for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do [ -e "$f" ] && exec "$@"; done; SSL_CERT_FILE=` + hostCA + ` exec "$@"`
)

// sailAgent is sailSession for an agent sailboat knows only by its
// command: this machine's executable, mounted, when it is one that runs
// as it is; otherwise the command by its name, which the image then has
// to have (installed in the Sailfile). Its login and settings are not
// brought along: sailboat does not know where each agent keeps them. They
// come from the image, or from mounts in the config's docker.runArgs.
func (m *Manager) sailAgent(s store.Session, cwd string, link hooks.Link, path string, args []string) (claude.Spec, error) {
	dir := filepath.Join(m.cfg.SessionsDir(), s.ID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return claude.Spec{}, err
	}
	// By the name it has here: an agent can go by more than one.
	run := sailRun{dir: cwd, cmd: append([]string{filepath.Base(path)}, args...)}
	if real, err := filepath.EvalSymlinks(path); err == nil && isELF(real) {
		run.mounts = []sail.Mount{same(filepath.Dir(real), true)}
		run.cmd[0] = real
	}
	return m.sailRun(s, dir, link, run)
}

// sailRun is what differs between the agents run in a session's container.
type sailRun struct {
	dir     string       // where the command runs
	cmd     []string     // the agent, by its path in the container
	env     []string     // its environment
	mounts  []sail.Mount // its executable and folders
	runArgs []string     // docker create flags it needs
}

// sailRun writes the spec of session s's container and the command to run
// in it, and returns the terminal that does (sailboat sail).
func (m *Manager) sailRun(s store.Session, dir string, link hooks.Link, run sailRun) (claude.Spec, error) {
	root := m.sailRoot(s)
	if s.ProjectID != "" && !hasSailfile(root) {
		return claude.Spec{}, errSailfileMissing(filepath.Base(root))
	}
	spec := m.sailBase(s.ID, root)
	sailImage(&spec, root, s.ProjectID, s.ID)
	spec.Keep = true
	spec.Socket, spec.Session, spec.Token = link.Socket, link.Session, link.Token

	uploads := filepath.Join(m.cfg.UploadsDir(), s.ID)
	if err := os.MkdirAll(uploads, 0o700); err != nil {
		return claude.Spec{}, err
	}
	git, gitMounts, err := gitConfig(dir)
	if err != nil {
		return claude.Spec{}, err
	}
	spec.Mounts = append(spec.Mounts, same(dir, true), same(uploads, true), same(filepath.Dir(link.Socket), false))
	spec.Mounts = append(spec.Mounts, run.mounts...)
	spec.Mounts = append(spec.Mounts, gitMounts...)
	if !within(root, run.dir) {
		spec.Mounts = append(spec.Mounts, same(run.dir, false))
	}
	spec.RunArgs = append(append([]string{}, run.runArgs...), spec.RunArgs...)
	spec.Workdir = run.dir
	spec.Cmd = run.cmd
	spec.Env = append([]string{"TERM=xterm-256color", "COLORTERM=truecolor", "GIT_CONFIG_SYSTEM=" + git}, run.env...)

	path := filepath.Join(dir, "sail.json")
	if err := spec.Write(path); err != nil {
		return claude.Spec{}, err
	}
	return claude.Spec{Path: m.self, Args: []string{"sail", path}, Dir: run.dir}, nil
}

// within reports whether path is dir or inside it.
func within(dir, path string) bool {
	rel, err := filepath.Rel(dir, path)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

// sailTrust has the container's Claude Code trust dir, as registering the
// project does for the machine's.
func sailTrust(dir string) error {
	config, err := claude.ContainerConfig()
	if err != nil {
		return err
	}
	return claude.TrustIn(config, dir)
}

// sailShell is a shell for a project with a Sailfile in Docker mode: in a
// container of its own from the project's image, gone when it ends.
func (m *Manager) sailShell(id string, proj store.Project) (claude.Spec, error) {
	spec := m.sailBase("shell-"+id, proj.Path)
	sailImage(&spec, proj.Path, proj.ID, "")
	spec.Workdir = proj.Path
	spec.Env = []string{"TERM=xterm-256color", "COLORTERM=truecolor"}
	spec.Cmd = []string{"sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash -l; fi; exec sh -l"}
	dir := filepath.Join(m.cfg.SessionsDir(), "shell-"+id)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return claude.Spec{}, err
	}
	path := filepath.Join(dir, "sail.json")
	if err := spec.Write(path); err != nil {
		return claude.Spec{}, err
	}
	return claude.Spec{Path: m.self, Args: []string{"sail", path}, Dir: proj.Path}, nil
}

// HandleSail hears a Docker mode session's terminal say how far it is.
func (m *Manager) HandleSail(req ipc.Request) (any, error) {
	if l := m.get(req.Session); l != nil && req.Token == l.token {
		l.sailPhase(req.Event)
	}
	return struct{}{}, nil
}

// stopContainer stops session id's container, should the terminal that
// ran it have gone without doing so (killed, not asked to end).
func (m *Manager) stopContainer(id string) {
	if _, err := exec.LookPath(m.cfg.DockerPath()); err != nil {
		return
	}
	_ = sail.Stop(m.cfg.DockerPath(), sail.ContainerName(id))
}

// removeContainer removes session (or shell) id's container.
func (m *Manager) removeContainer(id string) {
	if _, err := exec.LookPath(m.cfg.DockerPath()); err != nil {
		return
	}
	_ = sail.Remove(m.cfg.DockerPath(), sail.ContainerName(id))
}

// removeProjectImage removes what Docker mode made for a project that is
// gone: its sessions' containers, then its image. The Sailfile stays, with
// the rest of the folder.
func (m *Manager) removeProjectImage(projectID string, sessions []string) {
	if m.cfg == nil {
		return
	}
	docker := m.cfg.DockerPath()
	if _, err := exec.LookPath(docker); err != nil {
		return
	}
	for _, id := range sessions {
		_ = sail.Remove(docker, sail.ContainerName(id))
	}
	_ = sail.RemoveImage(docker, projectImage(projectID))
}

// containersEvery is how often stopped containers are looked at.
const containersEvery = 5 * time.Minute

// watchContainers removes the containers kept past the owner's limit
// (store.ContainerRetentionMinutes), freeing their disk.
func (m *Manager) watchContainers() {
	tick := time.NewTicker(containersEvery)
	defer tick.Stop()
	for range tick.C {
		m.RemoveIdleContainers(time.Now())
	}
}

// RemoveIdleContainers removes, as of now, the containers of sessions
// stopped for longer than the owner's limit, and those whose session is
// gone. The sessions stay: each gets a new container from its Sailfile
// when it next starts, without what was installed in the old one.
func (m *Manager) RemoveIdleContainers(now time.Time) {
	if m.cfg == nil {
		return
	}
	minutes := m.store.ContainerRetentionMinutes()
	docker := m.cfg.DockerPath()
	if _, err := exec.LookPath(docker); err != nil {
		return
	}
	stopped, err := sail.StoppedContainers(docker, sail.LabelData, m.cfg.DataDir())
	if err != nil {
		return
	}
	limit := time.Duration(minutes) * time.Minute
	for _, c := range stopped {
		if strings.HasPrefix(c.Session, "shell-") || m.get(c.Session) != nil {
			continue // a shell's goes with it; a session starting is about to use its own
		}
		_, err := m.store.Session(c.Session)
		switch {
		case err != nil:
			log.Printf("docker: removing container %s, whose session is gone", c.Name)
		case minutes > 0 && !c.Finished.IsZero() && now.Sub(c.Finished) >= limit:
			log.Printf("docker: removing container %s, stopped since %s", c.Name, c.Finished.Local().Format("01-02 15:04"))
		default:
			continue
		}
		_ = sail.Remove(docker, c.Name)
	}
}

// StopContainers stops the containers a previous run of this server left
// up: their sessions are not running any more.
func (m *Manager) StopContainers() {
	docker := m.cfg.DockerPath()
	if _, err := exec.LookPath(docker); err != nil {
		return
	}
	ids, err := sail.Running(docker, sail.LabelData, m.cfg.DataDir())
	if err != nil {
		return
	}
	for _, id := range ids {
		log.Printf("docker: stopping container %s left running", id)
		_ = sail.Stop(docker, id)
	}
}
