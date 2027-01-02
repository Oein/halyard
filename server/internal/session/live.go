package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"

	"remotecl/server/internal/vt10x"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
	"remotecl/server/internal/store"
)

// live is a session whose claude is running.
type live struct {
	m         *Manager
	id        string
	projectID string
	account   string // the Claude account it runs on (store.Session.Account)
	token     string
	proc      *claude.Process
	gone      chan struct{} // closed after the process exits and is cleaned up
	ready     chan struct{} // closed once the TUI accepts input
	readyOnce sync.Once
	// A Docker mode session: prepared closes once the agent runs in its
	// container; until then preparing says what its terminal is doing.
	prepared     chan struct{}
	preparedOnce sync.Once
	preparing    string
	// typing is held while sailboat types into the input box, so that a
	// message sent and a queued one taken out (queue.go) do not mix keys.
	typing sync.Mutex

	mu         sync.Mutex
	state      string
	claudeID   string
	transcript string
	events     []proto.Event
	tailCancel context.CancelFunc
	tailDone   chan struct{}
	status     json.RawMessage
	pending    map[string]*pending
	order      []string // pending request ids, oldest first
	preTool    map[string]string
	lastText   string
	exitErr    string
	screen     claude.Screen
	trusted    bool
	resumed    bool // started to go on with an earlier conversation
	// texts counts the replies read from the transcript; textsAtPrompt is
	// the count when the last prompt was submitted (see alertDone).
	texts         int
	textsAtPrompt int
	// term draws the TUI as a terminal would, to read menus off it.
	term      vt10x.Terminal
	menuCheck *time.Timer
	menuKey   string      // the menu on screen, "" for none
	cutShort  bool        // an Esc-interrupted turn on screen is being handled
	idleCheck *time.Timer // the screen shows no turn while the state says working (menu.go)
	menuReq   string      // its request id
	menuPrev  string      // the state before it appeared
	mode      string      // live permission mode, from the footer or hooks
	btw       *btwWait
	agents    []proto.AgentInfo
	tasks     []proto.TaskInfo
	// taskOut is each Codex background script's output, by task id
	// (Codex writes no output file).
	taskOut   map[string]string
	workflows []proto.WorkflowRun
	artifacts []proto.ArtifactInfo
	shell     *proto.RunningShell
	// The reply being written, off the screen (see stream.go).
	// leaf is where the conversation was rewound to until the next
	// message is written ("" for its end); active caches what is shown.
	dim         claude.DimMarker
	submits     int                      // UserPromptSubmit hooks so far
	ports       map[int]proto.SharedPort // shared by Claude (share_port); gone with this live
	agent       agents.Agent             // another agent than Claude Code (its ID set), see agent.go
	codexQueue  []string                 // queued previews from the Codex TUI
	queue       []string                 // Claude Code's queued messages, from the transcript
	popAlls     int                      // times its queue was taken back into the input box
	osc         string                   // the agent's last OSC 7501 state
	sawWork     bool                     // the agent showed it was working since it was last idle or waiting
	oscErr      bool                     // the agent reported an error not yet alerted (state=error)
	outAt       time.Time                // when the agent last wrote to its screen
	settleSince time.Time                // when the pending screen read was first due; zero when none is
	activeAt    time.Time                // the last sign of use, for stopping it when idle (idle.go)
	suggestion  string                   // the prompt Claude Code suggests in its input box
	leaf        string
	rewinding   bool
	active      []proto.Event
	activeLen   int
	activeLeaf  string
	streaming   claude.Streaming
	held        []string // Codex's held messages, off its screen
	streamTimer *time.Timer
	streamSeen  time.Time // when the reply streaming was last read off the screen
	workEnded   time.Time
	startedAt   time.Time // agents left unfinished before this belong to an earlier run
	ultracode   bool      // Claude Code's ultracode, as this run turned it
	// Codex's thread state, from its rollout (codexstate.go); codexWake is
	// closed and replaced on each change of it, for codexDrive to wait on.
	codex     agents.CodexState
	codexWake chan struct{}
	driving   bool // sailboat types a command into the agent itself (codexdrive.go)
	// codexModeWant is the mode codexSetMode is switching Codex to: what
	// the state read back meanwhile is shown as, where Codex tells
	// "default" and "acceptEdits" apart no more than by it.
	codexModeWant string
	// codexTurns: Codex's rollout has told a turn's start or end in this
	// run, and tells them from then on (codexstate.go): the screen no
	// longer tells a turn done. codexEnded are the turns whose end was
	// told.
	codexTurns bool
	codexEnded map[string]bool
	codexHooks bool // Codex runs sailboat's hooks (codexhooks.go)
	// Pi's extension reported in, and what it says pi is on (pihooks.go).
	piHooked                  bool
	piModel, piEffort, piWant string
	piCommands                []proto.SlashCommand // nil until told
	piRewound                 string               // the prompt pi last rewound to before
	errAlertAt                time.Time            // when Codex's last error was alerted (codexErrorAlert)
	tty                       ttyIO                // what keys go to: the process, or a test's fake

	stateTimer *time.Timer
	lastState  time.Time
}

type pending struct {
	req proto.PermissionRequest
	ch  chan proto.PermissionRespondParams
	// settled closes when the request was answered elsewhere (in the
	// terminal) while its hook still waits: the tool ran, or the turn is
	// over. Claude Code does not always drop the hook when that happens.
	settled chan struct{}
	done    bool
	// turnOver: settled because the turn ended (codexTurnEdge); the
	// session is idle, not back at work.
	turnOver bool
}

