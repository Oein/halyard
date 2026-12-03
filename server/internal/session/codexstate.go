package session

import (
	"context"
	"encoding/json"
	"reflect"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
)

// Codex has no statusline to report through: its rollout tells the model,
// the effort, how full the context is and the account's limits (see
// agents.CodexState). sailboat makes a status of them in the shape of Claude
// Code's statusline payload, which the app already reads.

// ttyIO is where sailboat types into an agent: its process, or a test's fake.
type ttyIO interface {
	Write([]byte) error
	Key(string) error
}

// codexUsageFresh is how old the limits in a rollout may be and still be
// shown: an old conversation resumed tells old limits.
const codexUsageFresh = 15 * time.Minute

// applyCodexState takes the state the rollout's tail read (ctx is the
// tail's: one replaced tells an old transcript's), and the edges of the
// turns it tells.
func (l *live) applyCodexState(ctx context.Context, st agents.CodexState) {
	if ctx.Err() != nil {
		return
	}
	l.mu.Lock()
	prev := l.codex.Turn
	l.mu.Unlock()
	l.storeCodexState(st)
	l.codexTurnEdge(prev, st.Turn)
}

// codexBudgetText is what the apps are told of a turn Codex stopped at
// the goal's token budget.
const codexBudgetText = "토큰 예산에 도달해 멈췄습니다"

// codexTurnEdge follows Codex's turns from its rollout, from prev to t:
// one starting has the session work, one ending has it idle, with the
// alert the end deserves. This is what tells a turn done for Codex: its
// screen can miss the spinner mid-turn (checkAgentScreen). Turns of an
// earlier run, read again as a tail starts, are no edges: a turn never
// outlives its run, and its own times say which run it was. A rewind's
// history is read again too, its turns' ends told already
// (codexEnded).
func (l *live) codexTurnEdge(prev, t agents.CodexTurn) {
	since := l.startedAt.Add(-2 * time.Second)
	if t.ID == "" || t.StartedAt.Before(since) {
		return
	}
	if t.Active {
		if t.ID == prev.ID && prev.Active {
			return
		}
		l.mu.Lock()
		l.codexTurns = true
		l.sawWork = true
		l.mu.Unlock()
		l.setState(proto.StateWorking, false)
		return
	}
	l.mu.Lock()
	if l.codexEnded[t.ID] || t.EndedAt.Before(since) {
		l.mu.Unlock()
		return
	}
	if l.codexEnded == nil {
		l.codexEnded = map[string]bool{}
	}
	l.codexEnded[t.ID] = true
	l.codexTurns = true
	l.sawWork = false
	l.settleTurnLocked()
	l.mu.Unlock()
	l.setState(proto.StateIdle, true)
	switch {
	case t.Error != "":
		l.codexErrorAlert(firstLine(t.Error, 180))
	case t.Aborted == "":
		// The turn's reply comes with its end ("" when it ended on a
		// tool call): no need to wait for the transcript (alertDone).
		l.alertReply(t.LastMessage)
	case t.Aborted == "budget_limited":
		l.m.n.Alert(l.id, proto.AlertError, l.title(), codexBudgetText)
	}
	// Interrupted (Esc, in the terminal or from the app), replaced by
	// another turn, or a review's end: nothing to tell.
}

// settleTurnLocked closes, as answered in the terminal, the hook
// requests of a turn that is over (an approval Esc'd in the terminal
// ends the turn), and lets them go at once: the hooks that wait on them
// tell the apps, and the session goes idle rather than back to waiting.
func (l *live) settleTurnLocked() {
	l.settleLocked(nil, true)
	for id, p := range l.pending {
		if p.req.Kind != "menu" && p.done {
			p.turnOver = true
			l.removePendingLocked(id)
		}
	}
}

// codexErrorAlertEvery: an error both Codex's screen (its OSC report)
// and its rollout tell is alerted once.
const codexErrorAlertEvery = 10 * time.Second

// codexErrorAlert alerts Codex's error, unless it was just alerted.
func (l *live) codexErrorAlert(detail string) {
	l.mu.Lock()
	if !l.errAlertAt.IsZero() && time.Since(l.errAlertAt) < codexErrorAlertEvery {
		l.mu.Unlock()
		return
	}
	l.errAlertAt = time.Now()
	l.mu.Unlock()
	l.m.n.Alert(l.id, proto.AlertError, l.title(), detail)
}

