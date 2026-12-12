package e2e

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/client"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
)

// dockerImage is what the test's Sailfile starts from. The test runs only
// where it is already there: it must not need the network.
const dockerImage = "debian:stable-slim"

func needDocker(t *testing.T) {
	t.Helper()
	arch, err := sail.Check("docker")
	if err != nil {
		t.Skip("no docker: ", err)
	}
	if runtime.GOOS != "linux" && linuxSelf(arch) == "" {
		t.Skip("containers are Linux: build this test for linux/" + arch + " as sailboat-linux-" + arch + " beside it")
	}
	if exec.Command("docker", "image", "inspect", dockerImage).Run() != nil {
		t.Skip("docker has no " + dockerImage + " image")
	}
}

// settled waits until session id's agent is up in its container and idle.
// It asks rather than listens: an idle from before a restart may still be
// on its way.
func settled(t *testing.T, c *client.Client, id string) {
	t.Helper()
	deadline := time.Now().Add(60 * time.Second)
	for {
		got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: id})
		if got.State == proto.StateIdle && got.Preparing == "" {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the session is %q (preparing %q), not idle", got.State, got.Preparing)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func containerState(id string) string {
	out, err := exec.Command("docker", "container", "inspect", "-f", "{{.State.Status}}", sail.ContainerName(id)).Output()
	if err != nil {
		return "none"
	}
	return strings.TrimSpace(string(out))
}

func awaitContainer(t *testing.T, id, state string) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); ; time.Sleep(200 * time.Millisecond) {
		got := containerState(id)
		if got == state {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("container of %s is %s, want %s", id, got, state)
		}
	}
}

