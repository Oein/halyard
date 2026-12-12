// Package sail runs sessions in containers: Docker mode.
//
// A project's Sailfile (Dockerfile syntax; the Dockerfile itself is left
// to deployment) describes its development environment. Each session gets
// a container of its own from that image, with the project's folder
// mounted at the path it has on the machine, so only the files live
// there. The container stays for as long as the session does: what was
// installed in it is still there when the session is resumed. It is made
// again when the Sailfile changes.
//
// The daemon does not drive docker itself. A session's terminal runs
// "sailboat sail <spec>" (Run), which builds the image, starts the
// container and runs the agent in it with docker exec, all in that
// terminal: the build's output shows where the user can read it, and a
// slow build holds up nothing else.
package sail

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"

	"remotecl/server/internal/ipc"
)

// FileName is the file in a project's folder that describes its
// development environment.
const FileName = "Sailfile"

// Labels on the containers sailboat makes.
const (
	LabelData    = "sailboat.data"    // the daemon's data directory
	LabelSession = "sailboat.session" // the session (or shell) it is for
	labelSpec    = "sailboat.spec"    // what it was made from (Spec.hash)
)

// Phases Run reports to the daemon (ipc.OpSail).
const (
	PhaseFetch = "fetch" // fetching the Linux executables (Fetch)
	PhaseBuild = "build" // building the image
	PhaseStart = "start" // starting the container
	PhaseRun   = "run"   // the command is running in it
)

// IdleCommand is the argument that makes sailboat a container's first
// process (Idle).
const IdleCommand = "sail-idle"

type Mount struct {
	Src      string `json:"src"`
	Dst      string `json:"dst"`
	ReadOnly bool   `json:"readOnly,omitempty"`
}

// Spec is one run in a container.
type Spec struct {
	Docker string `json:"docker"` // the docker executable
	Name   string `json:"name"`   // the container
	Image  string `json:"image"`  // the tag its image is built as
	// Sailfile is the file to build; when empty, Builtin is its content.
	Sailfile string `json:"sailfile,omitempty"`
	Builtin  string `json:"builtin,omitempty"`
	// Context is the build's context directory; empty with Builtin.
	Context string  `json:"context,omitempty"`
	Mounts  []Mount `json:"mounts"`
	// Fetches are what to download first, where this machine's own
	// executables cannot run in a container.
	Fetches []Fetch           `json:"fetches,omitempty"`
	Network string            `json:"network"`
	RunArgs []string          `json:"runArgs,omitempty"` // more docker create flags
	Labels  map[string]string `json:"labels,omitempty"`
	// Self is the sailboat executable as the container sees it (a Linux
	// one, mounted): its first process (Idle), which keeps it up between
	// commands.
	Self string `json:"self"`
	// Workdir, Env ("KEY=VALUE") and Cmd are the command to run in it.
	Workdir string   `json:"workdir"`
	Env     []string `json:"env,omitempty"`
	Cmd     []string `json:"cmd"`
	// Keep leaves the container, stopped, when the command ends, for the
	// next run; otherwise it is removed.
	Keep bool `json:"keep,omitempty"`
	// Socket, Session and Token say whom to tell the phases; none when
	// Session is empty.
	Socket  string `json:"socket,omitempty"`
	Session string `json:"session,omitempty"`
	Token   string `json:"token,omitempty"`
}

// Write stores s at path for Run to read. It holds the session's token.
func (s Spec) Write(path string) error {
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, b, 0o600)
}

// Read loads a Spec written by Write.
func Read(path string) (Spec, error) {
	var s Spec
	b, err := os.ReadFile(path)
	if err != nil {
		return s, err
	}
	return s, json.Unmarshal(b, &s)
}

// sailfile is the content the image is built from.
func (s Spec) sailfile() ([]byte, error) {
	if s.Sailfile == "" {
		return []byte(s.Builtin), nil
	}
	return os.ReadFile(s.Sailfile)
}

// hash identifies what a container is made from. One whose hash differs
// from its spec's is out of date. The command and its environment are not
// part of it: they change from run to run.
func (s Spec) hash(sailfile []byte) string {
	h := sha256.New()
	b, _ := json.Marshal([]any{s.Image, s.Mounts, s.Network, s.RunArgs, s.Self, s.Labels})
	h.Write(b)
	h.Write([]byte{0})
	h.Write(sailfile)
	return hex.EncodeToString(h.Sum(nil))[:24]
}

