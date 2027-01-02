package claude

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// Several Claude logins side by side. Claude Code keeps one login per
// config dir (CLAUDE_CONFIG_DIR): the tokens in .credentials.json (the
// Keychain on macOS, under an entry named for the folder) and who they
// belong to in .claude.json, both of which a running claude keeps reading
// and rewriting. So an account is a config dir of its own, and nothing is
// ever swapped under a session that runs.
//
// What is the user's rather than the account's (conversations, settings,
// skills, plugins, …) stays in the machine's own config dir, ConfigDir,
// and an account's dir has symlinks to it. That is also what lets a
// session continue on another account: its transcript is the same file.
//
// Everywhere, an empty account dir stands for the machine's own login.

// sharedDirs and sharedFiles are the entries of the config dir every
// account shares. Anything else, above all the login, is an account's own:
// entries a later Claude Code adds are not shared until listed here. Plans
// are not: Claude Code asks before it writes one through a link, which in
// plan mode is every time. (For what it does with projects, see
// AccountMemory and AccountReadable.)
var (
	sharedDirs = []string{
		"projects", "file-history", "tasks", "todos", "paste-cache",
		"skills", "commands", "agents", "plugins", "output-styles", "rules", "workflows", "themes",
	}
	sharedFiles = []string{"settings.json", "CLAUDE.md", "history.jsonl", "keybindings.json"}
)

// alwaysShared exist in the machine's config dir from the first account
// on: they hold what a session needs to go on elsewhere.
var alwaysShared = map[string]bool{"projects": true, "file-history": true, "tasks": true}

// loginEnv are the variables that give Claude Code another login than its
// config dir's. They are about the machine's own, never an account's.
var loginEnv = map[string]bool{
	"CLAUDE_CONFIG_DIR":                       true,
	"CLAUDE_SECURESTORAGE_CONFIG_DIR":         true,
	"ANTHROPIC_API_KEY":                       true,
	"ANTHROPIC_AUTH_TOKEN":                    true,
	"ANTHROPIC_PROFILE":                       true,
	"CLAUDE_CODE_OAUTH_TOKEN":                 true,
	"CLAUDE_CODE_OAUTH_REFRESH_TOKEN":         true,
	"CLAUDE_CODE_OAUTH_SCOPES":                true,
	"CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR": true,
	"CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR":     true,
	"CLAUDE_CODE_USE_BEDROCK":                 true,
	"CLAUDE_CODE_USE_VERTEX":                  true,
	"CLAUDE_CODE_USE_FOUNDRY":                 true,
}

// AccountsProblem says why this machine cannot keep several accounts;
// empty when it can.
func AccountsProblem() string {
	if runtime.GOOS == "windows" {
		// Symlinks there need a privilege ordinary users do not have.
		return "Windows 서버에서는 아직 Claude 계정을 여러 개 둘 수 없습니다"
	}
	return ""
}

// AccountEnv is env for running claude on the account in dir.
func AccountEnv(env []string, dir string) []string {
	if dir == "" {
		return env
	}
	out := make([]string, 0, len(env)+1)
	for _, kv := range env {
		if k, _, _ := strings.Cut(kv, "="); !loginEnv[k] {
			out = append(out, kv)
		}
	}
	return append(out, "CLAUDE_CONFIG_DIR="+dir)
}

// Environ is the daemon's environment for running claude, outside a
// terminal, on the account in dir.
func Environ(dir string) []string { return AccountEnv(cleanEnv(os.Environ()), dir) }

// AccountConfig is the config file of the account in dir (not "").
func AccountConfig(dir string) string { return filepath.Join(dir, ".claude.json") }

