package session

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"remotecl/server/internal/agents"
	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
)

// The Claude accounts: the machine's own login, and others added from the
// app, each with a config dir under cfg.AccountsDir (claude/account.go).
// An account is chosen when a session's claude starts and stays with that
// process, so choosing another never touches what runs.

// AccountsNotifier is a Notifier that also tells the owner's apps about
// the accounts.
type AccountsNotifier interface {
	AccountsChanged(list proto.AccountList)
}

type accounts struct {
	// removing are the accounts being removed: nothing starts on them.
	// Guarded by Manager.mu, with lives.
	removing map[string]bool

	// files is held for writing while an account's folder is deleted, and
	// for reading by whatever runs claude in one outside a session.
	files sync.RWMutex

	// choose is held while the accounts in use are changed: so one stays.
	choose sync.Mutex

	// starting is held while a login starts, so there is one at a time.
	starting sync.Mutex

	mu     sync.Mutex
	status map[string]accountStatus // by id, proto.MainAccount included
	login  *accountLogin
}

type accountStatus struct {
	state   string
	method  string
	expires time.Time
	at      time.Time
}

// accountLogin is a login waiting for its code.
type accountLogin struct {
	proto.AccountLogin
	label string
	dir   string // of the account; "": the machine's own
	run   *claude.Login
	busy  bool // the code is being tried
	timer *time.Timer
}

// account is the id of the account it is for, a new one's included.
func (l *accountLogin) account() string {
	if l.dir == "" {
		return proto.MainAccount
	}
	return filepath.Base(l.dir)
}

const (
	loginTTL = 10 * time.Minute
	// statusEvery is how long what claude said of a login is taken as read.
	statusEvery = 5 * time.Minute
	// loginMarker, in an account's folder, says its first login has not
	// succeeded: the folder is nobody's if sailboat was stopped meanwhile.
	loginMarker = ".sailboat-login"
)

func conflict(format string, a ...any) error {
	return &proto.Error{Code: proto.ErrConflict, Message: fmt.Sprintf(format, a...)}
}

var (
	errAccountGone     = conflict("이 세션의 Claude 계정이 제거되었습니다. 세션에서 다른 계정을 고르세요")
	errAccountRemoving = conflict("이 계정은 제거하는 중입니다")
	errNoAccount       = &proto.Error{Code: proto.ErrNotFound, Message: "Claude 계정을 찾을 수 없습니다"}
	errNoLogin         = &proto.Error{Code: proto.ErrNotFound, Message: "진행 중인 로그인이 없습니다. 시간이 지났다면 처음부터 다시 시작하세요"}
	errSignedOut       = conflict("이 계정은 로그인이 끝났습니다. 다시 로그인한 뒤에 쓸 수 있습니다")
	errDisabled        = conflict("이 계정은 사용 안 함으로 되어 있습니다. 다시 사용으로 바꾼 뒤에 고르세요")
	errLastAccount     = conflict("사용 중인 계정이 하나뿐이라 사용 안 함으로 바꿀 수 없습니다")
	errDockerDisabled  = errors.New("이 세션의 계정은 사용 안 함이고, 이 서버의 Docker 세션은 서버 기본 계정으로만 실행할 수 있습니다. 서버 기본 계정을 다시 사용으로 바꾸세요")
)

// storeAccount is id as store.Session.Account has it.
func storeAccount(id string) string {
	if id == proto.MainAccount {
		return ""
	}
	return id
}

func protoAccount(account string) string {
	if account == "" {
		return proto.MainAccount
	}
	return account
}

// accountDir is the config dir of an account; "" for the machine's own.
func (m *Manager) accountDir(account string) string {
	if storeAccount(account) == "" {
		return ""
	}
	return filepath.Join(m.cfg.AccountsDir(), account)
}

// accountDirs are the config dirs of the accounts added.
func (m *Manager) accountDirs() []string {
	var out []string
	for _, a := range m.store.Accounts() {
		out = append(out, m.accountDir(a.ID))
	}
	return out
}

