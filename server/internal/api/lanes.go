package api

import (
	"remotecl/server/internal/secure"
	"remotecl/server/internal/store"
)

func (h *Hub) reserveLane(peer []byte, hello secure.Hello) (*client, store.Device, func(), bool) {
	if hello.Pair != "" || (hello.Lane != "terminal" && hello.Lane != "transfer") {
		return nil, store.Device{}, nil, false
	}
	d, ok := h.Store.DeviceByKey(peer)
	if !ok {
		return nil, store.Device{}, nil, false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	parent := h.streamSessions[hello.Parent]
	if parent == nil || parent.ctx.Err() != nil || parent.device.ID != d.ID ||
		parent.guest != d.Guest || parent.lanes[hello.Lane] {
		return nil, store.Device{}, nil, false
	}
	if parent.lanes == nil {
		parent.lanes = make(map[string]bool)
	}
	parent.lanes[hello.Lane] = true
	return parent, d, func() {
		h.mu.Lock()
		delete(parent.lanes, hello.Lane)
		h.mu.Unlock()
	}, true
}

func laneAllows(lane, method string) bool {
	switch lane {
	case "terminal":
		return method == "terminal.attach" || method == "terminal.detach"
	case "transfer":
		switch method {
		case "fs.read", "fs.write", "upload.get", "upload.put", "project.history", "session.events", "session.agent":
			return true
		}
		return false
	default:
		return lane == ""
	}
}
