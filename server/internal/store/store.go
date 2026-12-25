// Package store persists projects, sessions and paired devices.
//
// The data is small (tens of records) and written rarely, so it lives in
// one JSON file rewritten atomically on every change.
package store

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"os"
	"sort"
	"sync"
	"time"

	"remotecl/server/internal/config"
	"remotecl/server/internal/proto"
)

type Project struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	Path      string    `json:"path"`
	CreatedAt time.Time `json:"createdAt"`
	// AlwaysWorktree starts every new session in its own worktree.
	AlwaysWorktree bool  `json:"alwaysWorktree,omitempty"`
	DoNotDisturb   bool  `json:"doNotDisturb,omitempty"`
	MuteUntil      int64 `json:"muteUntil,omitempty"`
}

// NotificationMute also reads the original project-wide boolean preference.
func (p Project) NotificationMute() int64 {
	if p.MuteUntil == 0 && p.DoNotDisturb {
		return proto.MuteForever
	}
	return p.MuteUntil
}

type Session struct {
	ID string `json:"id"`
	// ClaudeID is Claude Code's session id. It starts out equal to ID, and
	// changes if Claude Code assigns a new one (on resume, for instance).
	ClaudeID string `json:"claudeId"`
	// ProjectID is empty for a scratch session.
	ProjectID string `json:"projectId,omitempty"`
	Cwd       string `json:"cwd"`
	Title     string `json:"title"`
	// TitleSet means the user named the session; generated titles from
	// the transcript no longer replace it.
	TitleSet       bool      `json:"titleSet,omitempty"`
	PermissionMode string    `json:"permissionMode,omitempty"`
	Model          string    `json:"model,omitempty"`
	CreatedAt      time.Time `json:"createdAt"`
	LastActiveAt   time.Time `json:"lastActiveAt"`
	// Started is set once claude has been launched for this session, so a
	// later launch has to resume rather than start fresh.
	Started bool `json:"started"`
	// Archived sessions are hidden from the default list.
	Archived bool `json:"archived,omitempty"`
	// Worktree is the claude -w name; WorktreePath where it was created
	// (also Cwd, once claude has started in it).
	Worktree     string `json:"worktree,omitempty"`
	WorktreePath string `json:"worktreePath,omitempty"`
	// WantWorktree asks for a worktree when claude first starts; its name
	// comes from the first message unless Worktree is already set.
	WantWorktree bool `json:"wantWorktree,omitempty"`
	// Btws are the session's /btw side questions, oldest first.
	Btws []proto.Btw `json:"btws,omitempty"`
	// Interrupts: see proto.SessionInfo.Interrupts.
	Interrupts []int64 `json:"interrupts,omitempty"`
	// Agent is the coding agent the session runs (agents.Catalog); empty
	// for Claude Code. AgentSession is that agent's own id for the
	// conversation, to resume it, once known.
	Agent        string `json:"agent,omitempty"`
	AgentSession string `json:"agentSession,omitempty"`
	// AgentTranscript is that agent's file of the conversation, where it
	// keeps one sailboat can read (agents.HasTranscript).
	AgentTranscript string `json:"agentTranscript,omitempty"`
	// Effort is the model's effort level ("low" … "max"); empty: the
	// agent's default.
	Effort string `json:"effort,omitempty"`
	// IdleStopped: its Claude was stopped for sitting idle; the next
	// message starts it again.
	IdleStopped bool  `json:"idleStopped,omitempty"`
	MuteUntil   int64 `json:"muteUntil,omitempty"`
	// Docker: the session runs in a container of its own (Docker mode was
	// on when it was made), built from its project's Sailfile.
	Docker bool `json:"docker,omitempty"`
	// Account is the Claude account the session runs on (Store.Account);
	// empty: the machine's own login.
	Account string `json:"account,omitempty"`
}

func (s *Session) Scratch() bool { return s.ProjectID == "" }

type Device struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	PublicKey []byte    `json:"publicKey"` // Noise static key (X25519)
	CreatedAt time.Time `json:"createdAt"`
	LastSeen  time.Time `json:"lastSeen"`
	// APNsToken is set when the device registered for push notifications.
	APNsToken   string `json:"apnsToken,omitempty"`
	APNsSandbox bool   `json:"apnsSandbox,omitempty"`
	MuteUntil   int64  `json:"muteUntil,omitempty"`
	// Guest: the device joined through a share link and reaches only what
	// its Shares cover. A guest whose shares are all gone reaches nothing.
	Guest  bool     `json:"guest,omitempty"`
	Shares []string `json:"shares,omitempty"`
}

// Share kinds and roles.
const (
	ShareSession = "session"
	ShareProject = "project"
	RoleView     = "view" // read the conversation
	RoleChat     = "chat" // also send messages and answer questions; approves nothing
	RoleFull     = "full" // also approve requests, run "!" commands, use the session's terminal
)

