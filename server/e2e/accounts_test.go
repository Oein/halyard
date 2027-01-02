package e2e

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/client"
	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// lockedBuffer collects the daemon's log.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// startAccounts is start on a machine logged in as "main", watching the
// log for anything that must not be there.
func startAccounts(t *testing.T) *env {
	t.Helper()
	logged := &lockedBuffer{}
	e := start(t)
	log.SetOutput(logged)
	t.Cleanup(func() {
		log.SetOutput(os.Stderr)
		for _, secret := range []string{"fake-at-", "fake-rt-", "code-", "sk-ant-", "@example.test", "oauth/authorize"} {
			if strings.Contains(logged.String(), secret) {
				t.Errorf("the log has %q:\n%s", secret, logged)
			}
		}
	})
	fakeLogin(filepath.Join(claude.ConfigDir(), ".credentials.json"), filepath.Join(claude.ConfigDir(), ".claude.json"), "main")
	return e
}

// raw is a method's answer as it came, checked for tokens.
func raw(t *testing.T, c *client.Client, method string, params any) string {
	t.Helper()
	b, err := callErr(c, method, params)
	if err != nil {
		t.Fatalf("%s: %v", method, err)
	}
	if strings.Contains(string(b), "fake-at-") || strings.Contains(string(b), "fake-rt-") {
		t.Fatalf("%s gives a token away: %s", method, b)
	}
	return string(b)
}

func addAccount(t *testing.T, c *client.Client, name, label string) proto.AccountInfo {
	t.Helper()
	l := call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{Label: label})
	if !strings.HasPrefix(l.URL, "https://claude.ai/oauth/authorize?") || l.ID == "" || time.Until(l.Expires) < time.Minute {
		t.Fatalf("login %+v", l)
	}
	return call[proto.AccountInfo](t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "  code-" + name + "\n"})
}

func accountIn(l proto.AccountList, id string) proto.AccountInfo {
	for _, a := range l.Accounts {
		if a.ID == id {
			return a
		}
	}
	return proto.AccountInfo{}
}

// whoami asks a session which account it runs on.
func whoami(t *testing.T, c *client.Client, id, want string) {
	t.Helper()
	call[proto.SessionSubscribeResult](t, c, "session.subscribe", proto.SessionSubscribeParams{ID: id})
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: id, Text: "whoami"})
	await(t, c, "account "+want, eventKind(id, "assistant_text", "account: "+want))
}

// idleSession creates a session and waits until it can be talked to.
func idleSession(t *testing.T, c *client.Client, p proto.SessionCreateParams) proto.SessionInfo {
	t.Helper()
	s := call[proto.SessionInfo](t, c, "session.create", p)
	return pollInfo(t, c, s.ID, "idle", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle })
}

