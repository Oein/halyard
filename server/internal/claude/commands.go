package claude

import (
	"bufio"
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"remotecl/server/internal/proto"
)

// builtinCommands are Claude Code's own slash commands worth offering from
// a chat. Terminal marks the ones that answer with an interactive screen
// or output shown only in the TUI. Commands that would break the session
// (/exit, /resume) or only make sense in a local terminal are left out.
var builtinCommands = []proto.SlashCommand{
	{Name: "compact", Description: "대화를 요약해 컨텍스트를 비웁니다", Hint: "[요약 지침]"},
	{Name: "clear", Description: "빈 컨텍스트로 새로 시작합니다"},
	{Name: "init", Description: "이 프로젝트의 CLAUDE.md를 씁니다"},
	{Name: "review", Description: "변경 사항이나 PR을 리뷰합니다"},
	{Name: "security-review", Description: "변경 사항의 보안 문제를 찾습니다"},
	{Name: "pr-comments", Description: "GitHub PR의 댓글을 가져옵니다"},
	{Name: "fast", Description: "Fast 모드를 켜거나 끕니다", Hint: "[on|off]", Terminal: true},
	{Name: "model", Description: "모델을 보거나 바꿉니다", Hint: "[모델]", Terminal: true},
	{Name: "context", Description: "컨텍스트 사용량을 봅니다", Terminal: true},
	{Name: "cost", Description: "이 세션의 비용과 시간을 봅니다", Terminal: true},
	{Name: "usage", Description: "요금제 사용량을 봅니다", Terminal: true},
	{Name: "status", Description: "버전, 계정, 연결 상태를 봅니다", Terminal: true},
	{Name: "todos", Description: "현재 할 일 목록을 봅니다", Terminal: true},
	{Name: "memory", Description: "메모리 파일(CLAUDE.md)을 편집합니다", Terminal: true},
	{Name: "config", Description: "설정을 엽니다", Terminal: true},
	{Name: "permissions", Description: "도구 권한 규칙을 관리합니다", Terminal: true},
	{Name: "agents", Description: "서브에이전트를 관리합니다", Terminal: true},
	{Name: "mcp", Description: "MCP 서버를 관리합니다", Terminal: true},
	{Name: "hooks", Description: "훅 설정을 봅니다", Terminal: true},
	{Name: "plugin", Description: "플러그인을 관리합니다", Terminal: true},
	{Name: "add-dir", Description: "작업 폴더를 추가합니다", Hint: "<경로>"},
	{Name: "rewind", Description: "대화와 코드를 이전 지점으로 되돌립니다", Terminal: true},
	{Name: "export", Description: "대화를 파일이나 클립보드로 내보냅니다", Terminal: true},
	{Name: "doctor", Description: "Claude Code 설치 상태를 점검합니다", Terminal: true},
	{Name: "release-notes", Description: "릴리스 노트를 봅니다", Terminal: true},
	{Name: "help", Description: "도움말을 봅니다", Terminal: true},
}

// ConfigDir is Claude Code's settings directory.
func ConfigDir() string {
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		return d
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".claude")
}

// Commands lists the slash commands available to a session in cwd: the
// built-in ones, then custom commands and skills from the project and the
// user (project ones first), skills synced from claude.ai, and those of
// installed plugins.
func Commands(cwd string) []proto.SlashCommand {
	out := append([]proto.SlashCommand(nil), builtinCommands...)
	seen := map[string]bool{}
	for _, c := range out {
		seen[c.Name] = true
	}
	add := func(cs []proto.SlashCommand) {
		sort.Slice(cs, func(i, j int) bool { return cs[i].Name < cs[j].Name })
		for _, c := range cs {
			if !seen[c.Name] {
				seen[c.Name] = true
				out = append(out, c)
			}
		}
	}
	for _, src := range []struct{ dir, source string }{
		{filepath.Join(cwd, ".claude"), "project"},
		{ConfigDir(), "user"},
	} {
		if cwd == "" && src.source == "project" {
			continue
		}
		add(customCommands(filepath.Join(src.dir, "commands"), src.source, ""))
		add(skills(filepath.Join(src.dir, "skills"), src.source, ""))
	}
	// Synced from claude.ai: skills/synced/<bucket>/<name>/SKILL.md, which
	// Claude Code names anthropic-skills:<name>.
	buckets, _ := filepath.Glob(filepath.Join(ConfigDir(), "skills", "synced", "*"))
	for _, b := range buckets {
		add(skills(b, "synced", "anthropic-skills:"))
	}
	for _, dir := range pluginDirs() {
		var meta struct {
			Name string `json:"name"`
		}
		b, err := os.ReadFile(filepath.Join(dir, ".claude-plugin", "plugin.json"))
		if err != nil || json.Unmarshal(b, &meta) != nil || meta.Name == "" {
			continue
		}
		add(customCommands(filepath.Join(dir, "commands"), "plugin", meta.Name+":"))
		add(skills(filepath.Join(dir, "skills"), "plugin", meta.Name+":"))
	}
	return out
}

