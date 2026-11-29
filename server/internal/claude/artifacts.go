package claude

import (
	"html"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"remotecl/server/internal/proto"
)

// artifactPublished is how Claude Code's Artifact tool says it published a
// page: "Published <file> at <url> (Version N, …".
var artifactPublished = regexp.MustCompile(`Published (.+?) at (https://claude\.ai/\S*artifact/[A-Za-z0-9_-]+)(?: \(Version (\d+))?`)

var htmlTitle = regexp.MustCompile(`(?is)<title[^>]*>(.*?)</title>`)

// Artifacts lists the pages published in a session's events, newest first,
// one per address (its latest version). The title comes from the page
// published, when its file is still there.
func Artifacts(events []proto.Event) []proto.ArtifactInfo {
	uses := map[string]bool{}
	byURL := map[string]int{}
	var out []proto.ArtifactInfo
	for _, e := range events {
		if e.Sidechain {
			continue
		}
		switch e.Kind {
		case proto.KindToolUse:
			if e.ToolName == "Artifact" {
				uses[e.ToolUseID] = true
			}
		case proto.KindToolResult:
			if !uses[e.ToolUseID] || e.IsError {
				continue
			}
			m := artifactPublished.FindStringSubmatch(e.Text)
			if m == nil {
				continue
			}
			a := proto.ArtifactInfo{URL: m[2], Path: m[1], UpdatedAt: e.Time}
			a.Version, _ = strconv.Atoi(m[3])
			if i, ok := byURL[a.URL]; ok {
				out[i] = a
			} else {
				byURL[a.URL] = len(out)
				out = append(out, a)
			}
		}
	}
	for i := range out {
		out[i].Title = pageTitle(out[i].Path)
	}
	// Newest first.
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out
}

// pageTitle reads an HTML page's <title> from its start, else names it by
// its file.
func pageTitle(path string) string {
	if path == "" {
		return ""
	}
	if f, err := os.Open(path); err == nil {
		b, _ := io.ReadAll(io.LimitReader(f, 64<<10))
		f.Close()
		if m := htmlTitle.FindSubmatch(b); m != nil {
			if t := strings.TrimSpace(html.UnescapeString(string(m[1]))); t != "" {
				return t
			}
		}
	}
	return strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))
}
