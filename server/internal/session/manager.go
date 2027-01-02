// Package session owns the lifecycle of Claude Code sessions: launching
// claude for a project or scratch directory, following its transcript,
// answering its hooks, and resuming it after it exits.
package session

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/config"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/sail"
	"remotecl/server/internal/store"
)

// Notifier receives everything clients need to hear about. The API hub
// implements it.
type Notifier interface {
	SessionState(info proto.SessionInfo)
	SessionEvents(id string, evs []proto.Event)
	SessionRemoved(id string)
	ProjectsChanged()
	Permission(req proto.PermissionRequest)
	PermissionResolved(sessionID, requestID, behavior string)
	SessionBtw(sessionID string, b proto.Btw)
	// JobsChanged reports Claude Code's background sessions.
	JobsChanged(jobs []proto.BackgroundJob)
	// ShellsChanged reports the plain shells running.
	ShellsChanged(shells []proto.ShellInfo)
	// UsageChanged reports the agents' subscription usage.
	UsageChanged(usage []proto.AgentUsage)
	// Alert is for notifications: the session finished a turn, needs an
	// answer, or stopped on an error. kind is one of the proto.Alert*
	// kinds, title the session's title, detail the specific text.
	Alert(sessionID, kind, title, detail string)
}

// PushWorder is a Notifier that also sends push notifications to closed
// iOS apps, which show them as sailboat words them. Some alerts keep there the
// wording they have always had, which their kind and detail alone do not
// tell apart (a menu waiting for a choice reads as a question): those come
// with the push notification's own title and body. Empty ones mean the
// usual wording for the kind.
type PushWorder interface {
	AlertWorded(sessionID, kind, title, detail, pushTitle, pushBody string)
}

type Manager struct {
	cfg   *config.Config
	store *store.Store
	self  string // sailboat executable, for hook commands
	n     Notifier
	// Version is this sailboat's, when it is a release: the Linux build of
	// itself it fetches for containers off Linux is the same one.
	Version string

	mu          sync.Mutex
	lives       map[string]*live
	seqs        map[string]seqCache // LastSeq of sessions that are not running
	transcripts transcriptCache

	jobs   jobs
	shells shells
	usage  usage
	hist   usageHistory
	models claudeModelCache
	stop   chan struct{} // closed by Shutdown
	once   sync.Once
	docker dockerCheck

	accounts accounts
	uploadMu sync.Mutex
}

type seqCache struct {
	path    string
	size    int64
	mod     time.Time
	lastSeq int64
}

func New(cfg *config.Config, st *store.Store, self string, n Notifier) *Manager {
	m := &Manager{cfg: cfg, store: st, self: self, n: n, lives: map[string]*live{}, seqs: map[string]seqCache{}, stop: make(chan struct{})}
	go m.watchUsage()
	go m.watchIdle()
	go m.watchContainers()
	return m
}

var (
	ErrNotFound = errors.New("session not found")
	ErrRunning  = errors.New("session is running")
	ErrStopped  = errors.New("session is not running")
)

// Create makes a session in a project, or a scratch session when
// projectID is empty, and launches claude for it.
func (m *Manager) Create(p proto.SessionCreateParams) (proto.SessionInfo, error) {
	id := uuid.NewString()
	var cwd string
	if p.ProjectID != "" {
		proj, err := m.store.Project(p.ProjectID)
		if err != nil {
			return proto.SessionInfo{}, fmt.Errorf("project: %w", err)
		}
		cwd = proj.Path
	} else {
		cwd = filepath.Join(m.cfg.ScratchDir(), id)
		if err := os.MkdirAll(cwd, 0o755); err != nil {
			return proto.SessionInfo{}, err
		}
	}
	// Claude Code keys transcripts by the resolved directory.
	if real, err := filepath.EvalSymlinks(cwd); err == nil {
		cwd = real
	}
	if p.Agent == "" {
		p.Agent = m.defaultAgent()
	}
	agent := ""
	if p.Agent != "" && p.Agent != agents.Claude {
		a, ok := agents.Find(p.Agent)
		if !ok {
			return proto.SessionInfo{}, fmt.Errorf("unknown agent %q", p.Agent)
		}
		if a.Path() == "" {
			return proto.SessionInfo{}, fmt.Errorf("%s is not installed on the server", a.Name)
		}
		agent = a.ID
	}
	docker := m.DockerMode()
	if docker {
		if err := m.checkDocker(p.ProjectID); err != nil {
			if p.ProjectID == "" {
				_ = os.Remove(cwd)
			}
			return proto.SessionInfo{}, err
		}
	}
	account, err := m.newSessionAccount(p.Account)
	if err != nil {
		return proto.SessionInfo{}, err
	}
	now := time.Now()
	s := store.Session{
		Agent: agent, Docker: docker, Account: account,
		ID: id, ClaudeID: id, ProjectID: p.ProjectID, Cwd: cwd,
		Title: strings.TrimSpace(p.Title), TitleSet: strings.TrimSpace(p.Title) != "",
		PermissionMode: p.PermissionMode, Model: p.Model,
		CreatedAt: now, LastActiveAt: now,
	}
	if p.ProjectID != "" {
		proj, _ := m.store.Project(p.ProjectID)
		use := proj.AlwaysWorktree
		if p.Worktree != nil {
			use = *p.Worktree
		}
		if use {
			if !isGitRepo(cwd) {
				return proto.SessionInfo{}, errors.New("a worktree needs the project to be a git repository")
			}
			s.WantWorktree = true
			if p.WorktreeName != "" || !p.Lazy {
				s.Worktree = worktreeName(p.WorktreeName, p.Title, p.Prompt, id)
			}
		}
	}
	if s.Title == "" {
		if s.Scratch() {
			s.Title = "Scratch " + now.Format("01-02 15:04")
		} else {
			s.Title = "New session"
		}
	}
	if err := m.store.PutSession(s); err != nil {
		return proto.SessionInfo{}, err
	}
	if p.Lazy {
		return m.notifyState(id)
	}
	if err := m.launch(s, p.Prompt); err != nil {
		return proto.SessionInfo{}, err
	}
	if p.ProjectID != "" {
		m.n.ProjectsChanged()
	}
	return m.Info(id)
}

// repairCwd moves a started session back to the folder its transcript
// began in, if a cd recorded as its folder had moved it away. Resuming
// from there keeps Claude Code and sailboat on the same transcript.
func (m *Manager) repairCwd(s store.Session) store.Session {
	if !s.Started || s.ClaudeID == "" || s.Worktree != "" {
		return s
	}
	found := claude.FindTranscript(s.Cwd, s.ClaudeID)
	if found == claude.TranscriptPath(s.Cwd, s.ClaudeID) {
		return s
	}
	cwd := claude.TranscriptCwd(found)
	if cwd == "" || claude.ProjectKey(cwd) != filepath.Base(filepath.Dir(found)) {
		return s
	}
	if fi, err := os.Stat(cwd); err != nil || !fi.IsDir() {
		return s
	}
	log.Printf("session %s: back to %s, where its transcript is (was %s)", s.ID, cwd, s.Cwd)
	if u, err := m.store.UpdateSession(s.ID, func(x *store.Session) { x.Cwd = cwd }); err == nil {
		return u
	}
	return s
}