// LinkAccount makes dir a config dir that shares what accounts share. It
// is run before every launch: something shared may have appeared since. An
// entry that claude made in dir while the machine had none moves over.
func LinkAccount(dir string) error {
	main := ConfigDir()
	for _, d := range []string{main, dir} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return err
		}
	}
	for _, name := range append(append([]string{}, sharedDirs...), sharedFiles...) {
		target, link := filepath.Join(main, name), filepath.Join(dir, name)
		if alwaysShared[name] {
			if err := os.MkdirAll(target, 0o700); err != nil {
				return err
			}
		}
		_, terr := os.Stat(target)
		fi, err := os.Lstat(link)
		switch {
		case err != nil && !errors.Is(err, os.ErrNotExist):
			return err
		case err != nil && terr != nil:
			continue // neither has it
		case err != nil:
		case fi.Mode()&os.ModeSymlink != 0:
			if to, _ := os.Readlink(link); to == target {
				continue
			}
			// The config dir moved (CLAUDE_CONFIG_DIR changed).
			if err := os.Remove(link); err != nil {
				return err
			}
			if terr != nil {
				continue
			}
		case errors.Is(terr, os.ErrNotExist):
			if err := os.Rename(link, target); err != nil {
				log.Printf("claude account: sharing %s: %v", name, err)
				continue
			}
		case alwaysShared[name]:
			// Conversations kept here would be out of sailboat's sight. An
			// empty folder is only in the way.
			if err := os.Remove(link); err != nil {
				return fmt.Errorf("%s is not shared between the accounts: %w", link, err)
			}
		default:
			continue // both have one: the account keeps its own
		}
		if err := os.Symlink(target, link); err != nil && !errors.Is(err, os.ErrExist) {
			return err
		}
	}
	return nil
}

// Keys of .claude.json an account takes from the machine's when it has
// none: the questions its user has answered once already. Never who is
// logged in, nor anything cached about them.
var (
	sharedConfig  = []string{"theme", "lastOnboardingVersion", "bypassPermissionsModeAccepted", "editorMode", "installMethod", "autoUpdates"}
	sharedProject = []string{
		"hasTrustDialogAccepted", "hasCompletedProjectOnboarding",
		"hasClaudeMdExternalIncludesApproved", "hasClaudeMdExternalIncludesWarningShown",
		"enabledMcpjsonServers", "disabledMcpjsonServers", "mcpServers", "mcpContextUris", "allowedTools",
		// What was toggled in /mcp: built-ins that are off until turned on
		// (computer-use) are in the first.
		"enabledMcpServers", "disabledMcpServers",
	}
)

// SyncAccountConfig brings the account in dir's .claude.json up to the
// machine's: onboarding done, the same folders trusted and the same user
// MCP servers. trust, unless empty, is one more folder to trust.
func SyncAccountConfig(dir, trust string) error {
	from, err := readConfig(configFile())
	if err != nil {
		return err
	}
	unlock, err := lockConfig(AccountConfig(dir))
	if err != nil {
		return err
	}
	defer unlock()
	cfg, err := readConfig(AccountConfig(dir))
	if err != nil {
		return err
	}
	changed := fill(cfg, from, sharedConfig)
	if string(cfg["hasCompletedOnboarding"]) != "true" {
		cfg["hasCompletedOnboarding"] = json.RawMessage("true")
		changed = true
	}

	var servers, fromServers map[string]json.RawMessage
	_ = json.Unmarshal(from["mcpServers"], &fromServers)
	_ = json.Unmarshal(cfg["mcpServers"], &servers)
	if servers == nil {
		servers = map[string]json.RawMessage{}
	}
	added := false
	for name, s := range fromServers {
		if !sameJSON(servers[name], s) {
			servers[name] = s
			added = true
		}
	}
	if added {
		cfg["mcpServers"], _ = json.Marshal(servers)
		changed = true
	}

	var projects, fromProjects map[string]map[string]json.RawMessage
	_ = json.Unmarshal(from["projects"], &fromProjects)
	if raw := cfg["projects"]; len(raw) > 0 {
		if err := json.Unmarshal(raw, &projects); err != nil {
			return err
		}
	}
	if projects == nil {
		projects = map[string]map[string]json.RawMessage{}
	}
	if trust != "" {
		if fromProjects == nil {
			fromProjects = map[string]map[string]json.RawMessage{}
		}
		trust = filepath.Clean(trust)
		p := map[string]json.RawMessage{}
		for k, v := range fromProjects[trust] {
			p[k] = v
		}
		p["hasTrustDialogAccepted"] = json.RawMessage("true")
		fromProjects[trust] = p
	}
	added = false
	for path, p := range fromProjects {
		to := projects[path]
		if to == nil {
			to = map[string]json.RawMessage{}
		}
		if fill(to, p, sharedProject) {
			projects[path] = to
			added = true
		}
	}
	if added {
		if cfg["projects"], err = json.Marshal(projects); err != nil {
			return err
		}
		changed = true
	}
	if !changed {
		return nil
	}
	b, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	tmp := AccountConfig(dir) + ".sailboat-tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, AccountConfig(dir))
}