// newSessionAccount is the account (as the store has it) a new session
// runs on when asked for id ("": the default).
func (m *Manager) newSessionAccount(id string) (string, error) {
	if id == "" {
		return m.store.DefaultAccount(), nil
	}
	a, ok := m.store.Account(id)
	if !ok {
		return "", errNoAccount
	}
	if a.Disabled {
		return "", errDisabled
	}
	return storeAccount(id), nil
}

// accountStays reports whether sessions may start on account.
func (m *Manager) accountStays(account string) bool {
	_, ok := m.store.Account(protoAccount(account))
	return ok
}

// enabledAccount is the account session s runs on: its own, or the default
// one when its own is disabled, which is also stored then. Nothing changes
// for a session already running, which does not come here, nor for one of
// another agent.
func (m *Manager) enabledAccount(s store.Session) (store.Session, error) {
	if s.Agent != "" && s.Agent != agents.Claude {
		return s, nil
	}
	if a, _ := m.store.Account(protoAccount(s.Account)); !a.Disabled {
		return s, nil
	}
	to := m.store.DefaultAccount()
	if foreign, _ := m.foreign(); s.Docker && foreign && to != "" {
		return s, errDockerDisabled
	}
	u, err := m.store.UpdateSession(s.ID, func(x *store.Session) { x.Account = to })
	if err != nil {
		return s, ErrNotFound
	}
	log.Printf("session %s: claude account %s is disabled, now on %s", s.ID, protoAccount(s.Account), protoAccount(to))
	return u, nil
}

// readyAccount gets the account of session s ready for claude to start on,
// and returns its config dir.
func (m *Manager) readyAccount(s store.Session) (string, error) {
	if s.Account == "" {
		return "", nil
	}
	if !m.accountStays(s.Account) {
		return "", errAccountGone
	}
	if foreign, _ := m.foreign(); s.Docker && foreign {
		return "", errors.New("이 서버의 Docker 세션은 서버 기본 계정으로만 실행할 수 있습니다")
	}
	m.accounts.files.RLock()
	defer m.accounts.files.RUnlock()
	dir := m.accountDir(s.Account)
	if _, err := os.Stat(dir); err != nil {
		return "", conflict("이 세션의 Claude 계정 폴더가 서버에 없습니다. 계정을 제거하고 다시 추가하거나 다른 계정을 고르세요")
	}
	if err := claude.LinkAccount(dir); err != nil {
		return "", fmt.Errorf("claude account: %w", err)
	}
	if err := claude.SyncAccountConfig(dir, ""); err != nil {
		// Claude asks its questions again at worst.
		log.Printf("session %s: claude account %s: %v", s.ID, s.Account, err)
	}
	return dir, nil
}

// Accounts lists the accounts, asking claude about the ones it has not
// been asked about lately (all of them with refresh).
func (m *Manager) Accounts(ctx context.Context, refresh bool) proto.AccountList {
	var wg sync.WaitGroup
	for _, id := range m.accountIDs() {
		m.accounts.mu.Lock()
		old := time.Since(m.accounts.status[id].at) > statusEvery
		m.accounts.mu.Unlock()
		if refresh || old {
			wg.Add(1)
			go func() {
				defer wg.Done()
				m.checkAccount(ctx, id)
			}()
		}
	}
	wg.Wait()
	return m.accountList()
}

func (m *Manager) accountIDs() []string {
	ids := []string{proto.MainAccount}
	for _, a := range m.store.Accounts() {
		ids = append(ids, a.ID)
	}
	return ids
}

