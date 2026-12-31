package session

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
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
	arch string // the containers' architecture, as docker names it
	// checking: KnownDockerProblem is asking docker in the background.
	checking bool

	// On a machine that is not Linux (macOS: docker runs a Linux virtual
	// machine there) a container shares neither its sockets nor its
	// executables. hooks then go over TCP, to hookPort on this machine;
	// agents are fetched as Linux builds (sail.Fetch).
	foreignHooks, foreignAgents bool
	hookPort                    int

	versions map[string]agentVersion // by executable
}

// agentVersion remembers what an agent's executable said its version is,
// for as long as the file is the same.
type agentVersion struct {
	mod     time.Time
	size    int64
	version string
}

// SetForeign says how sessions in containers get to this machine: hooks
// over TCP at port (0: by the hook socket), and agents fetched as Linux
// builds rather than mounted. serve sets both off Linux.
func (m *Manager) SetForeign(hookPort int, agents bool) {
	m.docker.mu.Lock()
	m.docker.foreignHooks, m.docker.hookPort, m.docker.foreignAgents = hookPort != 0, hookPort, agents
	m.docker.mu.Unlock()
}

func (m *Manager) foreign() (hooks, agents bool) {
	m.docker.mu.Lock()
	defer m.docker.mu.Unlock()
	return m.docker.foreignHooks, m.docker.foreignAgents
}

// hookSocket is how a session in a container reaches sailboat for its
// hooks: the hook socket, mounted, or this machine's TCP port.
func (m *Manager) hookSocket() string {
	m.docker.mu.Lock()
	port := m.docker.hookPort
	m.docker.mu.Unlock()
	if port == 0 {
		return m.cfg.HookSocketPath()
	}
	host := m.cfg.Docker.HookHost
	if host == "" {
		host = "host.docker.internal"
	}
	return ipc.TCPPrefix + net.JoinHostPort(host, strconv.Itoa(port))
}

// dockerArch is the architecture containers run on here.
func (m *Manager) dockerArch() (string, error) {
	if prob := m.DockerProblem(); prob != "" {
		return "", errors.New(prob)
	}
	m.docker.mu.Lock()
	defer m.docker.mu.Unlock()
	return m.docker.arch, nil
}

// fetchedDir is where the Linux builds fetched for containers are kept.
func (m *Manager) fetchedDir() string { return filepath.Join(m.cfg.DataDir(), "docker") }

var versionRE = regexp.MustCompile(`\d+\.\d+\.\d+[0-9A-Za-z.+-]*`)

// versionOf asks the agent's executable at path for its version: the
// Linux build to fetch is the same one.
func (m *Manager) versionOf(path string) (string, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	m.docker.mu.Lock()
	v, ok := m.docker.versions[path]
	m.docker.mu.Unlock()
	if ok && v.mod.Equal(fi.ModTime()) && v.size == fi.Size() {
		return v.version, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, path, "--version").Output()
	version := versionRE.FindString(string(out))
	if err != nil || version == "" {
		return "", fmt.Errorf("%s의 버전을 알 수 없습니다", filepath.Base(path))
	}
	m.docker.mu.Lock()
	if m.docker.versions == nil {
		m.docker.versions = map[string]agentVersion{}
	}
	m.docker.versions[path] = agentVersion{mod: fi.ModTime(), size: fi.Size(), version: version}
	m.docker.mu.Unlock()
	return version, nil
}

var releasedRE = regexp.MustCompile(`^v\d+\.\d+\.\d+$`)

// helper is the sailboat that runs in containers (their first process,
// and the sessions' hooks): this one on Linux. Elsewhere a Linux build
// for arch: the one shipped beside this executable (the desktop app's),
// copied to the data folder, which docker can mount; or this release's,
// to fetch.
func (m *Manager) helper(arch string) (path string, fetch *sail.Fetch, err error) {
	return helperFor(runtime.GOOS, m.self, m.fetchedDir(), m.Version, arch)
}

