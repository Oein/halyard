// Package proto defines the messages exchanged between sailboat and clients.
// docs/PROTOCOL.md is the prose version; keep the two in step.
package proto

import (
	"encoding/json"
	"time"
)

// ProtocolVersion is bumped on incompatible changes.
const ProtocolVersion = 1

// Request is sent by a client. ID is echoed in the matching Response.
type Request struct {
	OperationID string          `json:"operationId,omitempty"`
	ID          int64           `json:"id"`
	Method      string          `json:"method"`
	Params      json.RawMessage `json:"params,omitempty"`
}

type Response struct {
	ID     int64  `json:"id"`
	Result any    `json:"result,omitempty"`
	Error  *Error `json:"error,omitempty"`
}

type Error struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *Error) Error() string { return e.Code + ": " + e.Message }

// Error codes.
const (
	ErrBadRequest = "bad_request"
	ErrNotFound   = "not_found"
	ErrConflict   = "conflict"
	ErrInternal   = "internal"
	// ErrForbidden: a guest (someone a session or project was shared with)
	// asked for something its share does not cover.
	ErrForbidden = "forbidden"
	// ErrSailfileMissing: session.create in Docker mode, for a project
	// without a Sailfile. The app offers one (sailfile.templates,
	// sailfile.put) and asks again.
	ErrSailfileMissing = "sailfile_missing"
)

// Push is an unsolicited server message. Responses never carry Event, so
// clients can tell the two apart by that field.
type Push struct {
	Event string `json:"event"`
	Data  any    `json:"data"`
}

// Push event names.
const (
	PushSessionEvent       = "session.event"       // SessionEvent, subscribers only
	PushSessionState       = "session.state"       // SessionInfo, everyone
	PushSessionRemoved     = "session.removed"     // {"id"}
	PushProjectsChanged    = "projects.changed"    // []Project
	PushPermission         = "permission.request"  // PermissionRequest
	PushPermissionResolved = "permission.resolved" // {"sessionId","requestId","behavior"}
	PushDevicesChanged     = "devices.changed"     // refresh the paired device list
	PushTerminalData       = "terminal.data"       // TerminalData, attached only
	PushJobsChanged        = "jobs.changed"        // []BackgroundJob
	PushShellsChanged      = "shells.changed"      // []ShellInfo
	PushUsageChanged       = "usage.changed"       // []AgentUsage
	PushServerInfo         = "server.info"         // ServerInfo, when it changes (e.g. URL)
	PushSessionBtw         = "session.btw"         // SessionBtw, subscribers only
	PushPortData           = "port.data"           // PortData, the stream's opener only
	PushPortClosed         = "port.closed"         // PortClosed: the server side closed the stream
	PushSharesChanged      = "shares.changed"      // []ShareInfo, owners only
	PushAlert              = "alert"               // Alert, everyone
)

// Alert kinds: what a session wants the user to know about.
const (
	AlertDone       = "done"       // a turn finished normally
	AlertBackground = "background" // a turn finished, its subagents or workflows still running
	AlertQuestion   = "question"   // Claude asks something, or waits for a choice in a menu
	AlertPermission = "permission" // a tool, or the folder, needs the user's approval
	AlertError      = "error"      // the turn stopped because of an error
)

// Alert is a notification-worthy moment in a session, pushed to every
// connected app; each app decides, by its own settings, whether to show it.
// Detail is the specific text (the reply's first line, the question, the
// tool) with no wording around it, so apps phrase it in their own language.
type Alert struct {
	SessionID string    `json:"sessionId"`
	Kind      string    `json:"kind"`
	Title     string    `json:"title"`
	Detail    string    `json:"detail,omitempty"`
	Time      time.Time `json:"time"`
}

// Event is one entry of a session's chat timeline, derived from Claude
// Code's transcript. Seq is dense and starts at 1; replaying a transcript
// always yields the same Seq for the same entry.
type Event struct {
	Seq       int64           `json:"seq"`
	Kind      string          `json:"kind"`
	Time      time.Time       `json:"time,omitempty"`
	MsgID     string          `json:"msgId,omitempty"`
	Text      string          `json:"text,omitempty"`
	ToolUseID string          `json:"toolUseId,omitempty"`
	ToolName  string          `json:"toolName,omitempty"`
	Input     json.RawMessage `json:"input,omitempty"`
	IsError   bool            `json:"isError,omitempty"`
	Truncated bool            `json:"truncated,omitempty"`
	Sidechain bool            `json:"sidechain,omitempty"`
	Images    int             `json:"images,omitempty"`
	// UUID is the transcript entry the event came from, and Parent the
	// nearest entry before it in the conversation that has events ("?"
	// when the chain leads somewhere unknown). Rewinding makes the
	// conversation branch: see claude.Active.
	UUID   string `json:"uuid,omitempty"`
	Parent string `json:"parent,omitempty"`
}

// Event kinds.
const (
	KindUser          = "user"           // Text, Images
	KindAssistantText = "assistant_text" // Text (markdown), MsgID
	KindThinking      = "thinking"       // Text, MsgID
	KindToolUse       = "tool_use"       // ToolUseID, ToolName, Input
	KindToolResult    = "tool_result"    // ToolUseID, Text, IsError
	KindTitle         = "title"          // Text
	KindInterrupted   = "interrupted"    // Text
	KindCommand       = "command"        // Text: "/compact args"
	KindCommandOutput = "command_output" // Text
	KindCompact       = "compact"        // context was compacted
	KindQueued        = "queued"         // Text: typed while Claude was busy
	KindUnqueued      = "unqueued"       // Text: left the queue, sent or dropped; Input: PoppedAll if taken back to the input
	KindSummary       = "summary"        // Text: what compaction kept of the earlier conversation
	KindShell         = "shell"          // Text: a command the user ran with "!"
	KindShellOutput   = "shell_output"   // Text: its stdout and stderr
	KindTask          = "task"           // Text: a background task finished or a monitor saw an event; ToolUseID, Input: TaskNote; IsError if it failed
	KindGoal          = "goal"           // Text: the /goal condition; Input: GoalStatus
	KindUltracode     = "ultracode"      // Text: "on" or "off", as Claude Code turned it
)

