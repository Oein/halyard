package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"sync"
	"time"

	"github.com/coder/websocket"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/plugins"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/session"
	"remotecl/server/internal/store"
	"remotecl/server/internal/sysstat"
)

type client struct {
	hub    *Hub
	conn   link
	device store.Device
	// guest: the connection came in through a share and reaches only its
	// grants (see share.go). web: from a browser, not a paired device.
	guest  bool
	web    bool
	grants grants
	out    chan []byte
	ctx    context.Context
	cancel context.CancelFunc
	// why the connection ended, when this side ended it (see drop).
	why string

	// The parent owns lane reservations under the hub mutex.
	lane  string
	lanes map[string]bool

	// bulk carries forwarded port data; it is sent only when out is empty.
	bulk chan []byte

	// stream: terminal output goes as proto's terminal messages, and the
	// app says what it has taken of it.
	stream          bool
	resumeTerminal  bool
	trackOperations bool
	// ping returns once the app's end has answered a WebSocket ping, and so
	// has had all that was sent before it; nil where there is none.
	ping func(context.Context) error
	// wake tells the write loop of terminal output (see terminal.go).
	wake chan struct{}

	mu         sync.Mutex
	subs       map[string]bool
	terms      map[string]*term
	inFlight   int // terminal output the app has yet to take
	unasked    int // part of inFlight no ping was sent after yet (see ask)
	ports      map[string]net.Conn
	nextStream int
}

// The time a link may move nothing before it is taken as gone. Generous:
// on a link that loses packets TCP waits longer between its tries each
// time (half a minute after a few), and a connection ended for that costs
// more than the wait, a reconnect and a resync over that same link.
const (
	// keepaliveEvery is how often the app is pinged.
	keepaliveEvery = 25 * time.Second
	// stalledAfter is how long an answer to a ping, or a message being
	// sent, may take.
	stalledAfter = 60 * time.Second
)

// drop ends the connection, noting why for the log.
func (c *client) drop(why string) {
	c.mu.Lock()
	if c.why == "" {
		c.why = why
	}
	c.mu.Unlock()
	c.cancel()
}

// endedBy is why the connection ended, as far as this side knows.
func (c *client) endedBy() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.why == "" {
		return "closed"
	}
	return c.why
}

func (c *client) subscribed(id string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.subs[id]
}

func jsonPush(event string, data any) ([]byte, error) {
	return json.Marshal(proto.Push{Event: event, Data: data})
}

func (c *client) push(event string, data any) {
	b, err := jsonPush(event, data)
	if err != nil {
		log.Printf("api: marshal %s: %v", event, err)
		return
	}
	c.enqueue(b)
}

// enqueue never blocks: a client too slow to keep up is dropped and will
// resynchronise when it reconnects.
func (c *client) enqueue(b []byte) {
	select {
	case c.out <- b:
	case <-c.ctx.Done():
	default:
		log.Printf("api: %s is not keeping up; disconnecting", c.device.Name)
		c.drop("not keeping up")
	}
}

// writeLoop sends replies and pushes, taking turns with terminal output,
// and forwarded port data when there is neither.
func (c *client) writeLoop() {
	later := time.NewTimer(time.Hour)
	defer later.Stop()
	for terminalNext := true; ; terminalNext = !terminalNext {
		b, wait := c.nextMessage(terminalNext)
		if b == nil {
			var due <-chan time.Time
			if wait > 0 {
				later.Reset(wait)
				due = later.C
			}
			select {
			case <-c.ctx.Done():
			case b = <-c.out:
			case b = <-c.bulk:
			case <-c.wake:
			case <-due:
			}
		}
		if c.ctx.Err() != nil {
			c.conn.Close()
			return
		}
		if b == nil {
			continue
		}
		if !c.send(b) {
			return
		}
		c.ask()
	}
}