// The account the machine is logged in on is there from the start; another
// is added next to it, sessions are put on either, and it is removed again.
func TestAccounts(t *testing.T) {
	e := startAccounts(t)
	c, _ := e.pair("desk")
	if info := call[proto.ServerInfo](t, c, "server.info", nil); !info.Accounts || info.AccountsProblem != "" {
		t.Fatalf("server.info %+v", info)
	}
	before := idleSession(t, c, proto.SessionCreateParams{}) // from before there were accounts
	if before.Account != "" {
		t.Fatalf("account %q", before.Account)
	}

	list := call[proto.AccountList](t, c, "account.list", nil)
	if len(list.Accounts) != 1 || list.Default != proto.MainAccount || list.Login != nil {
		t.Fatalf("accounts %+v", list)
	}
	if m := list.Accounts[0]; m.ID != proto.MainAccount || m.Email != "main@example.test" || m.Plan != "max" ||
		m.State != proto.AccountOK || m.ExpiresAt == nil || m.AuthMethod != "" {
		t.Fatalf("the machine's own %+v", m)
	}

	kim := addAccount(t, c, "kim", " Work ")
	if kim.Label != "Work" || kim.Email != "kim@example.test" || kim.State != proto.AccountOK || kim.ID == proto.MainAccount {
		t.Fatalf("added %+v", kim)
	}
	await(t, c, "accounts.changed", func(p client.Push) bool {
		var l proto.AccountList
		_ = json.Unmarshal(p.Data, &l)
		return p.Event == proto.PushAccountsChanged && len(l.Accounts) == 2 && l.Login == nil
	})
	raw(t, c, "account.list", proto.AccountListParams{Refresh: true})

	// On disk: its own login, for the server's user alone, and the rest of
	// the config dir shared.
	dir := filepath.Join(e.cfg.AccountsDir(), kim.ID)
	for path, want := range map[string]fs.FileMode{e.cfg.AccountsDir(): 0o700, dir: 0o700, filepath.Join(dir, ".credentials.json"): 0o600, filepath.Join(dir, ".claude.json"): 0o600} {
		if fi, err := os.Lstat(path); err != nil || fi.Mode().Perm() != want {
			t.Fatalf("%s: %v %v", path, fi, err)
		}
	}
	if to, err := os.Readlink(filepath.Join(dir, "projects")); err != nil || to != claude.ProjectsRoot() {
		t.Fatalf("projects -> %q %v", to, err)
	}

	// The same account again is refused, and leaves nothing behind.
	l := call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{})
	wantCode(t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "code-kim"}, proto.ErrConflict)
	l = call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{})
	wantCode(t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "code-main"}, proto.ErrConflict)
	if entries, _ := os.ReadDir(e.cfg.AccountsDir()); len(entries) != 1 {
		t.Fatalf("account folders %v", entries)
	}

	if a := call[proto.AccountInfo](t, c, "account.rename", proto.AccountRenameParams{ID: proto.MainAccount, Label: "Home"}); a.Label != "Home" || a.Email != "main@example.test" {
		t.Fatalf("renamed %+v", a)
	}
	wantCode(t, c, "account.rename", proto.AccountRenameParams{ID: "nope", Label: "x"}, proto.ErrNotFound)
	wantCode(t, c, "account.rename", proto.AccountRenameParams{ID: kim.ID, Label: "a\nb"}, proto.ErrBadRequest)

	// A session on the account chosen, next to the one that runs. What
	// would give the machine another login does not reach it.
	t.Setenv("ANTHROPIC_API_KEY", "fake-key")
	s := idleSession(t, c, proto.SessionCreateParams{Account: kim.ID})
	if s.Account != kim.ID {
		t.Fatalf("session %+v", s)
	}
	whoami(t, c, s.ID, "kim")
	os.Unsetenv("ANTHROPIC_API_KEY")
	whoami(t, c, before.ID, "main")
	wantCode(t, c, "session.create", proto.SessionCreateParams{Account: "nope"}, proto.ErrNotFound)

	// The default is for new sessions only.
	if l := call[proto.AccountList](t, c, "account.setDefault", proto.IDParams{ID: kim.ID}); l.Default != kim.ID {
		t.Fatalf("default %+v", l)
	}
	wantCode(t, c, "account.setDefault", proto.IDParams{ID: "nope"}, proto.ErrNotFound)
	if i := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: before.ID}); i.Account != "" || i.State != proto.StateIdle {
		t.Fatalf("the running session %+v", i)
	}
	lazy := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{Lazy: true})
	onMain := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{Lazy: true, Account: proto.MainAccount})
	if lazy.Account != kim.ID || onMain.Account != "" {
		t.Fatalf("accounts %q, %q", lazy.Account, onMain.Account)
	}

	// Its limits are its own.
	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "limits"})
	await(t, c, "its usage", func(p client.Push) bool {
		var l proto.AccountList
		_ = json.Unmarshal(p.Data, &l)
		return p.Event == proto.PushAccountsChanged && len(accountIn(l, kim.ID).Usage) == 2 && len(accountIn(l, proto.MainAccount).Usage) == 0
	})
	if u := call[[]proto.AgentUsage](t, c, "usage.get", nil); len(u) == 0 || u[0].Agent != "claude" {
		t.Fatalf("the default account's usage %+v", u)
	}

	// Not while something runs on it, nor the machine's own.
	wantCode(t, c, "account.remove", proto.IDParams{ID: kim.ID}, proto.ErrConflict)
	wantCode(t, c, "account.remove", proto.IDParams{ID: proto.MainAccount}, proto.ErrBadRequest)
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	if r := call[proto.AccountRemoveResult](t, c, "account.remove", proto.IDParams{ID: kim.ID}); !r.Revoked {
		t.Fatalf("removed %+v", r)
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatalf("its folder is still there: %v", err)
	}
	if b, _ := os.ReadFile(dir + ".logout"); string(b) != "kim" {
		t.Fatalf("logged out %q", b)
	}
	list = call[proto.AccountList](t, c, "account.list", nil)
	if len(list.Accounts) != 1 || list.Default != proto.MainAccount || list.Accounts[0].State != proto.AccountOK {
		t.Fatalf("accounts %+v", list)
	}
	// Its session is on the machine's own now, its conversation with it.
	if i := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); i.Account != "" {
		t.Fatalf("session %+v", i)
	}
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	pollInfo(t, c, s.ID, "idle", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle })
	if evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID}); !hasText(evs, "account: kim") {
		t.Fatalf("the conversation is gone: %+v", evs)
	}
	whoami(t, c, s.ID, "main")
	whoami(t, c, before.ID, "main")
}

