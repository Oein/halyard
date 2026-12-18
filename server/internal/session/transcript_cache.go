package session

import (
	"errors"
	"hash/fnv"
	"os"
	"sync"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// Keep pages of a stopped transcript reusable without retaining an
// unbounded number of histories. A file change invalidates the snapshot.
type transcriptCache struct {
	readers [16]sync.Mutex
	mu      sync.Mutex
	entries []transcriptSnapshot // most recently used first
	weight  int64
}

type transcriptSnapshot struct {
	key    string
	file   os.FileInfo
	events []proto.Event
	weight int64
}

const transcriptCacheBudget = 96 << 20

func (m *Manager) stoppedTimeline(s store.Session) ([]proto.Event, error) {
	path, parser := transcriptOf(s)
	events, err := m.transcripts.read(path, path, func() (events []proto.Event, cacheable bool, err error) {
		cacheable = true
		if s.Agent == "codex" {
			// A rewind segment also depends on its base files. Those can
			// change independently of the segment's identity and mtime.
			if meta, ok := agents.ReadCodexMeta(path); ok && meta.HistoryBase != nil {
				cacheable = false
			}
			events, _, err = agents.ReadCodexAll(path)
		} else {
			events, err = claude.ReadAllWith(path, parser())
		}
		events, _ = claude.Active(events, "")
		return events, cacheable, err
	})
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	return events, err
}

// readAgent parses a subagent's transcript. Subagents' have keys of their
// own: they are kept as parsed, before claude.Active.
func (m *Manager) readAgent(path string) ([]proto.Event, error) {
	return m.transcripts.read("agent:"+path, path, func() ([]proto.Event, bool, error) {
		events, err := claude.ReadAll(path)
		return events, true, err
	})
}

// readCodexAgent is readAgent for a Codex subagent's rollout.
func (m *Manager) readCodexAgent(path string, meta agents.CodexMeta) ([]proto.Event, error) {
	return m.transcripts.read("agent:"+path, path, func() ([]proto.Event, bool, error) {
		events, err := agents.ReadCodexChild(path, meta)
		return events, meta.HistoryBase == nil, err
	})
}

// read returns what parse made of the file at path, kept under key until
// the file changes. The events are shared: not to be changed.
func (c *transcriptCache) read(key, path string, parse func() (events []proto.Event, cacheable bool, err error)) ([]proto.Event, error) {
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(path))
	reader := &c.readers[hash.Sum32()%uint32(len(c.readers))]
	reader.Lock()
	defer reader.Unlock()

	file, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if events, ok := c.get(key, file); ok {
		return events, nil
	}
	events, cacheable, err := parse()
	if err != nil {
		return nil, err
	}
	if after, err := os.Stat(path); cacheable && err == nil && sameTranscriptFile(file, after) {
		c.put(transcriptSnapshot{
			key: key, file: file, events: events,
			weight: file.Size() + int64(len(events))*256,
		})
	}
	return events, nil
}

func sameTranscriptFile(a, b os.FileInfo) bool {
	return a.Size() == b.Size() && a.ModTime().Equal(b.ModTime()) && os.SameFile(a, b)
}

func (c *transcriptCache) get(key string, file os.FileInfo) ([]proto.Event, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for i, entry := range c.entries {
		if entry.key != key {
			continue
		}
		if !sameTranscriptFile(entry.file, file) {
			c.weight -= entry.weight
			copy(c.entries[i:], c.entries[i+1:])
			c.entries[len(c.entries)-1] = transcriptSnapshot{}
			c.entries = c.entries[:len(c.entries)-1]
			return nil, false
		}
		copy(c.entries[1:], c.entries[:i])
		c.entries[0] = entry
		return entry.events, true
	}
	return nil, false
}

func (c *transcriptCache) put(entry transcriptSnapshot) {
	c.mu.Lock()
	defer c.mu.Unlock()
	// A single very large session can still benefit from paging. It
	// occupies the cache alone until a different session is read.
	for len(c.entries) > 0 && (c.weight+entry.weight > transcriptCacheBudget || len(c.entries) >= 8) {
		i := len(c.entries) - 1
		c.weight -= c.entries[i].weight
		c.entries[i] = transcriptSnapshot{}
		c.entries = c.entries[:i]
	}
	c.entries = append(c.entries, transcriptSnapshot{})
	copy(c.entries[1:], c.entries)
	c.entries[0] = entry
	c.weight += entry.weight
}