// Resume launches claude again for a session that is not running.
func (m *Manager) Resume(id string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if m.get(id) != nil {
		return m.Info(id)
	}
	if _, err := os.Stat(s.Cwd); err != nil {
		return proto.SessionInfo{}, fmt.Errorf("working directory: %w", err)
	}
	if err := m.launch(s, ""); err != nil {
		return proto.SessionInfo{}, err
	}
	if s.ProjectID != "" {
		m.n.ProjectsChanged()
	}
	return m.Info(id)
}

func (m *Manager) launch(s store.Session, firstPrompt string) error {
	if s.Agent != "" && s.Agent != agents.Claude {
		return m.launchAgent(s, firstPrompt)
	}
	path, err := m.cfg.Claude()
	if err != nil {
		if errors.Is(err, exec.ErrNotFound) {
			return errors.New("서버에 Claude Code가 설치되어 있지 않습니다. 설치하거나 다른 에이전트를 골라 주세요")
		}
		return err
	}
	s = m.repairCwd(s)
	if s, err = m.enabledAccount(s); err != nil {
		return err
	}
	account, err := m.readyAccount(s)
	if err != nil {
		return err
	}
	dir := filepath.Join(m.cfg.SessionsDir(), s.ID)
	// Files the user attached are theirs to show Claude: no need to ask.
	uploads, err := filepath.Abs(filepath.Join(m.cfg.UploadsDir(), s.ID))
	if err != nil {
		return err
	}
	token := randHex(16)
	link := hooks.Link{Socket: m.cfg.SocketPath(), Session: s.ID, Token: token}
	if s.Docker {
		// The one socket a container gets: hooks, none of the administration.
		link.Socket = m.hookSocket()
		if s.ProjectID != "" && !hasSailfile(m.sailRoot(s)) {
			return errSailfileMissing(filepath.Base(m.sailRoot(s)))
		}
	}
	memory, readable := "", []string{uploads}
	if account != "" {
		memory, readable = claude.AccountMemory(s.Cwd), append(readable, claude.AccountReadable(account, s.Cwd)...)
	}
	settings, err := hooks.WriteSettings(dir, m.self, link, m.cfg.PermissionTimeout(), memory, readable...)
	if err != nil {
		return err
	}
	mcpConfig, err := hooks.WriteMCPConfig(dir, m.self, link)
	if err != nil {
		return err
	}
	env := []string{}
	if os.Geteuid() == 0 && !s.Docker {
		// Claude Code refuses bypass mode as root unless told it is in a
		// sandbox.
		env = append(env, "IS_SANDBOX=1")
	}
	// Bypass stays reachable through Shift+Tab, so the app can switch to it.
	args := []string{"--settings", settings, "--mcp-config", mcpConfig, "--allow-dangerously-skip-permissions"}
	// A session started from the terminal and left before anything was
	// said has no transcript to resume: it starts again under its id.
	if s.Started && s.Worktree == "" && !transcriptExists(s.Cwd, s.ClaudeID) {
		s.Started = false
	}
	if s.Started {
		args = append(args, "--resume", s.ClaudeID)
	} else {
		args = append(args, "--session-id", s.ClaudeID)
		if s.TitleSet {
			args = append(args, "--name", s.Title)
		}
		if s.WantWorktree && s.Worktree == "" {
			title := ""
			if s.TitleSet {
				title = s.Title
			}
			s.Worktree = worktreeName("", title, firstPrompt, s.ID)
			if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) { x.Worktree = s.Worktree }); err != nil {
				return err
			}
		}
		if s.Worktree != "" {
			// claude -w refuses folders whose trust was never accepted.
			switch {
			case account != "":
				err = claude.SyncAccountConfig(account, s.Cwd)
			case s.Docker:
				err = sailTrust(s.Cwd)
			default:
				err = claude.EnsureTrusted(path, s.Cwd, env)
			}
			if err != nil {
				return fmt.Errorf("trusting %s: %w", s.Cwd, err)
			}
			args = append(args, "--worktree", s.Worktree)
		}
	}
	if s.PermissionMode != "" {
		args = append(args, "--permission-mode", s.PermissionMode)
	}
	if s.Model != "" {
		args = append(args, "--model", s.Model)
	}
	if s.Effort != "" && s.Effort != "auto" {
		args = append(args, "--effort", s.Effort)
	}

	env = append(env,
		"CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY=1",
		hooks.EnvSocket+"="+link.Socket,
		hooks.EnvSession+"="+s.ID,
		hooks.EnvToken+"="+token,
	)
	spec := claude.Spec{Path: path, Args: args, Dir: s.Cwd, Env: env, Account: account}
	if s.Docker {
		if m.cfg.AutoTrust {
			// The dialog would be answered anyway, once it shows.
			trust := func() error { return sailTrust(s.Cwd) }
			if account != "" {
				trust = func() error { return claude.SyncAccountConfig(account, s.Cwd) }
			}
			if err := trust(); err != nil {
				log.Printf("session %s: trusting %s: %v", s.ID, s.Cwd, err)
			}
		}
		if spec, err = m.sailSession(s, dir, link, path, account, args, env); err != nil {
			return err
		}
	}

	l := newLive(m, s, token)
	if s.Docker {
		l.preparing, l.prepared = sail.PhaseStart, make(chan struct{})
	}
	m.mu.Lock()
	if m.lives[s.ID] != nil {
		m.mu.Unlock()
		return ErrRunning
	}
	if m.accounts.removing[s.Account] || !m.accountStays(s.Account) {
		m.mu.Unlock()
		return errAccountGone
	}
	m.lives[s.ID] = l
	m.mu.Unlock()

	proc, err := claude.Start(spec)
	if err != nil {
		m.mu.Lock()
		delete(m.lives, s.ID)
		m.mu.Unlock()
		return fmt.Errorf("start claude: %w", err)
	}
	if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) {
		x.Started = true
		x.IdleStopped = false
		x.LastActiveAt = time.Now()
	}); err != nil {
		log.Printf("session %s: %v", s.ID, err)
	}
	log.Printf("session %s: claude started (pid %d) in %s", s.ID, proc.Pid(), s.Cwd)
	l.start(proc, firstPrompt)
	return nil
}

func (m *Manager) get(id string) *live {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.lives[id]
}

// exited is called by a live session once claude has exited and the
// transcript has been drained.
func (m *Manager) exited(l *live) {
	m.mu.Lock()
	if m.lives[l.id] == l {
		delete(m.lives, l.id)
		m.seqs[l.id] = l.seqCache()
	}
	m.mu.Unlock()
	if info, err := m.Info(l.id); err == nil {
		m.n.SessionState(info)
	}
	s, err := m.store.Session(l.id)
	if err == nil && s.ProjectID != "" {
		m.n.ProjectsChanged()
	}
	if err == nil && s.Docker {
		go m.stopContainer(s.ID)
	}
}