// helperFor is helper for a sailboat at self, of version, on goos, that
// keeps what it fetches in dir.
func helperFor(goos, self, dir, version, arch string) (path string, fetch *sail.Fetch, err error) {
	if goos == "linux" {
		return self, nil, nil
	}
	if !sail.KnownArch(arch) {
		return "", nil, fmt.Errorf("Docker의 %s 아키텍처는 지원하지 않습니다", arch)
	}
	name := "sailboat-linux-" + arch
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", nil, err
	}
	if src := filepath.Join(filepath.Dir(self), name); isELF(src) {
		dst := filepath.Join(dir, name)
		return dst, nil, copyNewer(src, dst)
	}
	if !releasedRE.MatchString(version) {
		return "", nil, fmt.Errorf("컨테이너에서 쓸 %s가 없습니다. sailboat 실행 파일 옆에 두세요 (make release로 빌드)", name)
	}
	dst := filepath.Join(dir, name+"-"+version)
	return dst, &sail.Fetch{Kind: sail.FetchSailboat, Version: version, Arch: arch, Dst: dst}, nil
}

// copyNewer copies the executable src to dst unless dst is already that
// copy (same size and time).
func copyNewer(src, dst string) error {
	sfi, err := os.Stat(src)
	if err != nil {
		return err
	}
	if dfi, err := os.Stat(dst); err == nil && dfi.Size() == sfi.Size() && dfi.ModTime().Equal(sfi.ModTime()) {
		return nil
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	tmp := dst + ".part"
	out, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Chtimes(tmp, sfi.ModTime(), sfi.ModTime())
	}
	if err != nil {
		os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dst)
}

// pruneFetched removes the agents fetched for versions this machine has
// moved on from: all but the newest of each.
func (m *Manager) pruneFetched() {
	entries, err := os.ReadDir(m.fetchedDir())
	if err != nil {
		return
	}
	newest := map[string]os.FileInfo{}
	var all []os.FileInfo
	kind := func(name string) string { k, _, _ := strings.Cut(name, "-"); return k }
	for _, e := range entries {
		fi, err := e.Info()
		if err != nil || !e.IsDir() || strings.HasSuffix(e.Name(), ".part") {
			continue
		}
		all = append(all, fi)
		if cur, ok := newest[kind(e.Name())]; !ok || fi.ModTime().After(cur.ModTime()) {
			newest[kind(e.Name())] = fi
		}
	}
	for _, fi := range all {
		if newest[kind(fi.Name())].Name() != fi.Name() {
			_ = os.RemoveAll(filepath.Join(m.fetchedDir(), fi.Name()))
		}
	}
	// And the sailboats fetched for other releases than this one.
	for _, e := range entries {
		if name := e.Name(); !e.IsDir() && strings.HasPrefix(name, "sailboat-linux-") && strings.Contains(name, "-v") && !strings.HasSuffix(name, "-"+m.Version) {
			_ = os.Remove(filepath.Join(m.fetchedDir(), name))
		}
	}
}

// DockerMode reports whether new sessions run in containers.
func (m *Manager) DockerMode() bool { return m.store.DockerMode() }

// dockerCheckFor is how long what docker answered is taken as still so.
const dockerCheckFor = 30 * time.Second

// DockerProblem is why Docker mode cannot be used on this server; empty
// when it can.
func (m *Manager) DockerProblem() string {
	if m.cfg == nil {
		return ""
	}
	c := &m.docker
	c.mu.Lock()
	if !c.at.IsZero() && time.Since(c.at) < dockerCheckFor {
		defer c.mu.Unlock()
		return c.prob
	}
	c.mu.Unlock()
	return m.askDocker()
}

// KnownDockerProblem is DockerProblem without waiting for docker, which
// on a busy machine takes seconds: for ServerInfo, which an app asks for
// to see that its connection is still there. It is what docker answered
// last, asked again in the background when that is old; only the first
// time waits.
func (m *Manager) KnownDockerProblem() string {
	if m.cfg == nil {
		return ""
	}
	c := &m.docker
	c.mu.Lock()
	if c.at.IsZero() {
		c.mu.Unlock()
		return m.DockerProblem()
	}
	prob := c.prob
	stale := time.Since(c.at) >= dockerCheckFor && !c.checking
	if stale {
		c.checking = true
	}
	c.mu.Unlock()
	if stale {
		go func() {
			m.askDocker()
			c.mu.Lock()
			c.checking = false
			c.mu.Unlock()
		}()
	}
	return prob
}