// checkAccount asks claude about an account's login, and reports whether
// its state changed.
func (m *Manager) checkAccount(ctx context.Context, id string) bool {
	m.accounts.files.RLock()
	defer m.accounts.files.RUnlock()
	if _, ok := m.store.Account(id); !ok {
		return false // removed meanwhile
	}
	s := m.readStatus(ctx, m.accountDir(id))
	now := accountStatus{state: proto.AccountUnknown, at: time.Now()}
	if s != nil {
		now.state = proto.AccountSignedOut
		if s.LoggedIn {
			now.state, now.expires = proto.AccountOK, s.ExpiresAt
			if s.AuthMethod != "claude.ai" {
				now.method = s.AuthMethod
			}
			if err := m.store.UpdateAccount(id, func(a *store.Account) {
				a.Email, a.OrgID, a.Org, a.Plan = s.Email, s.OrgID, s.Org, s.Plan
			}); err != nil {
				log.Printf("claude account %s: %v", id, err)
			}
		}
	}
	m.accounts.mu.Lock()
	defer m.accounts.mu.Unlock()
	if m.accounts.status == nil {
		m.accounts.status = map[string]accountStatus{}
	}
	old := m.accounts.status[id]
	m.accounts.status[id] = now
	return old.state != now.state
}

// readStatus is nil when claude could not say.
func (m *Manager) readStatus(ctx context.Context, dir string) *claude.AuthStatus {
	path, err := m.cfg.Claude()
	if err != nil {
		return nil
	}
	s, err := claude.ReadAuthStatus(ctx, path, dir)
	if err != nil {
		log.Printf("claude account: %v", err)
		return nil
	}
	return &s
}

// recheckAccount looks at an account again after a turn on it failed.
func (m *Manager) recheckAccount(account string) {
	if m.checkAccount(context.Background(), protoAccount(account)) {
		m.accountsChanged()
	}
}

func (m *Manager) accountInfo(id string) proto.AccountInfo {
	a, _ := m.store.Account(id)
	info := proto.AccountInfo{
		ID: id, Label: a.Label, Badge: a.Badge, BadgeColor: a.BadgeColor, Email: a.Email, Org: a.Org, Plan: a.Plan,
		State: proto.AccountUnknown, Disabled: a.Disabled,
	}
	m.accounts.mu.Lock()
	s := m.accounts.status[id]
	m.accounts.mu.Unlock()
	if s.state != "" {
		info.State, info.AuthMethod = s.state, s.method
	}
	if !s.expires.IsZero() {
		info.ExpiresAt = &s.expires
		if s.expires.Before(time.Now()) {
			info.State = proto.AccountSignedOut
		}
	}
	m.usage.mu.Lock()
	u, ok := m.usage.byAgent[claudeUsageKey(storeAccount(id))]
	m.usage.mu.Unlock()
	if ok {
		info.Usage, info.UsageAt = u.Windows, &u.UpdatedAt
	}
	info.UsageError = m.claudeUsageError(storeAccount(id))
	return info
}

func (m *Manager) accountList() proto.AccountList {
	list := proto.AccountList{Default: protoAccount(m.store.DefaultAccount())}
	for _, id := range m.accountIDs() {
		list.Accounts = append(list.Accounts, m.accountInfo(id))
	}
	m.accounts.mu.Lock()
	if l := m.accounts.login; l != nil {
		login := l.AccountLogin
		list.Login = &login
	}
	m.accounts.mu.Unlock()
	return list
}

func (m *Manager) accountsChanged() {
	if n, ok := m.n.(AccountsNotifier); ok {
		n.AccountsChanged(m.accountList())
	}
}

// accountLabel checks a label its user typed.
func accountLabel(s string) (string, error) {
	s = strings.TrimSpace(s)
	if utf8.RuneCountInString(s) > 60 || strings.ContainsFunc(s, unicode.IsControl) {
		return "", errors.New("계정 이름은 60자까지, 한 줄로 적어 주세요")
	}
	return s, nil
}

