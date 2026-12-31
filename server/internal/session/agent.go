package session

import (
	"bytes"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"remotecl/server/internal/vt10x"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
	"remotecl/server/internal/store"
)

// Sessions of agents other than Claude Code run the same way, in a PTY,
// but without Claude Code's hooks and transcript: the app shows them as
// their terminal, and sailboat follows their state from the screen. Codex
// tells more: its rollout (agents.CodexParser) and, from 0.172, hooks of
// Claude Code's kind (codexhooks.go).

// launchAgent starts session s's agent (s.Agent is not Claude Code).
func (m *Manager) launchAgent(s store.Session, firstPrompt string) error {
	a, ok := agents.Find(s.Agent)
	if !ok {
		return fmt.Errorf("unknown agent %q", s.Agent)
	}
	if a.Plugin != nil {
		if err := a.Plugin.Manifest.Check(); err != nil {
			return err
		}
	}
	path := a.Path()
	if path == "" {
		return fmt.Errorf("%s is not installed on the server", a.Name)
	}
	if s.Docker && s.ProjectID != "" && !hasSailfile(m.sailRoot(s)) {
		return errSailfileMissing(filepath.Base(m.sailRoot(s)))
	}
	s, err := m.agentWorktree(s, firstPrompt)
	if err != nil {
		return err
	}
	dir := s.Cwd
	if s.WorktreePath != "" {
		dir = s.WorktreePath
	}
	// The live first: its token goes into the hooks' commands.
	l := newLive(m, s, randHex(16))
	l.agent = a
	l.mode = s.PermissionMode
	if s.Docker {
		l.preparing, l.prepared = sail.PhaseStart, make(chan struct{})
	}
	l.transcript = ""
	if agents.HasTranscript(a.ID) && s.Started && s.AgentSession != "" {
		l.transcript = agents.TranscriptPath(a.ID, s.AgentSession)
	}
	var args []string
	switch {
	case a.Plugin != nil:
		args = a.Plugin.Args(s.ID, s.Started)
	case s.Started && s.AgentSession != "" && a.Resume != nil:
		args = append(args, a.Resume(s.AgentSession)...)
	case s.Started && a.ID == "codex":
		// The last conversation in this folder (resume looks there by
		// default).
		args = []string{"resume", "--last"}
	}
	if a.ID == agents.Pi && m.self != "" && m.cfg != nil {
		link := hooks.Link{Socket: m.cfg.SocketPath(), Session: s.ID, Token: l.token}
		if s.Docker {
			link.Socket = m.hookSocket()
		}
		ext, err := hooks.WritePiExtension(filepath.Join(m.cfg.SessionsDir(), s.ID), m.self, link)
		if err != nil {
			return err
		}
		args = append(args, piArgs(s, ext)...)
	}
	if s.Effort != "" && a.ID == "codex" {
		args = append(args, "-c", "model_reasoning_effort="+s.Effort)
	}
	if s.Model != "" && a.ID == "codex" {
		args = append(args, "-m", s.Model)
	}
	if a.ID == "codex" && !agents.CodexConfigHas("model_reasoning_summary") {
		// Reasoning summaries, for the thinking rows (Codex's default
		// writes none).
		args = append(args, "-c", "model_reasoning_summary=auto")
	}
	if a.ID == "codex" && m.self != "" && m.cfg != nil {
		link := hooks.Link{Socket: m.cfg.SocketPath(), Session: s.ID, Token: l.token}
		if s.Docker {
			// The one socket a container gets.
			link.Socket = m.hookSocket()
		}
		if agents.CodexHasHooks() {
			// Note: the flag that runs sailboat's hooks untrusted runs the
			// user's own untrusted ones (~/.codex/hooks.json) too.
			l.codexHooks = true
			args = append(args, hooks.CodexHookArgs(m.self, link, m.cfg.PermissionTimeout())...)
		}
		// sailboat's own MCP tools (share_port), as Claude Code has them.
		args = append(args, hooks.CodexMCPArgs(m.self, link)...)
	}
	args = append(args, agents.ModeArgs(a.ID, s.PermissionMode)...)
	if m.cfg != nil && m.cfg.AutoTrust {
		if err := agents.Trust(a.ID, dir); err != nil {
			log.Printf("session %s: trusting %s for %s: %v", s.ID, dir, a.Name, err)
		}
	}
	m.mu.Lock()
	if m.lives[s.ID] != nil {
		m.mu.Unlock()
		return ErrRunning
	}
	m.lives[s.ID] = l
	m.mu.Unlock()
	spec := claude.Spec{Path: path, Args: args, Dir: dir}
	if s.Docker {
		link := hooks.Link{Socket: m.hookSocket(), Session: s.ID, Token: l.token}
		if a.ID == agents.Pi {
			spec, err = m.sailPi(s, dir, link, path, args)
		} else if a.ID == "codex" {
			spec, err = m.sailCodex(s, dir, link, path, args)
		} else {
			spec, err = m.sailAgent(s, dir, link, path, args)
		}
		if err != nil {
			m.mu.Lock()
			delete(m.lives, s.ID)
			m.mu.Unlock()
			return err
		}
	}
	proc, err := claude.Start(spec)
	if err != nil {
		m.mu.Lock()
		delete(m.lives, s.ID)
		m.mu.Unlock()
		return fmt.Errorf("start %s: %w", a.Name, err)
	}
	if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) {
		x.Started = true
		x.IdleStopped = false
		x.LastActiveAt = time.Now()
	}); err != nil {
		log.Printf("session %s: %v", s.ID, err)
	}
	log.Printf("session %s: %s started (pid %d) in %s", s.ID, a.Name, proc.Pid(), dir)
	l.startAgent(proc, firstPrompt)
	return nil
}