// An account is marked by a badge its owner chose: it is kept on the
// server, shown to every device, and checked before it is kept.
func TestAccountBadge(t *testing.T) {
	e := startAccounts(t)
	c, _ := e.pair("desk")
	other, _ := e.pair("phone")
	if info := call[proto.ServerInfo](t, c, "server.info", nil); !info.AccountBadges {
		t.Fatalf("server.info %+v", info)
	}
	kim := addAccount(t, c, "kim", "Work")
	if kim.Badge != "" {
		t.Fatalf("a badge from the start: %+v", kim)
	}
	set := func(id, badge string) proto.AccountInfo {
		return call[proto.AccountInfo](t, c, "account.setBadge", proto.AccountSetBadgeParams{ID: id, Badge: badge})
	}
	if a := set(kim.ID, " 2 "); a.Badge != "2" || a.Label != "Work" || a.Email != "kim@example.test" {
		t.Fatalf("set %+v", a)
	}
	// Every device is told, the machine's own account can have one too.
	await(t, other, "accounts.changed", func(p client.Push) bool {
		var l proto.AccountList
		_ = json.Unmarshal(p.Data, &l)
		return p.Event == proto.PushAccountsChanged && accountIn(l, kim.ID).Badge == "2"
	})
	if a := set(proto.MainAccount, "icon:home"); a.Badge != "icon:home" {
		t.Fatalf("main %+v", a)
	}
	l := call[proto.AccountList](t, other, "account.list", nil)
	if accountIn(l, kim.ID).Badge != "2" || accountIn(l, proto.MainAccount).Badge != "icon:home" {
		t.Fatalf("accounts %+v", l)
	}
	// Kept by the server, and by what it saved.
	var saved struct {
		Accounts map[string]struct{ Badge string }
	}
	b, err := os.ReadFile(e.cfg.StatePath())
	if err != nil || json.Unmarshal(b, &saved) != nil {
		t.Fatalf("state: %v", err)
	}
	if saved.Accounts[kim.ID].Badge != "2" || saved.Accounts[proto.MainAccount].Badge != "icon:home" {
		t.Fatalf("saved %s", b)
	}
	if a := set("main", "🏠"); a.Badge != "🏠" {
		t.Fatalf("emoji %+v", a)
	}
	for _, bad := range []string{"123", "ab\ncd", "icon:", "icon:Not Ok", "🏠🏠🏠"} {
		wantCode(t, c, "account.setBadge", proto.AccountSetBadgeParams{ID: kim.ID, Badge: bad}, proto.ErrBadRequest)
	}
	wantCode(t, c, "account.setBadge", proto.AccountSetBadgeParams{ID: "nope", Badge: "1"}, proto.ErrNotFound)
	if accountIn(call[proto.AccountList](t, c, "account.list", nil), kim.ID).Badge != "2" {
		t.Fatal("a refused badge changed it")
	}
	color := "#FF8800"
	withColor := proto.AccountSetBadgeParams{ID: kim.ID, Badge: "2", Color: &color}
	if a := call[proto.AccountInfo](t, c, "account.setBadge", withColor); a.BadgeColor != "#ff8800" {
		t.Fatalf("color: %+v", a)
	}
	if a := set(kim.ID, "2"); a.BadgeColor != "#ff8800" {
		t.Fatalf("color not kept: %+v", a)
	}
	bad := "red"
	wantCode(t, c, "account.setBadge", proto.AccountSetBadgeParams{ID: kim.ID, Badge: "2", Color: &bad}, proto.ErrBadRequest)
	if a := set(kim.ID, ""); a.Badge != "" {
		t.Fatalf("cleared %+v", a)
	}
	if a, _ := e.st.Account(kim.ID); a.Badge != "" {
		t.Fatalf("cleared on disk %+v", a)
	}
}

