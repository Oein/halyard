package sail

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func testSpec() Spec {
	return Spec{
		Docker: "docker", Name: "sailboat-abc", Image: "sailboat-env:p-1",
		Network: "host", Self: "/usr/local/bin/sailboat",
		Labels:  map[string]string{LabelSession: "abc", LabelData: "/data"},
		Mounts:  []Mount{{Src: "/p", Dst: "/p"}, {Src: "/usr/local/bin/sailboat", Dst: "/usr/local/bin/sailboat", ReadOnly: true}},
		RunArgs: []string{"--gpus", "all"},
		Workdir: "/p", Env: []string{"RCLD_TOKEN=secret", "TERM=xterm"}, Cmd: []string{"claude", "--resume", "x"},
	}
}

func TestCreateArgs(t *testing.T) {
	got := strings.Join(testSpec().createArgs("h1"), " ")
	want := "create --name sailboat-abc --label sailboat.spec=h1 --label sailboat.data=/data --label sailboat.session=abc" +
		" --network host -v /p:/p -v /usr/local/bin/sailboat:/usr/local/bin/sailboat:ro -w /p --gpus all" +
		" --entrypoint /usr/local/bin/sailboat sailboat-env:p-1 sail-idle"
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
}

// The command's environment goes by name: its values, the session's token
// among them, stay off the command line.
func TestExecArgs(t *testing.T) {
	args := testSpec().execArgs(true, []string{"ANTHROPIC_API_KEY"})
	got := strings.Join(args, " ")
	want := "exec -i -t -w /p -e RCLD_TOKEN -e TERM -e ANTHROPIC_API_KEY sailboat-abc claude --resume x"
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
	if slices.Contains(testSpec().execArgs(false, nil), "-t") {
		t.Fatal("a terminal asked for without one")
	}
}

// A container is made again when its Sailfile or its mounts change, and
// kept when only the command does.
func TestHash(t *testing.T) {
	s := testSpec()
	base := s.hash([]byte("FROM debian\n"))
	if s.hash([]byte("FROM debian\nRUN true\n")) == base {
		t.Fatal("a changed Sailfile hashes the same")
	}
	moved := testSpec()
	moved.Mounts[0] = Mount{Src: "/q", Dst: "/q"}
	if moved.hash([]byte("FROM debian\n")) == base {
		t.Fatal("changed mounts hash the same")
	}
	resumed := testSpec()
	resumed.Cmd, resumed.Env, resumed.Workdir = []string{"claude"}, nil, "/p/.claude/worktrees/x"
	if resumed.hash([]byte("FROM debian\n")) != base {
		t.Fatal("another command changed the hash")
	}
}

func TestPassedEnv(t *testing.T) {
	got := passedEnv([]string{"PATH=/bin", "ANTHROPIC_API_KEY=k", "CLAUDE_CODE_USE_BEDROCK=1", "HOME=/root"})
	if strings.Join(got, ",") != "ANTHROPIC_API_KEY,CLAUDE_CODE_USE_BEDROCK" {
		t.Fatalf("passed %v", got)
	}
}

func TestSpecFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "sail.json")
	if err := testSpec().Write(path); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(path)
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("spec file %v %v: it holds the session's token", fi, err)
	}
	got, err := Read(path)
	if err != nil || got.Name != "sailboat-abc" || len(got.Mounts) != 2 || !got.Mounts[1].ReadOnly {
		t.Fatalf("read %+v %v", got, err)
	}
}

func TestTemplates(t *testing.T) {
	seen := map[string]bool{}
	for _, tpl := range Templates {
		if tpl.ID == "" || tpl.Name == "" || seen[tpl.ID] {
			t.Fatalf("template %+v", tpl)
		}
		seen[tpl.ID] = true
		if !Valid(tpl.Content) {
			t.Fatalf("template %s has no FROM", tpl.ID)
		}
	}
	if !Valid(Default()) || Valid("# FROM nothing\nRUN true\n") || !Valid("from alpine\n") {
		t.Fatal("Valid")
	}
}

// With docker and the network (SAIL_TEMPLATES=1, or a list of template
// ids): every template builds. The images are removed again; the base
// images they pulled stay.
func TestTemplatesBuild(t *testing.T) {
	which := os.Getenv("SAIL_TEMPLATES")
	if which == "" {
		t.Skip("set SAIL_TEMPLATES=1 to build the templates with docker")
	}
	if _, err := Check("docker"); err != nil {
		t.Skip(err)
	}
	for _, tpl := range Templates {
		if which != "1" && !slices.Contains(strings.Split(which, ","), tpl.ID) {
			continue
		}
		t.Run(tpl.ID, func(t *testing.T) {
			dir := t.TempDir()
			file := filepath.Join(dir, FileName)
			if err := os.WriteFile(file, []byte(tpl.Content), 0o644); err != nil {
				t.Fatal(err)
			}
			tag := "sailboat-env:test-" + tpl.ID
			if out, err := run("docker", 20*time.Minute, "build", "-t", tag, "-f", file, dir); err != nil {
				t.Fatalf("%v\n%s", err, out)
			}
			defer RemoveImage("docker", tag)
			// What every environment has, and its own tool.
			check := map[string]string{"node": "node --version && pnpm --version", "python": "python3 --version && uv --version",
				"go": "go version", "rust": "cargo --version && cargo clippy --version", "java": "javac -version && mvn -version",
				"fullstack": "node --version && python3 --version && pnpm --version"}[tpl.ID]
			if check == "" {
				check = "true"
			}
			if out, err := run("docker", 2*time.Minute, "run", "--rm", tag, "sh", "-c", "git --version && rg --version && "+check); err != nil {
				t.Fatalf("%v\n%s", err, out)
			}
		})
	}
}
