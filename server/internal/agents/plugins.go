package agents

import (
	"strings"

	"remotecl/server/internal/plugins"
)

type PluginHandler struct {
	Manifest plugins.Plugin
	spec     plugins.Agent
}

// Args uses a stable sailboat session ID even when no transcript is available.
func (h *PluginHandler) Args(sessionID string, started bool) []string {
	args := append([]string(nil), h.spec.Args...)
	if started {
		args = append(args, h.spec.Resume...)
	}
	for i, arg := range args {
		args[i] = strings.ReplaceAll(arg, "{id}", sessionID)
	}
	return args
}

// RegisterPlugins extends Catalog once at startup, before serving requests.
// Replacements remain separate so existing sessions and clients that opt
// out can still launch the original handler.
func RegisterPlugins(loaded []plugins.Plugin) {
	for _, plugin := range loaded {
		for _, spec := range plugin.Agents {
			if _, exists := Find(spec.ID); exists {
				continue
			}
			Catalog = append(Catalog, Agent{
				ID: spec.ID, Name: spec.Name, Cmds: []string{spec.Command}, Paste: spec.Paste,
				Plugin: &PluginHandler{Manifest: plugin, spec: spec},
			})
		}
	}
}