// Info describes a session as clients see it.
func (m *Manager) Info(id string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if l := m.get(id); l != nil {
		return l.info(s), nil
	}
	return m.stoppedInfo(s), nil
}

func (m *Manager) stoppedInfo(s store.Session) proto.SessionInfo {
	info := stoppedSessionInfo(s)
	if s.Started {
		info.LastSeq = m.lastSeq(s)
	}
	return info
}

func stoppedSessionInfo(s store.Session) proto.SessionInfo {
	info := baseInfo(s)
	info.State = proto.StateExited
	if !s.Started {
		info.State = proto.StateNew
		info.WantWorktree = s.WantWorktree
	}
	return info
}

// SubscriptionInfo avoids counting an entire stopped transcript before the
// subscription reads its page. The page supplies the most recent sequence.
func (m *Manager) SubscriptionInfo(id string) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if l := m.get(id); l != nil {
		return l.info(s), nil
	}
	return stoppedSessionInfo(s), nil
}

func baseInfo(s store.Session) proto.SessionInfo {
	branch := ""
	if s.Worktree != "" {
		branch = "worktree-" + s.Worktree
	}
	info := proto.SessionInfo{
		Worktree: s.Worktree, Branch: branch,
		ID: s.ID, ProjectID: s.ProjectID, Scratch: s.Scratch(), Cwd: s.Cwd, Title: s.Title,
		PermissionMode: s.PermissionMode, Model: s.Model, CreatedAt: s.CreatedAt,
		LastActiveAt: s.LastActiveAt, Archived: s.Archived, TranscriptID: s.ClaudeID,
		Interrupts: s.Interrupts, Agent: s.Agent, Effort: s.Effort,
		Chat:        s.Agent == "" || s.Agent == agents.Claude || agents.HasTranscript(s.Agent),
		IdleStopped: s.IdleStopped, MuteUntil: s.MuteUntil, Docker: s.Docker,
	}
	if s.Agent != "" && s.Agent != agents.Claude {
		info.TranscriptID = transcriptID(s.AgentTranscript)
	} else {
		info.Account = s.Account
	}
	if s.Agent == "codex" {
		info.Models = codexModelChoices()
		info.Efforts = codexEfforts(s.Model)
	}
	if s.Agent == agents.Pi {
		info.Models = agents.PiModels()
		info.Efforts = piEfforts(s.Model)
		info.Effort = s.Effort
	}
	return info
}

// lastSeq counts a stopped session's events, re-reading the transcript
// only when it changed since the last count.
func (m *Manager) lastSeq(s store.Session) int64 {
	path, _ := transcriptOf(s)
	fi, err := os.Stat(path)
	if err != nil {
		return 0
	}
	m.mu.Lock()
	c, ok := m.seqs[s.ID]
	m.mu.Unlock()
	if ok && c.path == path && c.size == fi.Size() && c.mod.Equal(fi.ModTime()) {
		return c.lastSeq
	}
	evs, err := m.stoppedTimeline(s)
	if err != nil {
		return c.lastSeq
	}
	c = seqCache{path: path, size: fi.Size(), mod: fi.ModTime()}
	if len(evs) > 0 {
		c.lastSeq = evs[len(evs)-1].Seq
	}
	m.mu.Lock()
	m.seqs[s.ID] = c
	m.mu.Unlock()
	return c.lastSeq
}

func (m *Manager) List(p proto.SessionListParams) []proto.SessionInfo {
	var out []proto.SessionInfo
	for _, s := range m.store.Sessions() {
		if s.Archived && !p.Archived {
			continue
		}
		if p.ProjectID != "" && s.ProjectID != p.ProjectID {
			continue
		}
		if p.Scratch && !s.Scratch() {
			continue
		}
		if l := m.get(s.ID); l != nil {
			out = append(out, l.info(s))
		} else {
			info := stoppedSessionInfo(s)
			m.mu.Lock()
			info.LastSeq = m.seqs[s.ID].lastSeq
			m.mu.Unlock()
			out = append(out, info)
		}
	}
	return out
}

// Running counts live sessions per project id.
func (m *Manager) Running() map[string]int {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := map[string]int{}
	for _, l := range m.lives {
		out[l.projectID]++
	}
	return out
}

// Events returns the timeline after sinceSeq, at most limit events (the
// newest ones) when limit > 0.
func (m *Manager) Events(id string, sinceSeq int64, limit int) ([]proto.Event, error) {
	return m.eventPage(id, func(evs []proto.Event) []proto.Event {
		i := sort.Search(len(evs), func(i int) bool { return evs[i].Seq > sinceSeq })
		return newest(evs[i:], limit)
	})
}

// Subscription is Events, with the goal events from before the page when
// the page leaves older ones out: a goal set long ago still applies, and
// Codex tells of one only when it changes, so the page alone may not have
// it.
func (m *Manager) Subscription(id string, sinceSeq int64, limit int) (page, goals []proto.Event, err error) {
	page, err = m.eventPage(id, func(evs []proto.Event) []proto.Event {
		i := sort.Search(len(evs), func(i int) bool { return evs[i].Seq > sinceSeq })
		p := newest(evs[i:], limit)
		if sinceSeq == 0 {
			for _, e := range evs[:len(evs)-len(p)] {
				if e.Kind == proto.KindGoal {
					goals = append(goals, e)
				}
			}
		}
		return p
	})
	return page, goals, err
}

// EventsBefore pages backwards through the timeline.
func (m *Manager) EventsBefore(id string, beforeSeq int64, limit int) ([]proto.Event, error) {
	if limit <= 0 {
		limit = 200
	}
	return m.eventPage(id, func(evs []proto.Event) []proto.Event {
		if beforeSeq > 0 {
			j := sort.Search(len(evs), func(i int) bool { return evs[i].Seq >= beforeSeq })
			evs = evs[:j]
		}
		return newest(evs, limit)
	})
}

func newest(events []proto.Event, limit int) []proto.Event {
	if limit > 0 && len(events) > limit {
		return events[len(events)-limit:]
	}
	return events
}

func (m *Manager) eventPage(id string, selectPage func([]proto.Event) []proto.Event) ([]proto.Event, error) {
	if l := m.get(id); l != nil {
		l.mu.Lock()
		defer l.mu.Unlock()
		return append([]proto.Event(nil), selectPage(l.activeLocked())...), nil
	}
	events, err := m.timeline(id)
	if err != nil {
		return nil, err
	}
	return selectPage(events), nil
}