// Docker mode: a project needs a Sailfile before it gets a session; the
// session then runs in a container of its own, with hooks, transcript and
// attachments working as on the machine, and keeps the container until it
// is deleted.
func TestDockerSession(t *testing.T) {
	needDocker(t)
	e := start(t)
	// The fake claude is this test binary, told by its environment.
	e.fakeInDocker()
	c, _ := e.pair("laptop")

	info := call[proto.ServerInfo](t, c, "server.info", nil)
	if info.DockerMode || info.DockerProblem != "" || !info.Sailfiles {
		t.Fatalf("server info %+v", info)
	}
	info = call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: true})
	if !info.DockerMode {
		t.Fatal("Docker mode did not turn on")
	}

	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	var pe *proto.Error
	err := c.Call(ctx, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first"}, nil)
	if !errors.As(err, &pe) || pe.Code != proto.ErrSailfileMissing {
		t.Fatalf("creating a session without a Sailfile: %v", err)
	}
	if got := call[[]proto.SessionInfo](t, c, "session.list", proto.SessionListParams{ProjectID: p.ID}); len(got) != 0 {
		t.Fatalf("the refused session was kept: %+v", got)
	}

	templates := call[[]proto.SailTemplate](t, c, "sailfile.templates", nil)
	if len(templates) == 0 || !sail.Valid(templates[0].Content) {
		t.Fatalf("templates %+v", templates)
	}
	if err := c.Call(ctx, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "RUN true"}, nil); err == nil {
		t.Fatal("a Sailfile without FROM was accepted")
	}
	call[proto.Sailfile](t, c, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "FROM " + dockerImage + "\nRUN touch /made-by-sailfile"})
	if sf := call[proto.Sailfile](t, c, "sailfile.get", proto.SailfileGetParams{ProjectID: p.ID}); !sf.Exists || !strings.Contains(sf.Content, dockerImage) {
		t.Fatalf("sailfile %+v", sf)
	}

	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first"})
	if !s.Docker {
		t.Fatalf("session %+v is not a Docker one", s)
	}
	t.Cleanup(func() { _ = sail.Remove("docker", sail.ContainerName(s.ID)) })
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	awaitFor(t, c, "the first prompt's reply", 90*time.Second, eventKind(s.ID, proto.KindAssistantText, "echo: first"))
	awaitContainer(t, s.ID, "running")
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); got.Preparing != "" {
		t.Fatalf("still preparing: %+v", got)
	}

	// What is installed in the container stays through a stop and a resume.
	if out, err := exec.Command("docker", "exec", sail.ContainerName(s.ID), "sh", "-c", "test -f /made-by-sailfile && touch /installed-later").CombinedOutput(); err != nil {
		t.Fatalf("in the container: %v: %s", err, out)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	settled(t, c, s.ID)
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "second"})
	await(t, c, "the second reply", eventKind(s.ID, proto.KindAssistantText, "echo: second"))
	if out, err := exec.Command("docker", "exec", sail.ContainerName(s.ID), "test", "-f", "/installed-later").CombinedOutput(); err != nil {
		t.Fatalf("the container was made again: %v: %s", err, out)
	}

	// Stopped past the owner's limit, the container is removed; the session
	// stays, and starts again in a new one from the Sailfile.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
	if got := call[proto.ServerInfo](t, c, "server.setContainerRetention", proto.ServerSetContainerRetentionParams{Minutes: 60}); got.ContainerRetentionMinutes != 60 {
		t.Fatalf("retention %+v", got)
	}
	e.mgr.RemoveIdleContainers(time.Now().Add(30 * time.Minute))
	if got := containerState(s.ID); got != "exited" {
		t.Fatalf("removed before its time: %s", got)
	}
	e.mgr.RemoveIdleContainers(time.Now().Add(2 * time.Hour))
	awaitContainer(t, s.ID, "none")
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	await(t, c, "idle in the new container", stateIs(s.ID, proto.StateIdle))
	awaitContainer(t, s.ID, "running")
	if out, err := exec.Command("docker", "exec", sail.ContainerName(s.ID), "sh", "-c", "test -f /made-by-sailfile && ! test -f /installed-later").CombinedOutput(); err != nil {
		t.Fatalf("the new container: %v: %s", err, out)
	}

	// A shell of the project runs in its image too.
	sh := call[proto.ShellInfo](t, c, "shell.open", proto.ShellOpenParams{ProjectID: p.ID})
	id := "shell:" + sh.ID
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: id, Cols: 80, Rows: 24})
	var seen strings.Builder
	typed := false
	awaitFor(t, c, "the shell in the container", 60*time.Second, func(p client.Push) bool {
		if p.Event != proto.PushTerminalData {
			return false
		}
		var d proto.TerminalData
		_ = json.Unmarshal(p.Data, &d)
		if d.SessionID != id {
			return false
		}
		seen.Write(d.Data)
		if !typed && strings.Contains(seen.String(), "컨테이너를 시작합니다") {
			typed = true
			go func() {
				time.Sleep(time.Second)
				_ = c.Call(context.Background(), "terminal.input", proto.TerminalInputParams{ID: id, Data: []byte("ls /made-by-sailfile && echo in-$(basename $PWD)-ok\r")}, nil)
			}()
		}
		return strings.Contains(seen.String(), "in-repo-ok")
	})
	call[struct{}](t, c, "shell.close", proto.IDParams{ID: sh.ID})
	awaitContainer(t, "shell-"+sh.ID, "none")

	// Turned off, the mode leaves the session its container; deleting the
	// session takes it away.
	call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: false})
	host := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Lazy: true})
	if host.Docker {
		t.Fatal("a session made with the mode off is a Docker one")
	}
	call[struct{}](t, c, "session.delete", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "none")
	// Removing the project takes its image, and leaves its Sailfile.
	image := "sailboat-env:p-" + p.ID
	if exec.Command("docker", "image", "inspect", image).Run() != nil {
		t.Fatalf("no image %s", image)
	}
	call[struct{}](t, c, "project.remove", proto.IDParams{ID: p.ID})
	for deadline := time.Now().Add(15 * time.Second); exec.Command("docker", "image", "inspect", image).Run() == nil; time.Sleep(200 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("image %s is still there", image)
		}
	}
	if _, err := os.Stat(filepath.Join(dir, sail.FileName)); err != nil {
		t.Fatal(err)
	}
}