func (c *client) send(b []byte) bool {
	ctx, cancel := context.WithTimeout(c.ctx, stalledAfter)
	defer cancel()
	if err := c.conn.Send(ctx, b); err != nil {
		c.drop(fmt.Sprintf("send %d bytes: %v", len(b), err))
		return false
	}
	return true
}

// nextMessage returns a message that is ready to go, terminal output
// before others or after them, or nil and when to look for output again.
func (c *client) nextMessage(terminalFirst bool) (b []byte, wait time.Duration) {
	if terminalFirst {
		if b, wait = c.terminalMessage(); b != nil {
			return b, 0
		}
	}
	select {
	case b = <-c.out:
		return b, 0
	default:
	}
	if !terminalFirst {
		return c.terminalMessage()
	}
	return nil, wait
}

func (c *client) keepalive(ws *websocket.Conn) {
	t := time.NewTicker(keepaliveEvery)
	defer t.Stop()
	for {
		select {
		case <-c.ctx.Done():
			return
		case <-t.C:
			ctx, cancel := context.WithTimeout(c.ctx, stalledAfter)
			err := ws.Ping(ctx)
			cancel()
			if err != nil {
				c.drop(fmt.Sprintf("keepalive: %v", err))
				return
			}
		}
	}
}

func (c *client) readLoop() {
	for {
		b, err := c.conn.Recv(c.ctx)
		if err != nil {
			c.drop(fmt.Sprintf("receive: %v", err))
			return
		}
		if c.ctx.Err() != nil {
			return
		}
		if n, ok := proto.DecodeTerminalAck(b); ok && c.stream {
			c.terminalTaken(n)
			continue
		}
		var req proto.Request
		if err := json.Unmarshal(b, &req); err != nil {
			continue
		}
		// Keystrokes must reach the terminal in the order they were typed,
		// so those requests run inline. The rest run concurrently so a slow
		// one (git clone) does not hold up others; clients match responses
		// by id.
		if ordered[req.Method] || c.lane != "" {
			c.respond(req)
		} else {
			go c.respond(req)
		}
	}
}

// ordered methods are quick and order-sensitive.
var ordered = map[string]bool{
	"terminal.attach":   true,
	"terminal.detach":   true,
	"terminal.input":    true,
	"terminal.resize":   true,
	"session.key":       true,
	"session.interrupt": true,
	"port.write":        true,
	"port.close":        true,
}

func (c *client) respond(req proto.Request) {
	resp := c.operationResponse(req)
	resp.ID = req.ID
	b, err := json.Marshal(resp)
	if err != nil {
		b, _ = json.Marshal(proto.Response{ID: req.ID, Error: &proto.Error{Code: proto.ErrInternal, Message: err.Error()}})
	}
	// The transfer connection handles one RPC at a time, including its
	// write. Large replies cannot accumulate while the peer is slow.
	if c.lane == "transfer" {
		c.send(b)
		return
	}
	c.enqueue(b)
}

func toError(err error) *proto.Error {
	var pe *proto.Error
	switch {
	case errors.As(err, &pe):
		return pe
	case errors.Is(err, session.ErrNotFound), errors.Is(err, store.ErrNotFound):
		return &proto.Error{Code: proto.ErrNotFound, Message: err.Error()}
	case errors.Is(err, session.ErrRunning), errors.Is(err, session.ErrStopped), errors.Is(err, session.ErrExists), errors.Is(err, session.ErrFileChanged):
		return &proto.Error{Code: proto.ErrConflict, Message: err.Error()}
	}
	return &proto.Error{Code: proto.ErrBadRequest, Message: err.Error()}
}

func bad(format string, a ...any) error {
	return &proto.Error{Code: proto.ErrBadRequest, Message: fmt.Sprintf(format, a...)}
}

func decode[T any](raw json.RawMessage) (T, error) {
	var v T
	if len(raw) == 0 {
		return v, nil
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		return v, bad("params: %v", err)
	}
	return v, nil
}

type empty struct{}