// agentWorktree gives session s, run by another agent than Claude Code,
// the worktree it is to work in, laid out as claude -w lays out its own
// (removeWorktree and Delete clean it up alike): named now if it was left
// to the first prompt, made if not there yet. s comes back in it. A
// worktree that cannot be made fails the start: the agent must not work
// in the project's own checkout instead.
func (m *Manager) agentWorktree(s store.Session, firstPrompt string) (store.Session, error) {
	if s.WantWorktree && s.Worktree == "" && !s.Started {
		title := ""
		if s.TitleSet {
			title = s.Title
		}
		s.Worktree = worktreeName("", title, firstPrompt, s.ID)
		if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) { x.Worktree = s.Worktree }); err != nil {
			return s, err
		}
	}
	if s.Worktree == "" {
		return s, nil
	}
	if s.WorktreePath != "" {
		if fi, err := os.Stat(s.WorktreePath); err == nil && fi.IsDir() {
			return s, nil
		}
	}
	project := s.Cwd
	if s.ProjectID != "" {
		if p, err := m.store.Project(s.ProjectID); err == nil && p.Path != "" {
			project = p.Path
		}
	}
	wt, err := ensureAgentWorktree(project, s.Worktree)
	if err != nil {
		return s, fmt.Errorf("worktree %s: %w", s.Worktree, err)
	}
	s.WorktreePath, s.Cwd = wt, wt
	if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) {
		x.WorktreePath, x.Cwd = wt, wt
	}); err != nil {
		return s, err
	}
	return s, nil
}

