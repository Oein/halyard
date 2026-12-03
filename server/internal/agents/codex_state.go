package agents

import (
	"encoding/json"
	"reflect"
	"strings"
	"time"
)

// Besides the conversation, Codex's rollout records the thread's state:
// the settings in force (thread_settings_applied, on every change, and
// turn_context, at each turn), how full the context is and the account's
// limits (token_count). They change no timeline; the parser keeps them
// aside, for the session's status.

// CodexState is a Codex thread's state as its rollout last told it.
type CodexState struct {
	Model       string
	Effort      string // "" is the model's default
	ServiceTier string
	// The approval and sandbox settings, in Codex's words.
	ApprovalPolicy, ApprovalsReviewer, PermissionProfile, SandboxType string
	Collab                                                            string // the collaboration mode ("default", "plan")
	// SettingsSeq counts thread_settings_applied records: a change of
	// settings sailboat asked for is confirmed by the next one.
	SettingsSeq int
	// SettingsAt is when the settings were last recorded: a resumed
	// thread's are its last run's until its first turn.
	SettingsAt time.Time
	Context    *CodexContext
	RateLimits *CodexRateLimits
	// Agents are the thread's subagents, in the order they were spawned
	// (codex_agents.go).
	Agents []CodexAgent
	// LinesAdded and LinesRemoved count the lines the thread's patches
	// changed (codex_items.go).
	LinesAdded, LinesRemoved int
	// Turn is the thread's last turn: its start and its end are the
	// session's turn edges (session/codexstate.go).
	Turn CodexTurn
}

// CodexTurn is a turn as its rollout's task_started, task_complete and
// turn_aborted records tell it.
type CodexTurn struct {
	ID     string
	Active bool
	// LastMessage is the reply it ended with; Aborted why it was cut
	// short (turn_aborted's reason: "interrupted", "replaced",
	// "review_ended", "budget_limited"); Error the error it ended on
	// (task_complete's error, as a model Codex does not take).
	LastMessage, Aborted, Error string
	// StartedAt and EndedAt are the turn's own times (its records'
	// started_at and completed_at, which a rewind's copy of the history
	// keeps), else its records'.
	StartedAt, EndedAt time.Time
}

// CodexContext is the context window's use: Used tokens of Window now,
// Total spent in the whole thread.
type CodexContext struct {
	Used, Window, Total int64
}

// CodexRateLimits are the account's limits, as of At.
type CodexRateLimits struct {
	Primary, Secondary *CodexWindow
	PlanType           string
	At                 time.Time
}

// CodexWindow is one limit window.
type CodexWindow struct {
	UsedPercent   float64
	WindowMinutes int
	ResetsAt      int64 // epoch seconds
}

func (s CodexState) clone() CodexState {
	s.Agents = append([]CodexAgent(nil), s.Agents...)
	if s.Context != nil {
		c := *s.Context
		s.Context = &c
	}
	if s.RateLimits != nil {
		r := *s.RateLimits
		if r.Primary != nil {
			w := *r.Primary
			r.Primary = &w
		}
		if r.Secondary != nil {
			w := *r.Secondary
			r.Secondary = &w
		}
		s.RateLimits = &r
	}
	return s
}

// State is the thread's state as read so far.
func (p *CodexParser) State() CodexState { return p.state.clone() }

// TakeChanged tells whether the state changed since it was last asked.
func (p *CodexParser) TakeChanged() bool {
	c := p.changed
	p.changed = false
	return c
}

// update applies f to a copy of the state, and keeps it if it differs.
func (p *CodexParser) update(f func(*CodexState)) {
	ns := p.state.clone()
	f(&ns)
	if !reflect.DeepEqual(ns, p.state) {
		p.state = ns
		p.changed = true
	}
}