// With the real Claude Code (REAL_CLAUDE=1, signed in): it starts in a
// Docker mode session's container signed in as on the machine, and its
// hooks and statusline reach sailboat from there. Nothing is sent to it.
func TestRealDockerSession(t *testing.T) {
	if os.Getenv("REAL_CLAUDE") == "" {
		t.Skip("set REAL_CLAUDE=1 to run Claude Code for real")
	}
	real, err := exec.LookPath("claude")
	if err != nil {
		t.Skip("no claude on PATH")
	}
	needDocker(t)
	e := start(t)
	// The real one, with the owner's sign-in.
	e.cfg.ClaudePath = real
	t.Setenv("FAKE_CLAUDE", "")
	os.Unsetenv("CLAUDE_CONFIG_DIR")
	if os.Getenv("SAIL_FOREIGN") != "" || runtime.GOOS != "linux" {
		// As on macOS: the Linux build is fetched (some hundred MB).
		e.foreign(true)
	}
	c, _ := e.pair("desk")
	call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: true})
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	call[proto.Sailfile](t, c, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "FROM " + dockerImage})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	t.Cleanup(func() {
		_ = sail.Remove("docker", sail.ContainerName(s.ID))
		_ = sail.RemoveImage("docker", "sailboat-env:p-"+p.ID)
	})
	// Its terminal, to show should it not come up.
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: s.ID, Cols: 100, Rows: 30})
	var screen strings.Builder
	t.Cleanup(func() {
		if t.Failed() {
			out := screen.String()
			t.Logf("the end of the session's terminal:\n%q", out[max(0, len(out)-3000):])
		}
	})
	awaitFor(t, c, "its statusline", 300*time.Second, func(p client.Push) bool {
		if p.Event == proto.PushTerminalData {
			var d proto.TerminalData
			_ = json.Unmarshal(p.Data, &d)
			screen.Write(d.Data)
		}
		var i proto.SessionInfo
		_ = json.Unmarshal(p.Data, &i)
		return p.Event == proto.PushSessionState && i.ID == s.ID && len(i.Status) > 0 && i.State == proto.StateIdle
	})
	awaitContainer(t, s.ID, "running")
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
}

// With the real Codex (REAL_AGENTS=codex, signed in): it starts in a
// Docker mode session's container, from this machine's executable and
// folder, and its own sandbox works there. Nothing is sent to it.
func TestRealDockerCodex(t *testing.T) {
	if !strings.Contains(os.Getenv("REAL_AGENTS"), "codex") {
		t.Skip("set REAL_AGENTS=codex to run Codex for real")
	}
	needDocker(t)
	e := start(t)
	if os.Getenv("SAIL_FOREIGN") != "" || runtime.GOOS != "linux" {
		// As on macOS: the Linux build is fetched (some hundred MB).
		e.foreign(true)
	}
	c, _ := e.pair("desk")
	call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: true})
	dir := t.TempDir()
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir})
	call[proto.Sailfile](t, c, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "FROM " + dockerImage})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "codex"})
	if !s.Docker || s.Agent != "codex" {
		t.Fatalf("session %+v", s)
	}
	t.Cleanup(func() {
		_ = sail.Remove("docker", sail.ContainerName(s.ID))
		_ = sail.RemoveImage("docker", "sailboat-env:p-"+p.ID)
	})
	// Its terminal, to show should it not come up.
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: s.ID, Cols: 100, Rows: 30})
	var screen strings.Builder
	t.Cleanup(func() {
		if t.Failed() {
			out := screen.String()
			t.Logf("the end of the session's terminal:\n%q", out[max(0, len(out)-1500):])
		}
	})
	idle := stateIs(s.ID, proto.StateIdle)
	awaitFor(t, c, "idle", 90*time.Second, func(p client.Push) bool {
		if p.Event == proto.PushTerminalData {
			var d proto.TerminalData
			_ = json.Unmarshal(p.Data, &d)
			screen.Write(d.Data)
		}
		return idle(p)
	})
	awaitContainer(t, s.ID, "running")
	name := sail.ContainerName(s.ID)
	out, err := exec.Command("docker", "exec", name, "sh", "-c", `for p in /proc/[0-9]*; do tr '\0' ' ' < $p/cmdline; echo; done`).CombinedOutput()
	if err != nil || !strings.Contains(string(out), "/bin/codex") {
		t.Fatalf("no codex in the container: %v\n%s", err, out)
	}
	// Its sandbox, as Codex runs a command: the folder writable, the rest not.
	var exe string
	for _, f := range strings.Fields(string(out)) {
		if strings.HasSuffix(f, "/bin/codex") {
			exe = f
			break
		}
	}
	out, err = exec.Command("docker", "exec", "-w", dir, "-e", "CODEX_HOME="+os.Getenv("HOME")+"/.codex", name, exe, "sandbox", "--", "sh", "-c", "echo sandbox-ok").CombinedOutput()
	if err != nil || !strings.Contains(string(out), "sandbox-ok") {
		t.Fatalf("Codex's sandbox in the container: %v\n%s", err, out)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
}