// PoppedAll is the Input of a KindUnqueued event for a message Claude Code
// took back from its queue into its input box (the up arrow, or Esc),
// rather than sent.
var PoppedAll = json.RawMessage(`{"popAll":true}`)

// TaskNote is a KindTask event's Input: Claude Code's notice about a
// background task.
type TaskNote struct {
	TaskID     string `json:"taskId,omitempty"`
	Status     string `json:"status,omitempty"` // completed, failed, killed; "" for a monitor event
	Event      string `json:"event,omitempty"`  // a monitor's output line
	OutputFile string `json:"outputFile,omitempty"`
	// Output is what the task printed, when the note tells it (Codex's
	// background scripts, which have no output file).
	Output       string            `json:"output,omitempty"`
	AgentMessage *AgentMessageNote `json:"agentMessage,omitempty"`
}

// AgentMessageNote is the message a Codex subagent sent.
type AgentMessageNote struct {
	From      string `json:"from"`
	To        string `json:"to"`
	Message   string `json:"message,omitempty"`
	Encrypted bool   `json:"encrypted,omitempty"`
}

// GoalStatus is a KindGoal event's Input: what happened to the session's
// /goal. After each turn Claude Code checks the condition and, until it is
// met, keeps Claude working.
type GoalStatus struct {
	Status     string `json:"status"` // GoalSet, GoalChecked, GoalMet, GoalFailed, GoalPaused, GoalCleared
	Reason     string `json:"reason,omitempty"`
	Iterations int    `json:"iterations,omitempty"`
	DurationMs int64  `json:"durationMs,omitempty"`
}

// Goal statuses.
const (
	GoalSet     = "set"
	GoalChecked = "checked" // checked and not met yet; Claude keeps going
	GoalMet     = "met"
	GoalFailed  = "failed" // judged impossible
	GoalPaused  = "paused" // stopped for now and may resume (Codex: paused, out of budget or usage)
	GoalCleared = "cleared"
)

type SessionEvent struct {
	SessionID string  `json:"sessionId"`
	Events    []Event `json:"events"`
}

// Session states.
const (
	StateStarting = "starting"
	StateIdle     = "idle"
	StateWorking  = "working"
	StateWaiting  = "waiting" // a permission request or prompt needs an answer
	StateExited   = "exited"
	// StateNew is a session whose claude has not started yet: it starts
	// with the first message.
	StateNew = "new"
)

type Project struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	Path      string    `json:"path"`
	CreatedAt time.Time `json:"createdAt"`
	// Running is the number of live sessions in the project.
	Running int `json:"running"`
	// Git is true when the project is a git repository, so sessions can
	// get their own worktree.
	Git bool `json:"git"`
	// AlwaysWorktree starts every new session in its own worktree.
	AlwaysWorktree bool  `json:"alwaysWorktree,omitempty"`
	DoNotDisturb   bool  `json:"doNotDisturb,omitempty"`
	MuteUntil      int64 `json:"muteUntil,omitempty"`
}

type SessionInfo struct {
	// Interrupts are the seqs of events after which a turn was cut short
	// by Esc before any reply, which the transcript does not record.
	Interrupts []int64 `json:"interrupts,omitempty"`
	ID         string  `json:"id"`
	ProjectID  string  `json:"projectId,omitempty"`
	Scratch    bool    `json:"scratch"`
	Cwd        string  `json:"cwd"`
	Title      string  `json:"title"`
	State      string  `json:"state"`
	// PermissionMode is the live mode while claude runs (default,
	// acceptEdits, plan, auto, bypassPermissions), else the last one seen.
	PermissionMode string    `json:"permissionMode,omitempty"`
	Model          string    `json:"model,omitempty"`
	CreatedAt      time.Time `json:"createdAt"`
	LastActiveAt   time.Time `json:"lastActiveAt"`
	Archived       bool      `json:"archived,omitempty"`
	// Worktree is the session's worktree name when it runs in one; its
	// branch is "worktree-<name>".
	Worktree string `json:"worktree,omitempty"`
	Branch   string `json:"branch,omitempty"`
	// WantWorktree: a session not started yet will get a worktree, named
	// from its first message.
	WantWorktree bool `json:"wantWorktree,omitempty"`
	// TranscriptID identifies the transcript events are numbered in. When
	// it changes, cached events are stale and must be fetched again.
	TranscriptID string `json:"transcriptId"`
	// LastSeq is the newest timeline event, so a client can tell whether its
	// cached copy is current without subscribing.
	LastSeq int64 `json:"lastSeq"`
	// Status is the latest statusline payload from Claude Code (model,
	// context window, rate limits), passed through as is.
	Status json.RawMessage `json:"status,omitempty"`
	// Pending lists unanswered permission requests and prompts.
	Pending []PermissionRequest `json:"pending,omitempty"`
	// ExitError explains why claude exited, when it did not exit cleanly.
	ExitError string `json:"exitError,omitempty"`
	// Agents are the subagents Claude started in this transcript, oldest
	// first; running sessions only.
	Agents []AgentInfo `json:"agents,omitempty"`
	// Tasks are the background shells and monitors Claude started in this
	// transcript, oldest first; running sessions only.
	Tasks []TaskInfo `json:"tasks,omitempty"`
	// Workflows are the workflow runs Claude started in this session.
	Workflows []WorkflowRun `json:"workflows,omitempty"`
	// Artifacts are the pages Claude published in this session (its
	// Artifact tool), newest first.
	Artifacts []ArtifactInfo `json:"artifacts,omitempty"`
	// Shell is a "!" command the user ran that has not finished: Claude
	// Code records it only once it ends.
	Shell *RunningShell `json:"shell,omitempty"`
	// Ports are the ports Claude showed the user (share_port): servers
	// it started, to open in the app. They go when the session's Claude
	// does.
	Ports []SharedPort `json:"ports,omitempty"`
	// Agent is the coding agent the session runs; empty for Claude Code.
	// Other agents show as their terminal.
	Agent string `json:"agent,omitempty"`
	// Effort is the effort level the session asked for; empty: default.
	Effort string `json:"effort,omitempty"`
	// Ultracode: Claude Code's ultracode is on in the running session.
	Ultracode     bool `json:"ultracode,omitempty"`
	FastAvailable bool `json:"fastAvailable,omitempty"`
	FastMode      bool `json:"fastMode,omitempty"`
	// Chat: its conversation can show as a chat (Claude Code's, and the
	// agents whose transcripts sailboat reads); otherwise only its terminal.
	Chat bool `json:"chat,omitempty"`
	// IdleStopped: stopped for sitting idle; a message starts it again.
	IdleStopped bool `json:"idleStopped,omitempty"`
	// Streaming is the reply Claude is writing, read off its terminal
	// before the transcript has it; StreamingCut when only its end fits
	// on the terminal.
	Streaming    string `json:"streaming,omitempty"`
	StreamingCut bool   `json:"streamingCut,omitempty"`
	// CodexQueue holds live previews of inputs waiting for the next turn.
	CodexQueue []string `json:"codexQueue,omitempty"`
	// Docker: the session runs in a container of its own (Docker mode).
	// Preparing says what its terminal is doing before the agent is up
	// there: "build" (the image) or "start" (the container).
	Docker    bool   `json:"docker,omitempty"`
	Preparing string `json:"preparing,omitempty"`
	// Held are the messages Codex holds for its turn's next tool call
	// (typed while it works); Esc interrupts and sends them at once.
	Held []string `json:"held,omitempty"`
	// Suggestion is the next prompt Claude Code suggests (drawn dim in its
	// input box) while Claude is idle; Tab takes it in Claude Code.
	Suggestion string `json:"suggestion,omitempty"`
	// Models are the models the session's agent can switch to
	// (session.setModel), for agents that list theirs (Codex).
	Models []ModelChoice `json:"models,omitempty"`
	// Efforts are the effort levels the agent's model takes, "auto"
	// first; empty: the app's own list.
	Efforts   []string `json:"efforts,omitempty"`
	MuteUntil int64    `json:"muteUntil,omitempty"`
	// Account is the Claude account the session runs on (AccountInfo.ID);
	// empty: the server's own, or another agent runs.
	Account string `json:"account,omitempty"`
}

