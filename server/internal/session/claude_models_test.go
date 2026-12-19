package session

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"remotecl/server/internal/proto"
)

func TestParseClaudeModels(t *testing.T) {
	out := []byte(`{"type":"system"}
{"type":"control_response","response":{"request_id":"models","subtype":"success","response":{"models":[` +
		`{"value":"default","displayName":"Default","resolvedModel":"claude-opus-5-5","supportedEffortLevels":["low"]},` +
		`{"value":"claude-old","displayName":"Old","overflow":true},{"value":""}]}}}
`)
	got, err := parseClaudeModels(out)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0].ResolvedModel != "claude-opus-5-5" || got[0].Efforts[0] != "low" || !got[1].Overflow {
		t.Fatalf("got %+v", got)
	}
	if _, err := parseClaudeModels([]byte("nothing\n")); err == nil {
		t.Fatal("no models should fail")
	}
}

func modelManager(t *testing.T, fetch func(context.Context, string, string) ([]proto.ModelChoice, error)) (*Manager, string) {
	m, _ := histManager(t)
	m.models.fetch = fetch
	bin := filepath.Join(t.TempDir(), "claude")
	if err := os.WriteFile(bin, []byte("x"), 0o755); err != nil {
		t.Fatal(err)
	}
	return m, bin
}

func ids(l []proto.ModelChoice) string {
	s := ""
	for _, x := range l {
		s += x.ID + ","
	}
	return s
}

func TestModelsSharedAndCached(t *testing.T) {
	var calls atomic.Int32
	gate := make(chan struct{})
	m, bin := modelManager(t, func(ctx context.Context, _, _ string) ([]proto.ModelChoice, error) {
		calls.Add(1)
		<-gate
		return []proto.ModelChoice{{ID: "opus"}}, nil
	})
	defer m.closeModels()
	var wg sync.WaitGroup
	for i := 0; i < 5; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if l, err := m.claudeModelList(context.Background(), bin, ""); err != nil || ids(l) != "opus," {
				t.Errorf("got %v %v", l, err)
			}
		}()
	}
	time.Sleep(50 * time.Millisecond)
	close(gate)
	wg.Wait()
	if _, err := m.claudeModelList(context.Background(), bin, ""); err != nil {
		t.Fatal(err)
	}
	if calls.Load() != 1 {
		t.Fatalf("fetched %d times", calls.Load())
	}
	// Another account is another list.
	m.claudeModelList(context.Background(), bin, "other")
	if calls.Load() != 2 {
		t.Fatalf("fetched %d times", calls.Load())
	}
}

func TestModelsOldKeptOnFailure(t *testing.T) {
	var fail atomic.Bool
	var calls atomic.Int32
	m, bin := modelManager(t, func(context.Context, string, string) ([]proto.ModelChoice, error) {
		calls.Add(1)
		if fail.Load() {
			return nil, errors.New("boom")
		}
		return []proto.ModelChoice{{ID: "a"}}, nil
	})
	defer m.closeModels()
	if _, err := m.claudeModelList(context.Background(), bin, ""); err != nil {
		t.Fatal(err)
	}
	// Make the entry old; the old list is given at once, and kept after a failed refresh.
	key := protoAccount("")
	m.models.mu.Lock()
	m.models.entries[key] = modelEntry{At: time.Now().Add(-2 * modelsOld), By: claudeStamp(bin), Models: m.models.entries[key].Models}
	m.models.mu.Unlock()
	fail.Store(true)
	l, err := m.claudeModelList(context.Background(), bin, "")
	if err != nil || ids(l) != "a," {
		t.Fatalf("got %v %v", l, err)
	}
	m.models.wg.Wait()
	if calls.Load() != 2 {
		t.Fatalf("fetched %d times", calls.Load())
	}
	if l, _ := m.claudeModelList(context.Background(), bin, ""); ids(l) != "a," {
		t.Fatalf("old list lost: %v", l)
	}
}

func TestModelsFailureWithoutCacheAndSaved(t *testing.T) {
	var fail atomic.Bool
	fail.Store(true)
	m, bin := modelManager(t, func(context.Context, string, string) ([]proto.ModelChoice, error) {
		if fail.Load() {
			return nil, errors.New("boom")
		}
		return []proto.ModelChoice{{ID: "a"}}, nil
	})
	if _, err := m.claudeModelList(context.Background(), bin, ""); err == nil {
		t.Fatal("want an error")
	}
	fail.Store(false)
	if _, err := m.claudeModelList(context.Background(), bin, ""); err != nil {
		t.Fatal(err)
	}
	m.closeModels()
	// A new manager on the same data dir has the list without asking.
	m2 := &Manager{cfg: m.cfg}
	m2.models.fetch = func(context.Context, string, string) ([]proto.ModelChoice, error) {
		t.Error("asked again")
		return nil, errors.New("no")
	}
	l, err := m2.claudeModelList(context.Background(), bin, "")
	if err != nil || ids(l) != "a," {
		t.Fatalf("got %v %v", l, err)
	}
}

func TestModelsShutdown(t *testing.T) {
	started := make(chan struct{})
	m, bin := modelManager(t, func(ctx context.Context, _, _ string) ([]proto.ModelChoice, error) {
		close(started)
		<-ctx.Done()
		return nil, ctx.Err()
	})
	errc := make(chan error, 1)
	go func() {
		_, err := m.claudeModelList(context.Background(), bin, "")
		errc <- err
	}()
	<-started
	m.closeModels() // cancels and waits
	if err := <-errc; err == nil {
		t.Fatal("want an error")
	}
	if _, err := m.claudeModelList(context.Background(), bin, "x"); err == nil {
		t.Fatal("no fetch after shutdown")
	}
	if _, err := os.Stat(m.modelsFile()); err == nil {
		t.Fatal("written after shutdown")
	}
}

func TestModelsCallerLeavingKeepsFetch(t *testing.T) {
	gate := make(chan struct{})
	m, bin := modelManager(t, func(context.Context, string, string) ([]proto.ModelChoice, error) {
		<-gate
		return []proto.ModelChoice{{ID: "a"}}, nil
	})
	defer m.closeModels()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if _, err := m.claudeModelList(ctx, bin, ""); err == nil {
		t.Fatal("want the caller's timeout")
	}
	close(gate)
	m.models.wg.Wait()
	if l, err := m.claudeModelList(context.Background(), bin, ""); err != nil || ids(l) != "a," {
		t.Fatalf("got %v %v", l, err)
	}
}