// fakeAgent puts a script named as the agent "aider" on PATH: it prompts,
// and answers each line typed.
func fakeAgent(t *testing.T) string {
	t.Helper()
	bin := t.TempDir()
	script := "#!/bin/sh\nprintf 'fake agent ready\\r\\n> '\n" +
		"while IFS= read -r line; do printf '\\r\\nworking on %s (esc to interrupt)\\r\\n' \"$line\"; sleep 1; " +
		"printf '\\033[2J\\033[Hdone: %s\\r\\n> ' \"$line\"; done\n"
	path := filepath.Join(bin, "aider")
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	return path
}

// Docker mode is for any agent: one sailboat knows only by its command
// runs in the container by that name, from the image.
func TestDockerOtherAgent(t *testing.T) {
	needDocker(t)
	agent := fakeAgent(t)
	e := start(t)
	// The image "has" the agent: its script, where the image's PATH finds it.
	e.cfg.Docker.RunArgs = []string{"-v", agent + ":/usr/local/bin/aider:ro"}
	c, _ := e.pair("desk")
	call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: true})
	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	call[proto.Sailfile](t, c, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "FROM " + dockerImage})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Agent: "aider"})
	if !s.Docker || s.Agent != "aider" {
		t.Fatalf("session %+v", s)
	}
	t.Cleanup(func() {
		_ = sail.Remove("docker", sail.ContainerName(s.ID))
		_ = sail.RemoveImage("docker", "sailboat-env:p-"+p.ID)
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	awaitFor(t, c, "idle", 60*time.Second, stateIs(s.ID, proto.StateIdle))
	awaitContainer(t, s.ID, "running")
	if got := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); got.Preparing != "" {
		t.Fatalf("still preparing: %+v", got)
	}
	// The prompt reaches the agent in the container, not the image's build.
	call[struct{}](t, c, "terminal.attach", proto.TerminalAttachParams{ID: s.ID, Cols: 80, Rows: 24})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "hello there"})
	var seen strings.Builder
	await(t, c, "the agent's answer", func(p client.Push) bool {
		if p.Event != proto.PushTerminalData {
			return false
		}
		var d proto.TerminalData
		_ = json.Unmarshal(p.Data, &d)
		seen.Write(d.Data)
		return strings.Contains(seen.String(), "done: hello there")
	})
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
}

