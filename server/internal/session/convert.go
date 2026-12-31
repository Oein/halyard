package session

import (
	"errors"
	"fmt"
	"log"
	"os"
	"time"

	"github.com/google/uuid"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/convert"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// Convert makes a session of another agent that goes on with session
// p.ID's conversation, in the same folder. The source is only read. The new
// session is not running: resuming it goes on with the converted file.
func (m *Manager) Convert(p proto.SessionConvertParams) (proto.SessionInfo, error) {
	bad := func(msg string) (proto.SessionInfo, error) {
		return proto.SessionInfo{}, &proto.Error{Code: proto.ErrBadRequest, Message: msg}
	}
	src, err := m.store.Session(p.ID)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	from, to := src.Agent, p.Agent
	if from == "" {
		from = agents.Claude
	}
	if !convert.Targets(to) {
		return bad("Claude Code, Codex, Pi로만 변환할 수 있습니다")
	}
	if from == to {
		return bad("같은 에이전트로는 변환할 수 없습니다")
	}
	if from != agents.Claude && !agents.HasTranscript(from) {
		return bad("이 에이전트의 대화는 읽을 수 없습니다")
	}
	a, _ := agents.Find(to)
	installed := a.Path() != ""
	if to == agents.Claude {
		_, err := m.cfg.Claude()
		installed = err == nil
	}
	if !installed {
		return bad(a.Name + "이(가) 서버에 설치되어 있지 않습니다")
	}
	cwd := src.Cwd
	if src.WorktreePath != "" {
		cwd = src.WorktreePath
	}
	if fi, err := os.Stat(cwd); err != nil || !fi.IsDir() {
		return bad("세션의 작업 폴더가 없습니다: " + cwd)
	}
	// A conversation from a container goes on in one; and Docker mode, when
	// on, holds for this new session as for any other.
	docker := src.Docker || m.DockerMode()
	if docker {
		if err := m.checkDocker(src.ProjectID); err != nil {
			return proto.SessionInfo{}, err
		}
	}
	// The branch the conversation is on, as the app shows it.
	events, err := m.eventPage(src.ID, func(evs []proto.Event) []proto.Event { return evs })
	if err != nil {
		return proto.SessionInfo{}, fmt.Errorf("대화를 읽지 못했습니다: %w", err)
	}
	c, err := convert.Read(events)
	if errors.Is(err, convert.ErrEmpty) {
		return bad(err.Error())
	}
	if err != nil {
		return proto.SessionInfo{}, err
	}
	id := uuid.NewString()
	now := time.Now()
	s := store.Session{
		ID: id, ClaudeID: id, ProjectID: src.ProjectID, Cwd: cwd,
		Title: src.Title + " (" + a.Name + ")", TitleSet: true, PermissionMode: src.PermissionMode,
		CreatedAt: now, LastActiveAt: now,
		// Started: there is a conversation to resume.
		Started: true, Docker: docker,
		Worktree: src.Worktree, WorktreePath: src.WorktreePath, WantWorktree: src.Worktree != "",
	}
	if to == agents.Claude {
		s.Account = m.store.DefaultAccount()
		if foreign, _ := m.foreign(); docker && foreign {
			s.Account = ""
		}
	}
	file, err := convert.Write(to, c, convert.Options{Cwd: cwd, Title: s.Title, ID: id, Now: now})
	if err != nil {
		return proto.SessionInfo{}, fmt.Errorf("대화를 변환하지 못했습니다: %w", err)
	}
	if to != agents.Claude {
		s.Agent, s.AgentSession, s.AgentTranscript = to, file.ID, file.Path
	}
	if err := m.store.PutSession(s); err != nil {
		_ = os.Remove(file.Path)
		return proto.SessionInfo{}, err
	}
	log.Printf("session %s: %s conversation converted to %s as session %s (%s)", src.ID, from, to, id, file.Path)
	if s.ProjectID != "" {
		m.n.ProjectsChanged()
	}
	return m.notifyState(id)
}