// Share lets other people into one session or one project: in a browser
// with the token, or in the app, which pairs with the token as a guest.
type Share struct {
	ID        string    `json:"id"`
	Kind      string    `json:"kind"`
	TargetID  string    `json:"targetId"`
	Role      string    `json:"role"`
	Token     string    `json:"token"`
	CreatedAt time.Time `json:"createdAt"`
	CreatedBy string    `json:"createdBy,omitempty"` // device name
}

type state struct {
	Projects map[string]*Project `json:"projects"`
	Sessions map[string]*Session `json:"sessions"`
	Devices  map[string]*Device  `json:"devices"`
	Shares   map[string]*Share   `json:"shares,omitempty"`
	// Name is what the owner calls this server; empty means its hostname.
	Name string `json:"name,omitempty"`
	// IdleStopMinutes stops a session's Claude once it has been idle this
	// long; 0 never does.
	IdleStopMinutes int `json:"idleStopMinutes,omitempty"`
	// ClaudeUsageManual: claude is asked for its accounts' usage only when
	// the user refreshes it, never by the server on its own.
	ClaudeUsageManual bool `json:"claudeUsageManual,omitempty"`
	// ProjectsDir, set from the app, takes the place of the config's
	// projectsDir: where clones and new projects go. Empty: the config's.
	ProjectsDir string `json:"projectsDir,omitempty"`
	MuteUntil   int64  `json:"muteUntil,omitempty"`
	// DockerMode runs new sessions in containers (see Session.Docker).
	DockerMode bool `json:"dockerMode,omitempty"`
	// ContainerRetentionMinutes removes a Docker mode session's container
	// once it has been stopped this long; 0 keeps it for as long as the
	// session.
	ContainerRetentionMinutes int `json:"containerRetentionMinutes,omitempty"`
	// Accounts are the Claude accounts added (see accounts.go), and
	// DefaultAccount the one new sessions run on; empty: the machine's own.
	Accounts       map[string]*Account `json:"accounts,omitempty"`
	DefaultAccount string              `json:"defaultAccount,omitempty"`
}

type Store struct {
	path string
	mu   sync.Mutex
	st   state
}

var ErrNotFound = errors.New("not found")

func Open(path string) (*Store, error) {
	s := &Store{path: path}
	b, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if len(b) > 0 {
		if err := json.Unmarshal(b, &s.st); err != nil {
			return nil, err
		}
	}
	if s.st.Projects == nil {
		s.st.Projects = map[string]*Project{}
	}
	if s.st.Sessions == nil {
		s.st.Sessions = map[string]*Session{}
	}
	if s.st.Devices == nil {
		s.st.Devices = map[string]*Device{}
	}
	if s.st.Shares == nil {
		s.st.Shares = map[string]*Share{}
	}
	return s, nil
}

func (s *Store) saveLocked() error {
	b, err := json.MarshalIndent(&s.st, "", "  ")
	if err != nil {
		return err
	}
	return config.WriteFileAtomic(s.path, b, 0o600)
}

// Projects

func (s *Store) Projects() []Project {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Project, 0, len(s.st.Projects))
	for _, p := range s.st.Projects {
		out = append(out, *p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (s *Store) Project(id string) (Project, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.st.Projects[id]
	if !ok {
		return Project{}, ErrNotFound
	}
	return *p, nil
}

func (s *Store) ProjectByPath(path string) (Project, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, p := range s.st.Projects {
		if p.Path == path {
			return *p, true
		}
	}
	return Project{}, false
}

func (s *Store) PutProject(p Project) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.Projects[p.ID] = &p
	return s.saveLocked()
}

// UpdateProject applies changes to a current project while holding the store lock.
func (s *Store) UpdateProject(id string, update func(*Project)) (Project, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	old := s.st.Projects[id]
	if old == nil {
		return Project{}, ErrNotFound
	}
	p := *old
	update(&p)
	s.st.Projects[id] = &p
	if err := s.saveLocked(); err != nil {
		s.st.Projects[id] = old
		return Project{}, err
	}
	return p, nil
}

func (s *Store) DeleteProject(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.st.Projects[id]; !ok {
		return ErrNotFound
	}
	delete(s.st.Projects, id)
	return s.saveLocked()
}

// Sessions

func (s *Store) Sessions() []Session {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Session, 0, len(s.st.Sessions))
	for _, x := range s.st.Sessions {
		out = append(out, *x)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].LastActiveAt.After(out[j].LastActiveAt) })
	return out
}

func (s *Store) Session(id string) (Session, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	x, ok := s.st.Sessions[id]
	if !ok {
		return Session{}, ErrNotFound
	}
	return *x, nil
}

func (s *Store) PutSession(x Session) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.Sessions[x.ID] = &x
	return s.saveLocked()
}

// UpdateSession applies fn to the stored session and saves it.
func (s *Store) UpdateSession(id string, fn func(*Session)) (Session, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	x, ok := s.st.Sessions[id]
	if !ok {
		return Session{}, ErrNotFound
	}
	fn(x)
	return *x, s.saveLocked()
}

