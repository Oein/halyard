package session

import (
	"encoding/json"
	"errors"
	"strings"
	"time"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/proto"
)

// SetFast changes speed in the running agent and returns its confirmed state.
func (m *Manager) SetFast(id string, enabled bool) (proto.SessionInfo, error) {
	s, err := m.store.Session(id)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	l := m.get(id)
	if l == nil {
		return proto.SessionInfo{}, ErrStopped
	}
	select {
	case <-l.ready:
	default:
		return proto.SessionInfo{}, errors.New("세션이 시작되는 중입니다")
	}
	switch s.Agent {
	case "", agents.Claude:
		err = l.claudeSetFast(enabled)
	case "codex":
		err = l.codexSetFast(enabled, s.Model)
	default:
		err = errors.New("이 에이전트는 Fast 모드를 지원하지 않습니다")
	}
	if err != nil {
		return proto.SessionInfo{}, err
	}
	return m.notifyState(id)
}

func (l *live) codexSetFast(enabled bool, storedModel string) error {
	model, _ := l.codexCurrent(storedModel)
	tier := codexFastTier(model)
	if tier == "" {
		return errors.New("현재 Codex 모델에서 Fast 모드를 사용할 수 없습니다")
	}
	l.mu.Lock()
	same := l.codexFresh(l.codex) && codexFastOn(l.codex.ServiceTier) == enabled
	l.mu.Unlock()
	if same {
		return nil
	}
	speed := "standard"
	if enabled {
		speed = tier
	}
	return l.codexDrive("/model --speed="+speed, func(st agents.CodexState) bool {
		if enabled {
			return codexFastOn(st.ServiceTier)
		}
		return st.ServiceTier == "" || st.ServiceTier == "default" || st.ServiceTier == "standard"
	}, codexDriveTimeout)
}

func codexFastTier(model string) string {
	if m, ok := agents.FindCodexModel(model); ok {
		for _, tier := range m.ServiceTiers {
			if codexFastOn(tier.ID) {
				return tier.ID
			}
		}
	}
	return ""
}

func codexFastOn(tier string) bool { return tier == "priority" || tier == "fast" }

func (l *live) claudeSetFast(enabled bool) error {
	l.mu.Lock()
	before := l.term.String()
	confirmed := claudeFastStatus(l.status, enabled)
	l.mu.Unlock()
	if confirmed {
		return nil
	}
	if inputHasText(before) {
		return errors.New("터미널 입력창에 쓰던 글이 있습니다. 비운 뒤 다시 시도하세요")
	}
	cmd := "/fast off"
	if enabled {
		cmd = "/fast on"
	}
	if err := l.input(cmd); err != nil {
		return err
	}
	deadline := time.NewTimer(10 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(150 * time.Millisecond)
	defer tick.Stop()
	for {
		l.mu.Lock()
		confirmed = claudeFastStatus(l.status, enabled)
		screen := l.term.String()
		l.mu.Unlock()
		if confirmed {
			return nil
		}
		for _, line := range strings.Split(screen, "\n") {
			line = strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(line), "⏺⎿●•✗↯ "))
			if strings.HasPrefix(line, "Fast mode") && !strings.Contains(before, line) &&
				(strings.Contains(line, "disabled") || strings.Contains(line, "unavailable") ||
					strings.Contains(line, "not available") || strings.Contains(line, "requires")) {
				return errors.New(line)
			}
		}
		select {
		case <-l.procDone():
			return ErrStopped
		case <-deadline.C:
			return errors.New("Claude Code가 Fast 모드 변경을 확인하지 않았습니다. 터미널에서 계정과 모델의 지원 여부를 확인하세요")
		case <-tick.C:
		}
	}
}

func claudeFastStatus(raw json.RawMessage, enabled bool) bool {
	var status struct {
		FastMode *bool `json:"fast_mode"`
	}
	return json.Unmarshal(raw, &status) == nil && status.FastMode != nil && *status.FastMode == enabled
}
