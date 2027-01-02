package store

import (
	"sort"
	"time"

	"remotecl/server/internal/proto"
)

// Account is a Claude login on this machine. The login itself is Claude
// Code's and is not here: only what tells the accounts apart.
type Account struct {
	ID    string `json:"id"`
	Label string `json:"label,omitempty"`
	// Badge is what marks the account on its icon (proto.AccountInfo).
	Badge      string `json:"badge,omitempty"`
	BadgeColor string `json:"badgeColor,omitempty"`
	// As Claude Code last reported them, to show once the login has ended.
	Email     string    `json:"email,omitempty"`
	Org       string    `json:"org,omitempty"`
	OrgID     string    `json:"orgId,omitempty"`
	Plan      string    `json:"plan,omitempty"`
	CreatedAt time.Time `json:"createdAt"`
	// Disabled keeps the account out of use and sight in the app; its login
	// is untouched. The machine's own can be disabled too.
	Disabled bool `json:"disabled,omitempty"`
}

// Accounts are the accounts added, oldest first. The machine's own
// (proto.MainAccount) always exists and is not among them.
func (s *Store) Accounts() []Account {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Account, 0, len(s.st.Accounts))
	for id, a := range s.st.Accounts {
		if id != proto.MainAccount {
			out = append(out, *a)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt.Before(out[j].CreatedAt) })
	return out
}

// Account finds an account; the machine's own is always there.
func (s *Store) Account(id string) (Account, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if a, ok := s.st.Accounts[id]; ok {
		return *a, true
	}
	return Account{ID: id}, id == proto.MainAccount
}

func (s *Store) PutAccount(a Account) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.st.Accounts == nil {
		s.st.Accounts = map[string]*Account{}
	}
	s.st.Accounts[a.ID] = &a
	return s.saveLocked()
}

// UpdateAccount applies fn to an account that is still there, saving only
// when it changed something.
func (s *Store) UpdateAccount(id string, fn func(*Account)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	a := Account{ID: id}
	if have, ok := s.st.Accounts[id]; ok {
		a = *have
	} else if id != proto.MainAccount {
		return ErrNotFound
	}
	before := a
	if fn(&a); a == before {
		return nil
	}
	if s.st.Accounts == nil {
		s.st.Accounts = map[string]*Account{}
	}
	s.st.Accounts[id] = &a
	return s.saveLocked()
}

// DeleteAccount forgets an account. Its sessions go to the default
// account, which is the machine's own if it was this one. It returns the
// ids of those sessions.
func (s *Store) DeleteAccount(id string) ([]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.st.Accounts[id]; !ok || id == proto.MainAccount {
		return nil, ErrNotFound
	}
	delete(s.st.Accounts, id)
	if s.st.DefaultAccount == id {
		s.st.DefaultAccount = s.enabledAccountLocked(id)
	}
	var moved []string
	for _, x := range s.st.Sessions {
		if x.Account == id {
			x.Account = s.st.DefaultAccount
			moved = append(moved, x.ID)
		}
	}
	return moved, s.saveLocked()
}

// DefaultAccount is the account new sessions run on, as Session.Account
// has it: "" for the machine's own.
func (s *Store) DefaultAccount() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.st.DefaultAccount
}

// SetDefaultAccount sets it; id is "" for the machine's own.
func (s *Store) SetDefaultAccount(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.st.Accounts[id]; !ok && id != "" {
		return ErrNotFound
	}
	s.st.DefaultAccount = id
	return s.saveLocked()
}

// enabledAccountLocked is an account (as Session.Account has it) that is not
// disabled, other than the added one except: the machine's own first, then
// the oldest. "" when it is the machine's own, or when none is.
func (s *Store) enabledAccountLocked(except string) string {
	if main := s.st.Accounts[proto.MainAccount]; main == nil || !main.Disabled {
		return ""
	}
	var best *Account
	for id, a := range s.st.Accounts {
		if id == proto.MainAccount || id == except || a.Disabled {
			continue
		}
		if best == nil || a.CreatedAt.Before(best.CreatedAt) {
			best = a
		}
	}
	if best != nil {
		return best.ID
	}
	return ""
}