// settleLocked closes the hook requests answered in the terminal: those
// whose tool has a result now (toolUseIDs), or all of them (all).
func (l *live) settleLocked(toolUseIDs map[string]bool, all bool) {
	for _, p := range l.pending {
		if p.done || p.req.Kind == "menu" {
			continue
		}
		if all || p.req.ToolUseID != "" && toolUseIDs[p.req.ToolUseID] {
			p.done = true
			close(p.settled)
		}
	}
}

func newLive(m *Manager, s store.Session, token string) *live {
	return &live{
		m: m, id: s.ID, projectID: s.ProjectID, account: s.Account, token: token,
		gone: make(chan struct{}), ready: make(chan struct{}),
		state: proto.StateStarting, claudeID: s.ClaudeID,
		transcript: claude.FindTranscript(s.Cwd, s.ClaudeID),
		pending:    map[string]*pending{}, preTool: map[string]string{},
		startedAt: time.Now(),
		resumed:   s.Started,
	}
}

func (l *live) start(proc *claude.Process, firstPrompt string) {
	l.proc = proc
	cols, rows := proc.Size()
	l.term = vt10x.New(vt10x.WithSize(cols, rows))
	proc.Watch(l.watchScreen)
	l.mu.Lock()
	l.startTailLocked()
	l.mu.Unlock()
	l.broadcast()

	go func() {
		// A Docker mode session's terminal builds its image first, which
		// takes as long as it takes.
		if l.prepared != nil {
			select {
			case <-l.prepared:
			case <-proc.Done():
				return
			}
		}
		// Without hooks (a broken install, say) nothing would ever mark the
		// session ready; let input through after a while regardless.
		select {
		case <-l.ready:
		case <-time.After(15 * time.Second):
			l.markReady()
			l.setState(proto.StateIdle, false)
		case <-proc.Done():
		}
	}()
	if firstPrompt != "" {
		go func() {
			if l.prepared != nil {
				select {
				case <-l.prepared:
				case <-proc.Done():
					return
				}
			}
			if err := l.input(firstPrompt); err != nil {
				log.Printf("session %s: first prompt: %v", l.id, err)
			}
		}()
	}
	go l.watchAgents()
	go l.wait()
}

// watchAgents keeps l.agents up to date while claude runs, from the
// subagents folder next to the transcript, and notices background shells
// whose output file says they ended.
func (l *live) watchAgents() {
	var cache claude.AgentCache
	var wcache claude.WorkflowCache
	tick := time.NewTicker(1500 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-l.proc.Done():
			return
		case <-tick.C:
		}
		l.mu.Lock()
		path := l.transcript
		l.mu.Unlock()
		// Which ended (stopped, killed, done) the session's events tell.
		l.mu.Lock()
		ends := claude.AgentEnds(l.events)
		l.mu.Unlock()
		agents := cache.List(path, ends)
		for i := range agents {
			// Claude was stopped while it ran: it never finished.
			if agents[i].Running && agents[i].UpdatedAt.Before(l.startedAt) {
				agents[i].Running = false
			}
		}
		// Workflow runs, tied to the calls that launched them.
		l.mu.Lock()
		links := claude.WorkflowLinks(l.events)
		l.mu.Unlock()
		runs := wcache.List(path, links)
		for i := range runs {
			// Claude was stopped while it ran: the run went with it.
			if runs[i].Running && runs[i].UpdatedAt.Before(l.startedAt) {
				runs[i].Running, runs[i].Status, runs[i].EndedAt = false, "stopped", runs[i].UpdatedAt
				for j := range runs[i].Agents {
					runs[i].Agents[j].Running = false
				}
			}
		}
		l.mu.Lock()
		changed := !reflect.DeepEqual(agents, l.agents)
		if changed {
			l.agents = agents
		}
		if !reflect.DeepEqual(runs, l.workflows) {
			l.workflows, changed = runs, true
		}
		// A background shell that ended without its notification reaching
		// the transcript.
		for i := range l.tasks {
			if claude.EndFromOutput(&l.tasks[i]) {
				changed = true
			}
		}
		l.mu.Unlock()
		if changed {
			l.broadcastSoon()
		}
	}
}

func (l *live) wait() {
	<-l.proc.Done()
	l.mu.Lock()
	if err := l.proc.Err(); err != nil {
		l.exitErr = err.Error()
	}
	l.state = proto.StateExited
	for _, p := range l.pending {
		close(p.ch)
	}
	l.pending, l.order = map[string]*pending{}, nil
	l.mu.Unlock()
	log.Printf("session %s: claude exited (%v)", l.id, l.proc.Err())
	// Let the tail pick up the last lines claude wrote.
	time.Sleep(500 * time.Millisecond)
	l.mu.Lock()
	cancel, done := l.tailCancel, l.tailDone
	l.mu.Unlock()
	if cancel != nil { // no tail for other agents
		cancel()
		<-done
	}
	l.m.exited(l)
	close(l.gone)
}

