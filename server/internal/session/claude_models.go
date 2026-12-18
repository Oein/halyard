package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os/exec"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

func (m *Manager) ClaudeModels(ctx context.Context, id string) ([]proto.ModelChoice, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return nil, ErrNotFound
	}
	if s.Agent != "" && s.Agent != agents.Claude {
		return nil, errors.New("this session does not use Claude Code")
	}
	if s.Docker {
		return nil, errors.New("model discovery is unavailable for Docker sessions")
	}
	path, err := m.cfg.Claude()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "-p", "--input-format", "stream-json",
		"--output-format", "stream-json", "--verbose", "--no-session-persistence",
		"--strict-mcp-config", "--mcp-config", `{"mcpServers":{}}`,
		"--settings", `{"disableAllHooks":true}`)
	if s.Account != "" {
		cmd.Env = claude.Environ(m.accountDir(s.Account))
	}
	cmd.Dir = s.Cwd
	if s.WorktreePath != "" {
		cmd.Dir = s.WorktreePath
	}
	// Initialize the SDK session and close stdin without sending a prompt.
	cmd.Stdin = strings.NewReader(`{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}` + "\n")
	out, err := cmd.Output()
	if err != nil {
		return nil, err
	}
	return parseClaudeModels(out)
}

func parseClaudeModels(out []byte) ([]proto.ModelChoice, error) {
	for _, line := range bytes.Split(out, []byte("\n")) {
		var msg struct {
			Type     string `json:"type"`
			Response struct {
				ID      string `json:"request_id"`
				Subtype string `json:"subtype"`
				Data    struct {
					Models []struct {
						Value       string   `json:"value"`
						DisplayName string   `json:"displayName"`
						Description string   `json:"description"`
						Efforts     []string `json:"supportedEffortLevels"`
					} `json:"models"`
				} `json:"response"`
			} `json:"response"`
		}
		if json.Unmarshal(line, &msg) != nil || msg.Type != "control_response" ||
			msg.Response.ID != "models" || msg.Response.Subtype != "success" {
			continue
		}
		var choices []proto.ModelChoice
		for _, model := range msg.Response.Data.Models {
			if model.Value != "" {
				choices = append(choices, proto.ModelChoice{
					ID: model.Value, Name: model.DisplayName, Description: model.Description, Efforts: model.Efforts,
				})
			}
		}
		if len(choices) > 0 {
			return choices, nil
		}
	}
	return nil, errors.New("Claude Code returned no models")
}