// Claude Code asks before it goes on with another account's conversation:
// the app gets the question, and a prompt sent meanwhile is refused rather
// than typed into it.
func TestSessionOfAnotherAccount(t *testing.T) {
	t.Setenv("FAKE_OWNER", "1")
	e := startAccounts(t)
	c, _ := e.pair("desk")
	kim := addAccount(t, c, "kim", "")
	s := idleSession(t, c, proto.SessionCreateParams{})
	whoami(t, c, s.ID, "main")
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	pollInfo(t, c, s.ID, "stopped", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateExited })
	call[proto.SessionInfo](t, c, "session.setAccount", proto.SessionSetAccountParams{ID: s.ID, Account: kim.ID})

	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	if _, err := callErr(c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "too early"}); err == nil {
		t.Fatal("a prompt went into the dialog")
	}
	answer := func(title string, option int) {
		t.Helper()
		var m claude.Menu
		i := pollInfo(t, c, s.ID, title, 20*time.Second, func(i proto.SessionInfo) bool {
			m = claude.Menu{}
			if len(i.Pending) == 1 {
				_ = json.Unmarshal(i.Pending[0].Input, &m)
			}
			return strings.Contains(m.Title, title)
		})
		if m.Kind != claude.AccountMenu || i.State != proto.StateWaiting {
			t.Fatalf("asked %+v, %s", m, i.State)
		}
		call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: i.Pending[0].RequestID, Behavior: "allow", Option: option})
	}
	answer("다른 계정으로 시작", 3)
	answer("복사할까요", 1)
	pollInfo(t, c, s.ID, "idle", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle && len(i.Pending) == 0 })
	whoami(t, c, s.ID, "kim")
	if evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID}); !hasText(evs, "account: main") || !hasText(evs, "account: kim") {
		t.Fatalf("events %+v", evs)
	}

	// The copy is the account's own: nothing is asked the next time.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	pollInfo(t, c, s.ID, "stopped", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateExited })
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: s.ID})
	whoami(t, c, s.ID, "kim")
}

// A session moves to another account by starting again there, with its
// conversation; what is at work is left alone.
func TestSessionSetAccount(t *testing.T) {
	e := startAccounts(t)
	c, _ := e.pair("desk")
	kim := addAccount(t, c, "kim", "")
	s := idleSession(t, c, proto.SessionCreateParams{})
	whoami(t, c, s.ID, "main")
	other := idleSession(t, c, proto.SessionCreateParams{})

	set := func(restart bool, account string) proto.SessionSetAccountParams {
		return proto.SessionSetAccountParams{ID: s.ID, Account: account, Restart: restart}
	}
	wantCode(t, c, "session.setAccount", set(false, kim.ID), proto.ErrConflict)
	wantCode(t, c, "session.setAccount", set(true, "nope"), proto.ErrNotFound)

	call[struct{}](t, c, "session.input", proto.SessionInputParams{ID: s.ID, Text: "perm please"})
	waiting := pollInfo(t, c, s.ID, "waiting", 20*time.Second, func(i proto.SessionInfo) bool { return len(i.Pending) > 0 })
	wantCode(t, c, "session.setAccount", set(true, kim.ID), proto.ErrConflict)
	if i := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: s.ID}); len(i.Pending) == 0 || i.Account != "" {
		t.Fatalf("disturbed: %+v", i)
	}
	call[struct{}](t, c, "permission.respond", proto.PermissionRespondParams{SessionID: s.ID, RequestID: waiting.Pending[0].RequestID, Behavior: "allow"})
	pollInfo(t, c, s.ID, "idle", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle && len(i.Pending) == 0 })

	if i := call[proto.SessionInfo](t, c, "session.setAccount", set(true, kim.ID)); i.Account != kim.ID {
		t.Fatalf("moved %+v", i)
	}
	pollInfo(t, c, s.ID, "idle", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle })
	whoami(t, c, s.ID, "kim")
	evs := call[[]proto.Event](t, c, "session.events", proto.SessionEventsParams{ID: s.ID})
	if !hasText(evs, "account: main") || !hasText(evs, "account: kim") {
		t.Fatalf("events %+v", evs)
	}
	if i := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: other.ID}); i.State != proto.StateIdle || i.Account != "" {
		t.Fatalf("the other session %+v", i)
	}

	// Stopped, it takes the account for its next start.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: s.ID})
	if i := call[proto.SessionInfo](t, c, "session.setAccount", set(false, proto.MainAccount)); i.Account != "" || i.State != proto.StateExited {
		t.Fatalf("moved back %+v", i)
	}

	// An account whose login has ended cannot be chosen until it is logged
	// in again, which keeps the account.
	if err := os.Remove(filepath.Join(e.cfg.AccountsDir(), kim.ID, ".credentials.json")); err != nil {
		t.Fatal(err)
	}
	wantCode(t, c, "session.setAccount", set(false, kim.ID), proto.ErrConflict)
	wantCode(t, c, "account.setDefault", proto.IDParams{ID: kim.ID}, proto.ErrConflict)
	if a := accountIn(call[proto.AccountList](t, c, "account.list", nil), kim.ID); a.State != proto.AccountSignedOut || a.Email != "kim@example.test" {
		t.Fatalf("logged out %+v", a)
	}
	l := call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{Account: kim.ID})
	if l.Account != kim.ID || !strings.Contains(l.URL, "kim@example.test") {
		t.Fatalf("login %+v", l)
	}
	if a := call[proto.AccountInfo](t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "code-kim"}); a.ID != kim.ID || a.State != proto.AccountOK {
		t.Fatalf("logged in again %+v", a)
	}
}