// createArgs are the arguments of the docker create that makes the
// container.
func (s Spec) createArgs(hash string) []string {
	args := []string{"create", "--name", s.Name, "--label", labelSpec + "=" + hash}
	for _, k := range sortedKeys(s.Labels) {
		args = append(args, "--label", k+"="+s.Labels[k])
	}
	if s.Network != "" {
		args = append(args, "--network", s.Network)
	}
	for _, m := range s.Mounts {
		v := m.Src + ":" + m.Dst
		if m.ReadOnly {
			v += ":ro"
		}
		args = append(args, "-v", v)
	}
	if s.Workdir != "" {
		args = append(args, "-w", s.Workdir)
	}
	args = append(args, s.RunArgs...)
	// The image's own entrypoint and command are for deployment, if it has
	// any. sailboat, which needs nothing from the image, keeps it up.
	return append(args, "--entrypoint", s.Self, s.Image, IdleCommand)
}

// execArgs are the arguments of the docker exec that runs the command.
// The environment goes by name only, its values from docker's own
// environment, so the token is not on a command line others can list.
func (s Spec) execArgs(tty bool, passed []string) []string {
	args := []string{"exec", "-i"}
	if tty {
		args = append(args, "-t")
	}
	if s.Workdir != "" {
		args = append(args, "-w", s.Workdir)
	}
	for _, kv := range s.Env {
		k, _, _ := strings.Cut(kv, "=")
		args = append(args, "-e", k)
	}
	for _, k := range passed {
		args = append(args, "-e", k)
	}
	args = append(args, s.Name)
	return append(args, s.Cmd...)
}

func sortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	for i := 1; i < len(keys); i++ {
		for j := i; j > 0 && keys[j] < keys[j-1]; j-- {
			keys[j], keys[j-1] = keys[j-1], keys[j]
		}
	}
	return keys
}

// passedEnv are the names of this process's variables the command gets
// too: how the account is given to Claude Code when not by its login.
func passedEnv(environ []string) []string {
	var out []string
	for _, kv := range environ {
		k, _, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(k, "ANTHROPIC_") || strings.HasPrefix(k, "CLAUDE_CODE_") {
			out = append(out, k)
		}
	}
	return out
}

// runner is one Run in progress.
type runner struct {
	s   Spec
	out io.Writer

	ctx    context.Context // ends when a signal asks for the end
	cancel context.CancelFunc

	mu      sync.Mutex
	child   *exec.Cmd
	stopped bool // a signal asked for the end
}

// Run builds s's image, starts its container, runs its command there with
// this process's terminal, and returns the command's exit code. A hangup
// or termination signal ends the command and stops the container.
func Run(s Spec) int {
	r := &runner{s: s, out: os.Stdout}
	r.ctx, r.cancel = context.WithCancel(context.Background())
	defer r.cancel()
	withDockerPath(s.Docker)
	sig := make(chan os.Signal, 4)
	signal.Notify(sig, syscall.SIGHUP, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-sig
		r.cancel()
		r.mu.Lock()
		r.stopped = true
		if r.child != nil && r.child.Process != nil {
			_ = r.child.Process.Kill()
		}
		r.mu.Unlock()
	}()
	code, started := r.run()
	if started {
		if r.isStopped() {
			// Its terminal gone, the command got a hangup: a moment to
			// finish what it was writing, before the container goes.
			time.Sleep(400 * time.Millisecond)
		}
		r.cleanup()
	}
	return code
}

func (r *runner) say(format string, a ...any) {
	fmt.Fprintf(r.out, "\x1b[36m⛵ "+format+"\x1b[0m\r\n", a...)
}

func (r *runner) fail(format string, a ...any) {
	fmt.Fprintf(r.out, "\x1b[31m⛵ "+format+"\x1b[0m\r\n", a...)
}

func (r *runner) phase(p string) {
	if r.s.Session == "" || r.s.Socket == "" {
		return
	}
	_ = ipc.Call(r.s.Socket, 2*time.Second, ipc.Request{Op: ipc.OpSail, Session: r.s.Session, Token: r.s.Token, Event: p}, nil)
}

// docker runs docker with the terminal for its output. stdin is the
// terminal's only when asked: what the user types meanwhile is not for a
// build.
func (r *runner) docker(stdin io.Reader, env []string, args ...string) error {
	cmd := exec.Command(r.s.Docker, args...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = stdin, os.Stdout, os.Stderr
	cmd.Env = env
	r.mu.Lock()
	if r.stopped {
		r.mu.Unlock()
		return errors.New("stopped")
	}
	r.child = cmd
	r.mu.Unlock()
	err := cmd.Run()
	r.mu.Lock()
	r.child = nil
	r.mu.Unlock()
	return err
}

// quiet runs docker for its output alone.
func (r *runner) quiet(args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	var stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, r.s.Docker, args...)
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		if msg := strings.TrimSpace(stderr.String()); msg != "" {
			err = errors.New(msg)
		}
	}
	return strings.TrimSpace(string(out)), err
}

