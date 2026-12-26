package session

import (
	"context"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/proto"
)

// File completion for "@" mentions: the paths in a session's folder,
// listed by git when it is a repository (so ignored files stay out) and by
// walking it otherwise, kept for a few seconds between keystrokes.

const (
	maxIndexed     = 50000
	maxMatches     = 50
	indexFreshness = 10 * time.Second
)

type fileIndex struct {
	at    time.Time
	paths []proto.FSMatch
}

var (
	indexMu sync.Mutex
	indexes = map[string]*fileIndex{}
)

// Complete returns up to 50 files and folders in session id's folder
// matching query, best first.
func (m *Manager) Complete(id, query string) ([]proto.FSMatch, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return nil, ErrNotFound
	}
	return matchPaths(indexFor(s.Cwd), query), nil
}

func indexFor(dir string) []proto.FSMatch {
	indexMu.Lock()
	defer indexMu.Unlock()
	if ix := indexes[dir]; ix != nil && time.Since(ix.at) < indexFreshness {
		return ix.paths
	}
	paths := gitFiles(dir)
	if paths == nil {
		paths = walkFiles(dir)
	}
	indexes[dir] = &fileIndex{at: time.Now(), paths: withDirs(paths)}
	return indexes[dir].paths
}

// gitFiles lists tracked and untracked, not ignored, files; nil outside a
// repository.
func gitFiles(dir string) []string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "git", "-C", dir, "ls-files", "-z", "-co", "--exclude-standard").Output()
	if err != nil {
		return nil
	}
	var paths []string
	// -z keeps non-ASCII names intact instead of Git-quoting them.
	for _, l := range strings.Split(string(out), "\x00") {
		if l != "" && len(paths) < maxIndexed {
			paths = append(paths, l)
		}
	}
	if paths == nil {
		paths = []string{}
	}
	return paths
}

var skipDirs = map[string]bool{".git": true, "node_modules": true, ".venv": true, "__pycache__": true, ".dart_tool": true, "build": true, ".build": true}

func walkFiles(dir string) []string {
	var paths []string
	_ = filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil || len(paths) >= maxIndexed {
			return filepath.SkipDir
		}
		rel, _ := filepath.Rel(dir, p)
		if rel == "." {
			return nil
		}
		if d.IsDir() {
			if skipDirs[d.Name()] || strings.Count(rel, string(os.PathSeparator)) > 8 {
				return filepath.SkipDir
			}
			return nil
		}
		paths = append(paths, filepath.ToSlash(rel))
		return nil
	})
	return paths
}

// withDirs adds the folders the files are in.
func withDirs(files []string) []proto.FSMatch {
	seen := map[string]bool{}
	var out []proto.FSMatch
	for _, f := range files {
		for d := pathDir(f); d != "" && !seen[d]; d = pathDir(d) {
			seen[d] = true
			out = append(out, proto.FSMatch{Path: d + "/", Dir: true})
		}
	}
	for _, f := range files {
		out = append(out, proto.FSMatch{Path: f})
	}
	return out
}

func pathDir(p string) string {
	i := strings.LastIndex(p, "/")
	if i < 0 {
		return ""
	}
	return p[:i]
}

// matchPaths ranks paths for query: the name starting with it first, then
// the name containing it, then the path containing it, then its letters in
// order. Shorter paths win ties. An empty query lists the top level.
func matchPaths(paths []proto.FSMatch, query string) []proto.FSMatch {
	q := strings.ToLower(query)
	letters := []rune(q)
	type scored struct {
		m     proto.FSMatch
		score int
	}
	var hits []scored
	for _, m := range paths {
		p := strings.ToLower(strings.TrimSuffix(m.Path, "/"))
		name := p[strings.LastIndex(p, "/")+1:]
		score := -1
		switch {
		case q == "":
			if !strings.Contains(p, "/") {
				score = 0
			}
		case strings.HasPrefix(p, q):
			score = 0
		case strings.HasPrefix(name, q):
			score = 1
		case strings.Contains(name, q):
			score = 2
		case strings.Contains(p, q):
			score = 3
		case subsequence(p, letters):
			score = 4
		}
		if score >= 0 {
			hits = append(hits, scored{m, score})
		}
	}
	sort.SliceStable(hits, func(i, j int) bool {
		if hits[i].score != hits[j].score {
			return hits[i].score < hits[j].score
		}
		return len(hits[i].m.Path) < len(hits[j].m.Path)
	})
	out := []proto.FSMatch{}
	for _, h := range hits {
		if len(out) == maxMatches {
			break
		}
		out = append(out, h.m)
	}
	return out
}

func subsequence(s string, q []rune) bool {
	for _, r := range s {
		if len(q) == 0 {
			return true
		}
		if r == q[0] {
			q = q[1:]
		}
	}
	return len(q) == 0
}