// ModelChoice is a model an agent can switch to, with the effort levels
// it takes.
type ModelChoice struct {
	ID            string   `json:"id"`
	Name          string   `json:"name"`
	Description   string   `json:"description,omitempty"`
	Efforts       []string `json:"efforts,omitempty"`
	DefaultEffort string   `json:"defaultEffort,omitempty"`
	// ResolvedModel is the full model id an alias (ID) stands for, when
	// the agent says so; Overflow marks an older model the app folds away.
	ResolvedModel string `json:"resolvedModel,omitempty"`
	Overflow      bool   `json:"overflow,omitempty"`
}

type RunningShell struct {
	Command   string    `json:"command"`
	StartedAt time.Time `json:"startedAt"`
	// Output is what it has printed so far, its last 8KB.
	Output    string `json:"output,omitempty"`
	Truncated bool   `json:"truncated,omitempty"`
}

// TaskInfo is a command Claude runs in the background: a Bash call with
// run_in_background (or one moved there after its timeout), or a Monitor.
type TaskInfo struct {
	ID          string    `json:"id"`
	Kind        string    `json:"kind"` // "shell" or "monitor"
	Command     string    `json:"command,omitempty"`
	Description string    `json:"description,omitempty"`
	ToolUseID   string    `json:"toolUseId,omitempty"`
	Running     bool      `json:"running"`
	Status      string    `json:"status,omitempty"` // completed, failed, killed, stopped
	Summary     string    `json:"summary,omitempty"`
	StartedAt   time.Time `json:"startedAt,omitempty"`
	EndedAt     time.Time `json:"endedAt,omitempty"`
	OutputFile  string    `json:"outputFile,omitempty"`
	// Events counts a monitor's events; LastEvent is the newest.
	Events    int    `json:"events,omitempty"`
	LastEvent string `json:"lastEvent,omitempty"`
}

type TaskOutputParams struct {
	SessionID string `json:"sessionId"`
	TaskID    string `json:"taskId"`
}

type TaskOutputResult struct {
	Task TaskInfo `json:"task"`
	// Text is the end of the output file.
	Text      string `json:"text"`
	Size      int64  `json:"size"`
	Truncated bool   `json:"truncated,omitempty"`
}

// AgentInfo is a subagent Claude started with the Agent tool, read from
// the subagents folder Claude Code keeps next to the transcript.
type AgentInfo struct {
	ID          string `json:"id"`
	Type        string `json:"type,omitempty"` // "Explore", "general-purpose", …
	Description string `json:"description,omitempty"`
	// Model is the id of the model it runs on, as of its last reply (before
	// the first, what it was started with, which may be an alias: "opus").
	Model      string `json:"model,omitempty"`
	ToolUseID  string `json:"toolUseId,omitempty"` // the Agent call in the session's timeline
	Background bool   `json:"background,omitempty"`
	Running    bool   `json:"running"`
	// Status is how it ended: completed, failed, killed or stopped; "" while
	// it runs.
	Status    string    `json:"status,omitempty"`
	StartedAt time.Time `json:"startedAt,omitempty"`
	UpdatedAt time.Time `json:"updatedAt,omitempty"`
	// Activity is what it did last: a tool call, or the start of its text.
	Activity string `json:"activity,omitempty"`
	Tools    int    `json:"tools,omitempty"` // tool calls so far
	// Phase and Tokens, for an agent of a workflow run: the phase it runs
	// in, and its context size (as Claude Code counts a run's tokens).
	Phase  string `json:"phase,omitempty"`
	Tokens int64  `json:"tokens,omitempty"`
	// Unfinished: a workflow agent whose run ended before it returned.
	Unfinished bool `json:"unfinished,omitempty"`
}

// ArtifactInfo is a page Claude published on claude.ai.
type ArtifactInfo struct {
	URL       string    `json:"url"`
	Title     string    `json:"title,omitempty"`
	Path      string    `json:"path,omitempty"` // the local file published
	Version   int       `json:"version,omitempty"`
	UpdatedAt time.Time `json:"updatedAt,omitempty"`
}