// accountBadge checks a badge its user chose: nothing, up to two
// characters as a person counts them, or icon:<name>.
func accountBadge(s string) (string, error) {
	s = strings.TrimSpace(s)
	if name, ok := strings.CutPrefix(s, "icon:"); ok {
		if name == "" || len(name) > 24 || strings.ContainsFunc(name, func(r rune) bool {
			return !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_')
		}) {
			return "", errors.New("아이콘 이름이 올바르지 않습니다")
		}
		return s, nil
	}
	if len(s) > 64 || strings.ContainsFunc(s, func(r rune) bool { return unicode.IsControl(r) || unicode.IsSpace(r) && r != ' ' }) ||
		visibleChars(s) > 2 {
		return "", errors.New("표시는 두 글자까지, 한 줄로 적어 주세요")
	}
	return s, nil
}

// visibleChars counts the characters of s as a person sees them: marks,
// variation selectors, skin tones and the parts joined by a zero width
// joiner go with the character before, and two regional indicators are
// one flag.
func visibleChars(s string) int {
	n, joined, flag := 0, false, false
	for _, r := range s {
		switch {
		case joined:
			joined = false
		case r == 0x200D:
			joined = true
		case unicode.IsMark(r) || r >= 0x1F3FB && r <= 0x1F3FF || r >= 0xE0020 && r <= 0xE007F:
		case r >= 0x1F1E6 && r <= 0x1F1FF:
			if flag = !flag; flag {
				n++
			}
		default:
			n, flag = n+1, false
		}
	}
	return n
}

// StartLogin starts a login of a new account, or of p.Account again. It
// takes the place of one that was under way.
func (m *Manager) StartLogin(p proto.AccountLoginParams) (proto.AccountLogin, error) {
	label, err := accountLabel(p.Label)
	if err != nil {
		return proto.AccountLogin{}, err
	}
	path, err := m.cfg.Claude()
	if err != nil {
		return proto.AccountLogin{}, errors.New("서버에 Claude Code가 설치되어 있지 않습니다")
	}
	m.accounts.starting.Lock()
	defer m.accounts.starting.Unlock()
	m.cancelLogin("")
	m.accounts.mu.Lock()
	busy := m.accounts.login != nil
	m.accounts.mu.Unlock()
	if busy {
		return proto.AccountLogin{}, conflict("다른 로그인의 코드를 확인하고 있습니다. 잠시 뒤에 다시 시도하세요")
	}

	l := &accountLogin{label: label}
	email := ""
	if p.Account != "" {
		a, ok := m.store.Account(p.Account)
		if !ok {
			return proto.AccountLogin{}, errNoAccount
		}
		l.Account, l.dir, email = p.Account, m.accountDir(p.Account), a.Email
	} else {
		if why := claude.AccountsProblem(); why != "" {
			return proto.AccountLogin{}, errors.New(why)
		}
		l.dir = m.accountDir(randHex(8))
		if err := os.MkdirAll(l.dir, 0o700); err != nil {
			return proto.AccountLogin{}, err
		}
		err := os.WriteFile(filepath.Join(l.dir, loginMarker), nil, 0o600)
		if err == nil {
			err = claude.LinkAccount(l.dir)
		}
		if err == nil {
			err = claude.SyncAccountConfig(l.dir, "")
		}
		if err != nil {
			m.dropLogin(l)
			return proto.AccountLogin{}, err
		}
	}
	if l.run, err = claude.StartLogin(path, l.dir, email); err != nil {
		m.dropLogin(l)
		return proto.AccountLogin{}, err
	}
	l.ID, l.URL, l.Expires = randHex(8), l.run.URL, time.Now().Add(loginTTL)
	l.timer = time.AfterFunc(loginTTL, func() { m.cancelLogin(l.ID) })
	m.accounts.mu.Lock()
	m.accounts.login = l
	m.accounts.mu.Unlock()
	go func() {
		// claude gave up by itself.
		<-l.run.Done()
		m.accounts.mu.Lock()
		busy := l.busy
		m.accounts.mu.Unlock()
		if !busy {
			m.cancelLogin(l.ID)
		}
	}()
	log.Printf("claude account %s: login started", l.account())
	m.accountsChanged()
	return l.AccountLogin, nil
}

