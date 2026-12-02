package session

import (
	"strings"
	"testing"

	"remotecl/server/internal/agents"
)

func TestCodexFastModeConfirmsTier(t *testing.T) {
	m, l, _, tty := newCodexLive(t)
	codexScreen(l, "› ", "  GPT-6.2-Sol default · /w")
	l.codex = agents.CodexState{Model: "gpt-6.2-sol", ServiceTier: "default", SettingsSeq: 1}
	tty.onWrite = func(text string) {
		if text != "\r" {
			return
		}
		l.mu.Lock()
		state := l.codex
		l.mu.Unlock()
		state.ServiceTier = "default"
		writes := tty.got()
		if strings.Contains(writes[len(writes)-2], "--speed=priority") {
			state.ServiceTier = "priority"
		}
		state.SettingsSeq++
		l.storeCodexState(state)
	}
	for _, speed := range []struct {
		on      bool
		command string
	}{
		{true, "/model --speed=priority"},
		{false, "/model --speed=standard"},
	} {
		info, err := m.SetFast("c1", speed.on)
		if err != nil || !info.FastAvailable || info.FastMode != speed.on {
			t.Fatalf("set fast %v: %+v, %v", speed.on, info, err)
		}
		writes := tty.got()
		if !strings.Contains(writes[len(writes)-2], speed.command) {
			t.Fatalf("writes %q", writes)
		}
	}
	if _, err := m.SetFast("c1", false); err != nil || len(tty.got()) != 4 {
		t.Fatalf("same state was not a no-op: %v, %q", err, tty.got())
	}
}

func TestClaudeFastStatusNeedsAnExplicitValue(t *testing.T) {
	if !claudeFastStatus([]byte(`{"fast_mode":true}`), true) ||
		!claudeFastStatus([]byte(`{"fast_mode":false}`), false) ||
		claudeFastStatus([]byte(`{}`), false) {
		t.Fatal("incorrect fast mode status")
	}
}