// container is the hash the existing container was made from; ok is false
// when there is none.
func (r *runner) container() (hash string, ok bool) {
	out, err := r.quiet("container", "inspect", "-f", `{{index .Config.Labels "`+labelSpec+`"}}`, r.s.Name)
	if err != nil {
		return "", false
	}
	return out, true
}

func (r *runner) imageExists() bool {
	_, err := r.quiet("image", "inspect", "-f", "{{.Id}}", r.s.Image)
	return err == nil
}

func (r *runner) build(sailfile []byte) error {
	context := r.s.Context
	if r.s.Sailfile == "" {
		dir, err := os.MkdirTemp("", "sailboat-build-")
		if err != nil {
			return err
		}
		defer os.RemoveAll(dir)
		return r.docker(bytes.NewReader(sailfile), nil, "build", "-t", r.s.Image, "-f", "-", dir)
	}
	return r.docker(nil, nil, "build", "-t", r.s.Image, "-f", r.s.Sailfile, context)
}

// run is Run without the cleanup; started reports whether the container
// may be up.
func (r *runner) run() (code int, started bool) {
	s := r.s
	sailfile, err := s.sailfile()
	if err != nil {
		r.fail("%s을 읽을 수 없습니다: %v", FileName, err)
		return 1, false
	}
	for _, f := range s.Fetches {
		if f.present() {
			continue
		}
		r.phase(PhaseFetch)
		r.say("컨테이너에서 쓸 Linux용 %s 실행 파일을 내려받습니다…", f.label())
		if err := f.fetch(r.ctx, r.out); err != nil {
			if r.isStopped() {
				return 130, false
			}
			r.fail("내려받지 못했습니다: %v", err)
			return 1, false
		}
	}
	hash := s.hash(sailfile)
	have, exists := r.container()
	if exists && (have != hash || !s.Keep) {
		// Made from another Sailfile or other mounts: start over.
		if have != hash && s.Keep {
			r.say("개발 환경이 바뀌어 컨테이너를 새로 만듭니다.")
		}
		_, _ = r.quiet("rm", "-f", s.Name)
		exists = false
	}
	if !exists {
		r.phase(PhaseBuild)
		r.say("%s로 개발 환경 이미지를 빌드합니다…", FileName)
		if err := r.build(sailfile); err != nil {
			if r.isStopped() {
				return 130, false
			}
			// Offline, say, with the image built before: it will do.
			if !r.imageExists() {
				r.fail("이미지를 빌드하지 못했습니다. %s을 고친 뒤 세션을 다시 시작해 주세요.", FileName)
				return 1, false
			}
			r.fail("이미지를 다시 빌드하지 못해 이전에 만든 이미지를 씁니다.")
		}
		if _, err := r.quiet(s.createArgs(hash)...); err != nil {
			r.fail("컨테이너를 만들지 못했습니다: %v", err)
			return 1, false
		}
	}
	r.phase(PhaseStart)
	r.say("컨테이너를 시작합니다…")
	if _, err := r.quiet("start", s.Name); err != nil {
		r.fail("컨테이너를 시작하지 못했습니다: %v", err)
		return 1, true
	}
	if r.isStopped() {
		return 130, true
	}
	r.phase(PhaseRun)
	env := append(os.Environ(), s.Env...)
	err = r.docker(os.Stdin, env, s.execArgs(isTerminal(os.Stdin), passedEnv(os.Environ()))...)
	var exit *exec.ExitError
	switch {
	case err == nil:
		return 0, true
	case errors.As(err, &exit) && exit.ExitCode() >= 0:
		return exit.ExitCode(), true
	}
	return 1, true
}

func (r *runner) isStopped() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.stopped
}

// cleanup stops the container, or removes one not kept.
func (r *runner) cleanup() {
	if r.s.Keep {
		_ = Stop(r.s.Docker, r.s.Name)
		return
	}
	_ = Remove(r.s.Docker, r.s.Name)
}

func isTerminal(f *os.File) bool {
	fi, err := f.Stat()
	return err == nil && fi.Mode()&os.ModeCharDevice != 0
}

func run(docker string, timeout time.Duration, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, docker, args...).CombinedOutput()
	return strings.TrimSpace(string(out)), err
}