func (s *Store) DeleteSession(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.st.Sessions, id)
	return s.saveLocked()
}

// ServerName is the name the owner gave this server, or "".
func (s *Store) ServerName() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.Name
}

func (s *Store) ServerMute() int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.MuteUntil
}

func (s *Store) SetServerMute(until int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	old := s.st.MuteUntil
	s.st.MuteUntil = until
	if err := s.saveLocked(); err != nil {
		s.st.MuteUntil = old
		return err
	}
	return nil
}

// IdleStopMinutes is how long a session may sit idle before its Claude is
// stopped; 0: never.
func (s *Store) IdleStopMinutes() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.IdleStopMinutes
}

func (s *Store) SetIdleStopMinutes(n int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.IdleStopMinutes = n
	return s.saveLocked()
}

// ClaudeUsageAuto reports whether the server asks claude for its accounts'
// usage on its own; on unless turned off.
func (s *Store) ClaudeUsageAuto() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.st.ClaudeUsageManual
}

func (s *Store) SetClaudeUsageAuto(on bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.ClaudeUsageManual = !on
	return s.saveLocked()
}

// ProjectsDir is the projects folder set from the app; empty: none.
func (s *Store) ProjectsDir() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.ProjectsDir
}

func (s *Store) SetProjectsDir(dir string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.ProjectsDir = dir
	return s.saveLocked()
}

func (s *Store) SetServerName(name string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.Name = name
	return s.saveLocked()
}

// Devices

func (s *Store) Devices() []Device {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Device, 0, len(s.st.Devices))
	for _, d := range s.st.Devices {
		out = append(out, *d)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt.Before(out[j].CreatedAt) })
	return out
}

func (s *Store) DeviceByKey(pub []byte) (Device, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, d := range s.st.Devices {
		if string(d.PublicKey) == string(pub) {
			return *d, true
		}
	}
	return Device{}, false
}

func (s *Store) PutDevice(d Device) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.Devices[d.ID] = &d
	return s.saveLocked()
}

func (s *Store) UpdateDevice(id string, fn func(*Device)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	d, ok := s.st.Devices[id]
	if !ok {
		return ErrNotFound
	}
	fn(d)
	return s.saveLocked()
}

func (s *Store) DeleteDevice(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.st.Devices[id]; !ok {
		return ErrNotFound
	}
	delete(s.st.Devices, id)
	return s.saveLocked()
}

// Shares

func (s *Store) Shares() []Share {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Share, 0, len(s.st.Shares))
	for _, x := range s.st.Shares {
		out = append(out, *x)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt.Before(out[j].CreatedAt) })
	return out
}

func (s *Store) Share(id string) (Share, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if x, ok := s.st.Shares[id]; ok {
		return *x, true
	}
	return Share{}, false
}

// ShareByToken finds the share a link's token opens.
func (s *Store) ShareByToken(token string) (Share, bool) {
	if token == "" {
		return Share{}, false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var found *Share
	for _, x := range s.st.Shares {
		if subtle.ConstantTimeCompare([]byte(x.Token), []byte(token)) == 1 {
			found = x
		}
	}
	if found == nil {
		return Share{}, false
	}
	return *found, true
}

func (s *Store) PutShare(x Share) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.Shares[x.ID] = &x
	return s.saveLocked()
}

// DeleteShares removes shares and takes them from the guest devices that
// joined through them; a guest left with none is removed too. It returns
// the ids of the devices it changed or removed.
func (s *Store) DeleteShares(ids ...string) ([]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	gone := map[string]bool{}
	for _, id := range ids {
		if _, ok := s.st.Shares[id]; ok {
			gone[id] = true
			delete(s.st.Shares, id)
		}
	}
	if len(gone) == 0 {
		return nil, nil
	}
	var touched []string
	for id, d := range s.st.Devices {
		if !d.Guest {
			continue
		}
		kept := d.Shares[:0:0]
		for _, sh := range d.Shares {
			if !gone[sh] {
				kept = append(kept, sh)
			}
		}
		if len(kept) == len(d.Shares) {
			continue
		}
		touched = append(touched, id)
		if d.Shares = kept; len(kept) == 0 {
			delete(s.st.Devices, id)
		}
	}
	return touched, s.saveLocked()
}

// DockerMode reports whether new sessions run in containers.
func (s *Store) DockerMode() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.DockerMode
}

func (s *Store) SetDockerMode(on bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.DockerMode = on
	return s.saveLocked()
}

// ContainerRetentionMinutes is how long a stopped session's container is
// kept; 0: for as long as the session.
func (s *Store) ContainerRetentionMinutes() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.ContainerRetentionMinutes
}

func (s *Store) SetContainerRetentionMinutes(n int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.st.ContainerRetentionMinutes = n
	return s.saveLocked()
}