// startTailLocked follows l.transcript from its first line.
func (l *live) startTailLocked() {
	if l.tailCancel != nil {
		l.tailCancel()
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	l.tailCancel, l.tailDone = cancel, done
	path := l.transcript
	var parser claude.LineParser = &claude.Parser{}
	if l.agent.ID != "" {
		parser = agents.NewParser(l.agent.ID)
	}
	receive := func(evs []proto.Event, replay bool) {
		if cp, ok := parser.(*agents.CodexParser); ok {
			l.applyCodexState(ctx, cp.State())
		}
		l.onTranscriptEvents(ctx, evs, replay)
	}
	codex := l.agent.ID == "codex"
	go func() {
		defer close(done)
		// A Codex rewind's segment goes on from the history before it.
		var prefix []byte
		if codex {
			var err error
			if prefix, err = agents.CodexPrefix(path); err != nil {
				log.Printf("session %s: %v", l.id, err)
			}
		}
		if err := claude.TailWithReplay(ctx, prefix, path, parser,
			func(evs []proto.Event) { receive(evs, true) },
			func(evs []proto.Event) { receive(evs, false) },
		); err != nil {
			log.Printf("session %s: tail %s: %v", l.id, path, err)
		}
	}()
}

func (l *live) onEvents(ctx context.Context, evs []proto.Event) {
	l.onTranscriptEvents(ctx, evs, false)
}

func (l *live) onTranscriptEvents(ctx context.Context, evs []proto.Event, replay bool) {
	if len(evs) == 0 {
		return
	}
	l.mu.Lock()
	if ctx.Err() != nil {
		// A tail that was replaced; its events belong to the old transcript.
		l.mu.Unlock()
		return
	}
	l.events = append(l.events, evs...)
	l.activeAt = time.Now()
	for _, e := range evs {
		if e.UUID != "" && !e.Sidechain {
			l.leaf = "" // written after a rewind: the conversation goes on from there
		}
	}
	tasksChanged := l.updateTasksLocked(evs)
	results := map[string]bool{}
	for _, e := range evs {
		if e.Kind == proto.KindToolResult && e.ToolUseID != "" {
			results[e.ToolUseID] = true
		}
	}
	if len(results) > 0 {
		l.settleLocked(results, false)
	}
	shellDone := false
	title, prompt := "", ""
	interrupted, settled, ultraChanged := false, false, false
	for _, e := range evs {
		switch e.Kind {
		case proto.KindShell, proto.KindInterrupted:
			if l.shell != nil && !e.Sidechain {
				// The command is in the transcript now.
				l.shell, shellDone = nil, true
			}
		}
		switch e.Kind {
		case proto.KindTitle:
			title = e.Text
		case proto.KindUser:
			if !e.Sidechain && prompt == "" {
				prompt = e.Text
			}
		case proto.KindAssistantText:
			if !e.Sidechain {
				l.lastText = e.Text
				l.texts++
				settled = true
			}
		case proto.KindInterrupted:
			interrupted = true
		case proto.KindQueued:
			l.queue = append(l.queue, e.Text)
		case proto.KindUnqueued:
			if i := slices.Index(l.queue, e.Text); i >= 0 {
				l.queue = slices.Delete(l.queue, i, i+1)
			}
			if bytes.Equal(e.Input, proto.PoppedAll) {
				l.popAlls++
			}
		case proto.KindUltracode:
			// Only this run's: a Claude Code started again starts with it
			// off, whatever the transcript it resumes says.
			if !e.Time.Before(l.startedAt.Add(-2*time.Second)) && l.ultracode != (e.Text == "on") {
				l.ultracode = e.Text == "on"
				ultraChanged = true
			}
		}
	}
	visible := evs
	if replay {
		visible = l.activeLocked()
		if len(visible) > 300 {
			visible = visible[len(visible)-300:]
		}
	}
	l.mu.Unlock()
	if len(visible) != 0 {
		l.m.n.SessionEvents(l.id, visible)
	}
	if ultraChanged {
		l.broadcast()
	}
	if settled {
		// The reply streaming in is in the transcript now.
		l.checkStream()
	}
	if title != "" {
		l.setTitle(title)
	} else if t := promptTitle(prompt); t != "" {
		// Claude Code gives no ai-title in some folders (scratch ones among
		// them), so the first message names the session until it does.
		changed := false
		if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) {
			if !s.TitleSet && defaultTitle(s.Title) {
				s.Title, changed = t, true
			}
		}); err == nil && changed {
			l.broadcast()
		}
	}
	if interrupted {
		l.setState(proto.StateIdle, false)
	}
	if shellDone {
		l.broadcast()
	} else if tasksChanged {
		l.broadcastSoon()
	}
}

// updateTasksLocked refreshes l.tasks when new events may start or end a
// background task, and reports whether they changed.
func (l *live) updateTasksLocked(evs []proto.Event) bool {
	relevant := len(l.events) == len(evs) // a fresh transcript
	for _, e := range evs {
		relevant = relevant || e.Kind == proto.KindToolResult || e.Kind == proto.KindTask
	}
	if !relevant {
		return false
	}
	artifacts := claude.Artifacts(l.events)
	artifactsChanged := !reflect.DeepEqual(artifacts, l.artifacts)
	l.artifacts = artifacts
	tasks := claude.Tasks(l.events)
	if l.agent.ID == "codex" {
		// Codex's background scripts (its exec cells); they have no output
		// file of Claude Code's to read.
		tasks, l.taskOut = agents.CodexTasks(l.events)
		for i := range tasks {
			if tasks[i].Running && tasks[i].StartedAt.Before(l.startedAt) {
				tasks[i].Running = false
			}
		}
	}
	for i := range tasks {
		if l.agent.ID == "codex" {
			break
		}
		t := &tasks[i]
		if t.OutputFile == "" {
			t.OutputFile = claude.TaskOutputPath(l.transcript, t.ID)
		}
		// Background tasks die with the claude that started them.
		if t.Running && t.StartedAt.Before(l.startedAt) {
			t.Running = false
		}
		claude.EndFromOutput(t)
	}
	if reflect.DeepEqual(tasks, l.tasks) {
		return artifactsChanged
	}
	l.tasks = tasks
	return true
}