// A login is finished from whichever app has the code, and one that comes
// to nothing leaves nothing.
func TestAccountLogin(t *testing.T) {
	e := startAccounts(t)
	c, key := e.pair("phone")
	folders := func() int { d, _ := os.ReadDir(e.cfg.AccountsDir()); return len(d) }

	l := call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{Label: "Work"})
	// The phone's app goes away while its browser is open.
	c.Close()
	c = e.dial(key, "phone", "")
	if got := call[proto.AccountList](t, c, "account.list", nil); got.Login == nil || got.Login.ID != l.ID || got.Login.URL != l.URL || len(got.Accounts) != 1 {
		t.Fatalf("login under way %+v", got)
	}
	// Not a code: nothing is lost.
	wantCode(t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "two words"}, proto.ErrBadRequest)
	wantCode(t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: "other", Code: "code-kim"}, proto.ErrNotFound)
	if a := call[proto.AccountInfo](t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "code-kim"}); a.Label != "Work" {
		t.Fatalf("added %+v", a)
	}

	l = call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{})
	_, err := callErr(c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "wrong-secret"})
	if err == nil || !strings.Contains(err.Error(), "wasn't accepted") || strings.Contains(err.Error(), "wrong-secret") || strings.Contains(err.Error(), "sk-ant") {
		t.Fatalf("a wrong code: %v", err)
	}
	wantCode(t, c, "account.loginCode", proto.AccountLoginCodeParams{ID: l.ID, Code: "code-lee"}, proto.ErrNotFound)

	l = call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{})
	if folders() != 2 {
		t.Fatalf("%d folders", folders())
	}
	// A folder a stopped sailboat left is cleared; the login under way is not.
	left := filepath.Join(e.cfg.AccountsDir(), "0123")
	_ = os.MkdirAll(left, 0o700)
	_ = os.WriteFile(filepath.Join(left, ".sailboat-login"), nil, 0o600)
	e.mgr.Cleanup()
	if _, err := os.Stat(left); !os.IsNotExist(err) || folders() != 2 {
		t.Fatalf("%v, %d folders", err, folders())
	}
	call[struct{}](t, c, "account.loginCancel", proto.IDParams{ID: l.ID})
	wantCode(t, c, "account.loginCancel", proto.IDParams{ID: l.ID}, proto.ErrNotFound)
	if folders() != 1 {
		t.Fatalf("%d folders", folders())
	}
}

// Other people a session or a project is shared with reach no account, nor
// learn of them.
func TestAccountsAreTheOwners(t *testing.T) {
	e := startAccounts(t)
	owner, _ := e.pair("laptop")
	kim := addAccount(t, owner, "kim", "Secret label")
	dir := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	proj := call[proto.Project](t, owner, "project.add", proto.ProjectAddParams{Path: dir})
	s := idleSession(t, owner, proto.SessionCreateParams{ProjectID: proj.ID, Account: kim.ID})
	sh := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "project", TargetID: proj.ID, Role: "full"})
	kp, err := secure.Suite.GenerateKeypair(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	guest := e.guest("guest", sh, kp)
	web, _ := e.web(webToken(sh))

	for _, m := range []struct {
		method string
		params any
	}{
		{"account.list", nil},
		{"account.login", proto.AccountLoginParams{}},
		{"account.login", proto.AccountLoginParams{Account: kim.ID}},
		{"account.loginCode", proto.AccountLoginCodeParams{ID: "x", Code: "code-lee"}},
		{"account.loginCancel", proto.IDParams{ID: "x"}},
		{"account.rename", proto.AccountRenameParams{ID: kim.ID, Label: "mine"}},
		{"account.setBadge", proto.AccountSetBadgeParams{ID: kim.ID, Badge: "9"}},
		{"account.setDefault", proto.IDParams{ID: kim.ID}},
		{"account.setDisabled", proto.AccountSetDisabledParams{ID: kim.ID, Disabled: true}},
		{"account.remove", proto.IDParams{ID: kim.ID}},
		{"session.setAccount", proto.SessionSetAccountParams{ID: s.ID, Account: proto.MainAccount, Restart: true}},
		{"session.create", proto.SessionCreateParams{ProjectID: proj.ID, Lazy: true, Account: kim.ID}},
	} {
		wantCode(t, guest, m.method, m.params, proto.ErrForbidden)
		if code := web.call(m.method, m.params, nil); code != proto.ErrForbidden {
			t.Fatalf("%s in a browser: %q", m.method, code)
		}
	}
	for _, m := range []struct {
		method string
		params any
	}{
		{"server.info", nil}, {"usage.get", nil}, {"session.list", nil}, {"session.get", proto.IDParams{ID: s.ID}},
		{"session.create", proto.SessionCreateParams{ProjectID: proj.ID, Lazy: true}},
	} {
		got := raw(t, guest, m.method, m.params)
		for _, secret := range []string{"@example.test", "Secret label", `"accounts`, "Organization"} {
			if strings.Contains(got, secret) {
				t.Fatalf("%s tells a guest %q: %s", m.method, secret, got)
			}
		}
	}

	// Nor is it told when they change.
	call[proto.AccountInfo](t, owner, "account.rename", proto.AccountRenameParams{ID: kim.ID, Label: "Again"})
	call[proto.SessionInfo](t, owner, "session.rename", proto.SessionRenameParams{ID: s.ID, Title: "after it"})
	await(t, guest, "the rename", func(p client.Push) bool {
		if p.Event == proto.PushAccountsChanged {
			t.Fatal("a guest got accounts.changed")
		}
		return p.Event == proto.PushSessionState && strings.Contains(string(p.Data), "after it")
	})
	if l := call[proto.AccountList](t, owner, "account.list", nil); len(l.Accounts) != 2 || l.Default != proto.MainAccount {
		t.Fatalf("accounts %+v", l)
	}
}