// askDocker asks docker, without holding the lock while it answers.
func (m *Manager) askDocker() string {
	prob := ""
	arch, err := sail.Check(m.cfg.DockerPath())
	if err != nil {
		prob = err.Error()
	}
	c := &m.docker
	c.mu.Lock()
	defer c.mu.Unlock()
	c.prob, c.arch, c.at = prob, arch, time.Now()
	return prob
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
func (m *Manager) sailBase(id, root string) (sail.Spec, error) {
	arch, err := m.dockerArch()
	if err != nil {
		return sail.Spec{}, err
	}
	helper, fetch, err := m.helper(arch)
	if err != nil {
		return sail.Spec{}, err
	}
	network := m.cfg.Docker.Network
	if foreign, _ := m.foreign(); network == "" && !foreign {
		// The machine's own ports: where the app's port forwarding looks.
		// Off Linux the host is docker's virtual machine, not this one.
		network = "host"
	}
	spec := sail.Spec{
		Docker: m.cfg.DockerPath(), Name: sail.ContainerName(id),
		Network: network, RunArgs: m.cfg.Docker.RunArgs, Self: m.self,
		Labels: map[string]string{sail.LabelData: m.cfg.DataDir(), sail.LabelSession: id},
		// sailboat at the path it has here, which the sessions' hook
		// commands name.
		Mounts: []sail.Mount{same(root, false), {Src: helper, Dst: m.self, ReadOnly: true}},
	}
	if fetch != nil {
		spec.Fetches = append(spec.Fetches, *fetch)
	}
	return spec, nil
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
func (m *Manager) sailSession(s store.Session, dir string, link hooks.Link, claudePath, account string, args, env []string) (claude.Spec, error) {
	configDir := claude.ConfigDir()
	if err := os.MkdirAll(configDir, 0o700); err != nil {
		return claude.Spec{}, err
	}
	mounts := []sail.Mount{same(configDir, false)}
	if account != "" {
		// Another account's folder, whose links lead to the machine's.
		mounts = append(mounts, same(account, false))
		configDir = account
	}
	run := sailRun{
		dir: s.Cwd, mounts: mounts,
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
	// an update, when it is an executable that runs anywhere glibc is. Off
	// Linux, the Linux build of the same version, fetched. Otherwise (a
	// script) the image has to bring its own.
	command := "claude"
	if _, foreign := m.foreign(); foreign {
		exe, fetch, err := m.fetched(sail.FetchClaude, claudePath)
		if err != nil {
			return claude.Spec{}, err
		}
		exe = filepath.Join(exe, "claude")
		fetch.Dst = exe
		run.fetches = append(run.fetches, fetch)
		// The folder of all that is fetched, not this version's: the
		// container stays the same one when Claude Code is updated.
		run.mounts = append(run.mounts, same(m.fetchedDir(), true))
		command = exe
	} else if real, err := filepath.EvalSymlinks(claudePath); err == nil && isELF(real) {
		run.mounts = append(run.mounts, same(filepath.Dir(real), true))
		command = real
	}
	run.cmd = append([]string{command}, args...)
	return m.sailRun(s, dir, link, run)
}

// fetched is where the Linux build of the agent at path (this machine's)
// goes, a folder named for its version, and the Fetch that fills it.
func (m *Manager) fetched(kind, path string) (dir string, fetch sail.Fetch, err error) {
	arch, err := m.dockerArch()
	if err != nil {
		return "", fetch, err
	}
	if !sail.KnownArch(arch) {
		return "", fetch, fmt.Errorf("Docker의 %s 아키텍처는 지원하지 않습니다", arch)
	}
	version, err := m.versionOf(path)
	if err != nil {
		return "", fetch, err
	}
	dir = filepath.Join(m.fetchedDir(), kind+"-"+version+"-linux-"+arch)
	return dir, sail.Fetch{Kind: kind, Version: version, Arch: arch, Dst: dir}, nil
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
	var fetches []sail.Fetch
	var exe, folder string
	if _, foreign := m.foreign(); foreign {
		// Off Linux: the Linux build of the same version, fetched.
		dir, fetch, err := m.fetched(sail.FetchCodex, codexPath)
		if err != nil {
			return claude.Spec{}, err
		}
		fetches = append(fetches, fetch)
		// As for Claude Code: the folder that outlives an update.
		exe, _ = sail.CodexExe(dir, fetch.Arch)
		folder = m.fetchedDir()
	} else {
		var err error
		if exe, folder, err = codexNative(codexPath); err != nil {
			return claude.Spec{}, err
		}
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
		// By its real path: macOS's /etc is a link docker does not follow.
		if real, err := filepath.EvalSymlinks(ca); err == nil {
			ca = real
		}
		if fi, err := os.Stat(ca); err == nil && fi.Mode().IsRegular() {
			mounts = append(mounts, sail.Mount{Src: ca, Dst: hostCA, ReadOnly: true})
			cmd = append([]string{"sh", "-c", caScript, "sh"}, cmd...)
			break
		}
	}
	return m.sailRun(s, dir, link, sailRun{
		dir: cwd, cmd: cmd,
		mounts: mounts, fetches: fetches,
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

// sailPi is sailAgent for pi, with what sailboat needs of it: its config
// folder, where its login and conversations are, and sailboat's extension.
// The image has to have pi installed.
func (m *Manager) sailPi(s store.Session, cwd string, link hooks.Link, path string, args []string) (claude.Spec, error) {
	dir := filepath.Join(m.cfg.SessionsDir(), s.ID)
	home := os.Getenv("PI_CODING_AGENT_DIR")
	if home == "" {
		user, err := os.UserHomeDir()
		if err != nil {
			return claude.Spec{}, err
		}
		home = filepath.Join(user, ".pi", "agent")
	}
	if err := os.MkdirAll(home, 0o700); err != nil {
		return claude.Spec{}, err
	}
	return m.sailRun(s, dir, link, sailRun{
		dir: cwd, cmd: append([]string{filepath.Base(path)}, args...),
		mounts: []sail.Mount{same(home, false), same(filepath.Join(dir, "pi"), true)},
		env:    []string{"PI_CODING_AGENT_DIR=" + home},
	})
}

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
	if _, foreign := m.foreign(); foreign {
		// Off Linux this machine's executable is of no use there.
	} else if real, err := filepath.EvalSymlinks(path); err == nil && isELF(real) {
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
	fetches []sail.Fetch // what to download for it first
	runArgs []string     // docker create flags it needs
}

// sailRun writes the spec of session s's container and the command to run
// in it, and returns the terminal that does (sailboat sail).
func (m *Manager) sailRun(s store.Session, dir string, link hooks.Link, run sailRun) (claude.Spec, error) {
	root := m.sailRoot(s)
	if s.ProjectID != "" && !hasSailfile(root) {
		return claude.Spec{}, errSailfileMissing(filepath.Base(root))
	}
	spec, err := m.sailBase(s.ID, root)
	if err != nil {
		return claude.Spec{}, err
	}
	sailImage(&spec, root, s.ProjectID, s.ID)
	spec.Keep = true
	spec.Fetches = append(spec.Fetches, run.fetches...)
	// The terminal that runs it (sailboat sail) is on this machine, not in
	// the container: it reports by the socket, whatever the link is.
	spec.Socket, spec.Session, spec.Token = m.cfg.HookSocketPath(), link.Session, link.Token

	uploads := filepath.Join(m.cfg.UploadsDir(), s.ID)
	if err := os.MkdirAll(uploads, 0o700); err != nil {
		return claude.Spec{}, err
	}
	git, gitMounts, gerr := gitConfig(dir)
	err = gerr
	if err != nil {
		return claude.Spec{}, err
	}
	spec.Mounts = append(spec.Mounts, same(dir, true), same(uploads, true))
	if !strings.HasPrefix(link.Socket, ipc.TCPPrefix) {
		spec.Mounts = append(spec.Mounts, same(filepath.Dir(link.Socket), false))
	}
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
	spec, err := m.sailBase("shell-"+id, proj.Path)
	if err != nil {
		return claude.Spec{}, err
	}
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
	m.pruneFetched()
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