func (l *live) watchScreen(b []byte) {
	l.mu.Lock()
	hit := l.screen.Feed(b)
	_, _ = l.term.Write(l.dim.Rewrite(b))
	l.btwOutputLocked(b)
	// Replies stream in as the TUI draws them, a few times a second.
	if l.streamTimer == nil {
		l.streamTimer = time.AfterFunc(streamEvery, l.checkStream)
	}
	// Read the screen once the TUI has finished drawing.
	if l.menuCheck == nil {
		l.menuCheck = time.AfterFunc(250*time.Millisecond, func() {
			l.checkMenu()
			l.checkSuggestion()
			l.checkScreenMode()
		})
	} else {
		l.menuCheck.Reset(250 * time.Millisecond)
	}
	if m := l.screen.Mode(); m != "" && m != l.mode {
		l.mode = m
		go l.modeChanged(m)
	}
	if !hit || l.trusted {
		l.mu.Unlock()
		return
	}
	if l.m.cfg.AutoTrust {
		l.trusted = true
		l.mu.Unlock()
		log.Printf("session %s: accepting the folder trust dialog", l.id)
		go l.acceptTrust()
		return
	}
	for _, p := range l.pending {
		if p.req.Kind == "trust" {
			l.mu.Unlock()
			return
		}
	}
	req := proto.PermissionRequest{SessionID: l.id, RequestID: randHex(8), Kind: "trust", CreatedAt: time.Now()}
	l.addPendingLocked(req)
	l.mu.Unlock()
	l.setState(proto.StateWaiting, false)
	l.m.n.Permission(req)
	l.alertWorded(proto.AlertPermission, l.trustDetail(),
		"Trust this folder?", "Claude Code is asking whether to trust the session's folder.")
}

// acceptTrust moves the trust dialog's cursor to "Yes" and confirms. The
// dialog ignores keys while it is still being drawn, so each step waits,
// and Enter is only pressed once the screen shows "Yes" selected: Enter on
// the default option would exit claude.
func (l *live) acceptTrust() {
	ok := l.proc.AcceptTrust(func() bool {
		l.mu.Lock()
		defer l.mu.Unlock()
		return l.screen.TrustYesSelected()
	})
	if !ok {
		log.Printf("session %s: could not select \"Yes\" in the trust dialog; answer it in the terminal view", l.id)
	}
}

// modeChanged records a new permission mode, so clients see it and a
// resume starts in it.
func (l *live) modeChanged(mode string) {
	if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) { s.PermissionMode = mode }); err != nil {
		log.Printf("session %s: %v", l.id, err)
	}
	l.broadcastSoon()
}

func (l *live) currentMode() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.mode
}

// validModes are the modes Shift+Tab cycles through.
var validModes = map[string]bool{"default": true, "acceptEdits": true, "plan": true, "bypassPermissions": true, "auto": true}

// setMode presses Shift+Tab until the footer shows mode.
func (l *live) setMode(mode string) error {
	if !validModes[mode] {
		return fmt.Errorf("unknown permission mode %q", mode)
	}
	for i := 0; i < 8; i++ {
		cur := l.currentMode()
		if cur == mode {
			return nil
		}
		if err := l.proc.Key("shift-tab"); err != nil {
			return err
		}
		for j := 0; j < 40 && l.currentMode() == cur; j++ {
			time.Sleep(50 * time.Millisecond)
		}
	}
	return fmt.Errorf("could not switch to %s", mode)
}

func (l *live) addPendingLocked(req proto.PermissionRequest) *pending {
	p := &pending{req: req, ch: make(chan proto.PermissionRespondParams, 1), settled: make(chan struct{})}
	l.pending[req.RequestID] = p
	l.order = append(l.order, req.RequestID)
	return p
}

func (l *live) removePendingLocked(id string) {
	delete(l.pending, id)
	for i, x := range l.order {
		if x == id {
			l.order = append(l.order[:i], l.order[i+1:]...)
			break
		}
	}
}

// awaitPrepared waits until a Docker mode session's agent runs in its
// container (at once for any other session), and reports false when the
// terminal ended first.
func (l *live) awaitPrepared() bool {
	if l.prepared == nil {
		return true
	}
	select {
	case <-l.prepared:
		return true
	case <-l.proc.Done():
		return false
	}
}

// isPrepared reports whether the agent itself is on the terminal.
func (l *live) isPrepared() bool {
	if l.prepared == nil {
		return true
	}
	select {
	case <-l.prepared:
		return true
	default:
		return false
	}
}

// sailPhase hears how far a Docker mode session's terminal is (package
// sail): building, starting, or running the agent at last.
func (l *live) sailPhase(phase string) {
	l.mu.Lock()
	if l.prepared == nil {
		l.mu.Unlock()
		return
	}
	switch phase {
	case sail.PhaseFetch, sail.PhaseBuild, sail.PhaseStart:
		l.preparing = phase
	case sail.PhaseRun:
		l.preparing = ""
		// The agent's screen starts here: what settled before was the build.
		l.settleSince = time.Time{}
		l.preparedOnce.Do(func() { close(l.prepared) })
	}
	l.mu.Unlock()
	l.broadcast()
}

func (l *live) markReady() {
	l.readyOnce.Do(func() { close(l.ready) })
}