// fill copies the keys that say something in from and nothing in to.
func fill(to, from map[string]json.RawMessage, keys []string) bool {
	changed := false
	for _, k := range keys {
		if v := from[k]; !blank(v) && blank(to[k]) {
			to[k] = v
			changed = true
		}
	}
	return changed
}

func blank(v json.RawMessage) bool {
	switch strings.Join(strings.Fields(string(v)), "") {
	case "", "null", "false", `""`, "[]", "{}":
		return true
	}
	return false
}

func sameJSON(a, b json.RawMessage) bool {
	var x, y any
	if json.Unmarshal(a, &x) != nil || json.Unmarshal(b, &y) != nil {
		return false
	}
	p, _ := json.Marshal(x)
	q, _ := json.Marshal(y)
	return string(p) == string(q)
}

func readConfig(path string) (map[string]json.RawMessage, error) {
	cfg := map[string]json.RawMessage{}
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return cfg, nil
	}
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(b, &cfg); err != nil {
		// Not the decoder's words: they may quote the file.
		return nil, fmt.Errorf("%s is not readable JSON", path)
	}
	return cfg, nil
}

// lockConfig takes the lock Claude Code itself takes to write one of its
// files: a folder <path>.lock, abandoned when it is 10 seconds old.
func lockConfig(path string) (unlock func(), err error) {
	lock := path + ".lock"
	for end := time.Now().Add(3 * time.Second); ; {
		if err = os.Mkdir(lock, 0o700); err == nil {
			return func() { _ = os.Remove(lock) }, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return nil, err
		}
		if fi, serr := os.Stat(lock); serr == nil && time.Since(fi.ModTime()) > 10*time.Second {
			_ = os.Remove(lock)
			continue
		}
		if time.Now().After(end) {
			return nil, fmt.Errorf("%s is locked", path)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// SharedTranscript is path, a transcript a claude on the account in dir
// named, where sailboat knows it: under ProjectsRoot, which dir only
// links to.
func SharedTranscript(dir, path string) string {
	if dir == "" {
		return path
	}
	if rel, ok := strings.CutPrefix(path, filepath.Join(dir, "projects")+string(filepath.Separator)); ok {
		return filepath.Join(ProjectsRoot(), rel)
	}
	return path
}

// Claude Code takes a path that goes through a link for one outside its
// own folders, and asks the user about it. The two places the agent itself
// uses under projects would do that on every account but the machine's:

// AccountMemory is the folder of the memory Claude Code keeps for work in
// cwd, as the setting autoMemoryDirectory takes it: where the machine's
// own account has it, named without the link. Empty when there is nothing
// to set: the user chose a folder, or the name is one Claude Code shortens.
func AccountMemory(cwd string) string {
	var settings struct {
		Dir string `json:"autoMemoryDirectory"`
	}
	b, _ := os.ReadFile(filepath.Join(ConfigDir(), "settings.json"))
	_ = json.Unmarshal(b, &settings)
	key := ProjectKey(gitRoot(cwd))
	if settings.Dir != "" || len(key) > 200 {
		return ""
	}
	return filepath.Join(ProjectsRoot(), key, "memory")
}

// AccountReadable are the folders, as patterns of permission rules, where
// Claude Code puts long tool results of the sessions in cwd (and in its
// worktrees) for the agent to read, on the account in dir. The link and
// what it leads to both have to be allowed.
func AccountReadable(dir, cwd string) []string {
	key := ProjectKey(cwd) + "*"
	return []string{filepath.Join(ProjectsRoot(), key), filepath.Join(dir, "projects", key)}
}

// gitRoot is the folder of the repository dir is in, the main one for a
// worktree; dir itself outside of one.
func gitRoot(dir string) string {
	git := func(args ...string) string {
		out, err := exec.Command("git", append([]string{"-C", dir, "rev-parse", "--path-format=absolute"}, args...)...).Output()
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(out))
	}
	if common := git("--git-common-dir"); filepath.Base(common) == ".git" {
		return filepath.Dir(common)
	}
	if top := git("--show-toplevel"); top != "" {
		return top
	}
	return dir
}