// Agent returns one of a session's subagents with its timeline.
func (m *Manager) Agent(id, agentID string) (proto.SessionAgentResult, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionAgentResult{}, ErrNotFound
	}
	if s.Agent == "codex" {
		return m.codexAgent(s, agentID)
	}
	path := claude.FindTranscript(s.Cwd, s.ClaudeID)
	if l := m.get(id); l != nil {
		l.mu.Lock()
		path = l.transcript
		l.mu.Unlock()
	}
	var ends map[string]claude.AgentEnd
	if events, err := m.timeline(id); err == nil {
		ends = claude.AgentEnds(events)
	}
	info, evs, err := claude.Agent(path, agentID, ends, m.readAgent)
	if errors.Is(err, os.ErrNotExist) {
		return proto.SessionAgentResult{}, ErrNotFound
	}
	if l := m.get(id); l == nil || info.UpdatedAt.Before(l.startedAt) {
		info.Running = false
	} else if info.Type == "workflow" {
		// Its run's end ends it too (a run killed or failed before it
		// returned).
		l.mu.Lock()
		for _, r := range l.workflows {
			for _, a := range r.Agents {
				if a.ID == info.ID {
					info.Running, info.Unfinished = a.Running, a.Unfinished
				}
			}
		}
		l.mu.Unlock()
	}
	if evs == nil {
		evs = []proto.Event{}
	}
	return proto.SessionAgentResult{Agent: info, Events: evs}, err
}

func (m *Manager) timeline(id string) ([]proto.Event, error) {
	if l := m.get(id); l != nil {
		return l.snapshot(), nil
	}
	s, err := m.store.Session(id)
	if err != nil {
		return nil, ErrNotFound
	}
	return m.stoppedTimeline(s)
}

// transcriptOf is where a session's conversation is kept, and a maker of
// readers of it.
func transcriptOf(s store.Session) (string, func() claude.LineParser) {
	if s.Agent != "" && s.Agent != agents.Claude {
		path := s.AgentTranscript
		if s.Agent == "codex" {
			// The thread's newest file: a rewind's segment, it may be.
			if p := agents.TranscriptPath(s.Agent, s.AgentSession); p != "" {
				path = p
			}
		}
		if path == "" {
			path = agents.TranscriptPath(s.Agent, s.AgentSession)
		}
		id := s.Agent
		return path, func() claude.LineParser {
			if p := agents.NewParser(id); p != nil {
				return p
			}
			return noLines{}
		}
	}
	return claude.FindTranscript(s.Cwd, s.ClaudeID), func() claude.LineParser { return &claude.Parser{} }
}

// noLines reads nothing: the agents whose transcripts sailboat cannot read.
type noLines struct{}

func (noLines) Parse([]byte) []proto.Event { return nil }

// Input sends a prompt (or slash command) to a running session.
func (m *Manager) Input(id, text string, attachments []string) error {
	for _, a := range attachments {
		p, err := m.uploadPath(id, a)
		if err != nil {
			return err
		}
		text += "\n\nAttached file: " + p
	}
	l := m.get(id)
	if l == nil {
		// A new session starts with its first message.
		s, err := m.store.Session(id)
		if err != nil {
			return ErrNotFound
		}
		// Stopped for sitting idle: the message brings it back.
		if s.Started && !s.IdleStopped {
			return ErrStopped
		}
		if err := m.launch(s, text); err != nil {
			return err
		}
		if s.ProjectID != "" {
			m.n.ProjectsChanged()
		}
		return nil
	}
	return l.input(text)
}

func (m *Manager) Key(id, key string) error {
	if job, ok := jobID(id); ok {
		p, err := m.jobProcess(job)
		if err != nil {
			return err
		}
		return p.Key(key)
	}
	l := m.get(id)
	if l == nil {
		return ErrStopped
	}
	l.touch()
	if key == "esc" {
		// In the /btw panel Esc would not reach the turn.
		l.typing.Lock()
		defer l.typing.Unlock()
		l.leaveBtwPanel()
	}
	return l.proc.Key(key)
}

// Touch marks session id in use (its terminal typed in), for its idle time.
func (m *Manager) Touch(id string) {
	if l := m.get(id); l != nil {
		l.touch()
	}
}

func (m *Manager) Interrupt(id string) error { return m.Key(id, "esc") }

// SendNow stops the turn Claude is on and sends the messages waiting in
// its queue at once: Claude Code's Ctrl+X Ctrl+S.
func (m *Manager) SendNow(id string) error {
	l := m.get(id)
	if l == nil {
		return ErrStopped
	}
	l.mu.Lock()
	state := l.state
	l.mu.Unlock()
	if state != proto.StateWorking {
		return errors.New("Claude is not working; nothing is waiting to be sent")
	}
	l.typing.Lock()
	defer l.typing.Unlock()
	l.leaveBtwPanel()
	return l.proc.SendNow()
}

func (m *Manager) Kill(id string) error {
	l := m.get(id)
	if l == nil {
		return ErrStopped
	}
	l.proc.Stop()
	<-l.gone
	return nil
}

func (m *Manager) Rename(id, title string) (proto.SessionInfo, error) {
	title = strings.TrimSpace(title)
	if title == "" {
		return proto.SessionInfo{}, errors.New("title is empty")
	}
	if _, err := m.store.UpdateSession(id, func(s *store.Session) {
		s.Title, s.TitleSet = title, true
	}); err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	return m.notifyState(id)
}

// Archive hides a session, or brings it back. Hiding stops its Claude:
// out of sight, it would run on unnoticed.
func (m *Manager) Archive(id string, archived bool) (proto.SessionInfo, error) {
	if _, err := m.store.UpdateSession(id, func(s *store.Session) { s.Archived = archived }); err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if archived {
		_ = m.Kill(id)
	}
	return m.notifyState(id)
}

func (m *Manager) notifyState(id string) (proto.SessionInfo, error) {
	info, err := m.Info(id)
	if err == nil {
		m.n.SessionState(info)
	}
	return info, err
}

// Delete stops a session and forgets it. A scratch session's directory
// and transcript go with it; a project session's transcript is Claude
// Code's and stays.
func (m *Manager) Delete(id string) error {
	s, err := m.store.Session(id)
	if err != nil {
		return ErrNotFound
	}
	if l := m.get(id); l != nil {
		l.proc.Stop()
		<-l.gone
	}
	// A converted session works in its source's folder: what another
	// session still uses stays.
	shared := m.folderShared(s)
	if s.Scratch() {
		if shared {
			removeScratchTranscript(s)
		} else {
			m.removeScratch(s)
		}
	}
	if s.WorktreePath != "" && !shared {
		m.removeWorktree(s)
	}
	if s.Docker {
		go func() {
			m.removeContainer(id)
			if s.Scratch() {
				_ = sail.RemoveImage(m.cfg.DockerPath(), "sailboat-env:s-"+strings.ToLower(id))
			}
		}()
	}
	_ = os.RemoveAll(filepath.Join(m.cfg.SessionsDir(), id))
	_ = os.RemoveAll(filepath.Join(m.cfg.UploadsDir(), id))
	if err := m.store.DeleteSession(id); err != nil {
		return err
	}
	m.mu.Lock()
	delete(m.seqs, id)
	m.mu.Unlock()
	m.n.SessionRemoved(id)
	if s.ProjectID != "" {
		m.n.ProjectsChanged()
	}
	return nil
}