// storeCodexState keeps a new Codex state: the status made from it, the
// limits it tells, the permission mode it is in (switched in the terminal
// too: /permissions, Shift+Tab to Plan), and codexDrive's waiters woken.
func (l *live) storeCodexState(st agents.CodexState) {
	l.mu.Lock()
	prev := l.mode
	if l.codexModeWant != "" {
		prev = l.codexModeWant
	}
	mode := ""
	// A resumed thread's rollout tells its last run's settings until its
	// first turn; this run started with the session's own (ModeArgs).
	if l.codexFresh(st) {
		mode = agents.CodexModeFrom(st, prev)
	}
	if mode == l.mode {
		mode = ""
	}
	if mode != "" {
		// Set before the waiters wake, which may set it themselves.
		l.mode = mode
	}
	changed := l.setCodexLocked(st)
	l.mu.Unlock()
	if mode != "" {
		// Kept in order (the tail's goroutine): the next start's flags
		// follow (agents.ModeArgs).
		l.modeChanged(mode)
	}
	if changed {
		l.codexChanged(st)
	}
}

// codexFresh: st's settings were told in this run. A resumed thread's
// rollout tells its last run's until Codex records this one's.
func (l *live) codexFresh(st agents.CodexState) bool {
	return st.SettingsAt.IsZero() || !st.SettingsAt.Before(l.startedAt.Add(-2*time.Second))
}

// setCodexLocked keeps st as Codex's state, waking codexDrive's
// waiters; false when it is the state already kept. codexChanged is
// then to be called, without l.mu.
func (l *live) setCodexLocked(st agents.CodexState) bool {
	if reflect.DeepEqual(st, l.codex) {
		return false
	}
	l.codex = st
	l.wakeCodexLocked()
	return true
}

// codexChanged tells a new Codex state: its status, and the limits.
func (l *live) codexChanged(st agents.CodexState) {
	l.setAgentStatus(codexStatus(st))
	if r := st.RateLimits; r != nil && time.Since(r.At) < codexUsageFresh {
		u := proto.AgentUsage{Agent: "codex", Plan: r.PlanType, UpdatedAt: time.Now()}
		for _, w := range []*agents.CodexWindow{r.Primary, r.Secondary} {
			if w != nil {
				u.Windows = append(u.Windows, proto.UsageWindow{Minutes: w.WindowMinutes, UsedPercent: clampPercent(w.UsedPercent), ResetsAt: epoch(float64(w.ResetsAt))})
			}
		}
		if len(u.Windows) > 0 {
			l.m.setUsage(u)
		}
	}
}

// wakeCodexLocked wakes whoever waits for Codex's state to change.
func (l *live) wakeCodexLocked() {
	if l.codexWake != nil {
		close(l.codexWake)
	}
	l.codexWake = make(chan struct{})
}

// codexWakeLocked is closed on the next change of Codex's state.
func (l *live) codexWakeLocked() chan struct{} {
	if l.codexWake == nil {
		l.codexWake = make(chan struct{})
	}
	return l.codexWake
}

// codexStatus makes Codex's state into a statusline payload: the model,
// the context window (with its exact token count, which Claude Code's
// leaves to be worked out), the effort and the service tier.
func codexStatus(st agents.CodexState) json.RawMessage {
	out := map[string]any{"effort": st.Effort, "service_tier": st.ServiceTier}
	if st.Model != "" {
		name := st.Model
		if m, ok := agents.FindCodexModel(st.Model); ok && m.DisplayName != "" {
			name = m.DisplayName
		}
		out["model"] = map[string]any{"id": st.Model, "display_name": name}
	}
	if c := st.Context; c != nil {
		out["context_window"] = map[string]any{
			"used_percentage":     agents.CodexContextPercent(c.Used, c.Window),
			"context_window_size": c.Window,
			"current_tokens":      c.Used,
			"total_tokens":        c.Total,
		}
	}
	if st.LinesAdded != 0 || st.LinesRemoved != 0 {
		out["cost"] = map[string]any{"total_lines_added": st.LinesAdded, "total_lines_removed": st.LinesRemoved}
	}
	b, _ := json.Marshal(out)
	return b
}

// codexModelChoices are the models the app offers to switch Codex to:
// those its /model picker lists.
func codexModelChoices() []proto.ModelChoice {
	var out []proto.ModelChoice
	for _, m := range agents.CodexModels() {
		if m.Hidden {
			continue
		}
		out = append(out, proto.ModelChoice{ID: m.Slug, Name: m.DisplayName, Description: m.Description, Efforts: m.Efforts, DefaultEffort: m.DefaultEffort})
	}
	return out
}

// codexEfforts are the effort levels model takes, after "auto" (its
// default); model "" (or one not known) is the first one listed.
func codexEfforts(model string) []string {
	m, ok := agents.FindCodexModel(model)
	if !ok {
		choices := codexModelChoices()
		if len(choices) == 0 {
			return nil
		}
		return append([]string{"auto"}, choices[0].Efforts...)
	}
	return append([]string{"auto"}, m.Efforts...)
}