// A server without Claude Code: a session that names no agent gets the
// first one installed, not an error about claude.
func TestDefaultAgentWithoutClaude(t *testing.T) {
	fakeAgent(t)
	e := start(t)
	e.cfg.ClaudePath = filepath.Join(t.TempDir(), "no-claude-here")
	c, _ := e.pair("desk")
	for _, a := range call[[]proto.CodingAgent](t, c, "agent.list", nil) {
		if a.ID == "claude" && a.Installed {
			t.Fatal("claude passes for installed")
		}
	}
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{})
	if s.Agent == "" || s.Agent == "claude" {
		t.Fatalf("the session's agent is %q", s.Agent)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
}

// foreign has e's sessions reach sailboat as they do on a machine that is
// not Linux (macOS): hooks over TCP rather than a mounted socket and, with
// agents, Linux builds of the agents fetched rather than this machine's
// executables mounted. Here the containers share the machine's network,
// so the port is the loopback's.
func (e *env) foreign(agents bool) {
	if runtime.GOOS == "linux" {
		e.cfg.Docker.Network, e.cfg.Docker.HookHost = "host", "127.0.0.1"
	}
	e.mgr.SetForeign(e.hookPort, agents)
}

// linuxSelf is this test built for Linux, beside it under the name of the
// sailboat that runs in containers off Linux (which it stands for there,
// as this one does here), or "".
func linuxSelf(arch string) string {
	self, err := os.Executable()
	if err != nil {
		return ""
	}
	path := filepath.Join(filepath.Dir(self), "sailboat-linux-"+arch)
	if _, err := os.Stat(path); err != nil {
		return ""
	}
	return path
}

// fakeInDocker has e's Docker mode sessions run the fake claude: this
// test binary, told by its environment. Off Linux it cannot run in a
// container: its Linux build is the image's "claude" there.
func (e *env) fakeInDocker() {
	e.cfg.Docker.RunArgs = []string{"-e", "FAKE_CLAUDE=1", "-e", "FAKE_TRUST=1"}
	if runtime.GOOS != "linux" {
		arch, _ := sail.Check("docker")
		e.cfg.Docker.RunArgs = append(e.cfg.Docker.RunArgs, "-v", linuxSelf(arch)+":/usr/local/bin/claude:ro")
	}
}

// A session in a container that cannot share the machine's sockets (Docker
// on macOS): its hooks, its status and the port it shares come over TCP.
func TestDockerOverTCP(t *testing.T) {
	needDocker(t)
	e := start(t)
	e.fakeInDocker()
	e.foreign(false)
	c, _ := e.pair("laptop")
	call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: true})
	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	call[proto.Sailfile](t, c, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "FROM " + dockerImage})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first"})
	t.Cleanup(func() {
		_ = sail.Remove("docker", sail.ContainerName(s.ID))
		_ = sail.RemoveImage("docker", "sailboat-env:p-"+p.ID)
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	// The reply is read from the transcript; idle is what its hooks say.
	awaitFor(t, c, "the first prompt's reply", 90*time.Second, eventKind(s.ID, proto.KindAssistantText, "echo: first"))
	// Running, then idle again: the Stop hook, which may have come first.
	settled(t, c, s.ID)
	// A permission request is a hook that waits for its answer.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "needs perm"})
	push := awaitFor(t, c, "the permission request", 30*time.Second, func(p client.Push) bool { return p.Event == proto.PushPermission })
	var req proto.PermissionRequest
	_ = json.Unmarshal(push.Data, &req)
	if req.ToolName != "Bash" {
		t.Fatalf("request %+v", req)
	}
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: req.RequestID, Behavior: "deny", Message: "no thanks"})
	awaitFor(t, c, "the denied result", 30*time.Second, func(p client.Push) bool {
		var se proto.SessionEvent
		_ = json.Unmarshal(p.Data, &se)
		for _, ev := range se.Events {
			if ev.Kind == proto.KindToolResult && ev.IsError && ev.Text == "no thanks" {
				return true
			}
		}
		return false
	})
	out, err := exec.Command("docker", "container", "inspect", "-f", "{{range .Mounts}}{{.Source}}\n{{end}}", sail.ContainerName(s.ID)).Output()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(out), filepath.Dir(e.cfg.HookSocketPath())) {
		t.Fatalf("the hook socket's folder is mounted:\n%s", out)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
}

