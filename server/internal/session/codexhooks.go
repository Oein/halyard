package session

import (
	"context"
	"os"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/proto"
)

// Codex 0.172 runs Claude Code's kind of hooks, which sailboat gives it for
// each run (hooks.CodexHookArgs): SessionStart tells the thread it is on
// as soon as it starts one (/new, /clear, /fork, /resume), PreToolUse the
// id of a command it is about to run, and PermissionRequest asks before
// Codex draws its approval, so the app answers it as it answers Claude
// Code's.

// codexHook handles a hook Codex ran.
func (l *live) codexHook(ctx context.Context, event string, p hooks.Payload) []byte {
	switch event {
	case "SessionStart":
		// Whatever its source (startup, resume, clear, fork, compact):
		// the thread it names is the one to follow. Its permission_mode
		// tells no more than default or bypass, and the screen and the
		// rollout tell when Codex is ready and idle.
		l.codexSessionStart(p.SessionID, p.TranscriptPath)
	case "PreToolUse":
		// Its tool_use_id is the command's item id: the request below
		// is settled once the command has a result (onEvents).
		l.notePreTool(p)
	case "PermissionRequest":
		// Codex runs the hook before its auto-reviewer: in that mode
		// ("auto", :approve-for-me) the request is the reviewer's, and
		// asks the user only by its own approval, a menu (menu.go).
		l.mu.Lock()
		reviewed := l.mode == "auto" // read back from its rollout too
		l.mu.Unlock()
		if reviewed {
			return nil
		}
		// Skipping permissions, the answer is yes; otherwise the app is
		// asked, until the timeout hands the question back to Codex's own
		// approval, which the app is then shown as a menu (menu.go).
		return l.permission(ctx, p)
	}
	return nil
}

// codexSessionStartWait is how long a thread SessionStart names is
// waited for to be written, before it is followed.
const codexSessionStartWait = 10 * time.Minute

// codexSessionStart follows the thread Codex's SessionStart hook names,
// once its rollout is there: a thread id stored before its rollout is
// written would be resumed by an id Codex does not know.
func (l *live) codexSessionStart(id, path string) {
	if id == "" || path == "" {
		return
	}
	l.mu.Lock()
	same := path == l.transcript
	l.mu.Unlock()
	if same {
		return
	}
	if _, err := os.Stat(path); err == nil {
		l.followCodexThread(id, path)
		return
	}
	go func() {
		tick := time.NewTicker(250 * time.Millisecond)
		defer tick.Stop()
		end := time.After(codexSessionStartWait)
		for {
			select {
			case <-l.procDone():
				return
			case <-end:
				return
			case <-tick.C:
			}
			if _, err := os.Stat(path); err == nil {
				l.followCodexThread(id, path)
				return
			}
		}
	}()
}

// followCodexThread follows the thread id in the rollout at path, unless
// it is a subagent's: those are listed as the session's agents, while
// the session stays on the thread the user talks to.
func (l *live) followCodexThread(id, path string) {
	if m, ok := agents.ReadCodexMeta(path); ok && m.Subagent {
		return
	}
	l.switchCodexTranscript(id, path)
}

// answerToolRequests answers yes the hook requests waiting for the app,
// and waits a moment for them to go: the session now skips permissions.
func (l *live) answerToolRequests() {
	l.mu.Lock()
	var waiting []*pending
	for _, id := range l.order {
		if p := l.pending[id]; p != nil && !p.done && p.req.Kind == "tool" {
			waiting = append(waiting, p)
		}
	}
	l.mu.Unlock()
	for _, p := range waiting {
		select {
		case p.ch <- proto.PermissionRespondParams{SessionID: l.id, RequestID: p.req.RequestID, Behavior: "allow"}:
		default:
		}
	}
	// Gone once their hooks have answered (permission).
	for end := time.Now().Add(3 * time.Second); len(waiting) > 0 && time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		l.mu.Lock()
		left := 0
		for _, p := range waiting {
			if l.pending[p.req.RequestID] == p {
				left++
			}
		}
		l.mu.Unlock()
		if left == 0 {
			return
		}
	}
}
