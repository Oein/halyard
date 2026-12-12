package sail

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// publishers serves what the three kinds of Fetch are published as, and
// points the package at it.
func publishers(t *testing.T, files map[string][]byte) {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, ok := files[r.URL.Path]
		if !ok {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(bytes.ReplaceAll(b, []byte("{{base}}"), []byte("http://"+r.Host)))
	}))
	t.Cleanup(srv.Close)
	old := [3]string{claudeReleases, npmRegistry, sailboatReleases}
	claudeReleases, npmRegistry, sailboatReleases = srv.URL+"/claude", srv.URL+"/npm", srv.URL+"/sailboat"
	t.Cleanup(func() { claudeReleases, npmRegistry, sailboatReleases = old[0], old[1], old[2] })
}

func sha256hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func TestFetchClaude(t *testing.T) {
	exe := []byte("\x7fELF the linux claude")
	manifest := func(sum string) []byte {
		return []byte(fmt.Sprintf(`{"version":"1.2.3","platforms":{"linux-arm64":{"binary":"claude","checksum":%q,"size":%d},"darwin-arm64":{"checksum":"00","size":1}}}`, sum, len(exe)))
	}
	files := map[string][]byte{
		"/claude/1.2.3/manifest.json":      manifest(sha256hex(exe)),
		"/claude/1.2.3/linux-arm64/claude": exe,
	}
	publishers(t, files)
	f := Fetch{Kind: FetchClaude, Version: "1.2.3", Arch: "arm64", Dst: filepath.Join(t.TempDir(), "claude-1.2.3", "claude")}
	if f.present() {
		t.Fatal("present before it was fetched")
	}
	if err := f.fetch(context.Background(), io.Discard); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(f.Dst)
	if err != nil || !bytes.Equal(got, exe) {
		t.Fatalf("fetched %q, %v", got, err)
	}
	if fi, _ := os.Stat(f.Dst); fi.Mode()&0o111 == 0 {
		t.Fatalf("not executable: %v", fi.Mode())
	}
	if !f.present() {
		t.Fatal("not present once fetched")
	}

	// What does not match its publisher's sum is not kept.
	files["/claude/1.2.3/manifest.json"] = manifest(sha256hex([]byte("another")))
	bad := f
	bad.Dst = filepath.Join(t.TempDir(), "claude")
	if err := bad.fetch(context.Background(), io.Discard); err == nil || !strings.Contains(err.Error(), "체크섬") {
		t.Fatalf("a wrong checksum: %v", err)
	}
	if entries, _ := os.ReadDir(filepath.Dir(bad.Dst)); len(entries) != 0 {
		t.Fatalf("left behind: %v", entries)
	}
	// An architecture nothing is published for.
	bad.Arch = "riscv64"
	if err := bad.fetch(context.Background(), io.Discard); err == nil {
		t.Fatal("fetched for riscv64")
	}
}

func TestFetchSailboat(t *testing.T) {
	exe := []byte("\x7fELF sailboat for linux")
	publishers(t, map[string][]byte{
		"/sailboat/v1.0.0/SHA256SUMS":           []byte(sha256hex([]byte("apk")) + "  Halyard-1.0.0.apk\n" + sha256hex(exe) + "  sailboat-linux-amd64\n"),
		"/sailboat/v1.0.0/sailboat-linux-amd64": exe,
	})
	f := Fetch{Kind: FetchSailboat, Version: "v1.0.0", Arch: "amd64", Dst: filepath.Join(t.TempDir(), "sailboat-linux-amd64-v1.0.0")}
	if err := f.fetch(context.Background(), io.Discard); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(f.Dst); !bytes.Equal(got, exe) {
		t.Fatalf("fetched %q", got)
	}
	// A release without it.
	f.Arch, f.Dst = "arm64", filepath.Join(t.TempDir(), "x")
	if err := f.fetch(context.Background(), io.Discard); err == nil {
		t.Fatal("fetched what the release does not have")
	}
}

func TestFetchCodex(t *testing.T) {
	var tgz bytes.Buffer
	gz := gzip.NewWriter(&tgz)
	tw := tar.NewWriter(gz)
	add := func(name, content string, mode int64) {
		_ = tw.WriteHeader(&tar.Header{Name: name, Mode: mode, Size: int64(len(content)), Typeflag: tar.TypeReg})
		_, _ = tw.Write([]byte(content))
	}
	add("package/package.json", "{}", 0o644)
	add("package/vendor/aarch64-unknown-linux-musl/bin/codex", "\x7fELF codex", 0o755)
	add("package/vendor/aarch64-unknown-linux-musl/codex-path/rg", "rg", 0o755)
	add("package/vendor/aarch64-unknown-linux-musl/codex-resources/bwrap", "bwrap", 0o755)
	add("package/vendor/aarch64-unknown-linux-musl/codex-resources/voice/lib/libbig.so", "big", 0o644)
	_ = tw.Close()
	_ = gz.Close()
	sum := sha512.Sum512(tgz.Bytes())
	publishers(t, map[string][]byte{
		"/npm/@openai/codex/0.9.0-linux-arm64": []byte(`{"dist":{"tarball":"{{base}}/npm/codex.tgz","integrity":"sha512-` + base64.StdEncoding.EncodeToString(sum[:]) + `"}}`),
		"/npm/codex.tgz":                       tgz.Bytes(),
	})
	f := Fetch{Kind: FetchCodex, Version: "0.9.0", Arch: "arm64", Dst: filepath.Join(t.TempDir(), "codex-0.9.0-linux-arm64")}
	if err := f.fetch(context.Background(), io.Discard); err != nil {
		t.Fatal(err)
	}
	exe, folder := CodexExe(f.Dst, "arm64")
	if fi, err := os.Stat(exe); err != nil || fi.Mode()&0o111 == 0 {
		t.Fatalf("the executable: %v", err)
	}
	for name, want := range map[string]bool{"codex-path/rg": true, "codex-resources/bwrap": true, "codex-resources/voice": false} {
		if _, err := os.Stat(filepath.Join(folder, name)); (err == nil) != want {
			t.Errorf("%s: there %v, want %v", name, err == nil, want)
		}
	}
	if !f.present() {
		t.Fatal("not present once fetched")
	}
	if left, _ := filepath.Glob(f.Dst + ".*"); len(left) != 0 {
		t.Fatalf("left behind: %v", left)
	}
}
