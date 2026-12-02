package session

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

func TestStoppedTranscriptPages(t *testing.T) {
	m, _, _ := newCodexWatchLive(t, "")
	delete(m.lives, "c1")
	t.Setenv("CLAUDE_CONFIG_DIR", t.TempDir())
	path := filepath.Join(t.TempDir(), "rollout-test.jsonl")
	var history bytes.Buffer
	for i := 1; i <= 1000; i++ {
		fmt.Fprintf(&history, "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"Message %d\"}]}}\n", i)
	}
	if err := os.WriteFile(path, history.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := m.store.UpdateSession("c1", func(s *store.Session) {
		s.AgentTranscript, s.Started = path, true
	}); err != nil {
		t.Fatal(err)
	}

	if got := m.List(proto.SessionListParams{}); len(got) != 1 || len(m.transcripts.entries) != 0 {
		t.Fatalf("listing should skip transcript parsing, got %+v", got)
	}
	if _, err := m.SubscriptionInfo("c1"); err != nil || len(m.transcripts.entries) != 0 {
		t.Fatalf("subscription metadata should skip transcript parsing: %v", err)
	}
	recent, err := m.Events("c1", 0, 300)
	if err != nil || len(recent) != 300 || recent[0].Seq != 701 || recent[299].Text != "Message 1000" {
		t.Fatalf("recent page: length %d, error %v", len(recent), err)
	}
	cached := &m.transcripts.entries[0].events[0]
	older, err := m.EventsBefore("c1", recent[0].Seq, 200)
	if err != nil || len(older) != 200 || older[0].Seq != 501 || older[199].Seq != 700 || &m.transcripts.entries[0].events[0] != cached {
		t.Fatalf("older page didn't reuse the timeline: length %d, error %v", len(older), err)
	}

	if err := os.WriteFile(path, []byte("{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"Replacement\"}]}}\n"), 0600); err != nil {
		t.Fatal(err)
	}
	recent, err = m.Events("c1", 0, 300)
	if err != nil || len(recent) != 1 || recent[0].Text != "Replacement" {
		t.Fatalf("cache wasn't invalidated: %+v, %v", recent, err)
	}
}