// takeLogin takes the login under way off, if it is id ("": any) and its
// code is not being tried.
func (m *Manager) takeLogin(id string) *accountLogin {
	m.accounts.mu.Lock()
	defer m.accounts.mu.Unlock()
	l := m.accounts.login
	if l == nil || (id != "" && l.ID != id) || l.busy {
		return nil
	}
	m.accounts.login = nil
	return l
}

// cancelLogin gives up the login id ("": any).
func (m *Manager) cancelLogin(id string) bool {
	l := m.takeLogin(id)
	if l == nil {
		return false
	}
	m.dropLogin(l)
	m.accountsChanged()
	return true
}

// CancelLogin gives up a login its user no longer wants.
func (m *Manager) CancelLogin(id string) error {
	if id == "" || !m.cancelLogin(id) {
		return errNoLogin
	}
	return nil
}

// dropLogin ends a login's claude and deletes the folder of an account
// that never came to be. One logging in again keeps what it had.
func (m *Manager) dropLogin(l *accountLogin) {
	if l.timer != nil {
		l.timer.Stop()
	}
	if l.run != nil {
		l.run.Cancel()
	}
	if l.Account == "" {
		if err := os.RemoveAll(l.dir); err != nil {
			log.Printf("claude account %s: %v", l.account(), err)
		}
	}
}

// FinishLogin gives the login id the code its user got, and returns the
// account it is now.
func (m *Manager) FinishLogin(ctx context.Context, id, code string) (proto.AccountInfo, error) {
	m.accounts.mu.Lock()
	l := m.accounts.login
	if l == nil || l.ID != id {
		m.accounts.mu.Unlock()
		return proto.AccountInfo{}, errNoLogin
	}
	if l.busy {
		m.accounts.mu.Unlock()
		return proto.AccountInfo{}, conflict("이미 코드를 확인하고 있습니다")
	}
	l.busy = true
	m.accounts.mu.Unlock()

	err := l.run.Finish(code)
	if errors.Is(err, claude.ErrLoginCode) {
		m.accounts.mu.Lock()
		l.busy = false
		m.accounts.mu.Unlock()
		return proto.AccountInfo{}, errors.New("로그인 코드가 아닙니다. 로그인한 페이지에 나온 코드를 그대로 붙여 넣으세요")
	}
	if err != nil {
		err = fmt.Errorf("로그인하지 못했습니다: %w", err)
	} else if l.Account == "" {
		err = m.addAccount(l)
	}
	m.accounts.mu.Lock()
	l.busy = false
	m.accounts.login = nil
	m.accounts.mu.Unlock()
	if err != nil {
		m.dropLogin(l)
		m.accountsChanged()
		log.Printf("claude account %s: login failed", l.account())
		return proto.AccountInfo{}, err
	}
	l.timer.Stop()
	m.checkAccount(ctx, l.account())
	log.Printf("claude account %s: logged in", l.account())
	if m.store.ClaudeUsageAuto() {
		go m.refreshClaudeUsage(storeAccount(l.account()))
	}
	m.accountsChanged()
	return m.accountInfo(l.account()), nil
}

