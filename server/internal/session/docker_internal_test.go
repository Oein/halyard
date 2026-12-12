package session

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/config"
)

// The agents fetched for versions the machine has moved on from go: the
// newest of each stays, with this release's sailboat.
func TestPruneFetched(t *testing.T) {
	t.Setenv("RCLD_CONFIG_DIR", filepath.Join(t.TempDir(), "cfg"))
	t.Setenv("RCLD_DATA_DIR", filepath.Join(t.TempDir(), "data"))
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	m := &Manager{cfg: cfg, Version: "v1.2.0"}
	dir := m.fetchedDir()
	at := time.Now().Add(-time.Hour)
	for i, name := range []string{"claude-2.0.0-linux-arm64", "claude-2.1.0-linux-arm64", "codex-0.9.0-linux-arm64", "codex-0.8.0-linux-arm64.part"} {
		if err := os.MkdirAll(filepath.Join(dir, name), 0o755); err != nil {
			t.Fatal(err)
		}
		when := at.Add(time.Duration(i) * time.Minute)
		_ = os.Chtimes(filepath.Join(dir, name), when, when)
	}
	for _, name := range []string{"sailboat-linux-arm64", "sailboat-linux-arm64-v1.1.0", "sailboat-linux-arm64-v1.2.0"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("x"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	m.pruneFetched()
	for name, want := range map[string]bool{
		"claude-2.0.0-linux-arm64": false, "claude-2.1.0-linux-arm64": true, "codex-0.9.0-linux-arm64": true,
		"codex-0.8.0-linux-arm64.part": true, // a download under way
		"sailboat-linux-arm64":         true, "sailboat-linux-arm64-v1.1.0": false, "sailboat-linux-arm64-v1.2.0": true,
	} {
		if _, err := os.Stat(filepath.Join(dir, name)); (err == nil) != want {
			t.Errorf("%s: there %v, want %v", name, err == nil, want)
		}
	}
}

// The sailboat that runs in containers: this one on Linux; elsewhere the
// Linux build beside it, copied where docker can mount it, or this
// release's to fetch.
func TestHelperFor(t *testing.T) {
	app, data := t.TempDir(), filepath.Join(t.TempDir(), "docker")
	self := filepath.Join(app, "sailboat-darwin-arm64")
	if got, fetch, err := helperFor("linux", self, data, "v1.0.0", "amd64"); got != self || fetch != nil || err != nil {
		t.Fatalf("on Linux: %q %v %v", got, fetch, err)
	}

	// Nothing beside it: this release's is fetched; a build that is no
	// release has none.
	got, fetch, err := helperFor("darwin", self, data, "v1.0.0", "arm64")
	if err != nil || fetch == nil || fetch.Dst != got || fetch.Version != "v1.0.0" || fetch.Arch != "arm64" || filepath.Dir(got) != data {
		t.Fatalf("to fetch: %q %+v %v", got, fetch, err)
	}
	if _, _, err := helperFor("darwin", self, data, "v1.0.0-3-gabcdef-dirty", "arm64"); err == nil {
		t.Fatal("a development build found a release to fetch")
	}
	if _, _, err := helperFor("darwin", self, data, "v1.0.0", "riscv64"); err == nil {
		t.Fatal("riscv64 passed")
	}

	// Shipped beside it (the desktop app): copied, and again when the app
	// is updated.
	bundled := filepath.Join(app, "sailboat-linux-arm64")
	write := func(content string, at time.Time) {
		if err := os.WriteFile(bundled, []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
		_ = os.Chtimes(bundled, at, at)
	}
	write("\x7fELF one", time.Now().Add(-time.Hour))
	got, fetch, err = helperFor("darwin", self, data, "dev", "arm64")
	if err != nil || fetch != nil || got != filepath.Join(data, "sailboat-linux-arm64") {
		t.Fatalf("bundled: %q %+v %v", got, fetch, err)
	}
	if b, _ := os.ReadFile(got); string(b) != "\x7fELF one" {
		t.Fatalf("copied %q", b)
	}
	if fi, _ := os.Stat(got); fi.Mode()&0o111 == 0 {
		t.Fatal("the copy is not executable")
	}
	write("\x7fELF two, updated", time.Now())
	if _, _, err := helperFor("darwin", self, data, "dev", "arm64"); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(got); string(b) != "\x7fELF two, updated" {
		t.Fatalf("after the update: %q", b)
	}
}