// withDockerPath puts docker's folder on this process's PATH: docker
// starts the helpers beside it by name (its credential helper, when a
// build pulls an image), and an app started from the desktop has a bare
// PATH.
func withDockerPath(docker string) {
	path, err := exec.LookPath(docker)
	if err != nil || !filepath.IsAbs(path) {
		return
	}
	dir := filepath.Dir(path)
	for _, d := range filepath.SplitList(os.Getenv("PATH")) {
		if d == dir {
			return
		}
	}
	_ = os.Setenv("PATH", os.Getenv("PATH")+string(os.PathListSeparator)+dir)
}

// Stop stops container name, with what runs in it.
func Stop(docker, name string) error {
	_, err := run(docker, 30*time.Second, "stop", "-t", "1", name)
	return err
}

// Remove removes container name, running or not.
func Remove(docker, name string) error {
	_, err := run(docker, 30*time.Second, "rm", "-f", name)
	return err
}

// RemoveImage removes image tag, unless a container still uses it.
func RemoveImage(docker, tag string) error {
	_, err := run(docker, 30*time.Second, "rmi", tag)
	return err
}

// Running lists the running containers labelled label=value.
func Running(docker, label, value string) ([]string, error) {
	out, err := run(docker, 20*time.Second, "ps", "-q", "--filter", "label="+label+"="+value)
	if err != nil {
		return nil, errors.New(out)
	}
	return strings.Fields(out), nil
}

// Stopped is a container that is not running.
type Stopped struct {
	Name     string    // the container
	Session  string    // its LabelSession
	Finished time.Time // when it stopped; zero if it never ran
}

// StoppedContainers lists the stopped containers labelled label=value.
func StoppedContainers(docker, label, value string) ([]Stopped, error) {
	out, err := run(docker, 20*time.Second, "ps", "-aq", "--filter", "label="+label+"="+value,
		"--filter", "status=exited", "--filter", "status=created")
	if err != nil {
		return nil, errors.New(out)
	}
	ids := strings.Fields(out)
	if len(ids) == 0 {
		return nil, nil
	}
	args := append([]string{"container", "inspect", "-f",
		`{{.Name}}|{{index .Config.Labels "` + LabelSession + `"}}|{{.State.FinishedAt}}|{{.Created}}`}, ids...)
	out, err = run(docker, 20*time.Second, args...)
	if err != nil {
		return nil, errors.New(out)
	}
	var list []Stopped
	for _, line := range strings.Split(out, "\n") {
		f := strings.Split(strings.TrimSpace(line), "|")
		if len(f) != 4 {
			continue
		}
		c := Stopped{Name: strings.TrimPrefix(f[0], "/"), Session: f[1]}
		// One never started has no end: its making stands for it.
		for _, at := range f[2:] {
			if t, err := time.Parse(time.RFC3339Nano, at); err == nil && t.Year() > 1 {
				c.Finished = t
				break
			}
		}
		list = append(list, c)
	}
	return list, nil
}

// Check reports why Docker mode cannot be used here, or the architecture
// its containers run on, as docker names it ("amd64", "arm64").
func Check(docker string) (arch string, err error) {
	// Windows paths cannot be mounted where they are, which the sessions'
	// settings and transcripts count on.
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		return "", errors.New("Docker 모드는 Linux와 macOS 서버에서만 쓸 수 있습니다")
	}
	if _, err := exec.LookPath(docker); err != nil {
		return "", errors.New("서버에 docker가 설치되어 있지 않습니다")
	}
	out, err := run(docker, 10*time.Second, "version", "--format", "{{.Server.Os}}/{{.Server.Arch}}")
	if i := strings.LastIndexByte(out, '\n'); i >= 0 {
		out = out[i+1:]
	}
	out = strings.TrimSpace(out)
	if err != nil {
		return "", fmt.Errorf("Docker 데몬에 연결할 수 없습니다: %s", out)
	}
	kind, arch, _ := strings.Cut(out, "/")
	if kind != "linux" {
		return "", errors.New("Linux 컨테이너를 실행하는 Docker가 필요합니다")
	}
	return arch, nil
}

// ContainerName is the name of the container of session (or shell) id.
func ContainerName(id string) string { return "sailboat-" + id }

// Valid reports whether content can be a Sailfile: it must name the image
// to start from.
func Valid(content string) bool {
	for _, line := range strings.Split(content, "\n") {
		f := strings.Fields(line)
		if len(f) >= 2 && strings.EqualFold(f[0], "FROM") {
			return true
		}
	}
	return false
}
