package sail

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Containers are Linux. On a Linux machine the executables a session
// needs there are the machine's own, mounted. On any other (macOS, where
// docker runs a Linux virtual machine) they are of no use in a container:
// their Linux builds are fetched instead, once per version, from where
// each is published, and kept in sailboat's data folder.

// Kinds of Fetch.
const (
	FetchClaude   = "claude"   // Claude Code, from its releases
	FetchCodex    = "codex"    // Codex, from its npm package
	FetchSailboat = "sailboat" // sailboat itself, from its GitHub release
)

// Fetch is one thing to have before the container starts.
type Fetch struct {
	Kind    string `json:"kind"`
	Version string `json:"version"`
	Arch    string `json:"arch"` // the containers' architecture, as docker names it
	// Dst is where it goes: a file, or for Codex the folder holding its
	// executable and the tools beside it. There already, nothing is fetched.
	Dst string `json:"dst"`
}

// Where the Linux builds are published. Variables for the tests.
var (
	claudeReleases   = "https://downloads.claude.ai/claude-code-releases"
	npmRegistry      = "https://registry.npmjs.org"
	sailboatReleases = "https://github.com/Oein/halyard/releases/download"
)

// Arches are the architectures containers run on that all three are
// published for, by docker's name, with each one's own name for it.
var arches = map[string]struct{ node, rust string }{
	"amd64": {"x64", "x86_64"},
	"arm64": {"arm64", "aarch64"},
}

// KnownArch reports whether arch is one Fetch can serve.
func KnownArch(arch string) bool {
	_, ok := arches[arch]
	return ok
}

// CodexExe is the Codex executable inside the folder a FetchCodex fills,
// with the folder to mount for it (the tools Codex looks for are beside
// it there).
func CodexExe(dst, arch string) (exe, folder string) {
	folder = filepath.Join(dst, arches[arch].rust+"-unknown-linux-musl")
	return filepath.Join(folder, "bin", "codex"), folder
}

func (f Fetch) label() string {
	switch f.Kind {
	case FetchClaude:
		return "Claude Code " + f.Version
	case FetchCodex:
		return "Codex " + f.Version
	}
	return "sailboat " + f.Version
}

// present reports whether f is already there.
func (f Fetch) present() bool {
	path := f.Dst
	if f.Kind == FetchCodex {
		path, _ = CodexExe(f.Dst, f.Arch)
	}
	fi, err := os.Stat(path)
	return err == nil && fi.Mode().IsRegular() && fi.Size() > 0
}

// fetch downloads f to its Dst, checked against the sum its publisher
// gives, writing its progress to out.
func (f Fetch) fetch(ctx context.Context, out io.Writer) error {
	if !KnownArch(f.Arch) {
		return fmt.Errorf("%s 아키텍처용 실행 파일은 받을 수 없습니다", f.Arch)
	}
	if err := os.MkdirAll(filepath.Dir(f.Dst), 0o755); err != nil {
		return err
	}
	switch f.Kind {
	case FetchClaude:
		return f.claude(ctx, out)
	case FetchCodex:
		return f.codex(ctx, out)
	case FetchSailboat:
		return f.sailboat(ctx, out)
	}
	return fmt.Errorf("unknown fetch %q", f.Kind)
}

func (f Fetch) claude(ctx context.Context, out io.Writer) error {
	platform := "linux-" + arches[f.Arch].node
	var manifest struct {
		Platforms map[string]struct {
			Checksum string `json:"checksum"`
			Size     int64  `json:"size"`
		} `json:"platforms"`
	}
	base := claudeReleases + "/" + f.Version
	if err := getJSON(ctx, base+"/manifest.json", &manifest); err != nil {
		return err
	}
	p, ok := manifest.Platforms[platform]
	if !ok || len(p.Checksum) != 64 {
		return fmt.Errorf("Claude Code %s에 %s용 실행 파일이 없습니다", f.Version, platform)
	}
	return downloadFile(ctx, out, base+"/"+platform+"/claude", f.Dst, "sha256:"+p.Checksum, p.Size)
}

func (f Fetch) sailboat(ctx context.Context, out io.Writer) error {
	name := "sailboat-linux-" + f.Arch
	base := sailboatReleases + "/" + f.Version
	sums, err := getText(ctx, base+"/SHA256SUMS")
	if err != nil {
		return err
	}
	sum := ""
	for _, line := range strings.Split(sums, "\n") {
		if fields := strings.Fields(line); len(fields) == 2 && strings.TrimPrefix(fields[1], "*") == name {
			sum = fields[0]
		}
	}
	if len(sum) != 64 {
		return fmt.Errorf("sailboat %s 릴리즈에 %s가 없습니다", f.Version, name)
	}
	return downloadFile(ctx, out, base+"/"+name, f.Dst, "sha256:"+sum, 0)
}