// ensureAgentWorktree makes the worktree name of the git repository at
// project, where claude -w makes its own: <project>/.claude/worktrees/
// <name>, on branch worktree-<name> (a new one, or the one left from
// before). One already there is used as it is.
func ensureAgentWorktree(project, name string) (string, error) {
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\`) {
		return "", fmt.Errorf("invalid worktree name %q", name)
	}
	if fi, err := os.Stat(project); err != nil || !fi.IsDir() {
		return "", fmt.Errorf("no project folder %s", project)
	}
	path := filepath.Join(project, ".claude", "worktrees", name)
	git := func(args ...string) error {
		out, err := exec.Command("git", append([]string{"-C", project}, args...)...).CombinedOutput()
		if err != nil {
			return fmt.Errorf("git %s: %v: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
		}
		return nil
	}
	if fi, err := os.Stat(path); err == nil && fi.IsDir() && isWorktreeOf(project, path) {
		return path, nil
	} else if err != nil {
		// Its folder deleted by hand, the worktree is still registered
		// (git worktree add refuses the path then): forgotten first.
		_ = git("worktree", "prune")
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return "", err
	}
	branch := "worktree-" + name
	err := git("worktree", "add", "-b", branch, path)
	if err != nil && git("rev-parse", "--verify", "--quiet", "refs/heads/"+branch) == nil {
		// The branch is left from an earlier worktree of the name.
		err = git("worktree", "add", path, branch)
	}
	if err != nil {
		return "", err
	}
	return path, nil
}

// isWorktreeOf tells whether path is one of the worktrees of the git
// repository at project.
func isWorktreeOf(project, path string) bool {
	out, err := exec.Command("git", "-C", project, "worktree", "list", "--porcelain").Output()
	if err != nil {
		return false
	}
	want := realPath(path)
	for _, line := range strings.Split(string(out), "\n") {
		if p, ok := strings.CutPrefix(line, "worktree "); ok && realPath(p) == want {
			return true
		}
	}
	return false
}

// realPath is path with its symlinks resolved, where it can be.
func realPath(path string) string {
	if r, err := filepath.EvalSymlinks(path); err == nil {
		return r
	}
	return filepath.Clean(path)
}

// agentSettle is how long an agent's screen stays still before sailboat reads
// its state off it.
const agentSettle = 400 * time.Millisecond

// agentMaxSettle is the longest sailboat waits for the screen to settle before
// reading it anyway: TUIs animate a spinner for the whole of a turn, and a
// screen that is never read in the middle of one hides that it was one.
const agentMaxSettle = 1500 * time.Millisecond

func (l *live) startAgent(proc *claude.Process, firstPrompt string) {
	l.proc = proc
	l.tty = proc
	cols, rows := proc.Size()
	l.term = vt10x.New(vt10x.WithSize(cols, rows))
	// What the agent wrote before sailboat subscribed is in the snapshot: an
	// agent that draws its prompt at once and then waits would otherwise
	// never have its screen read. l.mu holds back the output that follows
	// until the snapshot is on the screen.
	l.mu.Lock()
	if snap, _ := proc.Subscribe(l.watchAgentScreen); len(snap) > 0 {
		l.watchAgentScreenLocked(snap)
	}
	l.mu.Unlock()
	// Pi's extension names its file (pihooks.go).
	if agents.HasTranscript(l.agent.ID) {
		l.mu.Lock()
		if l.transcript != "" {
			l.startTailLocked()
		}
		l.mu.Unlock()
		if l.agent.ID != agents.Pi {
			go l.findAgentTranscript()
		}
	}
	if l.agent.ID == "codex" {
		go l.watchCodex()
	}
	l.broadcast()
	go func() {
		if !l.awaitPrepared() {
			return
		}
		// An agent that never settles (a spinner from the start) still
		// takes input after a while.
		select {
		case <-l.ready:
		case <-time.After(20 * time.Second):
			l.markReady()
			l.setState(proto.StateIdle, false)
		case <-proc.Done():
		}
	}()
	if firstPrompt != "" {
		go func() {
			if !l.awaitPrepared() {
				return
			}
			// A trust dialog first would take the paste as its answer:
			// the prompt waits for it to be answered in the terminal.
			for end := time.Now().Add(5 * time.Minute); time.Now().Before(end); time.Sleep(500 * time.Millisecond) {
				select {
				case <-l.ready:
				case <-proc.Done():
					return
				}
				l.mu.Lock()
				screen := l.term.String()
				asking := agentAsking(screen) || l.codexThreadConflict(screen)
				l.mu.Unlock()
				if !asking {
					break
				}
			}
			if err := l.input(firstPrompt); err != nil {
				log.Printf("session %s: first prompt: %v", l.id, err)
			}
		}()
	}
	go l.wait()
}

func (l *live) codexThreadConflict(screen string) bool {
	return l.agent.ID == "codex" && agents.CodexThreadConflict(screen)
}

// agentAsking tells a dialog on the agent's screen that a paste would
// answer: its folder trust question.
func agentAsking(screen string) bool {
	s := strings.ToLower(screen)
	return strings.Contains(s, "do you trust") || strings.Contains(s, "trust this folder") || strings.Contains(s, "trust the contents")
}

// watchAgentScreen follows an agent's output: the screen, its OSC 7501
// status reports, and, once the screen settles, its state.
func (l *live) watchAgentScreen(b []byte) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.watchAgentScreenLocked(b)
}

func (l *live) watchAgentScreenLocked(b []byte) {
	// Dim drawn as blink, as for Claude Code: Codex's empty input box shows
	// its placeholder dim (agents.CodexComposerText).
	_, _ = l.term.Write(l.dim.Rewrite(b))
	// Codex's reply streams on its screen, as Claude Code's does.
	if l.agent.ID == "codex" && l.streamTimer == nil {
		l.streamTimer = time.AfterFunc(streamEvery, l.checkStream)
	}
	// The reports are noted as they come: by the time the screen is read,
	// a turn's "working" may have long given way to "idle".
	for _, st := range programStatuses(b) {
		switch {
		case st == "working":
			l.sawWork = true
		case st == "error" && l.osc != "error":
			l.oscErr = true
		}
		l.osc = st
	}
	now := time.Now()
	l.outAt = now
	switch {
	case l.menuCheck == nil:
		l.settleSince = now
		l.menuCheck = time.AfterFunc(agentSettle, l.checkAgentScreen)
	case l.settleSince.IsZero():
		l.settleSince = now
		l.menuCheck.Reset(agentSettle)
	case now.Sub(l.settleSince) < agentMaxSettle:
		l.menuCheck.Reset(agentSettle)
	}
	// Past agentMaxSettle the timer is left to fire: the screen is read
	// unsettled, and read again once it settles.
}

// checkAgentScreen reads the agent's state off its screen. Once it has
// settled, the first time, the agent is ready for input. A read of a
// screen still being drawn may only tell that the agent works (or, by its
// report, waits for an approval): a half-drawn frame without its spinner
// must not pass for the end of a turn.
func (l *live) checkAgentScreen() {
	if !l.isPrepared() {
		return // its image's build is on the screen, not the agent yet
	}
	l.mu.Lock()
	settled := time.Since(l.outAt) >= agentSettle
	if settled {
		l.settleSince = time.Time{}
	} else {
		// More is coming, or came while this read waited for the lock:
		// the screen is read again once it settles.
		l.settleSince = time.Now()
		l.menuCheck.Reset(agentSettle)
	}
	screen := l.term.String()
	osc := l.osc
	piHooked := l.piHooked
	l.mu.Unlock()
	if settled {
		l.markReady()
		if l.agent.ID == "codex" {
			l.codexFromFooter(screen)
		}
	}
	if piHooked {
		return // its extension tells its state
	}
	state := proto.StateIdle
	switch {
	case l.codexThreadConflict(screen):
		state = proto.StateWaiting
	case osc == "working":
		state = proto.StateWorking
	case osc == "blocked":
		state = proto.StateWaiting
	case osc == "idle" || osc == "done" || osc == "error":
	case agentBusy(screen):
		state = proto.StateWorking
	case agentAsking(screen):
		state = proto.StateWaiting
	}
	l.mu.Lock()
	errPending := l.oscErr
	l.oscErr = false
	codexTurns := l.codexTurns
	if t := l.codex.Turn; codexTurns && t.Active && state == proto.StateIdle && !t.StartedAt.Before(l.startedAt.Add(-2*time.Second)) {
		// Codex's rollout says its turn goes on: a screen read between
		// two frames of its spinner is not its end, which the rollout
		// tells (codexTurnEdge). A turn an earlier run left unfinished
		// (a thread resumed with /resume) goes on no more.
		state = proto.StateWorking
	}
	if !settled && state != proto.StateWorking && osc != "blocked" {
		// Nothing a half-drawn frame can be trusted with.
		prev := l.state
		l.mu.Unlock()
		if errPending && agentAlert(prev, prev, true, false) != "" {
			l.agentErrorAlert(screen)
		}
		return
	}
	prev, sawWork := l.state, l.sawWork || state == proto.StateWorking
	// A choice on the agent's screen (Codex's approval menu): a request the
	// app can answer, as Claude Code's menus are (menu.go).
	defer l.checkMenu()
	switch state {
	case proto.StateWorking:
		l.sawWork = true
	case proto.StateIdle, proto.StateWaiting:
		// What counts from here is work after this point: a turn
		// approved and carried on with ends in a "done".
		l.sawWork = false
	}
	l.mu.Unlock()
	l.setState(state, false)
	kind := agentAlert(prev, state, errPending, sawWork)
	switch {
	case kind == proto.AlertDone && codexTurns:
		// Codex's rollout tells its turns' ends, with their replies.
	case kind == proto.AlertError:
		l.agentErrorAlert(screen)
	case kind != "":
		if kind == proto.AlertDone && l.agentsRunning() {
			// Its subagents go on: not finished yet.
			kind = proto.AlertBackground
		}
		l.m.n.Alert(l.id, kind, l.title(), "")
	}
}

// agentErrorAlert alerts an error the agent reported (OSC 7501's
// state=error). Codex's names it on its screen; one its rollout told
// too is alerted once (codexErrorAlert).
func (l *live) agentErrorAlert(screen string) {
	if l.agent.ID == "codex" {
		l.codexErrorAlert(agents.CodexErrorLine(screen))
		return
	}
	l.m.n.Alert(l.id, proto.AlertError, l.title(), "")
}

// agentAlert tells which alert, if any, an agent's change of state from
// prev to next deserves: a turn done, an approval needed ("blocked"), or
// an error the agent reported (errPending, not alerted yet). sawWork is
// whether the agent showed it was working since it was last idle or
// waiting: sailboat marks it working as soon as a prompt is sent, and a
// screen read before the agent reacts must not count as a finished turn,
// while after an approval (given in the terminal, which sailboat does not
// see) the work that follows is what tells the turn went on. Nothing is
// said while it starts up, sailboat restarting included.
func agentAlert(prev, next string, errPending, sawWork bool) string {
	switch {
	case prev == proto.StateStarting || prev == proto.StateExited || prev == "":
		return ""
	case errPending:
		return proto.AlertError
	case (prev == proto.StateWorking || prev == proto.StateWaiting) && next == proto.StateIdle && sawWork:
		return proto.AlertDone
	case prev == proto.StateWorking && next == proto.StateWaiting:
		return proto.AlertPermission
	}
	return ""
}

// agentBusy tells, from its screen, whether an agent is in a turn: the
// TUIs show how to stop one while it runs ("esc to interrupt", "Esc to
// cancel").
func agentBusy(screen string) bool {
	s := strings.ToLower(screen)
	return strings.Contains(s, "esc to interrupt") || strings.Contains(s, "esc to cancel") ||
		strings.Contains(s, "to interrupt)") || strings.Contains(s, "esc to stop")
}

// programStatuses reads the OSC 7501 status reports in b, in order
// ("ESC ] 7501 ; state=working : kind=… ST"), which Codex and others send.
func programStatuses(b []byte) []string {
	var out []string
	const intro = "\x1b]7501;"
	for {
		i := bytes.Index(b, []byte(intro))
		if i < 0 {
			return out
		}
		b = b[i+len(intro):]
		rest := b
		if j := bytes.IndexAny(rest, "\x07\x1b"); j >= 0 {
			rest = rest[:j]
		}
		for _, f := range strings.Split(string(rest), ":") {
			if v, ok := strings.CutPrefix(f, "state="); ok {
				out = append(out, v)
				break
			}
		}
	}
}

// agentInput sends a prompt to an agent: pasted then submitted, or typed,
// as its composer expects.
func (l *live) agentInput(text string) error {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	if strings.TrimSpace(text) == "" {
		return errors.New("empty message")
	}
	if l.agent.ID == "codex" {
		l.mu.Lock()
		conflict := l.codexThreadConflict(l.term.String())
		l.mu.Unlock()
		if conflict {
			return errWaitingAnswer
		}
	}
	if !l.agent.Paste {
		return l.proc.SendText(text)
	}
	// Enter may steer a running Codex turn. Its native queue is read from
	// the screen, independently of how a prompt was entered.
	if l.agent.ID == "codex" && strings.HasPrefix(text, "/") {
		// Codex's command popup may take the first Enter.
		if err := l.codexSubmitSlash(text); err != nil {
			return err
		}
		l.setState(proto.StateWorking, false)
		return nil
	}
	var sh *proto.RunningShell
	if l.agent.ID == "codex" {
		// Codex's "!" command, shown running until its item is written
		// (it has no output file of Claude Code's for watchShell).
		sh = l.startShell(text)
	}
	tty := l.ttyIO()
	err := tty.Write([]byte("\x1b[200~" + text + "\x1b[201~"))
	if err == nil {
		// Enter in the same write as the paste is dropped by some (Codex).
		time.Sleep(200 * time.Millisecond)
		err = tty.Write([]byte("\r"))
	}
	if err != nil {
		if sh != nil {
			l.mu.Lock()
			if l.shell == sh {
				l.shell = nil
			}
			l.mu.Unlock()
		}
		return err
	}
	// A command or "!" line of pi's starts no turn: nothing would end it.
	if l.agent.ID != agents.Pi || !strings.HasPrefix(text, "/") && !strings.HasPrefix(text, "!") {
		l.setState(proto.StateWorking, false)
	}
	return nil
}

// SetAgent picks the agent of a session that has not started yet.
func (m *Manager) SetAgent(id, agent string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if s.Started || m.get(id) != nil {
		return proto.SessionInfo{}, errors.New("the session has already started")
	}
	if agent == agents.Claude {
		agent = ""
	}
	if agent != "" {
		a, ok := agents.Find(agent)
		if !ok {
			return proto.SessionInfo{}, fmt.Errorf("unknown agent %q", agent)
		}
		if a.Path() == "" {
			return proto.SessionInfo{}, fmt.Errorf("%s is not installed on the server", a.Name)
		}
	}
	// A model and effort picked for one agent mean nothing to another.
	if _, err := m.store.UpdateSession(id, func(x *store.Session) {
		if x.Agent != agent {
			x.Model, x.Effort = "", ""
		}
		x.Agent = agent
	}); err != nil {
		return proto.SessionInfo{}, err
	}
	if agent == agents.Pi {
		agents.LoadPiModels() // for the pickers
	}
	return m.notifyState(id)
}

var efforts = map[string]bool{"low": true, "medium": true, "high": true, "xhigh": true, "max": true, "ultra": true, "auto": true}

// SetEffort sets a session's effort level, for its next start and, in a
// running Claude Code or Codex, at once (Claude Code's /effort, Codex's
// /model --reasoning). "ultracode on" and "ultracode off" go to a running
// Claude Code only.
func (m *Manager) SetEffort(id, effort string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	ultracode := effort == "ultracode on" || effort == "ultracode off"
	piOnly := s.Agent == agents.Pi && (effort == "off" || effort == "minimal")
	if !efforts[effort] && !ultracode && !piOnly {
		return proto.SessionInfo{}, fmt.Errorf("unknown effort %q", effort)
	}
	l := m.get(id)
	claudeCode := s.Agent == "" || s.Agent == agents.Claude
	if ultracode && (l == nil || !claudeCode) {
		return proto.SessionInfo{}, errors.New("ultracode is for a running Claude Code session")
	}
	if effort == "ultra" && claudeCode {
		return proto.SessionInfo{}, fmt.Errorf("unknown effort %q", effort)
	}
	if s.Agent == "codex" && effort != "auto" {
		// The levels the model takes, when Codex's cache tells.
		model := s.Model
		if l != nil {
			model, _ = l.codexCurrent(s.Model)
		}
		if m, ok := agents.FindCodexModel(model); ok && !m.SupportsEffort(effort) {
			return proto.SessionInfo{}, fmt.Errorf("%s는 effort %s를 지원하지 않습니다", m.DisplayName, effort)
		}
	}
	switch {
	case l != nil && claudeCode:
		if err := l.input("/effort " + effort); err != nil {
			return proto.SessionInfo{}, err
		}
	case l != nil && s.Agent == agents.Pi && effort != "auto":
		if err := l.piSetEffort(effort); err != nil {
			return proto.SessionInfo{}, err
		}
	case l != nil && s.Agent == "codex":
		if err := l.codexSetEffort(effort, s.Model); err != nil {
			return proto.SessionInfo{}, err
		}
	}
	if !ultracode {
		stored := effort
		if stored == "auto" {
			stored = ""
		}
		if _, err := m.store.UpdateSession(id, func(x *store.Session) { x.Effort = stored }); err != nil {
			return proto.SessionInfo{}, err
		}
	}
	return m.notifyState(id)
}

// SetModel switches a session's model, and its effort when given ("auto"
// for the model's default): at once in a running Codex (/model) or Claude
// Code (/model), else for its next start.
func (m *Manager) SetModel(id, model, effort string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	model = strings.TrimSpace(model)
	if model == "" || strings.ContainsAny(model, " \t\r\n") {
		return proto.SessionInfo{}, fmt.Errorf("invalid model %q", model)
	}
	if effort != "" && !efforts[effort] {
		return proto.SessionInfo{}, fmt.Errorf("unknown effort %q", effort)
	}
	claudeCode := s.Agent == "" || s.Agent == agents.Claude
	if effort == "ultra" && claudeCode {
		return proto.SessionInfo{}, fmt.Errorf("unknown effort %q", effort)
	}
	if s.Agent == "codex" && len(agents.CodexModels()) > 0 {
		if _, ok := agents.FindCodexModel(model); !ok {
			return proto.SessionInfo{}, fmt.Errorf("Codex 모델 %s을(를) 알 수 없습니다", model)
		}
	}
	stored := s.Effort
	if effort != "" {
		stored = effort
		if stored == "auto" {
			stored = ""
		}
	}
	l := m.get(id)
	switch {
	case l == nil:
		// A level the new model does not take would fail Codex's start.
		if cm, ok := agents.FindCodexModel(model); ok && s.Agent == "codex" && stored != "" && !cm.SupportsEffort(stored) {
			stored = ""
		}
	case s.Agent == "codex":
		if stored, err = l.codexSetModel(model, effort, s.Model, s.Effort); err != nil {
			return proto.SessionInfo{}, err
		}
	case s.Agent == agents.Pi:
		if err := l.piSetModel(model); err != nil {
			return proto.SessionInfo{}, err
		}
		if effort != "" && effort != "auto" {
			if err := l.piSetEffort(effort); err != nil {
				return proto.SessionInfo{}, err
			}
		}
	case claudeCode:
		if err := l.input("/model " + model); err != nil {
			return proto.SessionInfo{}, err
		}
		if effort != "" {
			if err := l.input("/effort " + effort); err != nil {
				return proto.SessionInfo{}, err
			}
		}
	default:
		return proto.SessionInfo{}, errors.New("이 에이전트는 실행 중에 모델을 바꿀 수 없습니다. 멈춘 뒤 바꾸세요")
	}
	if _, err := m.store.UpdateSession(id, func(x *store.Session) {
		x.Model = model
		x.Effort = stored
	}); err != nil {
		return proto.SessionInfo{}, err
	}
	return m.notifyState(id)
}

// findAgentTranscript waits for the file the agent keeps this
// conversation in, when not known yet, then follows it, and remembers its
// id to resume it by.
func (l *live) findAgentTranscript() {
	s, err := l.m.store.Session(l.id)
	if err != nil {
		return
	}
	l.mu.Lock()
	known := l.transcript != ""
	l.mu.Unlock()
	if known {
		return
	}
	since := l.startedAt.Add(-2 * time.Second)
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-l.proc.Done():
			return
		case <-tick.C:
		}
		// Found meanwhile some other way (Codex's SessionStart hook).
		l.mu.Lock()
		known := l.transcript != ""
		l.mu.Unlock()
		if known {
			return
		}
		id, path := agents.FindNew(l.agent.ID, s.Cwd, since)
		if path == "" {
			continue
		}
		log.Printf("session %s: %s conversation %s (%s)", l.id, l.agent.Name, id, path)
		if _, err := l.m.store.UpdateSession(l.id, func(x *store.Session) {
			x.AgentSession, x.AgentTranscript = id, path
		}); err != nil {
			log.Printf("session %s: %v", l.id, err)
		}
		l.mu.Lock()
		l.transcript = path
		l.events = nil
		l.startTailLocked()
		l.mu.Unlock()
		l.broadcast()
		return
	}
}

// agentsRunning tells whether any of the session's subagents still runs.
func (l *live) agentsRunning() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, a := range l.agents {
		if a.Running {
			return true
		}
	}
	return false
}