// WorkflowRun is one of Claude Code's workflow runs (its Workflow tool:
// a script running many agents), as its terminal shows it under the
// prompt: Done of Total agents, the time since it started, and Tokens.
type WorkflowRun struct {
	ID          string      `json:"id"` // wf_…
	TaskID      string      `json:"taskId,omitempty"`
	ToolUseID   string      `json:"toolUseId,omitempty"` // the Workflow call in the timeline
	Name        string      `json:"name"`
	Description string      `json:"description,omitempty"`
	Phases      []string    `json:"phases,omitempty"`
	Phase       string      `json:"phase,omitempty"` // the newest agent's
	Done        int         `json:"done"`            // agents that returned
	Total       int         `json:"total"`           // agents started
	Running     bool        `json:"running"`
	Status      string      `json:"status,omitempty"` // completed, failed, killed, stopped
	StartedAt   time.Time   `json:"startedAt,omitempty"`
	EndedAt     time.Time   `json:"endedAt,omitempty"`
	UpdatedAt   time.Time   `json:"updatedAt,omitempty"`
	Tokens      int64       `json:"tokens"`
	Agents      []AgentInfo `json:"agents,omitempty"`
}

// PermissionRequest asks the user to approve a tool call. AskUserQuestion
// arrives through the same path; the client answers it with Answers.
// Kind "trust" is Claude Code's folder trust dialog.
type PermissionRequest struct {
	SessionID   string            `json:"sessionId"`
	RequestID   string            `json:"requestId"`
	Kind        string            `json:"kind"` // "tool", "question", "trust", "menu"
	ToolName    string            `json:"toolName,omitempty"`
	ToolUseID   string            `json:"toolUseId,omitempty"`
	Input       json.RawMessage   `json:"input,omitempty"`
	Suggestions []json.RawMessage `json:"suggestions,omitempty"`
	CreatedAt   time.Time         `json:"createdAt"`
}

type TerminalData struct {
	SessionID string `json:"sessionId"`
	Data      []byte `json:"data"` // base64 in JSON
	// Reset means Data is a replay of the scrollback; clear the screen first.
	Reset      bool   `json:"reset,omitempty"`
	Generation string `json:"generation,omitempty"`
	Replay     bool   `json:"replay,omitempty"`
	Offset     int64  `json:"offset,omitempty"`
}

// BackgroundJob is one of Claude Code's background sessions (`claude
// agents`). Its terminal is "job:<id>" for terminal.*, opened with
// `claude attach`.
type BackgroundJob struct {
	ID        string `json:"id"` // the short id `claude attach` takes
	SessionID string `json:"sessionId,omitempty"`
	Name      string `json:"name,omitempty"`
	Intent    string `json:"intent,omitempty"` // what it was asked to do
	State     string `json:"state"`            // e.g. working, blocked, done
	Detail    string `json:"detail,omitempty"` // what it is doing now
	Tempo     string `json:"tempo,omitempty"`  // active, idle or blocked
	NeedsYou  bool   `json:"needsYou,omitempty"`
	Needs     string `json:"needs,omitempty"`  // what it waits for
	Result    string `json:"result,omitempty"` // its final report
	Cwd       string `json:"cwd,omitempty"`
	// CwdProblem says why sailboat cannot reach Cwd: "missing" (it is gone)
	// or "denied" (the system keeps sailboat out, e.g. macOS's Downloads).
	CwdProblem string    `json:"cwdProblem,omitempty"`
	CreatedAt  time.Time `json:"createdAt"`
	UpdatedAt  time.Time `json:"updatedAt"`
}

// JobRemoveParams removes a background session (`claude rm`).
type JobRemoveParams struct {
	ID string `json:"id"`
}

type ServerInfo struct {
	Version           string `json:"version"`
	ProtocolVersion   int    `json:"protocolVersion"`
	Hostname          string `json:"hostname"`
	PublicURL         string `json:"publicUrl,omitempty"`
	ClaudeVersion     string `json:"claudeVersion,omitempty"`
	DeviceID          string `json:"deviceId"`
	Home              string `json:"home"`
	ProjectsDir       string `json:"projectsDir"`
	PushEnabled       bool   `json:"pushEnabled"`
	TerminalInputSize bool   `json:"terminalInputSize,omitempty"`
	CheckedFileWrites bool   `json:"checkedFileWrites,omitempty"`
	// IdleStopMinutes: sessions idle this long have their Claude stopped
	// (0: never); server.setIdleStop sets it.
	IdleStopMinutes int   `json:"idleStopMinutes"`
	MuteUntil       int64 `json:"muteUntil,omitempty"`
	// PreviewLimitMB: the largest file, in MiB, the app opens in its
	// preview (config previewLimitMB); 0: no limit. Missing from an older
	// server, where the app keeps to 32.
	PreviewLimitMB *int `json:"previewLimitMB,omitempty"`
	// DockerMode: new sessions run in containers built from their
	// projects' Sailfiles; server.setDockerMode sets it. DockerProblem is
	// why this server cannot do that (no docker, say); empty when it can.
	DockerMode    bool   `json:"dockerMode"`
	DockerProblem string `json:"dockerProblem,omitempty"`
	// ContainerRetentionMinutes: a Docker mode session's container is
	// removed once it has been stopped this long (0: kept with the
	// session); server.setContainerRetention sets it. The session stays,
	// and gets a new container from its Sailfile when it next starts.
	ContainerRetentionMinutes int `json:"containerRetentionMinutes"`
	// Sailfiles: the server knows Docker mode at all.
	Sailfiles bool `json:"sailfiles,omitempty"`
	// Shares: the server can share a session or a project (share.*).
	Shares bool `json:"shares,omitempty"`
	// Accounts: the server keeps several Claude accounts (account.*,
	// session.setAccount); AccountsProblem is why it cannot add any here.
	Accounts        bool   `json:"accounts,omitempty"`
	AccountsProblem string `json:"accountsProblem,omitempty"`
	// AccountBadges: account.setBadge is there.
	AccountBadges bool `json:"accountBadges,omitempty"`
	// AccountBadgeColors: account.setBadge takes a color.
	AccountBadgeColors bool `json:"accountBadgeColors,omitempty"`
	// AccountsDisable: accounts can be turned off (account.setDisabled).
	AccountsDisable bool `json:"accountsDisable,omitempty"`
	// UsageHistory: usage.history answers (owners only).
	UsageHistory bool `json:"usageHistory,omitempty"`
	// ClaudeUsageAuto: the server asks claude for its accounts' usage on
	// its own; off, only on usage.get's refresh. server.setClaudeUsageAuto
	// sets it. Missing for a guest, and from an older server.
	ClaudeUsageAuto *bool `json:"claudeUsageAuto,omitempty"`
	// Direct are the addresses ("host:port") this server answers at on its
	// own network, beside the tunnel. An owner's connection has the list
	// (empty when there are none); a guest's has null, and never learns
	// them.
	Direct []string `json:"direct"`
	// Guest is set for a connection that came in through a share: what it
	// reaches. Everything else on the server is hidden from it.
	Guest *GuestInfo `json:"guest,omitempty"`
}

