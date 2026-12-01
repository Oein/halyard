package agents

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// Codex keeps the models the account may use, as it last fetched them,
// in $CODEX_HOME/models_cache.json: the app lists them to switch to, with
// the effort levels each takes.

// CodexModel is one of the models Codex offers.
type CodexModel struct {
	Slug, DisplayName, Description string
	DefaultEffort                  string
	Efforts                        []string
	ContextWindow                  int64
	EffectivePercent               int
	Hidden                         bool // not in Codex's /model picker
	ServiceTiers                   []CodexTier
}

// CodexTier is a service tier a model offers ("priority": Fast).
type CodexTier struct {
	ID, Name, Description string
}

var codexModels struct {
	mu     sync.Mutex
	path   string
	mod    time.Time
	size   int64
	models []CodexModel
}

// CodexModels lists the models in Codex's cache, in its order, hidden
// ones included; nil when there is no cache.
func CodexModels() []CodexModel {
	path := filepath.Join(homeDir("CODEX_HOME", ".codex"), "models_cache.json")
	fi, err := os.Stat(path)
	if err != nil {
		return nil
	}
	c := &codexModels
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.path == path && c.mod.Equal(fi.ModTime()) && c.size == fi.Size() {
		return c.models
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var f struct {
		Models []struct {
			Slug          string `json:"slug"`
			DisplayName   string `json:"display_name"`
			Description   string `json:"description"`
			DefaultEffort string `json:"default_reasoning_level"`
			Levels        []struct {
				Effort string `json:"effort"`
			} `json:"supported_reasoning_levels"`
			Visibility       string `json:"visibility"`
			ContextWindow    int64  `json:"context_window"`
			EffectivePercent int    `json:"effective_context_window_percent"`
			ServiceTiers     []struct {
				ID          string `json:"id"`
				Name        string `json:"name"`
				Description string `json:"description"`
			} `json:"service_tiers"`
		} `json:"models"`
	}
	if json.Unmarshal(b, &f) != nil {
		return nil
	}
	var out []CodexModel
	for _, m := range f.Models {
		if m.Slug == "" {
			continue
		}
		cm := CodexModel{
			Slug: m.Slug, DisplayName: m.DisplayName, Description: m.Description, DefaultEffort: m.DefaultEffort,
			ContextWindow: m.ContextWindow, EffectivePercent: m.EffectivePercent, Hidden: m.Visibility == "hide",
		}
		if cm.DisplayName == "" {
			cm.DisplayName = m.Slug
		}
		for _, l := range m.Levels {
			if l.Effort != "" {
				cm.Efforts = append(cm.Efforts, l.Effort)
			}
		}
		for _, t := range m.ServiceTiers {
			cm.ServiceTiers = append(cm.ServiceTiers, CodexTier{ID: t.ID, Name: t.Name, Description: t.Description})
		}
		out = append(out, cm)
	}
	c.path, c.mod, c.size, c.models = path, fi.ModTime(), fi.Size(), out
	return out
}

// FindCodexModel is the model slug names in Codex's cache.
func FindCodexModel(slug string) (CodexModel, bool) {
	for _, m := range CodexModels() {
		if m.Slug == slug {
			return m, true
		}
	}
	return CodexModel{}, false
}

// SupportsEffort tells whether the model takes effort level e.
func (m CodexModel) SupportsEffort(e string) bool {
	for _, x := range m.Efforts {
		if x == e {
			return true
		}
	}
	return false
}