// codexSettings are the fields thread_settings_applied's thread_settings
// and turn_context's payload share. Their developer_instructions are left
// undecoded.
type codexSettings struct {
	Model             string          `json:"model"`
	ServiceTier       *string         `json:"service_tier"`
	ApprovalPolicy    json.RawMessage `json:"approval_policy"`
	ApprovalsReviewer string          `json:"approvals_reviewer"`
	ActiveProfile     *struct {
		ID string `json:"id"`
	} `json:"active_permission_profile"`
	ReasoningEffort *string `json:"reasoning_effort"` // thread_settings
	Effort          *string `json:"effort"`           // turn_context
	Collab          *struct {
		Mode     string `json:"mode"`
		Settings struct {
			ReasoningEffort *string `json:"reasoning_effort"`
		} `json:"settings"`
	} `json:"collaboration_mode"`
	SandboxPolicy *struct {
		Type string `json:"type"`
	} `json:"sandbox_policy"`
	// The sandbox itself, which thread_settings tells instead of a
	// sandbox_policy: "disabled", or "managed" with the paths it may
	// write.
	Sandbox *struct {
		Type       string `json:"type"`
		FileSystem *struct {
			Type    string `json:"type"`
			Entries []struct {
				Access string `json:"access"`
			} `json:"entries"`
		} `json:"file_system"`
	} `json:"permission_profile"`
}

// sandboxType is the sandbox policy's name ("read-only",
// "workspace-write", "danger-full-access") the settings tell, or "".
func (c codexSettings) sandboxType() string {
	if c.SandboxPolicy != nil && c.SandboxPolicy.Type != "" {
		return c.SandboxPolicy.Type
	}
	p := c.Sandbox
	if p == nil {
		return ""
	}
	switch {
	case p.Type == "disabled":
		return "danger-full-access"
	case p.Type != "managed" || p.FileSystem == nil:
		return ""
	case p.FileSystem.Type == "unrestricted":
		return "danger-full-access"
	case p.FileSystem.Type != "restricted":
		return ""
	}
	for _, e := range p.FileSystem.Entries {
		if e.Access == "write" {
			return "workspace-write"
		}
	}
	return "read-only"
}

// apply sets what the settings tell; effort is the record's own effort
// field.
func (c codexSettings) apply(s *CodexState, effort *string) {
	if c.Model != "" {
		s.Model = c.Model
	}
	if c.ServiceTier != nil {
		s.ServiceTier = *c.ServiceTier
	}
	if p := enumName(c.ApprovalPolicy); p != "" {
		s.ApprovalPolicy = p
	}
	if c.ApprovalsReviewer != "" {
		s.ApprovalsReviewer = c.ApprovalsReviewer
	}
	// Codex leaves the field out for settings no named profile made
	// (started with -s/-a flags, or resumed so): the last one is gone.
	s.PermissionProfile = ""
	if c.ActiveProfile != nil {
		s.PermissionProfile = c.ActiveProfile.ID
	}
	s.Effort = ""
	switch {
	case effort != nil && *effort != "":
		s.Effort = *effort
	case c.Collab != nil && c.Collab.Settings.ReasoningEffort != nil:
		s.Effort = *c.Collab.Settings.ReasoningEffort
	}
	if c.Collab != nil && c.Collab.Mode != "" {
		s.Collab = c.Collab.Mode
	}
	if t := c.sandboxType(); t != "" {
		s.SandboxType = t
	}
}

// enumName reads a serde enum: "on-request", or {"granular": {…}}.
func enumName(raw json.RawMessage) string {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) == nil && len(m) == 1 {
		for k := range m {
			return k
		}
	}
	return ""
}

type codexUsage struct {
	TotalTokens int64 `json:"total_tokens"`
}

type codexLimitWindow struct {
	UsedPercent   float64 `json:"used_percent"`
	WindowMinutes int     `json:"window_minutes"`
	ResetsAt      int64   `json:"resets_at"`
}

func (w *codexLimitWindow) window() *CodexWindow {
	if w == nil {
		return nil
	}
	return &CodexWindow{UsedPercent: w.UsedPercent, WindowMinutes: w.WindowMinutes, ResetsAt: w.ResetsAt}
}