// A container on a network of its own (docker's default; all there is on
// macOS) keeps its ports to itself: the app's port forwarding reaches a
// server in it through the container.
func TestDockerPorts(t *testing.T) {
	needDocker(t)
	e := start(t)
	e.fakeInDocker()
	e.cfg.Docker.Network = "bridge"
	c, _ := e.pair("laptop")
	call[proto.ServerInfo](t, c, "server.setDockerMode", proto.ServerSetDockerModeParams{Enabled: true})
	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	call[proto.Sailfile](t, c, "sailfile.put", proto.SailfilePutParams{ProjectID: p.ID, Content: "FROM " + dockerImage})
	s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{ProjectID: p.ID, Prompt: "first"})
	name := sail.ContainerName(s.ID)
	t.Cleanup(func() {
		_ = sail.Remove("docker", name)
		_ = sail.RemoveImage("docker", "sailboat-env:p-"+p.ID)
	})
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: s.ID})
	awaitFor(t, c, "the first prompt's reply", 90*time.Second, eventKind(s.ID, proto.KindAssistantText, "echo: first"))

	// A server in the container, on its loopback: it answers one line with
	// more than one chunk's worth, then hangs up. (The probe below hangs up
	// on it first.)
	const port = 18765
	server := `$SIG{PIPE}="IGNORE"; $s=IO::Socket::INET->new(Listen=>5,LocalAddr=>"127.0.0.1",LocalPort=>` + strconv.Itoa(port) + `,ReuseAddr=>1) or die; while($c=$s->accept){$l=<$c>; print $c "pong:$l", "x" x 200000; close $c}`
	if out, err := exec.Command("docker", "exec", "-d", name, "perl", "-MIO::Socket::INET", "-e", server).CombinedOutput(); err != nil {
		t.Skipf("no perl in the image to serve with: %v %s", err, out)
	}
	deadline := time.Now().Add(10 * time.Second)
	self, _ := os.Executable()
	for !sail.Listening("docker", name, self, port) {
		if time.Now().After(deadline) {
			t.Fatal("the server in the container never listened")
		}
		time.Sleep(200 * time.Millisecond)
	}
	if conn, err := net.DialTimeout("tcp", "127.0.0.1:"+strconv.Itoa(port), time.Second); err == nil {
		conn.Close()
		t.Fatal("the container's port is the machine's too: nothing to test")
	}

	open := call[proto.PortOpenResult](t, c, "port.open", proto.PortOpenParams{Port: port})
	call[struct{}](t, c, "port.write", proto.PortWriteParams{Stream: open.Stream, Data: []byte("ping\n")})
	var got []byte
	awaitFor(t, c, "the whole answer, then close", 30*time.Second, func(p client.Push) bool {
		switch p.Event {
		case proto.PushPortData:
			var d proto.PortData
			_ = json.Unmarshal(p.Data, &d)
			if d.Stream == open.Stream {
				got = append(got, d.Data...)
			}
		case proto.PushPortClosed:
			return true
		}
		return false
	})
	if !strings.HasPrefix(string(got), "pong:ping\n") || len(got) != len("pong:ping\n")+200000 {
		t.Fatalf("got %d bytes: %.40q", len(got), got)
	}

	// Nothing listens on the next port, there or here.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	var pe *proto.Error
	if err := c.Call(ctx, "port.open", proto.PortOpenParams{Port: port + 1}, nil); !errors.As(err, &pe) || pe.Code != proto.ErrNotFound {
		t.Fatalf("opening a port nothing listens on: %v", err)
	}
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	awaitContainer(t, s.ID, "exited")
}
