package api

import (
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

func (c *client) setMute(p proto.SetMuteParams) (any, error) {
	h := c.hub
	if p.Scope == "device" {
		if p.Until < proto.MuteForever {
			return nil, bad("invalid mute deadline")
		}
		return empty{}, h.Store.UpdateDevice(c.device.ID, func(d *store.Device) { d.MuteUntil = p.Until })
	}

	var until int64
	switch p.Minutes {
	case -1:
		until = proto.MuteForever
	case 0:
	case 15, 30, 60, 180, 300, 720, 1440:
		until = time.Now().Add(time.Duration(p.Minutes) * time.Minute).UnixMilli()
	default:
		return nil, bad("invalid mute duration")
	}

	switch p.Scope {
	case "server":
		if err := h.Store.SetServerMute(until); err != nil {
			return nil, err
		}
		h.each(func(peer *client) { peer.push(proto.PushServerInfo, h.info(peer)) })
	case "project":
		if _, err := h.Store.UpdateProject(p.ID, func(project *store.Project) {
			project.DoNotDisturb = until == proto.MuteForever
			project.MuteUntil = until
		}); err != nil {
			return nil, err
		}
		h.ProjectsChanged()
	case "session":
		if _, err := h.Store.UpdateSession(p.ID, func(s *store.Session) { s.MuteUntil = until }); err != nil {
			return nil, err
		}
		info, err := h.mgr.Info(p.ID)
		if err != nil {
			return nil, err
		}
		h.SessionState(info)
	default:
		return nil, bad("unknown mute scope")
	}
	return empty{}, nil
}
