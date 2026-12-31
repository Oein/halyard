package session

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/hooks"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// Pi has no hooks or permission prompts of its own. sailboat loads an
// extension into it (hooks.WritePiExtension) that reports the session, its
// turns and the reply being written, and asks before a tool runs.

// piHook handles a report of sailboat's pi extension.
func (l *live) piHook(ctx context.Context, event string, p hooks.Payload) []byte {
	switch event {
	case "SessionStart", "Saved":
		l.piModelNote(p)
		if event == "SessionStart" && (p.Source == "new" || p.Source == "fork" || p.Source == "resume") {
			l.piLeave(p.TranscriptPath)
		}
		l.piFollow(p.SessionID, p.TranscriptPath)
		if event == "SessionStart" {
			l.mu.Lock()
			l.piHooked = true
			l.mu.Unlock()
			// The editor is drawn a moment after.
			time.AfterFunc(800*time.Millisecond, l.markReady)
			l.setState(proto.StateIdle, true)
		}
	case "Model":
		l.piModelNote(p)
		l.piKeep(p)
		l.broadcast()
	case "Rewound":
		l.mu.Lock()
		l.piRewound = p.Message
		l.mu.Unlock()
	case "Catalog":
		agents.SetPiModels(p.Models)
		l.mu.Lock()
		l.piCommands = append([]proto.SlashCommand{}, p.Commands...)
		l.mu.Unlock()
		l.broadcast()
	case "Status":
		l.setAgentStatus(p.Status)
	case "UserPromptSubmit":
		l.mu.Lock()
		l.settleLocked(nil, true)
		l.streaming = claude.Streaming{}
		l.mu.Unlock()
		l.setState(proto.StateWorking, true)
	case "Stream":
		l.mu.Lock()
		changed := l.state == proto.StateWorking && !strings.HasPrefix(l.lastText, p.Message) && l.streaming.Text != p.Message
		if changed {
			l.streaming = claude.Streaming{Text: p.Message}
		}
		l.mu.Unlock()
		if changed {
			l.broadcastNow()
		}
	case "PermissionRequest":
		return l.piPermission(ctx, p)
	case "Stop":
		l.mu.Lock()
		l.settleLocked(nil, true)
		l.streaming = claude.Streaming{}
		l.mu.Unlock()
		l.setState(proto.StateIdle, true)
		// source is the reply's stopReason.
		switch p.Source {
		case "aborted":
		case "error":
			l.alertWorded(proto.AlertError, firstLine(p.Error, 180), "", "⚠️ "+p.Error)
		default:
			l.alertReply(p.LastAssistantMessage)
		}
	}
	return nil
}

// piPermission answers for a tool pi is about to run, by the session's
// permission mode: allowed, refused, or asked of the user.
func (l *live) piPermission(ctx context.Context, p hooks.Payload) []byte {
	p.ToolName, p.ToolInput = agents.PiTool(p.ToolName, p.ToolInput)
	l.mu.Lock()
	mode := l.mode
	l.mu.Unlock()
	edit := p.ToolName == "Edit" || p.ToolName == "MultiEdit" || p.ToolName == "Write"
	switch {
	case mode == "bypassPermissions":
		return hooks.Decision("allow", "", nil, nil)
	case mode == "plan":
		return hooks.Decision("deny", "Plan mode: read and plan only. Do not change files or run commands.", nil, nil)
	case edit && (mode == "acceptEdits" || mode == "auto"):
		// Pi has no reviewer of its own for "auto".
		return hooks.Decision("allow", "", nil, nil)
	}
	// The call's id settles the request once its result is written.
	p.PermissionMode = ""
	l.notePreTool(p)
	return l.permission(ctx, p)
}

// piModelNote keeps the model and thinking level pi says it is on.
func (l *live) piModelNote(p hooks.Payload) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if p.Model != "" {
		l.piModel = p.Model
	}
	if p.ThinkingLevel != "" {
		l.piEffort = p.ThinkingLevel
	}
}

// piKeep remembers for the next start what the user switched to in pi (not
// what pi came up with: that would pin its default).
func (l *live) piKeep(p hooks.Payload) {
	if p.Source == "restore" {
		return
	}
	if _, err := l.m.store.UpdateSession(l.id, func(s *store.Session) {
		if p.Source != "" && p.Model != "" { // model_select
			s.Model = p.Model
		} else if p.Source == "" && s.Effort != "" && p.ThinkingLevel != "" {
			s.Effort = p.ThinkingLevel
		}
	}); err != nil {
		log.Printf("session %s: %v", l.id, err)
	}
}

// piLeave empties the chat of a conversation pi has left for one whose file
// is not written yet (/new): piFollow takes it up once it is.
func (l *live) piLeave(path string) {
	if _, err := os.Stat(path); err == nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.transcript == "" || l.transcript == path {
		return
	}
	if l.tailCancel != nil {
		l.tailCancel()
	}
	l.transcript, l.events, l.leaf = "", nil, ""
}