// pluginDirs are the folders of the plugins Claude Code loads: the ones
// synced from claude.ai, and the ones installed from marketplaces that
// settings.json has not turned off.
func pluginDirs() []string {
	root := filepath.Join(ConfigDir(), "plugins")
	dirs, _ := filepath.Glob(filepath.Join(root, "synced", "*", "*", ".claude-plugin"))
	for i, d := range dirs {
		dirs[i] = filepath.Dir(d)
	}
	var installed struct {
		Plugins map[string]json.RawMessage `json:"plugins"`
	}
	b, err := os.ReadFile(filepath.Join(root, "installed_plugins.json"))
	if err != nil || json.Unmarshal(b, &installed) != nil {
		return dirs
	}
	var settings struct {
		Enabled map[string]bool `json:"enabledPlugins"`
	}
	if b, err := os.ReadFile(filepath.Join(ConfigDir(), "settings.json")); err == nil {
		_ = json.Unmarshal(b, &settings)
	}
	type install struct {
		InstallPath string `json:"installPath"`
	}
	for id, raw := range installed.Plugins {
		if on, ok := settings.Enabled[id]; ok && !on {
			continue
		}
		// Version 2 lists installs per scope; version 1 has one.
		var list []install
		if json.Unmarshal(raw, &list) != nil {
			var one install
			if json.Unmarshal(raw, &one) == nil {
				list = []install{one}
			}
		}
		for _, in := range list {
			if in.InstallPath != "" {
				dirs = append(dirs, in.InstallPath)
				break
			}
		}
	}
	return dirs
}

// customCommands reads <dir>/**/*.md; subfolders only organise them.
func customCommands(dir, source, prefix string) []proto.SlashCommand {
	var out []proto.SlashCommand
	_ = filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(d.Name(), ".md") {
			return nil
		}
		meta, body := readFrontmatter(path)
		desc := meta["description"]
		if desc == "" {
			desc = body
		}
		out = append(out, proto.SlashCommand{
			Name:        prefix + strings.TrimSuffix(d.Name(), ".md"),
			Description: shorten(desc),
			Hint:        meta["argument-hint"],
			Source:      source,
		})
		return nil
	})
	return out
}

// skills reads <dir>/<name>/SKILL.md; each skill is also a slash command.
func skills(dir, source, prefix string) []proto.SlashCommand {
	entries, _ := os.ReadDir(dir)
	var out []proto.SlashCommand
	for _, e := range entries {
		meta, _ := readFrontmatter(filepath.Join(dir, e.Name(), "SKILL.md"))
		if meta == nil || meta["user-invocable"] == "false" {
			continue
		}
		name := meta["name"]
		if name == "" {
			name = e.Name()
		}
		out = append(out, proto.SlashCommand{
			Name:        prefix + name,
			Description: shorten(meta["description"]),
			Hint:        meta["argument-hint"],
			Source:      source,
		})
	}
	return out
}

// readFrontmatter returns the simple "key: value" lines of a markdown
// file's front matter and its first line of text. meta is nil when the
// file cannot be read.
func readFrontmatter(path string) (meta map[string]string, firstLine string) {
	f, err := os.Open(path)
	if err != nil {
		return nil, ""
	}
	defer f.Close()
	meta = map[string]string{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	inFront := false
	last := "" // the key an indented line continues
	for n := 0; sc.Scan() && n < 200; n++ {
		raw := sc.Text()
		line := strings.TrimSpace(raw)
		if n == 0 && line == "---" {
			inFront = true
			continue
		}
		if inFront {
			if line == "---" {
				inFront = false
				continue
			}
			// A folded or multi-line value (description: >-) goes on in
			// indented lines.
			if last != "" && line != "" && (raw[0] == ' ' || raw[0] == '\t') {
				meta[last] = strings.TrimSpace(meta[last] + " " + line)
				continue
			}
			last = ""
			if k, v, ok := strings.Cut(line, ":"); ok {
				k, v = strings.TrimSpace(k), strings.TrimSpace(v)
				switch v {
				case ">", ">-", ">+", "|", "|-", "|+", "":
					v = ""
					last = k
				}
				meta[k] = strings.Trim(v, `"'`)
			}
			continue
		}
		if line != "" {
			return meta, strings.TrimLeft(line, "# ")
		}
	}
	return meta, ""
}

func shorten(s string) string {
	r := []rune(strings.TrimSpace(s))
	if len(r) > 140 {
		return string(r[:139]) + "…"
	}
	return string(r)
}