// GuestInfo is what a guest connection was given.
type GuestInfo struct {
	Grants []GuestGrant `json:"grants"`
}

// GuestGrant is one shared session or project and what the guest may do
// there: "view" reads; "chat" also sends messages and answers questions,
// but approves nothing; "full" also approves requests, runs "!" commands
// and uses the session's terminal.
type GuestGrant struct {
	Kind     string `json:"kind"` // session, project
	TargetID string `json:"targetId"`
	Role     string `json:"role"`
}

// ShareCreateParams shares a session or a project (share.create).
type ShareCreateParams struct {
	Kind     string `json:"kind"`
	TargetID string `json:"targetId"`
	Role     string `json:"role"` // view (default), chat, full
}

// ShareInfo is a share as its owner sees it. WebURL opens it in a
// browser and AppURI in the Halyard app; both are empty while the server
// has no public address.
type ShareInfo struct {
	ID        string    `json:"id"`
	Kind      string    `json:"kind"`
	TargetID  string    `json:"targetId"`
	Title     string    `json:"title"`
	Role      string    `json:"role"`
	CreatedAt time.Time `json:"createdAt"`
	WebURL    string    `json:"webUrl,omitempty"`
	AppURI    string    `json:"appUri,omitempty"`
	// Devices is how many apps joined through it, Online how many guests
	// (apps and browsers) are connected now.
	Devices int `json:"devices"`
	Online  int `json:"online"`
}

// ServerSetDockerModeParams sets ServerInfo.DockerMode.
type ServerSetDockerModeParams struct {
	Enabled bool `json:"enabled"`
}

// ServerSetContainerRetentionParams sets
// ServerInfo.ContainerRetentionMinutes.
type ServerSetContainerRetentionParams struct {
	Minutes int `json:"minutes"`
}

// SailTemplate is a Sailfile to start a project's from (sailfile.templates).
type SailTemplate struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Content     string `json:"content"`
}

// Sailfile is a project's Sailfile (sailfile.get, sailfile.put): the
// development environment its Docker mode sessions run in, in Dockerfile
// syntax.
type Sailfile struct {
	Path    string `json:"path"`
	Exists  bool   `json:"exists"`
	Content string `json:"content,omitempty"`
}

// SailfileGetParams reads a project's Sailfile.
type SailfileGetParams struct {
	ProjectID string `json:"projectId"`
}

// SailfilePutParams writes a project's Sailfile.
type SailfilePutParams struct {
	ProjectID string `json:"projectId"`
	Content   string `json:"content"`
}

// ServerSetProjectsDirParams sets ServerInfo.ProjectsDir: where clones and
// new projects go (made if missing); empty goes back to the config's.
type ServerSetProjectsDirParams struct {
	Path string `json:"path"`
}

// ServerSetClaudeUsageAutoParams sets ServerInfo.ClaudeUsageAuto.
type ServerSetClaudeUsageAutoParams struct {
	Enabled bool `json:"enabled"`
}

// ServerSetIdleStopParams sets ServerInfo.IdleStopMinutes.
type ServerSetIdleStopParams struct {
	Minutes int `json:"minutes"`
}

// Params for requests that take any.

type IDParams struct {
	ID string `json:"id"`
}

// SessionDropQueuedParams takes Text, a message typed while Claude
// works, out of its queue.
type SessionDropQueuedParams struct {
	ID   string `json:"id"`
	Text string `json:"text"`
}

type ProjectAddParams struct {
	Path string `json:"path"`
	Name string `json:"name,omitempty"`
	// Create makes the directory when it does not exist.
	Create bool `json:"create,omitempty"`
}

type ProjectCloneParams struct {
	// Repo is "owner/name", cloned with the server's gh login; URL is any
	// git URL. Give one of them.
	Repo string `json:"repo,omitempty"`
	URL  string `json:"url,omitempty"`
	Name string `json:"name,omitempty"` // directory under projectsDir
}

type ProjectRenameParams struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// FSCompleteParams asks for files and folders in a session's folder whose
// path matches Query, for "@" mentions.
type FSCompleteParams struct {
	SessionID string `json:"sessionId"`
	Query     string `json:"query"`
}

// FSMatch is a path relative to the session's folder; folders end in "/".
type FSMatch struct {
	Path string `json:"path"`
	Dir  bool   `json:"dir,omitempty"`
}

type FSListParams struct {
	DirsOnly   bool   `json:"dirsOnly,omitempty"`
	Path       string `json:"path"`
	ShowHidden bool   `json:"showHidden,omitempty"`
}

type FSEntry struct {
	Name string `json:"name"`
	Dir  bool   `json:"dir"`
	Git  bool   `json:"git,omitempty"`
	Size int64  `json:"size,omitempty"`
}

type FSListResult struct {
	Path    string    `json:"path"`
	Parent  string    `json:"parent,omitempty"`
	Entries []FSEntry `json:"entries"`
}

// FSReadParams reads part of a file: downloads come in pieces, so no one
// message grows past the transport's limits.
type FSReadParams struct {
	Path   string `json:"path"`
	Offset int64  `json:"offset,omitempty"`
	Limit  int    `json:"limit,omitempty"` // default and maximum FSChunk
	// SessionID is the session the file is read for (a link the agent
	// wrote, an image it read): a guest may read with full access there.
	SessionID string `json:"sessionId,omitempty"`
}

type FSReadResult struct {
	Data []byte `json:"data"`
	Size int64  `json:"size"` // of the whole file
	// When the file last changed, in Unix milliseconds: with Size, how a
	// download that goes on later knows it is still of the same file.
	ModTime int64 `json:"modTime,omitempty"`
}

