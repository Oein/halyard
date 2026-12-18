package store

import (
	"path/filepath"
	"testing"
	"time"

	"remotecl/server/internal/proto"
)

func TestAccountDisabled(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.json")
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	for i, id := range []string{"aa", "bb"} {
		if err := s.PutAccount(Account{ID: id, CreatedAt: now.Add(time.Duration(i) * time.Second)}); err != nil {
			t.Fatal(err)
		}
	}
	// The machine's own can be disabled, and is remembered.
	if err := s.UpdateAccount(proto.MainAccount, func(a *Account) { a.Disabled = true }); err != nil {
		t.Fatal(err)
	}
	if err := s.SetDefaultAccount("aa"); err != nil {
		t.Fatal(err)
	}
	s, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if a, ok := s.Account(proto.MainAccount); !ok || !a.Disabled {
		t.Fatalf("main %+v", a)
	}
	// Removing the default does not leave it on the disabled main.
	if _, err := s.DeleteAccount("aa"); err != nil {
		t.Fatal(err)
	}
	if got := s.DefaultAccount(); got != "bb" {
		t.Fatalf("default %q", got)
	}
}
