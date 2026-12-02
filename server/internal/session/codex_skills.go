package session

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
)

// Skills asks Codex for the skills available in this session's directory.
func (m *Manager) Skills(ctx context.Context, id string) ([]proto.SlashCommand, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return nil, ErrNotFound
	}
	if s.Agent != "codex" {
		return []proto.SlashCommand{}, nil
	}
	agent, _ := agents.Find("codex")
	path := agent.Path()
	if path == "" {
		return nil, errors.New("codex is not installed")
	}
	cwd := s.Cwd
	if s.WorktreePath != "" {
		cwd = s.WorktreePath
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	result, err := codexAppRequest(ctx, path, cwd, "skills/list", map[string]any{"cwds": []string{cwd}})
	if err != nil {
		return nil, err
	}
	return parseCodexSkills(result)
}

func parseCodexSkills(result json.RawMessage) ([]proto.SlashCommand, error) {
	var response struct {
		Data []struct {
			Skills []struct {
				Name             string `json:"name"`
				Description      string `json:"description"`
				ShortDescription string `json:"shortDescription"`
				Enabled          bool   `json:"enabled"`
				Scope            string `json:"scope"`
				PluginID         string `json:"pluginId"`
				Interface        struct {
					ShortDescription string `json:"shortDescription"`
				} `json:"interface"`
			} `json:"skills"`
		} `json:"data"`
	}
	if err := json.Unmarshal(result, &response); err != nil {
		return nil, err
	}
	skills := []proto.SlashCommand{}
	seen := make(map[string]bool)
	for _, group := range response.Data {
		for _, skill := range group.Skills {
			name := strings.TrimSpace(skill.Name)
			key := strings.ToLower(name)
			if !skill.Enabled || name == "" || seen[key] {
				continue
			}
			seen[key] = true
			description := skill.Interface.ShortDescription
			if description == "" {
				description = skill.ShortDescription
			}
			if description == "" {
				description = skill.Description
			}
			source := skill.Scope
			if skill.PluginID != "" {
				source = "plugin"
			} else if source == "repo" {
				source = "project"
			}
			skills = append(skills, proto.SlashCommand{Name: name, Description: description, Source: source})
		}
	}
	return skills, nil
}