// Every account has background sessions of its own: all are listed, and
// each is reached through its account.
func TestAccountJobs(t *testing.T) {
	e := startAccounts(t)
	c, _ := e.pair("desk")
	kim := addAccount(t, c, "kim", "")
	write := func(dir, id string) string {
		job := filepath.Join(dir, "jobs", id)
		_ = os.MkdirAll(job, 0o700)
		b, _ := json.Marshal(map[string]any{"state": "done", "name": id, "cwd": t.TempDir(), "sessionId": id + "-x", "updatedAt": time.Now()})
		_ = os.WriteFile(filepath.Join(job, "state.json"), b, 0o600)
		return job
	}
	acct := filepath.Join(e.cfg.AccountsDir(), kim.ID)
	write(claude.ConfigDir(), "aaaa1111")
	theirs := write(acct, "bbbb2222")
	if l := call[[]proto.BackgroundJob](t, c, "job.list", nil); len(l) != 2 {
		t.Fatalf("jobs %+v", l)
	}
	// One that runs keeps its account.
	_ = os.MkdirAll(filepath.Join(acct, "daemon"), 0o700)
	roster, _ := json.Marshal(map[string]any{"supervisorPid": os.Getpid(), "workers": map[string]any{"w": map[string]any{"job": "bbbb2222"}}})
	_ = os.WriteFile(filepath.Join(acct, "daemon", "roster.json"), roster, 0o600)
	wantCode(t, c, "account.remove", proto.IDParams{ID: kim.ID}, proto.ErrConflict)
	_ = os.Remove(filepath.Join(acct, "daemon", "roster.json"))

	call[struct{}](t, c, "job.remove", proto.IDParams{ID: "bbbb2222"})
	if _, err := os.Stat(theirs); !os.IsNotExist(err) {
		t.Fatalf("not removed: %v", err)
	}
	if l := call[[]proto.BackgroundJob](t, c, "job.list", nil); len(l) != 1 || l[0].ID != "aaaa1111" {
		t.Fatalf("jobs %+v", l)
	}
	// Its service, with nothing left to run, ends with it.
	_ = os.WriteFile(filepath.Join(acct, "daemon", "roster.json"), []byte(`{"supervisorPid":1,"workers":{}}`), 0o600)
	call[proto.AccountRemoveResult](t, c, "account.remove", proto.IDParams{ID: kim.ID})
	if b, _ := os.ReadFile(acct + ".daemon"); string(b) != "daemon stop --any" {
		t.Fatalf("its service: %q", b)
	}
}