// FSWriteParams uploads a file in pieces, in order from offset 0. The
// pieces collect in a hidden file next to Path, which takes its place with
// the last one (Done), so a broken upload never leaves half a file there.
type FSWriteParams struct {
	Path           string `json:"path"`
	Data           []byte `json:"data"`
	Offset         int64  `json:"offset"`
	Done           bool   `json:"done"`
	Overwrite      bool   `json:"overwrite,omitempty"` // replace an existing file
	ExpectedSHA256 string `json:"expectedSha256,omitempty"`
	UploadID       string `json:"uploadId,omitempty"`
}

type FSWriteResult struct {
	Path string `json:"path"`
	Size int64  `json:"size"` // written so far
}

// FSChunk is the most fs.read returns, and fs.write takes, at once.
const FSChunk = 4 << 20

type SessionListParams struct {
	ProjectID string `json:"projectId,omitempty"` // "" = all
	Scratch   bool   `json:"scratch,omitempty"`   // only scratch sessions
	Archived  bool   `json:"archived,omitempty"`  // include archived
}

type SessionCreateParams struct {
	ProjectID      string `json:"projectId,omitempty"` // empty = scratch
	Title          string `json:"title,omitempty"`
	PermissionMode string `json:"permissionMode,omitempty"`
	Model          string `json:"model,omitempty"`
	// Prompt, when set, is sent as the first message once claude is ready.
	Prompt string `json:"prompt,omitempty"`
	// Worktree runs the session in its own git worktree (claude -w).
	// Unset means the project's AlwaysWorktree setting.
	Worktree *bool `json:"worktree,omitempty"`
	// WorktreeName names it; empty means one made from the title or prompt.
	WorktreeName string `json:"worktreeName,omitempty"`
	// Lazy creates the session without starting claude; the first
	// session.input starts it with that message.
	Lazy bool `json:"lazy,omitempty"`
	// Agent is the coding agent to run (agent.list); empty: Claude Code.
	Agent string `json:"agent,omitempty"`
	// Account is the Claude account to run on (account.list); empty: the
	// default one. Owners only.
	Account string `json:"account,omitempty"`
}

// AgentUsage is how much of an agent's subscription limits the server's
// account has used (usage.get).
type AgentUsage struct {
	Agent     string        `json:"agent"` // a CodingAgent id
	Plan      string        `json:"plan,omitempty"`
	Windows   []UsageWindow `json:"windows,omitempty"`
	UpdatedAt time.Time     `json:"updatedAt"`
	Error     string        `json:"error,omitempty"`
}

// UsageWindow is one limit: used so far in a window of Minutes, until
// ResetsAt. Label names what it limits where an agent has several of the
// same length (Antigravity's Gemini and Claude/GPT weekly limits).
type UsageWindow struct {
	Minutes     int       `json:"minutes"`
	UsedPercent float64   `json:"usedPercent"`
	ResetsAt    time.Time `json:"resetsAt,omitempty"`
	Label       string    `json:"label,omitempty"`
}

// UsageHistoryParams asks for the usage of an agent over time
// (usage.history, owners only). Account is a Claude account's id (as in
// AccountInfo); "main" or empty is the server's own.
type UsageHistoryParams struct {
	Agent   string `json:"agent"`
	Account string `json:"account,omitempty"`
}

// UsageHistory is the answer: a series per window, oldest point first.
type UsageHistory struct {
	Windows []UsageSeries `json:"windows"`
}

// UsageSeries is the history of one window (like UsageWindow's Minutes and
// Label).
type UsageSeries struct {
	Minutes int          `json:"minutes"`
	Label   string       `json:"label,omitempty"`
	Points  []UsagePoint `json:"points"`
}

// UsagePoint is the percent used at a time (in unix seconds).
type UsagePoint struct {
	T int64   `json:"t"`
	P float64 `json:"p"`
}

// CodingAgent is a coding agent sailboat can run (agent.list).
type CodingAgent struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Installed bool   `json:"installed"`
	// Chat: its sessions show as a chat, not only their terminal.
	Chat bool `json:"chat"`
}

// SessionSetEffortParams sets a session's effort level ("low", "medium",
// "high", "xhigh", "max", "auto"), or turns ultracode on or off
// ("ultracode on", "ultracode off": Claude Code only, running).
type SessionSetFastParams struct {
	ID      string `json:"id"`
	Enabled bool   `json:"enabled"`
}

type SessionSetEffortParams struct {
	ID     string `json:"id"`
	Effort string `json:"effort"`
}

// SessionSetModelParams switches a session's model, and its effort level
// with it when given: at once in a running Codex or Claude Code, else for
// its next start.
type SessionSetModelParams struct {
	ID     string `json:"id"`
	Model  string `json:"model"`
	Effort string `json:"effort,omitempty"`
}

// SessionSetAgentParams picks the agent of a session not started yet.
type SessionSetAgentParams struct {
	ID    string `json:"id"`
	Agent string `json:"agent"`
}

// SessionConvertParams (session.convert) makes a new session of Agent
// ("claude", "codex" or "pi") that goes on with session ID's conversation.
type SessionConvertParams struct {
	ID    string `json:"id"`
	Agent string `json:"agent"`
}

type SessionSetWorktreeParams struct {
	ID string `json:"id"`
	On bool   `json:"on"`
}

// SlashCommand is a command offered when the user types "/".
type SlashCommand struct {
	Name        string `json:"name"` // without the slash
	Description string `json:"description,omitempty"`
	Hint        string `json:"hint,omitempty"` // arguments, e.g. "<path>"
	// Source is "" for Claude Code's own commands, else "project" or "user".
	Source string `json:"source,omitempty"`
	// Terminal: the answer is an interactive screen shown only in the TUI.
	Terminal bool `json:"terminal,omitempty"`
	// IdleOnly: the agent refuses it while it works (Codex's /compact).
	IdleOnly bool `json:"idleOnly,omitempty"`
}

type SessionSetModeParams struct {
	ID   string `json:"id"`
	Mode string `json:"mode"`
}

// Mute timestamps are milliseconds since the Unix epoch; -1 never expires.
const MuteForever int64 = -1

func MuteActive(until int64, now time.Time) bool {
	return until == MuteForever || until > now.UnixMilli()
}