// piRewind takes pi's conversation back to before the prompt with uuid
// target, as its /tree does, and returns that prompt's text for the app's
// input box. Files are left as they are.
func (l *live) piRewind(target, restore string) (string, error) {
	if restore != "" && restore != claude.RestoreConversation {
		return "", errors.New("pi는 코드를 되돌리지 않습니다")
	}
	l.mu.Lock()
	var prompt proto.Event
	for _, e := range l.activeLocked() {
		if e.Kind == proto.KindUser && e.UUID == target {
			prompt = e
		}
	}
	var err error
	switch {
	case !l.piHooked:
		err = errors.New("pi가 아직 준비되지 않았습니다")
	case l.state != proto.StateIdle || l.rewinding:
		err = errors.New("작업이 끝나거나 중지한 뒤 되돌릴 수 있습니다")
	case prompt.UUID == "":
		err = errors.New("그 메시지는 대화에 없습니다")
	}
	if err != nil {
		l.mu.Unlock()
		return "", err
	}
	l.rewinding, l.piRewound = true, ""
	l.mu.Unlock()
	defer func() {
		l.mu.Lock()
		l.rewinding = false
		l.mu.Unlock()
	}()
	// The entry's id, without the number of an event among its own.
	entry, _, _ := strings.Cut(target, ".")
	if err := l.piSwitch("sailboat-rewind", entry, func() bool { return l.piRewound == entry }); err != nil {
		return "", errors.New("pi를 되돌리지 못했습니다. 터미널 화면을 확인하세요")
	}
	return prompt.Text, nil
}

// piSwitch switches a running pi's model or thinking level through the
// commands sailboat's extension adds, and waits for pi to say it did.
func (l *live) piSwitch(command, value string, done func() bool) error {
	l.mu.Lock()
	already := done()
	hooked := l.piHooked
	l.mu.Unlock()
	if already {
		return nil
	}
	if !hooked {
		return errors.New("pi가 아직 준비되지 않았습니다")
	}
	if err := l.input("/" + command + " " + value); err != nil {
		return err
	}
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		l.mu.Lock()
		ok := done()
		l.mu.Unlock()
		if ok {
			return nil
		}
	}
	return fmt.Errorf("pi가 %s(으)로 바꾸지 못했습니다. 터미널 화면을 확인하세요", value)
}

func (l *live) piSetModel(model string) error {
	return l.piSwitch("sailboat-model", model, func() bool { return l.piModel == model })
}

func (l *live) piSetEffort(effort string) error {
	return l.piSwitch("sailboat-thinking", effort, func() bool { return l.piEffort == effort })
}

// piEfforts are the thinking levels of model, or nil when not known.
func piEfforts(model string) []string {
	for _, m := range agents.PiModels() {
		if m.ID == model {
			return m.Efforts
		}
	}
	return nil
}

// piFollow follows the session file pi names, once it is there (pi writes it
// with the first reply): a resume by a file not written yet would fail.
func (l *live) piFollow(id, path string) {
	if id == "" || path == "" {
		return
	}
	l.mu.Lock()
	l.piWant = path
	same := path == l.transcript
	l.mu.Unlock()
	if same {
		return
	}
	if _, err := os.Stat(path); err != nil {
		return // "Saved" tells again
	}
	l.mu.Lock()
	if l.state == proto.StateExited || l.piWant != path || l.transcript == path {
		l.mu.Unlock()
		return
	}
	l.transcript = path
	l.events = nil
	l.leaf = ""
	l.startTailLocked()
	l.mu.Unlock()
	log.Printf("session %s: %s conversation %s (%s)", l.id, l.agent.Name, id, path)
	if _, err := l.m.store.UpdateSession(l.id, func(x *store.Session) {
		x.AgentSession, x.AgentTranscript = id, path
	}); err != nil {
		log.Printf("session %s: %v", l.id, err)
	}
	l.broadcast()
}

// piArgs are pi's flags for this start of session s: sailboat's extension,
// the conversation to go on with, and the model and thinking level.
func piArgs(s store.Session, extension string) []string {
	args := []string{"-e", extension}
	if s.Started && s.AgentTranscript != "" {
		if _, err := os.Stat(s.AgentTranscript); err == nil {
			args = append(args, "--session", s.AgentTranscript)
		}
	}
	if s.Model != "" {
		args = append(args, "--model", s.Model)
	}
	switch s.Effort {
	case "":
	case "auto":
	case "max", "ultra":
		args = append(args, "--thinking", "xhigh")
	default:
		args = append(args, "--thinking", s.Effort)
	}
	return args
}
