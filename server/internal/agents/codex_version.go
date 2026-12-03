package agents

import (
	"context"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"sync"
	"time"
)

// Codex's hooks (codex-rs/hooks) take Claude Code's payloads and answers
// from 0.172 on; an older Codex is run without them.

// codexHooksSince is the first Codex version whose hooks sailboat uses.
var codexHooksSince = [3]int{0, 172, 0}

var codexVersion struct {
	mu   sync.Mutex
	path string
	mod  time.Time
	size int64
	v    [3]int
	ok   bool
	at   time.Time // when it was asked
}

// codexVersionRetry is how soon a Codex that did not tell its version
// (busy, say) is asked again.
const codexVersionRetry = time.Minute

var codexVersionRe = regexp.MustCompile(`(\d+)\.(\d+)\.(\d+)`)

// ParseCodexVersion reads "codex --version" ("codex-cli 0.172.0").
func ParseCodexVersion(s string) ([3]int, bool) {
	m := codexVersionRe.FindStringSubmatch(s)
	if m == nil {
		return [3]int{}, false
	}
	var v [3]int
	for i := range v {
		n, err := strconv.Atoi(m[i+1])
		if err != nil {
			return [3]int{}, false
		}
		v[i] = n
	}
	return v, true
}

// VersionAtLeast tells whether version v is want or later.
func VersionAtLeast(v, want [3]int) bool {
	for i := range v {
		if v[i] != want[i] {
			return v[i] > want[i]
		}
	}
	return true
}

// CodexVersion is the installed Codex's version, asked of it once per
// executable (its path and its file's time and size); again a while
// after it could not tell.
func CodexVersion() ([3]int, bool) {
	a, _ := Find("codex")
	path := a.Path()
	if path == "" {
		return [3]int{}, false
	}
	fi, err := os.Stat(path)
	if err != nil {
		return [3]int{}, false
	}
	c := &codexVersion
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.path == path && c.mod.Equal(fi.ModTime()) && c.size == fi.Size() && (c.ok || time.Since(c.at) < codexVersionRetry) {
		return c.v, c.ok
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, path, "--version").Output()
	c.v, c.ok = [3]int{}, false
	if err == nil {
		c.v, c.ok = ParseCodexVersion(string(out))
	}
	c.path, c.mod, c.size, c.at = path, fi.ModTime(), fi.Size(), time.Now()
	return c.v, c.ok
}

// CodexHasHooks tells whether the installed Codex runs the hooks sailboat
// gives it (hooks.CodexHookArgs).
func CodexHasHooks() bool {
	v, ok := CodexVersion()
	return ok && VersionAtLeast(v, codexHooksSince)
}
