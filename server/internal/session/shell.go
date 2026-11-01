package session

import (
	"os"
	"path/filepath"
	"strings"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// watchShell follows a "!" command's output while it runs. Claude Code
// writes it to a file in the session's tasks folder, as it does a
// background task's, and deletes the file once the command ends.
func (l *live) watchShell(sh *proto.RunningShell) {
	tick := time.NewTicker(700 * time.Millisecond)
	defer tick.Stop()
	path := ""
	for {
		select {
		case <-l.proc.Done():
			return
		case <-tick.C:
		}
		l.mu.Lock()
		if l.shell != sh {
			l.mu.Unlock()
			return // in the transcript now
		}
		dir := filepath.Dir(claude.TaskOutputPath(l.transcript, "x"))
		known := map[string]bool{}
		for _, t := range l.tasks {
			known[t.ID+".output"] = true
		}
		l.mu.Unlock()
		if path == "" {
			if path = newestOutput(dir, sh.StartedAt.Add(-time.Second), known); path == "" {
				continue
			}
		}
		text, _, truncated, err := readTail(path, 8<<10)
		if err != nil {
			continue
		}
		l.mu.Lock()
		changed := l.shell == sh && (sh.Output != text || sh.Truncated != truncated)
		if changed {
			sh.Output, sh.Truncated = text, truncated
		}
		l.mu.Unlock()
		if changed {
			l.broadcast()
		}
	}
}

// newestOutput is the newest output file in dir written since since,
// other than the known ones (Claude's background tasks).
func newestOutput(dir string, since time.Time, known map[string]bool) string {
	ents, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	best, bestT := "", since
	for _, e := range ents {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".output") || known[e.Name()] {
			continue
		}
		fi, err := e.Info()
		if err != nil || fi.ModTime().Before(bestT) {
			continue
		}
		best, bestT = filepath.Join(dir, e.Name()), fi.ModTime()
	}
	return best
}