// A worktree session starts on an account that never saw its folder.
func TestAccountWorktree(t *testing.T) {
	e := startAccounts(t)
	c, _ := e.pair("desk")
	kim := addAccount(t, c, "kim", "")
	repo := filepath.Join(t.TempDir(), "app")
	for _, args := range [][]string{{"init", "-q", "-b", "main", repo}, {"-C", repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"}} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	proj := call[proto.Project](t, c, "project.add", proto.ProjectAddParams{Path: repo})
	on := true
	s := idleSession(t, c, proto.SessionCreateParams{ProjectID: proj.ID, Worktree: &on, WorktreeName: "wt", Account: kim.ID})
	whoami(t, c, s.ID, "kim")
}

// Usage is fetched for every account with no session open, and a failure
// is told without erasing what is known.
func TestClaudeUsageFetched(t *testing.T) {
	t.Setenv("FAKE_USAGE", "1")
	e := startAccounts(t)
	c, _ := e.pair("desk")
	kim := addAccount(t, c, "kim", "")
	call[[]proto.AgentUsage](t, c, "usage.get", nil)
	var l proto.AccountList
	await(t, c, "both accounts' usage", func(p client.Push) bool {
		if p.Event != proto.PushAccountsChanged {
			return false
		}
		_ = json.Unmarshal(p.Data, &l)
		return len(accountIn(l, proto.MainAccount).Usage) == 2 && len(accountIn(l, kim.ID).Usage) == 3
	})
	main, k := accountIn(l, proto.MainAccount), accountIn(l, kim.ID)
	if main.Usage[0].Minutes != 300 || main.Usage[0].UsedPercent != 11 || main.UsageError != "" ||
		k.Usage[0].UsedPercent != 22 || k.Usage[2].Label != "Fable" || k.Usage[2].Minutes != 10080 || k.UsageAt == nil {
		t.Fatalf("usage %+v, %+v", main, k)
	}
	got := call[[]proto.AgentUsage](t, c, "usage.get", nil)
	if len(got) == 0 || got[0].Agent != "claude" || len(got[0].Windows) != 2 || got[0].Windows[0].UsedPercent != 11 {
		t.Fatalf("usage.get %+v", got)
	}

	// Asked again and failing: the figures stay, with the reason.
	t.Setenv("FAKE_USAGE", "")
	call[[]proto.AgentUsage](t, c, "usage.get", map[string]bool{"refresh": true})
	await(t, c, "the failure", func(p client.Push) bool {
		if p.Event != proto.PushAccountsChanged {
			return false
		}
		l = proto.AccountList{}
		_ = json.Unmarshal(p.Data, &l)
		a := accountIn(l, kim.ID)
		return a.UsageError != "" && len(a.Usage) == 3 && accountIn(l, proto.MainAccount).UsageError != ""
	})
	got = call[[]proto.AgentUsage](t, c, "usage.get", nil)
	if len(got) == 0 || got[0].Error == "" || len(got[0].Windows) != 2 {
		t.Fatalf("usage.get after a failure %+v", got)
	}
}

// With asking turned off, neither usage.get nor a new login has claude asked
// for its usage; a refresh by hand does, and turning it on asks at once.
func TestClaudeUsageAutoOff(t *testing.T) {
	t.Setenv("FAKE_USAGE", "1")
	e := startAccounts(t)
	c, _ := e.pair("desk")
	if info := call[proto.ServerInfo](t, c, "server.info", nil); info.ClaudeUsageAuto == nil || !*info.ClaudeUsageAuto {
		t.Fatalf("not on at first: %v", info.ClaudeUsageAuto)
	}
	set := func(on bool) {
		t.Helper()
		info := call[proto.ServerInfo](t, c, "server.setClaudeUsageAuto", proto.ServerSetClaudeUsageAutoParams{Enabled: on})
		if info.ClaudeUsageAuto == nil || *info.ClaudeUsageAuto != on {
			t.Fatalf("set to %t: %v", on, info.ClaudeUsageAuto)
		}
	}
	set(false)
	kim := addAccount(t, c, "kim", "")
	call[[]proto.AgentUsage](t, c, "usage.get", nil)
	time.Sleep(2 * time.Second)
	l := call[proto.AccountList](t, c, "account.list", nil)
	for _, id := range []string{proto.MainAccount, kim.ID} {
		if a := accountIn(l, id); len(a.Usage) != 0 || a.UsageError != "" {
			t.Fatalf("asked while off: %+v", a)
		}
	}

	fetched := func(what, id string) {
		t.Helper()
		await(t, c, what, func(p client.Push) bool {
			if p.Event != proto.PushAccountsChanged {
				return false
			}
			l = proto.AccountList{}
			_ = json.Unmarshal(p.Data, &l)
			return len(accountIn(l, id).Usage) > 0
		})
	}
	call[[]proto.AgentUsage](t, c, "usage.get", map[string]bool{"refresh": true})
	fetched("the usage refreshed by hand", kim.ID)

	lee := addAccount(t, c, "lee", "")
	set(true)
	fetched("the usage once on again", lee.ID)
}

// An account turned off is out of use and sight, the machine's own too: one
// stays on, the default moves, what runs goes on, and a session there starts
// again on the default.
func TestAccountDisable(t *testing.T) {
	e := startAccounts(t)
	c, _ := e.pair("desk")
	if info := call[proto.ServerInfo](t, c, "server.info", nil); !info.AccountsDisable {
		t.Fatalf("server.info %+v", info)
	}
	kim := addAccount(t, c, "kim", "")
	running := idleSession(t, c, proto.SessionCreateParams{}) // on main
	stopped := idleSession(t, c, proto.SessionCreateParams{})
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: stopped.ID})
	dis := func(id string, off bool) proto.AccountList {
		return call[proto.AccountList](t, c, "account.setDisabled", proto.AccountSetDisabledParams{ID: id, Disabled: off})
	}
	wantCode(t, c, "account.setDisabled", proto.AccountSetDisabledParams{ID: "nope", Disabled: true}, proto.ErrNotFound)

	// The default one goes: the other takes its place.
	l := dis(proto.MainAccount, true)
	if !accountIn(l, proto.MainAccount).Disabled || accountIn(l, kim.ID).Disabled || l.Default != kim.ID {
		t.Fatalf("main disabled %+v", l)
	}
	await(t, c, "accounts.changed", func(p client.Push) bool {
		var l proto.AccountList
		_ = json.Unmarshal(p.Data, &l)
		return p.Event == proto.PushAccountsChanged && accountIn(l, proto.MainAccount).Disabled
	})
	// The last one in use stays.
	wantCode(t, c, "account.setDisabled", proto.AccountSetDisabledParams{ID: kim.ID, Disabled: true}, proto.ErrConflict)
	wantCode(t, c, "account.remove", proto.IDParams{ID: kim.ID}, proto.ErrConflict)
	// Nothing new on it, and nothing moved onto it.
	wantCode(t, c, "session.create", proto.SessionCreateParams{Lazy: true, Account: proto.MainAccount}, proto.ErrConflict)
	wantCode(t, c, "account.setDefault", proto.IDParams{ID: proto.MainAccount}, proto.ErrConflict)
	wantCode(t, c, "session.setAccount", proto.SessionSetAccountParams{ID: stopped.ID, Account: proto.MainAccount}, proto.ErrConflict)
	if s := call[proto.SessionInfo](t, c, "session.create", proto.SessionCreateParams{Lazy: true}); s.Account != kim.ID {
		t.Fatalf("new session %+v", s)
	}
	// What runs there goes on; the server's own claude login is untouched.
	if i := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: running.ID}); i.Account != "" || i.State != proto.StateIdle {
		t.Fatalf("running session %+v", i)
	}
	whoami(t, c, running.ID, "main")
	if _, err := os.Stat(filepath.Join(claude.ConfigDir(), ".credentials.json")); err != nil {
		t.Fatal(err)
	}
	// One that stopped starts on the default.
	call[proto.SessionInfo](t, c, "session.resume", proto.IDParams{ID: stopped.ID})
	pollInfo(t, c, stopped.ID, "idle", 20*time.Second, func(i proto.SessionInfo) bool { return i.State == proto.StateIdle })
	if i := call[proto.SessionInfo](t, c, "session.get", proto.IDParams{ID: stopped.ID}); i.Account != kim.ID {
		t.Fatalf("resumed %+v", i)
	}
	whoami(t, c, stopped.ID, "kim")
	// The running one can be moved to the one account in use, too.
	call[struct{}](t, c, "session.kill", proto.IDParams{ID: running.ID})
	if i := call[proto.SessionInfo](t, c, "session.setAccount", proto.SessionSetAccountParams{ID: running.ID, Account: kim.ID}); i.Account != kim.ID {
		t.Fatalf("moved %+v", i)
	}

	// Logging in to a disabled account's identity says so.
	l2 := call[proto.AccountLogin](t, c, "account.login", proto.AccountLoginParams{})
	_, err := callErr(c, "account.loginCode", proto.AccountLoginCodeParams{ID: l2.ID, Code: "code-main"})
	if err == nil || !strings.Contains(err.Error(), "사용 안 함") {
		t.Fatalf("login again: %v", err)
	}

	// On again as it was, not as the default.
	l = dis(proto.MainAccount, false)
	if accountIn(l, proto.MainAccount).Disabled || l.Default != kim.ID {
		t.Fatalf("main enabled %+v", l)
	}
	l = dis(kim.ID, true)
	if !accountIn(l, kim.ID).Disabled || l.Default != proto.MainAccount {
		t.Fatalf("kim disabled %+v", l)
	}
	if got := call[proto.AccountList](t, c, "account.list", nil); !accountIn(got, kim.ID).Disabled {
		t.Fatalf("list %+v", got)
	}
	// A disabled account is removed on its own terms: not while it runs.
	wantCode(t, c, "account.remove", proto.IDParams{ID: kim.ID}, proto.ErrConflict)
}
