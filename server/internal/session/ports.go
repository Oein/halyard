package session

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"slices"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
)

// HandleMCP serves a tool call from a session's MCP server (sailboat mcp).
func (m *Manager) HandleMCP(req ipc.Request) (any, error) {
	l := m.get(req.Session)
	if l == nil || req.Token != l.token {
		return nil, errors.New("this session is not running in Halyard")
	}
	var args struct {
		Port  int    `json:"port"`
		Label string `json:"label"`
		Path  string `json:"path"`
	}
	_ = json.Unmarshal(req.Payload, &args)
	switch req.Event {
	case "share_port":
		return l.sharePort(args.Port, args.Label, args.Path)
	case "unshare_port":
		return l.unsharePort(args.Port)
	case "list_shared_ports":
		l.mu.Lock()
		ports := l.portsLocked()
		l.mu.Unlock()
		if len(ports) == 0 {
			return "No ports are shared.", nil
		}
		var b strings.Builder
		for _, p := range ports {
			fmt.Fprintf(&b, "%d %s %s\n", p.Port, p.Path, p.Label)
		}
		return b.String(), nil
	}
	return nil, fmt.Errorf("no tool %q", req.Event)
}

// listening tells whether something takes connections on port, on
// either loopback address.
func listening(port int) bool {
	for _, host := range []string{"127.0.0.1", "::1"} {
		c, err := net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(port)), 500*time.Millisecond)
		if err == nil {
			c.Close()
			return true
		}
	}
	return false
}

func (l *live) sharePort(port int, label, path string) (string, error) {
	if port < 1 || port > 65535 {
		return "", errors.New("port must be 1 to 65535")
	}
	if !listening(port) && !l.m.listeningIn(l, port) {
		return "", fmt.Errorf("nothing is listening on port %d; start the server first", port)
	}
	if path == "" || path[0] != '/' {
		path = "/" + path
	}
	label = strings.TrimSpace(label)
	if r := []rune(label); len(r) > 60 {
		label = string(r[:60])
	}
	l.mu.Lock()
	if l.ports == nil {
		l.ports = map[int]proto.SharedPort{}
	}
	_, again := l.ports[port]
	l.ports[port] = proto.SharedPort{Port: port, Label: label, Path: path, SharedAt: time.Now()}
	l.mu.Unlock()
	l.broadcastNow()
	if again {
		return fmt.Sprintf("Port %d was shared already; updated.", port), nil
	}
	return fmt.Sprintf("Shared port %d: the user can open it in the Halyard app now. It is unshared when this session ends.", port), nil
}

func (l *live) unsharePort(port int) (string, error) {
	l.mu.Lock()
	_, ok := l.ports[port]
	delete(l.ports, port)
	l.mu.Unlock()
	if !ok {
		return "", fmt.Errorf("port %d is not shared", port)
	}
	l.broadcastNow()
	return fmt.Sprintf("Port %d is no longer shared.", port), nil
}

func (l *live) portsLocked() []proto.SharedPort {
	var out []proto.SharedPort
	for _, p := range l.ports {
		out = append(out, p)
	}
	slices.SortFunc(out, func(a, b proto.SharedPort) int { return a.Port - b.Port })
	return out
}

// ownNetwork reports whether Docker mode's containers keep their ports to
// themselves: any network but the machine's own.
func (m *Manager) ownNetwork() bool {
	if m.cfg == nil {
		return false
	}
	if network := m.cfg.Docker.Network; network != "" {
		return network != "host"
	}
	foreign, _ := m.foreign()
	return foreign
}

// listeningIn reports whether something listens on port inside the
// container of l, a Docker mode session whose ports are its own.
func (m *Manager) listeningIn(l *live, port int) bool {
	if l.prepared == nil || !l.isPrepared() || !m.ownNetwork() {
		return false
	}
	return sail.Listening(m.cfg.DockerPath(), sail.ContainerName(l.id), m.self, port)
}

// DialContainer connects to port in a running Docker mode session's
// container, for the app's port forwarding when nothing listens on the
// machine itself: first in the sessions that shared the port.
func (m *Manager) DialContainer(port int) (net.Conn, error) {
	if !m.ownNetwork() {
		return nil, errors.New("no containers with ports of their own")
	}
	var shared, others []string
	m.mu.Lock()
	for id, l := range m.lives {
		if l.prepared == nil || !l.isPrepared() {
			continue
		}
		l.mu.Lock()
		_, ok := l.ports[port]
		l.mu.Unlock()
		if ok {
			shared = append(shared, id)
		} else {
			others = append(others, id)
		}
	}
	m.mu.Unlock()
	slices.Sort(shared)
	slices.Sort(others)
	for _, id := range append(shared, others...) {
		if conn, err := sail.DialIn(m.cfg.DockerPath(), sail.ContainerName(id), m.self, port); err == nil {
			return conn, nil
		}
	}
	return nil, fmt.Errorf("nothing is listening on port %d", port)
}