func (c *client) handle(req proto.Request) (any, error) {
	if !laneAllows(c.lane, req.Method) {
		return nil, bad("method is unavailable on this stream connection")
	}
	h, m := c.hub, c.hub.mgr
	if req.Method == "operation.status" && c.trackOperations && c.lane == "" {
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return h.operations.status(operationKey{c.device.ID, p.ID}), nil
	}
	if c.guest {
		if res, done, err := c.guestHandle(req); done || err != nil {
			return res, err
		}
	}
	switch req.Method {
	case "server.info":
		return h.info(c), nil

	case "project.list":
		return m.Projects(), nil
	case "project.add":
		p, err := decode[proto.ProjectAddParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.AddProject(p)
	case "project.clone":
		p, err := decode[proto.ProjectCloneParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.CloneProject(c.ctx, p)
	case "project.update":
		p, err := decode[proto.ProjectUpdateParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.UpdateProject(p)
	case "github.status":
		return session.GitHubStatus(c.ctx), nil
	case "github.owners":
		owners, err := session.GitHubOwners(c.ctx)
		return orEmpty(owners), err
	case "github.repos":
		p, err := decode[proto.GitHubReposParams](req.Params)
		if err != nil {
			return nil, err
		}
		if p.Kind == "" {
			// An app from before owners and pages: a plain list.
			repos, err := m.GitHubReposLegacy(c.ctx)
			return orEmpty(repos), err
		}
		return m.GitHubRepos(c.ctx, p)
	case "session.setFast":
		p, err := decode[proto.SessionSetFastParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetFast(p.ID, p.Enabled)
	case "session.setEffort":
		p, err := decode[proto.SessionSetEffortParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetEffort(p.ID, p.Effort)
	case "session.claudeModels":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.ClaudeModels(c.ctx, p.ID)
	case "session.setModel":
		p, err := decode[proto.SessionSetModelParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetModel(p.ID, p.Model, p.Effort)
	case "session.setAgent":
		p, err := decode[proto.SessionSetAgentParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetAgent(p.ID, p.Agent)
	case "session.setAccount", "account.list", "account.login", "account.loginCode", "account.loginCancel",
		"account.rename", "account.setBadge", "account.setDefault", "account.setDisabled", "account.remove":
		return c.handleAccounts(req)
	case "session.setWorktree":
		p, err := decode[proto.SessionSetWorktreeParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetWorktree(p.ID, p.On)
	case "session.setMode":
		p, err := decode[proto.SessionSetModeParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.SetMode(p.ID, p.Mode)
	case "project.rename":
		p, err := decode[proto.ProjectRenameParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.RenameProject(p.ID, p.Name)
	case "project.remove":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.RemoveProject(p.ID)
	case "project.history":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.History(p.ID)
	case "fs.complete":
		p, err := decode[proto.FSCompleteParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Complete(p.SessionID, p.Query)
	case "plugin.list":
		list := make([]map[string]any, 0, len(h.Plugins))
		for _, p := range h.Plugins {
			list = append(list, p.Public(func(id string) bool { a, ok := agents.Find(id); return ok && a.Path() != "" }))
		}
		return map[string]any{"plugins": list}, nil
	case "plugin.call":
		p, err := decode[plugins.Request](req.Params)
		if err != nil {
			return nil, err
		}
		return plugins.Call(c.ctx, h.Plugins, p)
	case "fs.list":
		p, err := decode[proto.FSListParams](req.Params)
		if err != nil {
			return nil, err
		}
		return session.FSList(p)
	case "fs.read":
		p, err := decode[proto.FSReadParams](req.Params)
		if err != nil {
			return nil, err
		}
		return session.FSRead(p)
	case "fs.write":
		p, err := decode[proto.FSWriteParams](req.Params)
		if err != nil {
			return nil, err
		}
		return session.FSWrite(p)

	case "session.list":
		p, err := decode[proto.SessionListParams](req.Params)
		if err != nil {
			return nil, err
		}
		return orEmpty(m.List(p)), nil
	case "session.commands":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Commands(p.ID)
	case "session.skills":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Skills(c.ctx, p.ID)
	case "session.get":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Info(p.ID)
	case "session.create":
		p, err := decode[proto.SessionCreateParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Create(p)
	case "session.convert":
		p, err := decode[proto.SessionConvertParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Convert(p)
	case "session.import":
		p, err := decode[proto.SessionImportParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Import(p)
	case "session.resume":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Resume(p.ID)
	case "session.rewind":
		p, err := decode[proto.SessionRewindParams](req.Params)
		if err != nil {
			return nil, err
		}
		text, err := m.Rewind(p.ID, p.UUID, p.Restore)
		if err != nil {
			return nil, err
		}
		return proto.SessionRewindResult{Text: text}, nil
	case "session.kill":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.Kill(p.ID)
	case "session.delete":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.Delete(p.ID)
	case "session.rename":
		p, err := decode[proto.SessionRenameParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Rename(p.ID, p.Title)
	case "session.archive":
		p, err := decode[proto.SessionArchiveParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Archive(p.ID, p.Archived)
	case "session.promote":
		p, err := decode[proto.SessionPromoteParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Promote(p)
	case "session.subscribe":
		p, err := decode[proto.SessionSubscribeParams](req.Params)
		if err != nil {
			return nil, err
		}
		// Subscribe before reading the timeline, so nothing falls between
		// the snapshot and live events; clients drop duplicates by seq.
		c.mu.Lock()
		c.subs[p.ID] = true
		c.mu.Unlock()
		info, err := m.SubscriptionInfo(p.ID)
		if err != nil {
			c.unsubscribe(p.ID)
			return nil, err
		}
		limit := 0
		if p.SinceSeq == 0 {
			limit = 300 // older events are paged in with session.events
		}
		evs, goals, err := m.Subscription(p.ID, p.SinceSeq, limit)
		if err != nil {
			return nil, err
		}
		if n := len(evs); n > 0 {
			info.LastSeq = evs[n-1].Seq
		}
		return proto.SessionSubscribeResult{Session: info, Events: orEmpty(evs), Goals: goals, Btws: orEmpty(m.Btws(p.ID))}, nil
	case "session.unsubscribe":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		c.unsubscribe(p.ID)
		return empty{}, nil
	case "session.agent":
		p, err := decode[proto.SessionAgentParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.AgentPage(p)
	case "session.events":
		p, err := decode[proto.SessionEventsParams](req.Params)
		if err != nil {
			return nil, err
		}
		evs, err := m.EventsBefore(p.ID, p.BeforeSeq, p.Limit)
		return orEmpty(evs), err
	case "session.input":
		p, err := decode[proto.SessionInputParams](req.Params)
		if err != nil {
			return nil, err
		}
		if p.Text == "" && len(p.Attachments) == 0 {
			return nil, bad("text is empty")
		}
		return empty{}, m.Input(p.ID, p.Text, p.Attachments)
	case "session.interrupt":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.Interrupt(p.ID)
	case "session.sendNow":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.SendNow(p.ID)
	case "session.dropQueued":
		p, err := decode[proto.SessionDropQueuedParams](req.Params)
		if err != nil {
			return nil, err
		}
		if p.Text == "" {
			return nil, bad("text is empty")
		}
		return empty{}, m.DropQueued(p.ID, p.Text)
	case "session.key":
		p, err := decode[proto.SessionKeyParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.Key(p.ID, p.Key)
	case "permission.respond":
		p, err := decode[proto.PermissionRespondParams](req.Params)
		if err != nil {
			return nil, err
		}
		switch p.Behavior {
		case "allow", "deny", "terminal":
		default:
			return nil, bad("behavior must be allow, deny or terminal")
		}
		return empty{}, m.RespondPermission(p)

	case "terminal.attach":
		p, err := decode[proto.TerminalAttachParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, c.attach(p)
	case "terminal.detach":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		c.detach(p.ID)
		return empty{}, nil
	case "terminal.resize":
		p, err := decode[proto.TerminalResizeParams](req.Params)
		if err != nil {
			return nil, err
		}
		proc, err := m.Process(p.ID)
		if err != nil {
			return nil, err
		}
		err = proc.Resize(p.Cols, p.Rows)
		if p.Redraw {
			go proc.Repaint()
		}
		return empty{}, err
	case "terminal.input":
		p, err := decode[proto.TerminalInputParams](req.Params)
		if err != nil {
			return nil, err
		}
		proc, err := m.Process(p.ID)
		if err != nil {
			return nil, err
		}
		if p.Cols > 0 && p.Rows > 0 {
			_ = proc.Resize(p.Cols, p.Rows)
		}
		m.Touch(p.ID)
		return empty{}, proc.Write(p.Data)

	case "job.list":
		return orEmpty(m.Jobs()), nil
	case "shell.open":
		p, err := decode[proto.ShellOpenParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.OpenShell(p)
	case "usage.get":
		var p struct {
			Refresh bool `json:"refresh"`
		}
		_ = json.Unmarshal(req.Params, &p)
		if p.Refresh {
			go m.RefreshUsage()
		}
		return orEmpty(m.Usage()), nil
	case "usage.history":
		p, err := decode[proto.UsageHistoryParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.UsageHistory(p), nil
	case "system.get":
		return sysstat.Get(), nil
	case "agent.list":
		return m.Agents(), nil
	case "shell.list":
		return orEmpty(m.Shells()), nil
	case "shell.close":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.CloseShell(p.ID)
	case "job.remove":
		p, err := decode[proto.JobRemoveParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.RemoveJob(p.ID)

	case "task.output":
		p, err := decode[proto.TaskOutputParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.TaskOutput(p.SessionID, p.TaskID)
	case "port.list":
		ports, err := ListeningPorts()
		return orEmpty(ports), err
	case "port.open":
		p, err := decode[proto.PortOpenParams](req.Params)
		if err != nil {
			return nil, err
		}
		return c.portOpen(p)
	case "port.write":
		p, err := decode[proto.PortWriteParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, c.portWrite(p)
	case "port.close":
		p, err := decode[proto.PortStreamParams](req.Params)
		if err != nil {
			return nil, err
		}
		c.portClose(p.Stream)
		return empty{}, nil

	case "upload.put":
		p, err := decode[proto.UploadPutParams](req.Params)
		if err != nil {
			return nil, err
		}
		if len(p.Data) > 20<<20 {
			return nil, bad("send pieces of at most 20 MB")
		}
		return m.SaveUpload(p)
	case "upload.get":
		p, err := decode[proto.UploadGetParams](req.Params)
		if err != nil {
			return nil, err
		}
		b, err := m.ReadUpload(p.SessionID, p.ID)
		if err != nil {
			return nil, err
		}
		return proto.UploadGetResult{Data: b}, nil

	case "device.list":
		return h.devices(c.device.ID), nil
	case "device.revoke":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		if err := h.Store.DeleteDevice(p.ID); err != nil {
			return nil, err
		}
		if p.ID != c.device.ID {
			h.DisconnectDevice(p.ID)
		} else {
			// Answer first, then hang up.
			time.AfterFunc(500*time.Millisecond, func() { h.DisconnectDevice(p.ID) })
		}
		return empty{}, nil
	case "share.create":
		p, err := decode[proto.ShareCreateParams](req.Params)
		if err != nil {
			return nil, err
		}
		return h.CreateShare(p, c.device.Name)
	case "share.list":
		return h.shares(), nil
	case "share.revoke":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		if _, ok := h.Store.Share(p.ID); !ok {
			return nil, store.ErrNotFound
		}
		log.Printf("api: %s ended share %s", c.device.Name, p.ID)
		return empty{}, h.RevokeShares(p.ID)
	case "server.pair":
		p, err := decode[proto.PairParams](req.Params)
		if err != nil {
			return nil, err
		}
		pr, err := h.NewPairing(time.Duration(p.TTLSec)*time.Second, p.Uses)
		if err != nil {
			return nil, err
		}
		log.Printf("api: %s made a pairing code for %d device(s)", c.device.Name, max(p.Uses, 1))
		return pr, nil
	case "notifications.setMute":
		p, err := decode[proto.SetMuteParams](req.Params)
		if err != nil {
			return nil, err
		}
		return c.setMute(p)
	case "server.setIdleStop":
		p, err := decode[proto.ServerSetIdleStopParams](req.Params)
		if err != nil {
			return nil, err
		}
		if p.Minutes < 0 || p.Minutes > 7*24*60 {
			return nil, bad("idle minutes must be 0 to a week")
		}
		if err := h.Store.SetIdleStopMinutes(p.Minutes); err != nil {
			return nil, err
		}
		return h.info(c), nil
	case "server.setClaudeUsageAuto":
		p, err := decode[proto.ServerSetClaudeUsageAutoParams](req.Params)
		if err != nil {
			return nil, err
		}
		if err := m.SetClaudeUsageAuto(p.Enabled); err != nil {
			return nil, err
		}
		log.Printf("api: %s turned asking for Claude usage %s", c.device.Name, map[bool]string{true: "on", false: "off"}[p.Enabled])
		h.each(func(o *client) { o.push(proto.PushServerInfo, h.info(o)) })
		return h.info(c), nil
	case "server.setDockerMode":
		p, err := decode[proto.ServerSetDockerModeParams](req.Params)
		if err != nil {
			return nil, err
		}
		if err := m.SetDockerMode(p.Enabled); err != nil {
			return nil, err
		}
		log.Printf("api: %s turned Docker mode %s", c.device.Name, map[bool]string{true: "on", false: "off"}[p.Enabled])
		h.each(func(o *client) { o.push(proto.PushServerInfo, h.info(o)) })
		return h.info(c), nil
	case "server.setContainerRetention":
		p, err := decode[proto.ServerSetContainerRetentionParams](req.Params)
		if err != nil {
			return nil, err
		}
		if p.Minutes < 0 || p.Minutes > 365*24*60 {
			return nil, bad("container retention must be 0 to a year of minutes")
		}
		if err := h.Store.SetContainerRetentionMinutes(p.Minutes); err != nil {
			return nil, err
		}
		go m.RemoveIdleContainers(time.Now())
		h.each(func(o *client) { o.push(proto.PushServerInfo, h.info(o)) })
		return h.info(c), nil
	case "sailfile.templates":
		return m.SailTemplates(), nil
	case "sailfile.get":
		p, err := decode[proto.SailfileGetParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Sailfile(p.ProjectID)
	case "sailfile.put":
		p, err := decode[proto.SailfilePutParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.PutSailfile(p)
	case "server.setProjectsDir":
		p, err := decode[proto.ServerSetProjectsDirParams](req.Params)
		if err != nil {
			return nil, err
		}
		if err := m.SetProjectsDir(p.Path); err != nil {
			return nil, err
		}
		// Every device shows the folder.
		h.each(func(o *client) { o.push(proto.PushServerInfo, h.info(o)) })
		return h.info(c), nil
	case "server.rename":
		p, err := decode[proto.ServerRenameParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, h.Rename(p.Name)
	case "device.rename":
		p, err := decode[proto.DeviceRenameParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, h.Store.UpdateDevice(c.device.ID, func(d *store.Device) { d.Name = p.Name })
	case "push.register":
		p, err := decode[proto.PushRegisterParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, h.Store.UpdateDevice(c.device.ID, func(d *store.Device) { d.APNsToken, d.APNsSandbox = p.Token, p.Sandbox })
	}
	return nil, bad("unknown method %q", req.Method)
}

func (c *client) unsubscribe(id string) {
	c.mu.Lock()
	delete(c.subs, id)
	c.mu.Unlock()
}

func orEmpty[T any](s []T) []T {
	if s == nil {
		return []T{}
	}
	return s
}
