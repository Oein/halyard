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
	path   string
	file   os.FileInfo
	events []proto.Event
	weight int64
}

const transcriptCacheBudget = 96 << 20

func (m *Manager) stoppedTimeline(s store.Session) ([]proto.Event, error) {
	path, parser := transcriptOf(s)
	cache := &m.transcripts
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(path))
	reader := &cache.readers[hash.Sum32()%uint32(len(cache.readers))]
	reader.Lock()
	defer reader.Unlock()

	file, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if events, ok := cache.get(path, file); ok {
		return events, nil
	}

	var events []proto.Event
	cacheable := true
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
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	events, _ = claude.Active(events, "")
	if after, err := os.Stat(path); cacheable && err == nil && sameTranscriptFile(file, after) {
		cache.put(transcriptSnapshot{
			path: path, file: file, events: events,
			weight: file.Size() + int64(len(events))*256,
		})
	}
	return events, nil
}

func sameTranscriptFile(a, b os.FileInfo) bool {
	return a.Size() == b.Size() && a.ModTime().Equal(b.ModTime()) && os.SameFile(a, b)
}

func (c *transcriptCache) get(path string, file os.FileInfo) ([]proto.Event, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for i, entry := range c.entries {
		if entry.path != path {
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