// addAccount keeps the account a login has just made, unless the server
// has it already. Then its folder goes (dropLogin) without logging out,
// which might reach the login there is.
func (m *Manager) addAccount(l *accountLogin) error {
	m.Accounts(context.Background(), false) // the others' emails, to compare
	a := store.Account{ID: l.account(), Label: l.label, CreatedAt: time.Now()}
	if s := m.readStatus(context.Background(), l.dir); s != nil {
		if !s.LoggedIn {
			return errors.New("로그인은 끝났지만 Claude Code가 이 계정을 쓰지 못합니다")
		}
		a.Email, a.OrgID, a.Org, a.Plan = s.Email, s.OrgID, s.Org, s.Plan
	}
	for _, id := range m.accountIDs() {
		have, _ := m.store.Account(id)
		if a.Email != "" && strings.EqualFold(have.Email, a.Email) && have.OrgID == a.OrgID {
			name := have.Label
			if name == "" {
				name = have.Email
			}
			if have.Disabled {
				return conflict("이미 있는 계정입니다(%s). 사용 안 함으로 되어 있으니 설정에서 다시 사용으로 바꾸세요", name)
			}
			return conflict("이미 있는 계정입니다(%s). 그 계정의 로그인이 끝났다면 목록에서 다시 로그인하세요", name)
		}
	}
	if err := os.Remove(filepath.Join(l.dir, loginMarker)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return m.store.PutAccount(a)
}

// cleanAccounts deletes the folders of logins a stopped sailboat left
// unfinished.
func (m *Manager) cleanAccounts() {
	m.accounts.starting.Lock()
	defer m.accounts.starting.Unlock()
	markers, _ := filepath.Glob(filepath.Join(m.cfg.AccountsDir(), "*", loginMarker))
	for _, path := range markers {
		dir := filepath.Dir(path)
		m.accounts.mu.Lock()
		l := m.accounts.login
		m.accounts.mu.Unlock()
		if l != nil && l.dir == dir {
			continue
		}
		if err := os.RemoveAll(dir); err != nil {
			log.Printf("claude accounts: %v", err)
		}
	}
}

// RenameAccount sets an account's label; an empty one shows its email.
func (m *Manager) RenameAccount(id, label string) (proto.AccountInfo, error) {
	label, err := accountLabel(label)
	if err != nil {
		return proto.AccountInfo{}, err
	}
	if err := m.store.UpdateAccount(id, func(a *store.Account) { a.Label = label }); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			err = errNoAccount
		}
		return proto.AccountInfo{}, err
	}
	m.accountsChanged()
	return m.accountInfo(id), nil
}

var badgeColorValue = regexp.MustCompile(`^(#[0-9a-f]{6})?$`)

// SetAccountBadge sets what marks an account on its icon; empty: none. A
// nil color leaves the badge's background as it is.
func (m *Manager) SetAccountBadge(id, badge string, color *string) (proto.AccountInfo, error) {
	badge, err := accountBadge(badge)
	if err != nil {
		return proto.AccountInfo{}, err
	}
	if color != nil {
		c := strings.ToLower(*color)
		if !badgeColorValue.MatchString(c) {
			return proto.AccountInfo{}, errors.New("색은 #RRGGBB 형식이어야 합니다")
		}
		color = &c
	}
	if err := m.store.UpdateAccount(id, func(a *store.Account) {
		a.Badge = badge
		if color != nil {
			a.BadgeColor = *color
		}
	}); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			err = errNoAccount
		}
		return proto.AccountInfo{}, err
	}
	m.accountsChanged()
	return m.accountInfo(id), nil
}

// usableAccount refuses accounts that are gone or logged out.
func (m *Manager) usableAccount(ctx context.Context, id string) error {
	a, ok := m.store.Account(id)
	if !ok {
		return errNoAccount
	}
	if a.Disabled {
		return errDisabled
	}
	if m.checkAccount(ctx, id) {
		m.accountsChanged()
	}
	if m.accountInfo(id).State == proto.AccountSignedOut {
		return errSignedOut
	}
	return nil
}

// SetDefaultAccount has new sessions run on account id. The ones there are
// stay on theirs.
func (m *Manager) SetDefaultAccount(ctx context.Context, id string) (proto.AccountList, error) {
	m.accounts.choose.Lock()
	defer m.accounts.choose.Unlock()
	if err := m.usableAccount(ctx, id); err != nil {
		return proto.AccountList{}, err
	}
	if err := m.store.SetDefaultAccount(storeAccount(id)); err != nil {
		return proto.AccountList{}, errNoAccount
	}
	m.accountsChanged()
	m.n.UsageChanged(m.usageList())
	return m.accountList(), nil
}