func (m *Manager) removeScratch(s store.Session) {
	// Only ever delete inside the scratch root.
	if rel, err := filepath.Rel(m.cfg.ScratchDir(), s.Cwd); err == nil && !strings.HasPrefix(rel, "..") && rel != "." {
		_ = os.RemoveAll(s.Cwd)
	} else if real, err := filepath.EvalSymlinks(m.cfg.ScratchDir()); err == nil {
		if rel, err := filepath.Rel(real, s.Cwd); err == nil && !strings.HasPrefix(rel, "..") && rel != "." {
			_ = os.RemoveAll(s.Cwd)
		}
	}
	removeScratchTranscript(s)
}

// folderShared tells whether another session works in s's folder or
// worktree.
func (m *Manager) folderShared(s store.Session) bool {
	for _, o := range m.store.Sessions() {
		if o.ID != s.ID && (o.Cwd == s.Cwd || s.WorktreePath != "" && (o.Cwd == s.WorktreePath || o.WorktreePath == s.WorktreePath)) {
			return true
		}
	}
	return false
}

func removeScratchTranscript(s store.Session) {
	tdir := filepath.Dir(claude.FindTranscript(s.Cwd, s.ClaudeID))
	_ = os.Remove(filepath.Join(tdir, s.ClaudeID+".jsonl"))
	_ = os.RemoveAll(filepath.Join(tdir, s.ClaudeID))
	_ = os.Remove(tdir) // only succeeds when empty
}

// removeWorktree deletes a session's worktree folder. Its branch stays,
// with whatever was committed on it.
func (m *Manager) removeWorktree(s store.Session) {
	proj, err := m.store.Project(s.ProjectID)
	if err != nil {
		return
	}
	out, err := exec.Command("git", "-C", proj.Path, "worktree", "remove", "--force", "--force", s.WorktreePath).CombinedOutput()
	if err != nil {
		log.Printf("session %s: git worktree remove: %v: %s", s.ID, err, strings.TrimSpace(string(out)))
	}
}

// SetMode switches a running session's permission mode.
func (m *Manager) SetMode(id, mode string) error {
	l := m.get(id)
	if l != nil && (l.agent.ID == "" || l.agent.ID == agents.Claude) {
		return l.setMode(mode)
	}
	if l != nil && l.agent.ID == "codex" {
		return l.codexSetModeAnswering(mode)
	}
	if l != nil {
		// Another agent takes its mode as flags when it starts: kept for
		// the next start; skipping permissions also answers its approvals
		// from now on (menu.go).
		if !validModes[mode] {
			return fmt.Errorf("unknown permission mode %q", mode)
		}
		if _, err := m.store.UpdateSession(id, func(x *store.Session) { x.PermissionMode = mode }); err != nil {
			return err
		}
		l.mu.Lock()
		l.mode = mode
		menu := l.screenMenuLocked()
		l.mu.Unlock()
		l.broadcast()
		// Switched to skipping permissions while an approval waits: that
		// one is answered yes at once too.
		if mode == "bypassPermissions" && menu != nil && approvalMenu(menu) {
			go func() {
				if err := l.chooseMenu(menu.Options[0].Number, ""); err != nil {
					log.Printf("session %s: approving: %v", id, err)
				}
			}()
		}
		return nil
	}
	// Not started yet: claude will start in this mode.
	if !validModes[mode] {
		return fmt.Errorf("unknown permission mode %q", mode)
	}
	s, err := m.store.Session(id)
	if err != nil {
		return ErrNotFound
	}
	// Claude Code started before takes its mode from the screen when it
	// runs again; another agent takes it as flags, so a stopped one keeps
	// it for its next start.
	if s.Started && (s.Agent == "" || s.Agent == agents.Claude) {
		return ErrStopped
	}
	if _, err := m.store.UpdateSession(id, func(x *store.Session) { x.PermissionMode = mode }); err != nil {
		return err
	}
	_, err = m.notifyState(id)
	return err
}

// Commands lists the slash commands available in a session.
func (m *Manager) Commands(id string) ([]proto.SlashCommand, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return nil, ErrNotFound
	}
	switch s.Agent {
	case agents.Pi:
		var told []proto.SlashCommand
		if l := m.get(id); l != nil {
			l.mu.Lock()
			told = l.piCommands
			l.mu.Unlock()
		}
		return agents.PiCommands(s.Cwd, told), nil
	case "", agents.Claude:
		return claude.Commands(s.Cwd), nil
	case "codex":
		model := s.Model
		var follows bool
		if l := m.get(id); l != nil {
			model, _ = l.codexCurrent(s.Model)
			follows = l.codexHooks
		} else {
			follows = agents.CodexHasHooks() // as its next start will
		}
		return agents.CodexCommands(s.Cwd, model, follows), nil
	}
	return []proto.SlashCommand{}, nil
}

// SetWorktree turns the worktree on or off for a session not started yet.
func (m *Manager) SetWorktree(id string, on bool) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if s.Started || m.get(id) != nil {
		return proto.SessionInfo{}, errors.New("the session has already started")
	}
	if on && (s.ProjectID == "" || !isGitRepo(s.Cwd)) {
		return proto.SessionInfo{}, errors.New("a worktree needs the project to be a git repository")
	}
	if _, err := m.store.UpdateSession(id, func(x *store.Session) {
		x.WantWorktree = on
		if !on {
			x.Worktree = ""
		}
	}); err != nil {
		return proto.SessionInfo{}, err
	}
	return m.notifyState(id)
}

func isGitRepo(dir string) bool {
	return exec.Command("git", "-C", dir, "rev-parse", "--git-dir").Run() == nil
}

var slugChars = regexp.MustCompile(`[^a-z0-9]+`)

// worktreeName picks a worktree name: the one asked for, else one made
// from the title or first prompt, else from the session id.
// defaultTitle reports whether title is one Create made up.
func defaultTitle(title string) bool {
	return title == "New session" || strings.HasPrefix(title, "Scratch ")
}

// promptTitle makes a session title from the first line of a message.
// pastedTag matches the tags Claude Code wraps pasted text in.
var pastedTag = regexp.MustCompile(`</?pasted_content[^>]*>`)

func promptTitle(prompt string) string {
	for _, line := range strings.Split(pastedTag.ReplaceAllString(prompt, ""), "\n") {
		if line = strings.Join(strings.Fields(line), " "); line != "" {
			if r := []rune(line); len(r) > 40 {
				line = strings.TrimSpace(string(r[:40])) + "…"
			}
			return line
		}
	}
	return ""
}

func worktreeName(asked, title, prompt, id string) string {
	for _, s := range []string{asked, title, prompt} {
		slug := strings.Trim(slugChars.ReplaceAllString(strings.ToLower(s), "-"), "-")
		if len(slug) > 40 {
			slug = strings.TrimRight(slug[:40], "-")
		}
		if len(slug) >= 3 {
			return slug
		}
	}
	return "session-" + id[:8]
}