func (l *live) hook(ctx context.Context, event string, p hooks.Payload, raw json.RawMessage) []byte {
	if l.agent.ID == "codex" {
		return l.codexHook(ctx, event, p)
	}
	if l.agent.ID == agents.Pi {
		return l.piHook(ctx, event, p)
	}
	switch event {
	case "SessionStart":
		p.TranscriptPath = claude.SharedTranscript(l.m.accountDir(l.account), p.TranscriptPath)
		l.mu.Lock()
		changed := false
		if p.SessionID != "" && p.SessionID != l.claudeID {
			l.claudeID = p.SessionID
			changed = true
		}
		if p.TranscriptPath != "" && p.TranscriptPath != l.transcript && !sameTranscript(l.transcript, p.TranscriptPath) {
			l.transcript = p.TranscriptPath
			changed = true
		}
		if changed {
			l.events = nil
			l.startTailLocked()
		}
		claudeID := l.claudeID
		l.trusted = true
		if l.mode == "" && p.PermissionMode != "" {
			l.mode = p.PermissionMode
		}
		l.mu.Unlock()
		// claude -w moves the session into its worktree; resume there. Only
		// at startup: later the cwd is wherever a command last cd'd to.
		if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) {
			s.ClaudeID = claudeID
			if p.Cwd != "" && p.Cwd != s.Cwd && (p.Source == "" || p.Source == "startup") {
				s.Cwd = p.Cwd
				if s.Worktree != "" {
					s.WorktreePath = p.Cwd
				}
			}
		}); err != nil {
			log.Printf("session %s: %v", l.id, err)
		}
		// The prompt is drawn a moment after the hook runs.
		time.AfterFunc(800*time.Millisecond, l.markReady)
		l.setState(proto.StateIdle, true)
	case "UserPromptSubmit":
		l.mu.Lock()
		l.submits++
		l.textsAtPrompt = l.texts
		l.settleLocked(nil, true) // a new turn: nothing from the last waits
		l.mu.Unlock()
		_, _ = l.m.store.UpdateSession(l.id, func(s *store.Session) { s.LastActiveAt = time.Now() })
		l.setState(proto.StateWorking, true)
	case "PreToolUse":
		l.notePreTool(p)
	case "PermissionRequest":
		return l.permission(ctx, p)
	case "PreCompact":
		// Only a /compact the user asked for starts work of its own: an
		// automatic one runs inside a turn, and PreCompact also fires for
		// a compaction that is then called off.
		if p.Trigger == "manual" {
			l.setState(proto.StateWorking, false)
		}
	case "PostCompact":
		// A manual /compact may end without a Stop.
		if p.Trigger == "manual" {
			l.setState(proto.StateIdle, true)
		}
	case "Stop", "StopFailure":
		l.mu.Lock()
		seen := l.texts
		l.settleLocked(nil, true) // the turn is over: nothing in it waits
		l.mu.Unlock()
		l.setState(proto.StateIdle, true)
		if event == "StopFailure" {
			go l.m.recheckAccount(l.account) // its login may have ended
			// The apps get the error's first line; a closed iOS app, the
			// whole message, as it always has.
			msg := p.Error
			if msg == "" {
				msg = "The turn ended with an error."
			}
			l.alertWorded(proto.AlertError, firstLine(p.Error, 180), "", "⚠️ "+msg)
		} else {
			go l.alertDone(p.LastAssistantMessage, seen)
		}
	}
	return nil
}

// alertDone tells the apps a turn is over, with the first line of its
// reply. Newer Claude Code hands the reply to the Stop hook; otherwise it
// comes from the transcript, which sailboat polls and which may be a moment
// behind the hook: it waits briefly for text newer than seen (the count of
// replies read when the turn ended). Text from before the turn's prompt
// is the last turn's, not this one's.
func (l *live) alertDone(reply string, seen int) {
	if reply == "" {
		end := time.Now().Add(700 * time.Millisecond)
		for {
			l.mu.Lock()
			texts, atPrompt, text := l.texts, l.textsAtPrompt, l.lastText
			l.mu.Unlock()
			if texts > seen || !time.Now().Before(end) {
				if texts > atPrompt {
					reply = text
				}
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
	}
	l.alertReply(reply)
}

// alertReply tells the apps a turn is over with reply, its first line.
func (l *live) alertReply(reply string) {
	// The agent's turn is over, but agents or workflows it started go on
	// (and it takes the turn again when they end): not finished yet.
	kind := proto.AlertDone
	l.mu.Lock()
	for _, a := range l.agents {
		if a.Running {
			kind = proto.AlertBackground
		}
	}
	for _, w := range l.workflows {
		if w.Running {
			kind = proto.AlertBackground
		}
	}
	l.mu.Unlock()
	l.m.n.Alert(l.id, kind, l.title(), firstLine(reply, 180))
}

// alertWorded alerts the apps as Alert does, and words the push
// notification of a closed iOS app as pushTitle and pushBody.
func (l *live) alertWorded(kind, detail, pushTitle, pushBody string) {
	if w, ok := l.m.n.(PushWorder); ok {
		w.AlertWorded(l.id, kind, l.title(), detail, pushTitle, pushBody)
		return
	}
	l.m.n.Alert(l.id, kind, l.title(), detail)
}

// questionText is the first question an AskUserQuestion asks.
func questionText(input json.RawMessage) string {
	var in struct {
		Questions []struct {
			Question string `json:"question"`
		} `json:"questions"`
	}
	if json.Unmarshal(input, &in) != nil || len(in.Questions) == 0 {
		return ""
	}
	return firstLine(in.Questions[0].Question, 180)
}

// trustDetail names what the folder trust dialog asks about.
func (l *live) trustDetail() string {
	if s, err := l.m.store.Session(l.id); err == nil && s.Cwd != "" {
		return "Trust folder " + s.Cwd
	}
	return "Trust this folder"
}

func (l *live) title() string {
	if s, err := l.m.store.Session(l.id); err == nil {
		return s.Title
	}
	return l.agentName()
}

// agentName is the name of the agent the session runs.
func (l *live) agentName() string {
	if l.agent.ID != "" && l.agent.ID != agents.Claude && l.agent.Name != "" {
		return l.agent.Name
	}
	return "Claude Code"
}

func toolKey(name string, input json.RawMessage) string {
	var b bytes.Buffer
	if json.Compact(&b, input) != nil {
		return name + string(input)
	}
	return name + b.String()
}

// notePreTool keeps a PreToolUse hook's tool call id, for the permission
// request that may follow for the same call.
func (l *live) notePreTool(p hooks.Payload) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.preTool) > 256 {
		l.preTool = map[string]string{}
	}
	l.preTool[toolKey(p.ToolName, p.ToolInput)] = p.ToolUseID
}