func (f Fetch) codex(ctx context.Context, out io.Writer) error {
	// The npm package's build for one platform is a version of its own.
	var meta struct {
		Dist struct {
			Tarball   string `json:"tarball"`
			Integrity string `json:"integrity"`
		} `json:"dist"`
	}
	if err := getJSON(ctx, npmRegistry+"/@openai/codex/"+f.Version+"-linux-"+arches[f.Arch].node, &meta); err != nil {
		return err
	}
	if meta.Dist.Tarball == "" || !strings.HasPrefix(meta.Dist.Integrity, "sha512-") {
		return fmt.Errorf("Codex %s의 Linux용 패키지를 찾지 못했습니다", f.Version)
	}
	tgz := f.Dst + ".tgz.part"
	defer os.Remove(tgz)
	if err := downloadFile(ctx, out, meta.Dist.Tarball, tgz, meta.Dist.Integrity, 0); err != nil {
		return err
	}
	tmp := f.Dst + ".part"
	_ = os.RemoveAll(tmp)
	defer os.RemoveAll(tmp)
	if err := untar(tgz, tmp); err != nil {
		return err
	}
	_ = os.RemoveAll(f.Dst)
	return os.Rename(tmp, f.Dst)
}

// untar unpacks what the Codex package ships under package/vendor into
// dir: the executable and its tools, without the voice mode's libraries
// (most of its size, and of no use in a terminal).
func untar(tgz, dir string) error {
	file, err := os.Open(tgz)
	if err != nil {
		return err
	}
	defer file.Close()
	gz, err := gzip.NewReader(file)
	if err != nil {
		return err
	}
	tr := tar.NewReader(gz)
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		name, ok := strings.CutPrefix(filepath.ToSlash(h.Name), "package/vendor/")
		if !ok || h.Typeflag != tar.TypeReg || strings.Contains(name, "/codex-resources/voice/") {
			continue
		}
		if !filepath.IsLocal(name) {
			return fmt.Errorf("unexpected path in the Codex package: %s", h.Name)
		}
		path := filepath.Join(dir, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
		mode := os.FileMode(0o644)
		if h.Mode&0o111 != 0 {
			mode = 0o755
		}
		w, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
		if err != nil {
			return err
		}
		_, err = io.Copy(w, tr)
		if cerr := w.Close(); err == nil {
			err = cerr
		}
		if err != nil {
			return err
		}
	}
}

func get(ctx context.Context, url string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "sailboat")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("%s: %s", url, resp.Status)
	}
	return resp, nil
}

func getText(ctx context.Context, url string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	resp, err := get(ctx, url)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	return string(b), err
}

func getJSON(ctx context.Context, url string, out any) error {
	text, err := getText(ctx, url)
	if err != nil {
		return err
	}
	return json.Unmarshal([]byte(text), out)
}

// downloadFile saves url as the executable dst, by way of a file beside
// it, once its content matches sum: "sha256:<hex>" or npm's
// "sha512-<base64>". size, when known, checks the length too.
func downloadFile(ctx context.Context, out io.Writer, url, dst, sum string, size int64) error {
	var h hash.Hash
	var want []byte
	var err error
	if hexsum, ok := strings.CutPrefix(sum, "sha256:"); ok {
		h = sha256.New()
		want, err = hex.DecodeString(hexsum)
	} else if b64, ok := strings.CutPrefix(sum, "sha512-"); ok {
		h = sha512.New()
		want, err = base64.StdEncoding.DecodeString(b64)
	} else {
		err = errors.New("no checksum")
	}
	if err != nil {
		return fmt.Errorf("%s: %w", url, err)
	}
	resp, err := get(ctx, url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	total := resp.ContentLength
	if size > 0 {
		total = size
	}
	part := dst + ".part"
	w, err := os.OpenFile(part, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	defer os.Remove(part)
	n, err := io.Copy(io.MultiWriter(w, h), &progress{r: resp.Body, out: out, total: total})
	if cerr := w.Close(); err == nil {
		err = cerr
	}
	fmt.Fprint(out, "\r\x1b[K")
	if err != nil {
		return err
	}
	if size > 0 && n != size {
		return fmt.Errorf("%s: %d바이트를 받았습니다 (%d바이트여야 함)", url, n, size)
	}
	if got := h.Sum(nil); string(got) != string(want) {
		return fmt.Errorf("%s: 받은 파일의 체크섬이 맞지 않습니다", url)
	}
	return os.Rename(part, dst)
}

// progress says how far a download is, on one line of the terminal.
type progress struct {
	r     io.Reader
	out   io.Writer
	total int64
	done  int64
	at    time.Time
}

func (p *progress) Read(b []byte) (int, error) {
	n, err := p.r.Read(b)
	p.done += int64(n)
	if time.Since(p.at) > 500*time.Millisecond {
		p.at = time.Now()
		const mb = 1 << 20
		if p.total > 0 {
			fmt.Fprintf(p.out, "\r\x1b[K   %d / %d MB", p.done/mb, p.total/mb)
		} else {
			fmt.Fprintf(p.out, "\r\x1b[K   %d MB", p.done/mb)
		}
	}
	return n, err
}