// parseState reads the state a record tells, if any: kind is the
// record's type, or its event's for an event_msg.
func (p *CodexParser) parseState(kind string, raw []byte, at time.Time) {
	switch kind {
	case "thread_settings_applied":
		var l struct {
			Payload struct {
				Settings codexSettings `json:"thread_settings"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil {
			return
		}
		p.update(func(s *CodexState) {
			l.Payload.Settings.apply(s, l.Payload.Settings.ReasoningEffort)
			s.SettingsSeq++
			s.SettingsAt = at
		})
	case "turn_context":
		// At each turn: what older rollouts, without
		// thread_settings_applied, tell the settings by.
		var l struct {
			Payload codexSettings `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil {
			return
		}
		p.update(func(s *CodexState) {
			l.Payload.apply(s, l.Payload.Effort)
			s.SettingsAt = at
		})
	case "token_count":
		var l struct {
			Payload struct {
				Info *struct {
					Total  codexUsage `json:"total_token_usage"`
					Last   codexUsage `json:"last_token_usage"`
					Window int64      `json:"model_context_window"`
				} `json:"info"`
				RateLimits *struct {
					LimitID   string            `json:"limit_id"`
					Primary   *codexLimitWindow `json:"primary"`
					Secondary *codexLimitWindow `json:"secondary"`
					PlanType  string            `json:"plan_type"`
				} `json:"rate_limits"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil {
			return
		}
		p.update(func(s *CodexState) {
			if in := l.Payload.Info; in != nil {
				c := CodexContext{Used: in.Last.TotalTokens, Window: in.Window, Total: in.Total.TotalTokens}
				if c.Window <= 0 && s.Context != nil {
					c.Window = s.Context.Window
				}
				s.Context = &c
			}
			// The account's own limits ("codex"), as Codex's /status shows
			// them; a model's own (another limit_id) are not the account's.
			if r := l.Payload.RateLimits; r != nil && (r.LimitID == "" || strings.EqualFold(r.LimitID, "codex")) &&
				(r.Primary != nil || r.Secondary != nil) {
				plan := r.PlanType
				if plan == "" && s.RateLimits != nil {
					plan = s.RateLimits.PlanType
				}
				s.RateLimits = &CodexRateLimits{Primary: r.Primary.window(), Secondary: r.Secondary.window(), PlanType: plan, At: at}
			}
		})
	case "task_started":
		var l struct {
			Payload struct {
				Window    int64  `json:"model_context_window"`
				TurnID    string `json:"turn_id"`
				StartedAt int64  `json:"started_at"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil {
			return
		}
		p.update(func(s *CodexState) {
			if l.Payload.Window > 0 {
				if s.Context == nil {
					s.Context = &CodexContext{}
				}
				s.Context.Window = l.Payload.Window
			}
			s.Turn = CodexTurn{ID: l.Payload.TurnID, Active: true, StartedAt: epochOr(l.Payload.StartedAt, at)}
		})
	case "task_complete", "turn_aborted":
		var l struct {
			Payload struct {
				TurnID      string  `json:"turn_id"`
				LastMessage *string `json:"last_agent_message"`
				Reason      string  `json:"reason"`
				Error       *struct {
					Message string `json:"message"`
				} `json:"error"`
				StartedAt   int64 `json:"started_at"`
				CompletedAt int64 `json:"completed_at"`
			} `json:"payload"`
		}
		if json.Unmarshal(raw, &l) != nil {
			return
		}
		pl := l.Payload
		p.update(func(s *CodexState) {
			t := CodexTurn{ID: pl.TurnID, StartedAt: epochOr(pl.StartedAt, at), EndedAt: epochOr(pl.CompletedAt, at)}
			if s.Turn.ID == pl.TurnID && !s.Turn.StartedAt.IsZero() && pl.StartedAt == 0 {
				t.StartedAt = s.Turn.StartedAt
			}
			if pl.LastMessage != nil {
				t.LastMessage = *pl.LastMessage
			}
			if pl.Error != nil {
				t.Error = pl.Error.Message
			}
			if kind == "turn_aborted" {
				t.Aborted = pl.Reason
				if t.Aborted == "" {
					t.Aborted = "interrupted"
				}
			}
			s.Turn = t
		})
	}
}

// epochOr is epoch seconds n as a time, or at when there are none.
func epochOr(n int64, at time.Time) time.Time {
	if n <= 0 {
		return at
	}
	return time.Unix(n, 0)
}

// codexBaseline is the tokens Codex counts as always in the context (the
// system prompt, tools), which its percentages leave out.
const codexBaseline = 12000

// CodexContextPercent is how full the context is, in percent, as Codex
// reckons it in its footer and /status (TokenUsage's
// percent_of_context_window_remaining, from 100).
func CodexContextPercent(used, window int64) float64 {
	if window <= 0 {
		return 0
	}
	if window <= codexBaseline {
		return min(max(float64(used)/float64(window)*100, 0), 100)
	}
	eff := float64(window - codexBaseline)
	left := (eff - float64(max(used-codexBaseline, 0))) / eff * 100
	left = min(max(left, 0), 100)
	return 100 - left
}