// SetAccountDisabled turns an account off, or on again as it was. One in
// use always stays, and the default one is replaced by another that can be
// used. Sessions running on it go on; they move when started again.
func (m *Manager) SetAccountDisabled(ctx context.Context, id string, disabled bool) (proto.AccountList, error) {
	m.accounts.choose.Lock()
	defer m.accounts.choose.Unlock()
	a, ok := m.store.Account(id)
	if !ok {
		return proto.AccountList{}, errNoAccount
	}
	if a.Disabled == disabled {
		return m.accountList(), nil
	}
	moved := false
	if disabled {
		var others []string
		for _, o := range m.accountIDs() {
			if b, _ := m.store.Account(o); o != id && !b.Disabled {
				others = append(others, o)
			}
		}
		if len(others) == 0 {
			return proto.AccountList{}, errLastAccount
		}
		if storeAccount(id) == m.store.DefaultAccount() {
			next := ""
			for _, o := range others {
				if m.usableAccount(ctx, o) == nil {
					next = o
					break
				}
			}
			if next == "" {
				return proto.AccountList{}, conflict("이 계정이 기본 계정인데, 넘겨받을 수 있는 다른 계정이 없습니다. 다른 계정에 로그인한 뒤에 사용 안 함으로 바꾸세요")
			}
			if err := m.store.SetDefaultAccount(storeAccount(next)); err != nil {
				return proto.AccountList{}, errNoAccount
			}
			moved = true
		}
	}
	if err := m.store.UpdateAccount(id, func(a *store.Account) { a.Disabled = disabled }); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			err = errNoAccount
		}
		return proto.AccountList{}, err
	}
	log.Printf("claude account %s: disabled=%t", id, disabled)
	m.accountsChanged()
	if !disabled {
		m.Usage() // its figures are old by now
	}
	if moved {
		m.n.UsageChanged(m.usageList())
	}
	return m.accountList(), nil
}

// SetSessionAccount has a session run on another account from its next
// start on: its conversation is in no account's own files, so claude can
// resume it there. It first asks whether to copy the conversation to that
// account (claude.AccountMenu), which the user answers: it shares the
// history with the account. A running session has to be started again for that,
// which restart asks for; only one with nothing under way is.
func (m *Manager) SetSessionAccount(ctx context.Context, p proto.SessionSetAccountParams) (proto.SessionInfo, error) {
	s, err := m.store.Session(p.ID)
	if err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	if s.Agent != "" && s.Agent != agents.Claude {
		return proto.SessionInfo{}, errors.New("Claude Code 세션만 Claude 계정을 고를 수 있습니다")
	}
	if err := m.usableAccount(ctx, p.Account); err != nil {
		return proto.SessionInfo{}, err
	}
	account := storeAccount(p.Account)
	if s.Account == account {
		return m.Info(p.ID)
	}
	if foreign, _ := m.foreign(); s.Docker && foreign && account != "" {
		return proto.SessionInfo{}, errors.New("이 서버의 Docker 세션은 서버 기본 계정으로만 실행할 수 있습니다")
	}
	l := m.get(p.ID)
	if l != nil {
		if !p.Restart {
			return proto.SessionInfo{}, conflict("실행 중인 세션입니다. 계정을 바꾸려면 세션을 다시 시작해야 합니다")
		}
		if why, _ := l.idleSince(); why != "" {
			return proto.SessionInfo{}, conflict("세션이 일하는 중입니다. 진행 중인 작업과 공유한 포트가 모두 끝난 뒤에 계정을 바꾸세요")
		}
		l.proc.Stop()
		<-l.gone
		if s.Docker {
			m.stopContainer(p.ID) // before one with the other account's folder
		}
	}
	// Its folder may have changed as it ended.
	if s, err = m.store.UpdateSession(p.ID, func(x *store.Session) { x.Account = account }); err != nil {
		return proto.SessionInfo{}, ErrNotFound
	}
	log.Printf("session %s: now on claude account %s", p.ID, p.Account)
	if l != nil {
		if err := m.launch(s, ""); err != nil {
			_, _ = m.notifyState(p.ID)
			return proto.SessionInfo{}, fmt.Errorf("계정은 바꿨지만 세션을 다시 시작하지 못했습니다: %w", err)
		}
	}
	return m.notifyState(p.ID)
}