type SetMuteParams struct {
	Scope   string `json:"scope"`
	ID      string `json:"id,omitempty"`
	Minutes int    `json:"minutes,omitempty"` // -1: indefinitely, 0: off
	Until   int64  `json:"until,omitempty"`   // device scope only, mirrors the app preference
}

type ProjectUpdateParams struct {
	ID             string  `json:"id"`
	Name           *string `json:"name,omitempty"`
	AlwaysWorktree *bool   `json:"alwaysWorktree,omitempty"`
	DoNotDisturb   *bool   `json:"doNotDisturb,omitempty"`
}

type GitHubStatus struct {
	LoggedIn bool   `json:"loggedIn"`
	Login    string `json:"login,omitempty"`
	Error    string `json:"error,omitempty"`
}

type GitHubRepo struct {
	FullName    string    `json:"fullName"`
	Name        string    `json:"name"`
	Owner       string    `json:"owner"`
	Private     bool      `json:"private"`
	Description string    `json:"description,omitempty"`
	Language    string    `json:"language,omitempty"`
	UpdatedAt   time.Time `json:"updatedAt"`
	// ProjectID is set when a registered project is a clone of it.
	ProjectID string `json:"projectId,omitempty"`
}

// Where repositories are browsed from.
const (
	GitHubOwnerUser   = "user"
	GitHubOwnerOrg    = "org"
	GitHubOwnerShared = "shared" // others' repositories shared with the account
)

// SharedPort is a port on the server Claude showed the user.
type SharedPort struct {
	Port     int       `json:"port"`
	Label    string    `json:"label,omitempty"`
	Path     string    `json:"path,omitempty"`
	SharedAt time.Time `json:"sharedAt"`
}

// ShellInfo is a plain shell sailboat runs in a project's folder, for the
// app's terminal: its terminal is reached as session "shell:<id>".
type ShellInfo struct {
	ID        string    `json:"id"`
	ProjectID string    `json:"projectId,omitempty"`
	Cwd       string    `json:"cwd"`
	Shell     string    `json:"shell"`
	StartedAt time.Time `json:"startedAt"`
}

// ShellOpenParams starts a shell in a project's folder, or in Cwd.
type ShellOpenParams struct {
	ProjectID string `json:"projectId,omitempty"`
	Cwd       string `json:"cwd,omitempty"`
}

// SessionRewindParams takes a running session back to before one of its
// prompts, the way Esc Esc does in Claude Code. Restore is one of
// "Restore code and conversation" (the default), "Restore conversation",
// "Restore code".
type SessionRewindParams struct {
	ID      string `json:"id"`
	UUID    string `json:"uuid"`
	Restore string `json:"restore,omitempty"`
}

// SessionRewindResult is the prompt rewound to, for the app to offer
// again.
type SessionRewindResult struct {
	Text string `json:"text"`
}

type GitHubOwner struct {
	Login string `json:"login,omitempty"`
	Kind  string `json:"kind"`
}

type GitHubReposParams struct {
	Owner string `json:"owner,omitempty"`
	Kind  string `json:"kind"`
	Query string `json:"query,omitempty"`
	Page  int    `json:"page,omitempty"` // from 1
}

type GitHubRepoPage struct {
	Repos []GitHubRepo `json:"repos"`
	More  bool         `json:"more"`
}

// SessionImportParams adopts a Claude Code session that was started
// outside sailboat (found with session.history) so it can be resumed here.
type SessionImportParams struct {
	ProjectID       string `json:"projectId"`
	ClaudeSessionID string `json:"claudeSessionId"` // a Codex thread's id, for Agent "codex"
	Agent           string `json:"agent,omitempty"` // "" is Claude Code
}

type HistoryEntry struct {
	ClaudeSessionID string    `json:"claudeSessionId"`
	Title           string    `json:"title"`
	FirstPrompt     string    `json:"firstPrompt,omitempty"`
	ModifiedAt      time.Time `json:"modifiedAt"`
	Size            int64     `json:"size"`
	// Known is true when sailboat already tracks this session; Archived when
	// that session is in the archive.
	Known    bool `json:"known"`
	Archived bool `json:"archived,omitempty"`
	// Agent is the agent that ran it ("" for Claude Code; "codex", whose
	// thread id ClaudeSessionID is then), Path its transcript.
	Agent string `json:"agent,omitempty"`
	Path  string `json:"path,omitempty"`
}

type SessionRenameParams struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

type SessionArchiveParams struct {
	ID       string `json:"id"`
	Archived bool   `json:"archived"`
}

type SessionPromoteParams struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	// Path is the new project directory; empty means projectsDir/Name.
	Path string `json:"path,omitempty"`
}

type SessionSubscribeParams struct {
	ID string `json:"id"`
	// SinceSeq replays events with Seq > SinceSeq before live ones.
	SinceSeq int64 `json:"sinceSeq"`
}

type SessionSubscribeResult struct {
	Session SessionInfo `json:"session"`
	Events  []Event     `json:"events"`
	// Goals are the goal events (KindGoal) before Events, when a first
	// subscription's page leaves older events out: what the session's goal
	// is worked out from. They are not part of the page.
	Goals []Event `json:"goals,omitempty"`
	Btws  []Btw   `json:"btws"`
}

// Btw is a /btw side question. Claude Code answers it in an overlay and
// keeps it out of the conversation and the transcript, so sailboat records it.
type Btw struct {
	ID       string    `json:"id"`
	Question string    `json:"question"`
	Answer   string    `json:"answer,omitempty"` // markdown
	State    string    `json:"state"`            // BtwAsking, BtwDone or BtwFailed
	Time     time.Time `json:"time"`
}

const (
	BtwAsking = "asking"
	BtwDone   = "done"
	BtwFailed = "failed"
)

type SessionBtw struct {
	SessionID string `json:"sessionId"`
	Btw       Btw    `json:"btw"`
}

type SessionAgentParams struct {
	ID      string `json:"id"`
	AgentID string `json:"agentId"`
	// Limit asks for a page: the newest Limit events, or with BeforeSeq
	// those before it. 0 (apps before paging) is the whole timeline.
	Limit     int   `json:"limit,omitempty"`
	BeforeSeq int64 `json:"beforeSeq,omitempty"`
	// Mark is the Mark of the newest events the app has. Without BeforeSeq
	// it asks for all events after them, however many.
	Mark string `json:"mark,omitempty"`
}