// preToolIDLocked is the id of the call a permission request is about,
// from its PreToolUse hook: the same input, or the same without the
// description Codex adds to its request ("May I run …?").
func (l *live) preToolIDLocked(name string, input json.RawMessage) string {
	if id := l.preTool[toolKey(name, input)]; id != "" {
		return id
	}
	var in map[string]json.RawMessage
	if json.Unmarshal(input, &in) != nil || in["description"] == nil {
		return ""
	}
	delete(in, "description")
	b, _ := json.Marshal(in)
	return l.preTool[toolKey(name, b)]
}

func (l *live) permission(ctx context.Context, p hooks.Payload) []byte {
	if p.ToolName == "ExitPlanMode" {
		// Claude Code asks about a plan in its terminal whatever the hook
		// says; that menu is what the app answers (checkMenu).
		return nil
	}
	kind := "tool"
	if p.ToolName == "AskUserQuestion" {
		kind = "question"
	}
	l.mu.Lock()
	bypass := p.PermissionMode == "bypassPermissions" || (p.PermissionMode == "" && l.mode == "bypassPermissions")
	if l.agent.ID == "codex" {
		// Codex tells only "default" or "bypassPermissions"; the mode it
		// is in is read back from its rollout (l.mode).
		bypass = l.mode == "bypassPermissions"
	}
	l.mu.Unlock()
	if bypass && kind == "tool" {
		// Skipping permissions, Claude Code still asks about some tools (a
		// command it thinks risky, a path outside the folder); the user
		// chose not to be asked, so the answer is yes. A question is still
		// theirs to answer.
		return hooks.Decision("allow", "", nil, nil)
	}
	l.mu.Lock()
	req := proto.PermissionRequest{
		SessionID: l.id, RequestID: randHex(8), Kind: kind, ToolName: p.ToolName,
		ToolUseID: l.preToolIDLocked(p.ToolName, p.ToolInput), Input: p.ToolInput,
		Suggestions: p.Suggestions, CreatedAt: time.Now(),
	}
	pend := l.addPendingLocked(req)
	l.mu.Unlock()
	l.setState(proto.StateWaiting, true)
	l.m.n.Permission(req)
	if kind == "question" {
		l.m.n.Alert(l.id, proto.AlertQuestion, l.title(), questionText(p.ToolInput))
	} else {
		l.m.n.Alert(l.id, proto.AlertPermission, l.title(), describeTool(p.ToolName, p.ToolInput))
	}

	timer := time.NewTimer(l.m.cfg.PermissionTimeout())
	defer timer.Stop()
	var out []byte
	behavior := "terminal"
	select {
	case r, ok := <-pend.ch:
		if ok {
			behavior = r.Behavior
			out = decide(req, r)
		}
	case <-ctx.Done():
		// Claude Code dropped the hook: the user answered in the terminal
		// or interrupted the turn.
		behavior = "cancelled"
	case <-pend.settled:
		behavior = "answered" // in the terminal
	case <-timer.C:
		behavior = "timeout"
	}
	l.mu.Lock()
	l.removePendingLocked(req.RequestID)
	left := len(l.pending)
	waiting := l.state == proto.StateWaiting && !pend.turnOver
	l.mu.Unlock()
	switch {
	case behavior == "answered":
		// The turn may be over already (Stop settles it): back to work
		// only from waiting on this.
		if left == 0 && waiting {
			l.setState(proto.StateWorking, true)
		} else {
			l.broadcast()
		}
		behavior = "terminal"
	case left == 0 && behavior != "terminal" && behavior != "timeout":
		l.setState(proto.StateWorking, true)
	default:
		l.broadcast()
	}
	l.m.n.PermissionResolved(l.id, req.RequestID, behavior)
	return out
}

// decide turns a client's answer into the PermissionRequest hook output.
// A nil result hands the decision back to the terminal UI.
func decide(req proto.PermissionRequest, r proto.PermissionRespondParams) []byte {
	switch r.Behavior {
	case "allow":
		input := r.UpdatedInput
		if len(r.Answers) > 0 {
			var in map[string]any
			if json.Unmarshal(req.Input, &in) == nil && in != nil {
				in["answers"] = r.Answers
				input, _ = json.Marshal(in)
			}
		}
		var perms []json.RawMessage
		if i := r.ApplySuggestion; i != nil && *i >= 0 && *i < len(req.Suggestions) {
			perms = []json.RawMessage{req.Suggestions[*i]}
		}
		return hooks.Decision("allow", "", input, perms)
	case "deny":
		msg := r.Message
		if msg == "" {
			msg = "The user denied this from the remote client."
		}
		return hooks.Decision("deny", msg, nil, nil)
	}
	return nil
}

func describeTool(name string, input json.RawMessage) string {
	var in map[string]any
	_ = json.Unmarshal(input, &in)
	for _, k := range []string{"command", "file_path", "path", "url", "pattern", "description"} {
		if s, ok := in[k].(string); ok && s != "" {
			return name + ": " + firstLine(s, 120)
		}
	}
	return name
}