// RemoveAccount logs an account out and deletes what was its own. Its
// sessions and their conversations stay, on the default account.
func (m *Manager) RemoveAccount(ctx context.Context, id string) (proto.AccountRemoveResult, error) {
	var res proto.AccountRemoveResult
	if id == proto.MainAccount {
		return res, errors.New("서버 기본 계정은 제거할 수 없습니다. 서버 터미널의 claude도 이 로그인을 씁니다")
	}
	m.accounts.choose.Lock()
	defer m.accounts.choose.Unlock()
	have, ok := m.store.Account(id)
	if !ok {
		return res, errNoAccount
	}
	if !have.Disabled {
		inUse := false
		for _, o := range m.accountIDs() {
			if b, _ := m.store.Account(o); o != id && !b.Disabled {
				inUse = true
			}
		}
		if !inUse {
			return res, conflict("사용 중인 계정이 하나뿐이라 제거할 수 없습니다. 다른 계정을 사용으로 바꾸거나 추가한 뒤에 제거하세요")
		}
	}
	m.mu.Lock()
	running := 0
	for _, l := range m.lives {
		if l.account == id && (l.agent.ID == "" || l.agent.ID == agents.Claude) {
			running++
		}
	}
	if running > 0 || m.accounts.removing[id] {
		m.mu.Unlock()
		if running == 0 {
			return res, errAccountRemoving
		}
		return res, conflict("이 계정으로 실행 중인 세션이 %d개 있습니다. 세션을 끝내거나 다른 계정으로 옮긴 뒤에 제거하세요", running)
	}
	if m.accounts.removing == nil {
		m.accounts.removing = map[string]bool{}
	}
	m.accounts.removing[id] = true
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		delete(m.accounts.removing, id)
		m.mu.Unlock()
	}()

	dir := m.accountDir(id)
	for _, j := range claude.AccountJobs(dir) {
		if claude.AccountJobLive(dir, j.ID, j.SessionID) {
			return res, conflict("이 계정으로 도는 백그라운드 세션이 있습니다. 끝내거나 삭제한 뒤에 제거하세요")
		}
	}
	m.accounts.mu.Lock()
	login := m.accounts.login
	m.accounts.mu.Unlock()
	if login != nil && login.account() == id {
		if !m.cancelLogin(login.ID) {
			return res, conflict("이 계정에 로그인하는 중입니다")
		}
	}

	m.accounts.files.Lock()
	path, err := m.cfg.Claude()
	if err == nil {
		if err := claude.StopDaemon(ctx, path, dir); err != nil {
			log.Printf("claude account %s: %v", id, err)
		}
		res.Revoked, err = claude.Logout(ctx, path, dir)
	}
	if err != nil {
		log.Printf("claude account %s: %v", id, err)
	}
	// The links go; what they lead to stays.
	err = os.RemoveAll(dir)
	var moved []string
	if err == nil {
		moved, err = m.store.DeleteAccount(id)
	}
	m.accounts.files.Unlock()
	if err != nil {
		return res, err
	}
	m.accounts.mu.Lock()
	delete(m.accounts.status, id)
	m.accounts.mu.Unlock()
	m.forgetClaudeUsage(id)
	m.forgetUsageHistory(id)
	log.Printf("claude account %s: removed (login revoked: %t)", id, res.Revoked)
	for _, s := range moved {
		_, _ = m.notifyState(s)
	}
	m.accountsChanged()
	m.n.UsageChanged(m.usageList())
	return res, nil
}
