package agents

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// Trust marks dir as trusted in agent id's own settings, as Orca does
// before a launch, so its "do you trust this folder" dialog does not
// stand between the user and their first prompt. Agents without such a
// dialog, or a known place for it, are left alone.
func Trust(id, dir string) error {
	switch id {
	case "antigravity":
		return trustAntigravity(dir)
	case "codex":
		return trustCodex(dir)
	}
	return nil
}

func homeDir(env, sub string) string {
	if d := os.Getenv(env); d != "" {
		return d
	}
	h, _ := os.UserHomeDir()
	return filepath.Join(h, sub)
}

// trustAntigravity adds dir to trustedWorkspaces in agy's settings
// (exact paths: a parent does not cover its children).
func trustAntigravity(dir string) error {
	path := filepath.Join(homeDir("GEMINI_HOME", ".gemini"), "antigravity-cli", "settings.json")
	settings := map[string]any{}
	if b, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(b, &settings); err != nil {
			return err // not ours to rewrite
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	list, _ := settings["trustedWorkspaces"].([]any)
	for _, x := range list {
		if x == dir {
			return nil
		}
	}
	settings["trustedWorkspaces"] = append(list, dir)
	b, err := json.MarshalIndent(settings, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	return os.WriteFile(path, append(b, '\n'), 0o600)
}

// trustCodex adds a [projects."dir"] table with trust_level = "trusted"
// to Codex's config.toml, unless it has one for dir already.
func trustCodex(dir string) error {
	path := filepath.Join(homeDir("CODEX_HOME", ".codex"), "config.toml")
	b, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	key := strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(dir)
	header := `[projects."` + key + `"]`
	if strings.Contains(string(b), header) {
		return nil
	}
	s := string(b)
	if s != "" && !strings.HasSuffix(s, "\n") {
		s += "\n"
	}
	s += "\n" + header + "\ntrust_level = \"trusted\"\n"
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	return os.WriteFile(path, []byte(s), 0o600)
}