func (l *live) respond(r proto.PermissionRespondParams) error {
	l.mu.Lock()
	p, ok := l.pending[r.RequestID]
	if !ok {
		l.mu.Unlock()
		return errors.New("no such pending request (already answered?)")
	}
	if p.req.Kind == "menu" {
		var menu claude.Menu
		_ = json.Unmarshal(p.req.Input, &menu)
		l.mu.Unlock()
		if menu.Kind == codexThreadConflictMenu {
			if r.Behavior != "allow" {
				return errors.New("choose a Codex recovery option")
			}
			return l.recoverCodexThread(r.Option)
		}
		// The request goes away once the menu leaves the screen.
		if r.Behavior == "deny" {
			return l.proc.Key("esc")
		}
		if r.Behavior != "allow" {
			return nil
		}
		return l.chooseMenu(r.Option, r.Message)
	}
	if p.req.Kind == "trust" {
		l.removePendingLocked(r.RequestID)
		l.trusted = true
		l.mu.Unlock()
		var err error
		if r.Behavior == "allow" {
			go l.acceptTrust()
		} else {
			err = l.proc.Key("enter") // "No, exit" is the default option
		}
		l.m.n.PermissionResolved(l.id, r.RequestID, r.Behavior)
		l.broadcast()
		return err
	}
	l.mu.Unlock()
	select {
	case p.ch <- r:
		return nil
	default:
		return errors.New("request already answered")
	}
}

// input waits until the TUI is ready, then types text into it.
func (l *live) input(text string) error {
	l.touch()
	if l.prepared != nil {
		// Typed now, it would go to the image's build.
		select {
		case <-l.prepared:
		default:
			return errors.New("개발 환경을 준비하는 중입니다. 준비가 끝난 뒤 다시 보내 주세요")
		}
	}
	select {
	case <-l.ready:
	case <-l.proc.Done():
		return ErrStopped
	case <-time.After(60 * time.Second):
		return errors.New("에이전트가 아직 입력을 받을 준비가 되지 않았습니다")
	}
	if l.agent.ID != "" {
		return l.agentInput(text)
	}
	l.awaitInputBox()
	// A dialog on screen (a permission, a question, a menu) would take the
	// typed text and its Enter as an answer. One just answered leaves the
	// screen a moment later, so it gets a little while to go.
	var asking, idle bool
	var submits int
	for end := time.Now().Add(1500 * time.Millisecond); ; time.Sleep(100 * time.Millisecond) {
		l.mu.Lock()
		asking, idle, submits = len(l.pending) > 0, l.state == proto.StateIdle, l.submits
		l.mu.Unlock()
		if !asking || time.Now().After(end) {
			break
		}
	}
	if asking {
		return errWaitingAnswer
	}
	if err := l.awaitBtwOverlay(); err != nil {
		return err
	}
	if q, ok := isBtw(text); ok {
		l.startBtw(q)
	}
	if sh := l.startShell(text); sh != nil {
		go l.watchShell(sh)
	}
	l.typing.Lock()
	l.leaveBtwPanel()
	err := l.proc.SendText(text)
	l.typing.Unlock()
	if err != nil {
		return err
	}
	// An Enter can be lost (typed before the input caught up with the
	// text); a prompt left in the box is submitted again, once. Only for
	// a plain prompt to an idle Claude: those are what UserPromptSubmit
	// reports.
	trimmed := strings.TrimSpace(text)
	if idle && trimmed != "" && !strings.HasPrefix(trimmed, "/") && !strings.HasPrefix(trimmed, "!") {
		go l.checkSubmitted(submits)
	}
	return nil
}

// awaitInputBox waits, after a resume, for Claude's input box. One whose
// conversation is another account's asks about that first, some time after
// its SessionStart hook ran, and Enter there would exit Claude. The box's
// footer, naming the mode, is never drawn before that dialog is answered.
func (l *live) awaitInputBox() {
	if !l.resumed {
		return
	}
	for end := time.Now().Add(10 * time.Second); time.Now().Before(end); {
		l.mu.Lock()
		there := l.screen.Mode() != "" || len(l.pending) > 0
		l.mu.Unlock()
		if there {
			return
		}
		select {
		case <-l.proc.Done():
			return
		case <-time.After(50 * time.Millisecond):
		}
	}
}

// startShell shows a "!" command as running, nil for other text: Claude
// Code and Codex write one to the transcript only once it ends (onEvents
// clears it then).
func (l *live) startShell(text string) *proto.RunningShell {
	cmd, ok := strings.CutPrefix(strings.TrimSpace(text), "!")
	if !ok || strings.TrimSpace(cmd) == "" {
		return nil
	}
	sh := &proto.RunningShell{Command: strings.TrimSpace(cmd), StartedAt: time.Now()}
	l.mu.Lock()
	l.shell = sh
	l.mu.Unlock()
	l.broadcast()
	return sh
}

var errWaitingAnswer = errors.New("터미널에서 응답을 기다리고 있습니다. 먼저 해당 요청에 답하세요")

// checkSubmitted presses Enter again if, a while after a prompt was sent,
// Claude has not taken it and it is still in the input box.
func (l *live) checkSubmitted(before int) {
	select {
	case <-time.After(2500 * time.Millisecond):
	case <-l.proc.Done():
		return
	}
	l.mu.Lock()
	taken := l.submits != before || l.state != proto.StateIdle || len(l.pending) > 0
	l.mu.Unlock()
	if taken || !inputHasText(l.term.String()) {
		return
	}
	log.Printf("session %s: the prompt stayed in the input box; pressing Enter again", l.id)
	l.typing.Lock()
	defer l.typing.Unlock()
	l.leaveBtwPanel()
	_ = l.proc.Write([]byte("\r"))
}

func (l *live) setStatus(raw json.RawMessage) {
	l.mu.Lock()
	if bytes.Equal(l.status, raw) {
		l.mu.Unlock()
		return
	}
	l.status = append(json.RawMessage(nil), raw...)
	l.mu.Unlock()
	l.m.claudeStatusUsage(l.account, raw)
	l.broadcastSoon()
}

// setAgentStatus keeps a status sailboat made up for another agent (Codex's,
// from its rollout), as setStatus keeps Claude Code's statusline payload.
func (l *live) setAgentStatus(raw json.RawMessage) {
	l.mu.Lock()
	if bytes.Equal(l.status, raw) {
		l.mu.Unlock()
		return
	}
	l.status = append(json.RawMessage(nil), raw...)
	l.mu.Unlock()
	l.broadcastSoon()
}