// Promote turns a stopped scratch session into a project: its directory
// moves to path (projectsDir/name by default) and its transcript follows,
// so the session can still be resumed there.
func (m *Manager) Promote(p proto.SessionPromoteParams) (proto.SessionInfo, error) {
	s, err := m.store.Session(p.ID)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if !s.Scratch() {
		return proto.SessionInfo{}, errors.New("session already belongs to a project")
	}
	if m.get(p.ID) != nil {
		return proto.SessionInfo{}, ErrRunning
	}
	if m.folderShared(s) {
		return proto.SessionInfo{}, errors.New("변환한 세션과 폴더를 함께 쓰고 있어 프로젝트로 옮길 수 없습니다. 다른 세션을 먼저 삭제하세요")
	}
	name := strings.TrimSpace(p.Name)
	if name == "" || strings.ContainsAny(name, `/\`) {
		return proto.SessionInfo{}, errors.New("invalid project name")
	}
	dest := p.Path
	if dest == "" {
		dest = filepath.Join(m.ProjectsDir(), name)
	}
	dest, err = filepath.Abs(expandHome(dest))
	if err != nil {
		return proto.SessionInfo{}, err
	}
	if _, err := os.Stat(dest); err == nil {
		return proto.SessionInfo{}, fmt.Errorf("%s already exists", dest)
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		return proto.SessionInfo{}, err
	}
	if err := moveDir(s.Cwd, dest); err != nil {
		return proto.SessionInfo{}, err
	}
	if real, err := filepath.EvalSymlinks(dest); err == nil {
		dest = real
	}
	if s.Docker && !hasSailfile(dest) {
		// A project's Docker mode sessions need its Sailfile: the default
		// one the session ran in so far, now the project's to change.
		if err := os.WriteFile(filepath.Join(dest, sail.FileName), []byte(sail.Default()), 0o644); err != nil {
			log.Printf("session %s: writing the project's %s: %v", s.ID, sail.FileName, err)
		}
	}
	oldT := filepath.Join(claude.ProjectsRoot(), claude.ProjectKey(s.Cwd))
	newT := filepath.Join(claude.ProjectsRoot(), claude.ProjectKey(dest))
	if err := os.MkdirAll(newT, 0o700); err == nil {
		_ = os.Rename(filepath.Join(oldT, s.ClaudeID+".jsonl"), filepath.Join(newT, s.ClaudeID+".jsonl"))
		_ = os.Rename(filepath.Join(oldT, s.ClaudeID), filepath.Join(newT, s.ClaudeID))
		_ = os.Remove(oldT)
	}
	proj := store.Project{ID: uuid.NewString(), Name: name, Path: dest, CreatedAt: time.Now()}
	if err := m.store.PutProject(proj); err != nil {
		return proto.SessionInfo{}, err
	}
	if _, err := m.store.UpdateSession(s.ID, func(x *store.Session) {
		x.ProjectID, x.Cwd = proj.ID, dest
	}); err != nil {
		return proto.SessionInfo{}, err
	}
	m.n.ProjectsChanged()
	return m.notifyState(s.ID)
}

func moveDir(src, dst string) error {
	if err := os.Rename(src, dst); err == nil {
		return nil
	}
	// Different filesystems: copy, then remove the original.
	if out, err := exec.Command("cp", "-a", src, dst).CombinedOutput(); err != nil {
		return fmt.Errorf("copy %s: %v: %s", src, err, out)
	}
	return os.RemoveAll(src)
}

// ProjectsDir is where clones and new projects go: the folder set from
// the app, else the config's.
func (m *Manager) ProjectsDir() string {
	if d := m.store.ProjectsDir(); d != "" {
		return d
	}
	return expandHome(m.cfg.ProjectsDir)
}

// SetProjectsDir sets the projects folder (made if missing); empty goes
// back to the config's.
func (m *Manager) SetProjectsDir(dir string) error {
	dir = strings.TrimSpace(dir)
	if dir != "" {
		dir = filepath.Clean(expandHome(dir))
		if !filepath.IsAbs(dir) {
			return errors.New("give the folder as a full path (/… or ~/…)")
		}
		if st, err := os.Stat(dir); err == nil && !st.IsDir() {
			return fmt.Errorf("%s is a file, not a folder", dir)
		}
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	return m.store.SetProjectsDir(dir)
}

func expandHome(p string) string {
	if p == "~" || strings.HasPrefix(p, "~/") {
		home, _ := os.UserHomeDir()
		return filepath.Join(home, strings.TrimPrefix(p, "~"))
	}
	return p
}

// History lists the Claude Code sessions recorded for a project directory,
// including ones started outside sailboat.
func (m *Manager) History(projectID string) ([]proto.HistoryEntry, error) {
	proj, err := m.store.Project(projectID)
	if err != nil {
		return nil, err
	}
	sums, err := claude.Summarize(proj.Path)
	if err != nil {
		return nil, err
	}
	known := map[string]bool{}      // by Claude session id: whether archived
	knownCodex := map[string]bool{} // by Codex thread id
	for _, s := range m.store.Sessions() {
		if s.Agent == "codex" {
			if s.AgentSession != "" {
				knownCodex[s.AgentSession] = s.Archived
			}
			continue
		}
		known[s.ClaudeID] = s.Archived
	}
	out := make([]proto.HistoryEntry, 0, len(sums))
	for _, s := range sums {
		archived, ok := known[s.ID]
		out = append(out, proto.HistoryEntry{
			ClaudeSessionID: s.ID, Title: s.Title, FirstPrompt: s.FirstPrompt,
			ModifiedAt: s.ModTime, Size: s.Size, Known: ok, Archived: archived,
		})
	}
	// Codex's threads begun in the folder too.
	for _, c := range agents.CodexHistory(proj.Path) {
		archived, ok := knownCodex[c.ID]
		title := c.Title
		if title == "" && c.FirstPrompt != "" {
			title = firstLine(c.FirstPrompt, 60)
		}
		out = append(out, proto.HistoryEntry{
			ClaudeSessionID: c.ID, Title: title, FirstPrompt: c.FirstPrompt,
			ModifiedAt: c.ModTime, Size: c.Size, Known: ok, Archived: archived,
			Agent: "codex", Path: c.Path,
		})
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].ModifiedAt.After(out[j].ModifiedAt) })
	return out, nil
}

// Import adopts a session from History so it can be resumed from sailboat.
func (m *Manager) Import(p proto.SessionImportParams) (proto.SessionInfo, error) {
	proj, err := m.store.Project(p.ProjectID)
	if err != nil {
		return proto.SessionInfo{}, err
	}
	if _, err := uuid.Parse(p.ClaudeSessionID); err != nil {
		return proto.SessionInfo{}, errors.New("invalid session id")
	}
	if p.Agent == "codex" {
		return m.importCodex(proj, p.ClaudeSessionID)
	}
	for _, s := range m.store.Sessions() {
		if s.ClaudeID == p.ClaudeSessionID {
			// Picked from History: wanted back, out of the archive too.
			if s.Archived {
				return m.Archive(s.ID, false)
			}
			return m.Info(s.ID)
		}
	}
	path := claude.TranscriptPath(proj.Path, p.ClaudeSessionID)
	fi, err := os.Stat(path)
	if err != nil {
		return proto.SessionInfo{}, fmt.Errorf("transcript: %w", err)
	}
	title, _ := summaryTitle(path)
	if title == "" {
		title = "Imported session"
	}
	s := store.Session{
		ID: uuid.NewString(), ClaudeID: p.ClaudeSessionID, ProjectID: proj.ID, Cwd: proj.Path,
		Title: title, CreatedAt: fi.ModTime(), LastActiveAt: fi.ModTime(), Started: true,
	}
	if err := m.store.PutSession(s); err != nil {
		return proto.SessionInfo{}, err
	}
	return m.notifyState(s.ID)
}

// importCodex adopts Codex's thread id, begun in project proj's folder.
func (m *Manager) importCodex(proj store.Project, id string) (proto.SessionInfo, error) {
	for _, s := range m.store.Sessions() {
		if s.Agent == "codex" && s.AgentSession == id {
			if s.Archived {
				return m.Archive(s.ID, false)
			}
			return m.Info(s.ID)
		}
	}
	path := agents.TranscriptPath("codex", id)
	if path == "" {
		return proto.SessionInfo{}, errors.New("Codex 대화를 찾지 못했습니다")
	}
	// One begun in the project's folder, as History lists them.
	meta, ok := agents.ReadCodexMeta(path)
	if !ok || meta.Subagent || filepath.Clean(meta.Cwd) != filepath.Clean(proj.Path) {
		return proto.SessionInfo{}, errors.New("Codex 대화를 찾지 못했습니다")
	}
	fi, err := os.Stat(path)
	if err != nil {
		return proto.SessionInfo{}, fmt.Errorf("transcript: %w", err)
	}
	title := agents.CodexThreadName(id)
	if title == "" {
		evs, _, _ := agents.ReadCodexAll(path)
		for _, e := range evs {
			if e.Kind == proto.KindUser {
				title = firstLine(e.Text, 60)
				break
			}
		}
	}
	if title == "" {
		title = "Imported session"
	}
	sid := uuid.NewString()
	s := store.Session{
		ID: sid, ClaudeID: sid, ProjectID: proj.ID, Cwd: proj.Path, Agent: "codex",
		AgentSession: id, AgentTranscript: path,
		Title: title, CreatedAt: fi.ModTime(), LastActiveAt: fi.ModTime(), Started: true,
	}
	if err := m.store.PutSession(s); err != nil {
		return proto.SessionInfo{}, err
	}
	return m.notifyState(s.ID)
}

func summaryTitle(path string) (string, error) {
	evs, err := claude.ReadAll(path)
	if err != nil {
		return "", err
	}
	title, first := "", ""
	for _, e := range evs {
		if e.Kind == proto.KindTitle {
			title = e.Text
		}
		if e.Kind == proto.KindUser && first == "" {
			first = e.Text
		}
	}
	if title == "" && first != "" {
		title = firstLine(first, 60)
	}
	return title, nil
}

func firstLine(s string, n int) string {
	s, _, _ = strings.Cut(strings.TrimSpace(s), "\n")
	if r := []rune(s); len(r) > n {
		return string(r[:n]) + "…"
	}
	return s
}

// RespondPermission delivers a client's answer to a waiting hook.
func (m *Manager) RespondPermission(p proto.PermissionRespondParams) error {
	l := m.get(p.SessionID)
	if l == nil {
		return ErrStopped
	}
	return l.respond(p)
}

// TaskOutput reads the end of a background task's output.
func (m *Manager) TaskOutput(sessionID, taskID string) (proto.TaskOutputResult, error) {
	l := m.get(sessionID)
	if l == nil {
		return proto.TaskOutputResult{}, ErrStopped
	}
	l.mu.Lock()
	var task *proto.TaskInfo
	for i := range l.tasks {
		if l.tasks[i].ID == taskID {
			t := l.tasks[i]
			task = &t
		}
	}
	codex, text := l.agent.ID == "codex", l.taskOut[taskID]
	l.mu.Unlock()
	if task == nil {
		return proto.TaskOutputResult{}, ErrNotFound
	}
	res := proto.TaskOutputResult{Task: *task}
	if codex {
		// Codex's background scripts: their output from the rollout.
		res.Size = int64(len(text))
		if len(text) > 64<<10 {
			text, res.Truncated = text[len(text)-64<<10:], true
			if i := strings.IndexByte(text, '\n'); i >= 0 {
				text = text[i+1:]
			}
		}
		res.Text = strings.ToValidUTF8(text, "")
		return res, nil
	}
	var err error
	res.Text, res.Size, res.Truncated, err = readTail(task.OutputFile, 64<<10)
	return res, err
}

// readTail reads the last max bytes of a file, starting on a whole line
// when it cuts. A file not there (not written yet, or cleaned up) is empty.
func readTail(path string, max int64) (text string, size int64, truncated bool, err error) {
	f, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return "", 0, false, nil
	}
	if err != nil {
		return "", 0, false, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return "", 0, false, err
	}
	size = st.Size()
	off := int64(0)
	if size > max {
		off, truncated = size-max, true
	}
	b := make([]byte, size-off)
	n, _ := f.ReadAt(b, off)
	text = strings.ToValidUTF8(string(b[:n]), "")
	if truncated {
		if i := strings.IndexByte(text, '\n'); i >= 0 {
			text = text[i+1:]
		}
	}
	return text, size, truncated, nil
}

// Process gives the API access to a running session's terminal.
func (m *Manager) Process(id string) (*claude.Process, error) {
	if job, ok := jobID(id); ok {
		return m.jobProcess(job)
	}
	if sh, ok := strings.CutPrefix(id, shellPrefix); ok {
		return m.shellProcess(sh)
	}
	l := m.get(id)
	if l == nil {
		return nil, ErrStopped
	}
	return l.proc, nil
}

// HandleHook serves hook and statusline calls arriving on the socket.
func (m *Manager) HandleHook(ctx context.Context, req ipc.Request) (any, error) {
	l := m.get(req.Session)
	if l == nil || req.Token != l.token {
		// A claude left over from a previous daemon, or a stranger.
		return ipc.HookResult{}, nil
	}
	if req.Op == ipc.OpStatus {
		l.setStatus(req.Payload)
		return nil, nil
	}
	var p hooks.Payload
	if err := json.Unmarshal(req.Payload, &p); err != nil {
		return ipc.HookResult{}, nil
	}
	out := l.hook(ctx, req.Event, p, req.Payload)
	return ipc.HookResult{Output: out}, nil
}

// SaveUpload stores a file a client sent for a session and returns its id.
func (m *Manager) SaveUpload(p proto.UploadPutParams) (proto.UploadPutResult, error) {
	if _, err := m.store.Session(p.SessionID); err != nil {
		return proto.UploadPutResult{}, ErrNotFound
	}
	dir := filepath.Join(m.cfg.UploadsDir(), p.SessionID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return proto.UploadPutResult{}, err
	}
	id := p.ID
	if p.StartID != "" && (id != "" || p.Offset != 0 || !validHex(p.StartID, 16)) {
		return proto.UploadPutResult{}, errors.New("invalid upload start id")
	}
	switch {
	case id == "" && p.Offset != 0:
		return proto.UploadPutResult{}, errors.New("a piece past the start needs the upload's id")
	case id == "":
		name := filepath.Base(strings.TrimSpace(p.Name))
		if name == "" || name == "." || name == "/" || name == ".." {
			name = "file"
		}
		prefix := p.StartID
		if prefix == "" {
			prefix = randHex(4)
		}
		id = prefix + "-" + fitUploadName(uploadName(name, p.Data), 255-len(prefix)-len("-")-len("..part"))
	case id != filepath.Base(id) || strings.HasPrefix(id, ".") || p.Offset <= 0:
		return proto.UploadPutResult{}, errors.New("invalid upload id")
	}
	path := filepath.Join(dir, id)
	part := filepath.Join(dir, "."+id+".part")
	// A retry can arrive on another connection before the first finishes.
	m.uploadMu.Lock()
	defer m.uploadMu.Unlock()
	// The last piece again, including a single-piece upload whose first reply was lost.
	if (p.ID != "" || p.StartID != "") && !p.More && sentAlready(part, path, p.Offset, p.Data) {
		return proto.UploadPutResult{ID: id, Path: path}, nil
	}
	if p.StartID != "" {
		if _, err := os.Stat(path); err == nil {
			return proto.UploadPutResult{}, ErrExists
		} else if !errors.Is(err, os.ErrNotExist) {
			return proto.UploadPutResult{}, err
		}
	}
	if p.More && (p.StartID != "" || p.Offset > 0) {
		// A delayed retry of an earlier piece must not discard bytes
		// accepted from a newer connection.
		if f, err := os.Open(part); err == nil {
			prev := make([]byte, len(p.Data))
			_, err := f.ReadAt(prev, p.Offset)
			_ = f.Close()
			if err == nil && bytes.Equal(prev, p.Data) {
				keepPart(part)
				return proto.UploadPutResult{ID: id, Path: path}, nil
			}
		}
	}
	flags := os.O_WRONLY | os.O_CREATE
	if p.Offset == 0 {
		flags |= os.O_TRUNC
	}
	f, err := os.OpenFile(part, flags, 0o600)
	if err != nil {
		return proto.UploadPutResult{}, err
	}
	err = pieceAt(f, p.Offset)
	if err == nil {
		_, err = f.WriteAt(p.Data, p.Offset)
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil && !p.More {
		err = os.Rename(part, path)
	}
	if err != nil {
		dropPart(part)
		return proto.UploadPutResult{}, err
	}
	if p.More {
		keepPart(part)
	} else {
		forgetPart(part)
		noteSent(part, path, p.Offset, p.Data)
	}
	return proto.UploadPutResult{ID: id, Path: path}, nil
}

// ReadUpload returns a file attached to a session.
func (m *Manager) ReadUpload(sessionID, id string) ([]byte, error) {
	if _, err := m.store.Session(sessionID); err != nil {
		return nil, ErrNotFound
	}
	p, err := m.uploadPath(sessionID, id)
	if err != nil {
		return nil, err
	}
	return os.ReadFile(p)
}

func (m *Manager) uploadPath(sessionID, id string) (string, error) {
	if id != filepath.Base(id) || id == "." || id == ".." {
		return "", errors.New("invalid attachment id")
	}
	dir := filepath.Join(m.cfg.UploadsDir(), sessionID)
	p := filepath.Join(dir, id)
	_, err := os.Stat(p)
	if err == nil {
		return p, nil
	}
	// Kept by an older sailboat under its decomposed Hangul name.
	if ents, rerr := os.ReadDir(dir); rerr == nil {
		want := composeHangul(id)
		for _, e := range ents {
			if e.Name() != id && composeHangul(e.Name()) == want {
				return filepath.Join(dir, e.Name()), nil
			}
		}
	}
	return "", fmt.Errorf("attachment %s: %w", id, err)
}

// Cleanup deletes scratch sessions idle for longer than the retention
// period. It runs at startup and then daily.
func (m *Manager) Cleanup() {
	m.cleanAccounts()
	days := m.cfg.ScratchRetentionDays
	if days <= 0 {
		return
	}
	cutoff := time.Now().AddDate(0, 0, -days)
	for _, s := range m.store.Sessions() {
		if s.Scratch() && s.LastActiveAt.Before(cutoff) && m.get(s.ID) == nil {
			log.Printf("session %s: deleting scratch session idle since %s", s.ID, s.LastActiveAt.Format(time.DateOnly))
			if err := m.Delete(s.ID); err != nil {
				log.Printf("session %s: %v", s.ID, err)
			}
		}
	}
}

func (m *Manager) RunCleanup(ctx context.Context) {
	m.Cleanup()
	t := time.NewTicker(24 * time.Hour)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			m.Cleanup()
		}
	}
}

// Shutdown stops every running claude. Sessions resume on next start.
func (m *Manager) Shutdown() {
	m.once.Do(func() { close(m.stop) })
	m.closeUsage()
	m.closeModels()
	defer m.histWrite() // once no session reports any more
	m.stopJobProcesses()
	m.cancelLogin("")
	m.CloseShells()
	m.mu.Lock()
	ls := make([]*live, 0, len(m.lives))
	for _, l := range m.lives {
		ls = append(ls, l)
	}
	m.mu.Unlock()
	var wg sync.WaitGroup
	for _, l := range ls {
		wg.Add(1)
		go func(l *live) {
			defer wg.Done()
			l.proc.Stop()
			select {
			case <-l.gone:
			case <-time.After(5 * time.Second):
			}
		}(l)
	}
	wg.Wait()
}

func randHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func transcriptExists(cwd, id string) bool {
	if id == "" {
		return false
	}
	_, err := os.Stat(claude.FindTranscript(cwd, id))
	return err == nil
}

// defaultAgent is the agent of a session that asked for none: Claude
// Code ("") where it is installed, else the first agent that is. With
// none at all it is Claude Code again, whose start says what is missing.
func (m *Manager) defaultAgent() string {
	if m.cfg == nil {
		return ""
	}
	if name := m.cfg.ClaudePath; name == "" {
		if _, err := exec.LookPath("claude"); err == nil {
			return ""
		}
	} else if _, err := exec.LookPath(name); err == nil {
		return ""
	}
	for _, a := range agents.Catalog {
		// Only clients that opted in can choose a plugin explicitly.
		if a.Plugin == nil && a.ID != agents.Claude && a.Path() != "" {
			return a.ID
		}
	}
	return ""
}

// Agents lists the coding agents sailboat knows, and whether each is
// installed on this machine.
func (m *Manager) Agents() []proto.CodingAgent {
	var out []proto.CodingAgent
	for _, a := range agents.Catalog {
		if a.Plugin != nil {
			// Plugin-aware clients discover these separately through plugin.list.
			continue
		}
		installed := a.Path() != ""
		if a.ID == agents.Claude {
			_, err := m.cfg.Claude()
			installed = err == nil
		}
		out = append(out, proto.CodingAgent{ID: a.ID, Name: a.Name, Installed: installed, Chat: a.ID == agents.Claude || agents.HasTranscript(a.ID)})
	}
	return out
}