// SessionAgentResult is one subagent and its timeline, or a page of it.
// Agent always sums up the whole timeline.
type SessionAgentResult struct {
	Agent  AgentInfo `json:"agent"`
	Events []Event   `json:"events"`
	// Mark names the timeline up to the last of Events: it changes when
	// any event up to there does. Set only on pages.
	Mark string `json:"mark,omitempty"`
	// HasOlder: events come before this page. Not told with the events
	// after a Mark.
	HasOlder bool `json:"hasOlder,omitempty"`
	// Reset: the timeline up to the Mark asked with is no longer the same
	// (rewritten, rolled back). Events are the newest page, to replace
	// what the app has.
	Reset bool `json:"reset,omitempty"`
}

type SessionEventsParams struct {
	ID string `json:"id"`
	// BeforeSeq pages backwards; 0 means from the newest event.
	BeforeSeq int64 `json:"beforeSeq,omitempty"`
	Limit     int   `json:"limit,omitempty"`
}

type SessionInputParams struct {
	ID   string `json:"id"`
	Text string `json:"text"`
	// Attachments are upload ids from upload.put; their paths are appended
	// to the prompt so Claude can read them.
	Attachments []string `json:"attachments,omitempty"`
}

// SessionKeyParams sends a named key, see the keys map in internal/claude.
type SessionKeyParams struct {
	ID  string `json:"id"`
	Key string `json:"key"`
}

type PermissionRespondParams struct {
	SessionID string `json:"sessionId"`
	RequestID string `json:"requestId"`
	// Behavior is "allow", "deny", or "terminal" (hand the prompt back to
	// the terminal UI unanswered).
	Behavior string `json:"behavior"`
	Message  string `json:"message,omitempty"`
	// Answers maps question text to the chosen label(s) for AskUserQuestion.
	// Several labels for one multi-select question are joined with ", ".
	Answers map[string]string `json:"answers,omitempty"`
	// ApplySuggestion is an index into the request's Suggestions, e.g. to
	// switch to acceptEdits mode or always allow a command.
	ApplySuggestion *int `json:"applySuggestion,omitempty"`
	// UpdatedInput replaces the tool input (e.g. an edited command).
	UpdatedInput json.RawMessage `json:"updatedInput,omitempty"`
	// Option is the number of the option to choose in a "menu" request
	// (behavior "allow"); "deny" presses Esc.
	Option int `json:"option,omitempty"`
}

type TerminalAttachParams struct {
	Recent     bool   `json:"recent,omitempty"`
	Generation string `json:"generation,omitempty"`
	Offset     int64  `json:"offset,omitempty"`
	ID         string `json:"id"`
	Cols       int    `json:"cols,omitempty"`
	Rows       int    `json:"rows,omitempty"`
	// Redraw: the app's terminal changed size with no word of it to the
	// server, so what it shows may be cut, whatever its size is now.
	Redraw bool `json:"redraw,omitempty"`
}

type TerminalResizeParams struct {
	ID     string `json:"id"`
	Cols   int    `json:"cols"`
	Rows   int    `json:"rows"`
	Redraw bool   `json:"redraw,omitempty"` // as in TerminalAttachParams
}

type TerminalInputParams struct {
	ID   string `json:"id"`
	Data []byte `json:"data"`
	Cols int    `json:"cols,omitempty"`
	Rows int    `json:"rows,omitempty"`
}

// ListeningPort is a TCP port listening on the server's loopback.
type ListeningPort struct {
	Port    int    `json:"port"`
	PID     int    `json:"pid,omitempty"`
	Process string `json:"process,omitempty"`
	Command string `json:"command,omitempty"`
	Cwd     string `json:"cwd,omitempty"`
}

type PortOpenParams struct {
	Port int `json:"port"`
}

type PortOpenResult struct {
	Stream string `json:"stream"`
}

type PortWriteParams struct {
	Stream string `json:"stream"`
	Data   []byte `json:"data"`
}

type PortStreamParams struct {
	Stream string `json:"stream"`
}

type PortData struct {
	Stream string `json:"stream"`
	Data   []byte `json:"data"`
}

type PortClosed struct {
	Stream string `json:"stream"`
	Error  string `json:"error,omitempty"`
}

// UploadPutParams attaches a file to a session, whole or in pieces. A
// large file goes up in order: the first piece without an ID, the rest
// with the ID it returned, the offset they start at, and More on all but
// the last. The file only appears once the last piece is in.
type UploadPutParams struct {
	SessionID string `json:"sessionId"`
	Name      string `json:"name"`
	Data      []byte `json:"data"`
	ID        string `json:"id,omitempty"`
	StartID   string `json:"startId,omitempty"`
	Offset    int64  `json:"offset,omitempty"`
	More      bool   `json:"more,omitempty"`
}

type UploadPutResult struct {
	ID   string `json:"id"`
	Path string `json:"path"`
}

// UploadGetParams names a file attached to a session, for previews.
type UploadGetParams struct {
	SessionID string `json:"sessionId"`
	ID        string `json:"id"`
}

type UploadGetResult struct {
	Data []byte `json:"data"`
}

// PairParams asks for a pairing link for another device.
type PairParams struct {
	TTLSec int `json:"ttlSec,omitempty"` // default 5 minutes, at most 24 hours
	Uses   int `json:"uses,omitempty"`   // default 1, at most 20
}

// Pairing is a pairing link: the QR code holds URI.
type Pairing struct {
	URI     string    `json:"uri"`
	Code    string    `json:"code"`
	URL     string    `json:"url"`
	Expires time.Time `json:"expires"`
}

type DeviceInfo struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	CreatedAt time.Time `json:"createdAt"`
	LastSeen  time.Time `json:"lastSeen"`
	Current   bool      `json:"current"`
	Push      bool      `json:"push"`
	Connected bool      `json:"connected"`
	// Guest: joined through a share, and reaches only what was shared.
	Guest bool `json:"guest,omitempty"`
}

type PushRegisterParams struct {
	Token   string `json:"token"`
	Sandbox bool   `json:"sandbox,omitempty"`
}

type DeviceRenameParams struct {
	Name string `json:"name"`
}

// ServerRenameParams names the server; an empty name means its hostname.
type ServerRenameParams struct {
	Name string `json:"name"`
}