func (l *live) setState(state string, force bool) {
	l.mu.Lock()
	if l.state == proto.StateExited {
		l.mu.Unlock()
		return
	}
	// Waiting wins over everything until the last request is answered.
	if len(l.pending) > 0 && state != proto.StateWaiting {
		state = proto.StateWaiting
	}
	if l.state == state && !force {
		l.mu.Unlock()
		return
	}
	l.activeAt = time.Now()
	// Starting work, needing an answer and finishing count as activity, so
	// the session and its project move up in the app. Claude starting up
	// does not: every session does that when sailboat restarts.
	active := state != l.state && (state == proto.StateWorking || state == proto.StateWaiting ||
		l.state == proto.StateWorking || l.state == proto.StateWaiting)
	if l.state == proto.StateWorking && state != proto.StateWorking {
		l.workEnded = time.Now()
		// Keep the reply up until the transcript has it, or let it go.
		if l.streamTimer == nil {
			l.streamTimer = time.AfterFunc(streamEvery, l.checkStream)
		}
	}
	l.state = state
	l.mu.Unlock()
	if active {
		_, _ = l.m.store.UpdateSession(l.id, func(s *store.Session) { s.LastActiveAt = time.Now() })
	}
	l.broadcast()
}

func (l *live) broadcast() {
	l.mu.Lock()
	if l.stateTimer != nil {
		l.stateTimer.Stop()
		l.stateTimer = nil
	}
	l.lastState = time.Now()
	l.mu.Unlock()
	if s, err := l.m.store.Session(l.id); err == nil {
		// Only Manager.exited announces the exit, after draining the transcript
		// and removing the old process. An earlier notification from a pending
		// status timer can make the first message after an idle stop fail.
		if info := l.info(s); info.State != proto.StateExited {
			l.m.n.SessionState(info)
		}
	}
}

// broadcastSoon coalesces frequent updates (the statusline runs on every
// redraw) into at most one broadcast every two seconds.
func (l *live) broadcastSoon() {
	l.mu.Lock()
	if l.stateTimer != nil {
		l.mu.Unlock()
		return
	}
	wait := 2*time.Second - time.Since(l.lastState)
	if wait < 0 {
		wait = 0
	}
	l.stateTimer = time.AfterFunc(wait, l.broadcast)
	l.mu.Unlock()
}

func (l *live) info(s store.Session) proto.SessionInfo {
	info := baseInfo(s)
	l.mu.Lock()
	defer l.mu.Unlock()
	info.State = l.state
	info.Ultracode = l.ultracode
	info.TranscriptID = l.viewLocked()
	if l.mode != "" {
		info.PermissionMode = l.mode
	}
	if active := l.activeLocked(); len(active) > 0 {
		info.LastSeq = active[len(active)-1].Seq
	}
	info.Status = l.status
	if l.agent.ID == "codex" && l.codex.Model != "" {
		info.Model = l.codex.Model
		info.Effort = l.codex.Effort
		if info.Effort == "" {
			info.Effort = "auto"
		}
		info.Efforts = codexEfforts(l.codex.Model)
	}
	if l.agent.ID == agents.Pi && l.piModel != "" {
		info.Model, info.Effort = l.piModel, l.piEffort
		info.Efforts = piEfforts(l.piModel)
	}
	switch l.agent.ID {
	case "", agents.Claude:
		info.FastAvailable = true
		info.FastMode = claudeFastStatus(l.status, true)
	case "codex":
		info.FastAvailable = codexFastTier(info.Model) != ""
		info.FastMode = codexFastOn(l.codex.ServiceTier)
	}
	info.ExitError = l.exitErr
	for _, id := range l.order {
		info.Pending = append(info.Pending, l.pending[id].req)
	}
	info.Agents = l.agents
	info.Tasks = l.tasks
	info.Workflows = l.workflows
	info.Artifacts = l.artifacts
	if l.shell != nil {
		sh := *l.shell // watchShell updates it
		info.Shell = &sh
	}
	info.Streaming, info.StreamingCut = l.streaming.Text, l.streaming.Cut
	info.Held = l.held
	info.Ports = l.portsLocked()
	info.CodexQueue = l.codexQueue
	info.Preparing = l.preparing
	if l.state == proto.StateIdle {
		info.Suggestion = l.suggestion
	}
	return info
}

func (l *live) snapshot() []proto.Event {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]proto.Event(nil), l.activeLocked()...)
}

func (l *live) seqCache() seqCache {
	l.mu.Lock()
	defer l.mu.Unlock()
	c := seqCache{path: l.transcript}
	if fi, err := os.Stat(l.transcript); err == nil {
		c.size, c.mod = fi.Size(), fi.ModTime()
	}
	if n := len(l.events); n > 0 {
		c.lastSeq = l.events[n-1].Seq
	}
	return c
}

// sameTranscript reports whether a hook's transcript path names the file
// sailboat already follows somewhere else. Claude Code may report the path for
// its current folder while still writing where the session began.
func sameTranscript(have, hook string) bool {
	if filepath.Base(have) != filepath.Base(hook) {
		return false
	}
	if _, err := os.Stat(hook); err == nil {
		return false
	}
	_, err := os.Stat(have)
	return err == nil
}

// checkScreenMode reads the permission mode off the drawn screen, under
// the prompt box: the output's markers miss the default mode (it names
// none) and parts redrawn without the footer.
func (l *live) checkScreenMode() {
	l.mu.Lock()
	m, ok := claude.ScreenMode(l.term.String())
	changed := ok && m != l.mode
	if changed {
		l.mode = m
	}
	l.mu.Unlock()
	if changed {
		go l.modeChanged(m)
	}
}
