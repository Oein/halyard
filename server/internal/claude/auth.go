package claude

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Claude Code's own login commands. sailboat never reads or handles the
// tokens: claude gets them, keeps them and refreshes them. Nor does it log
// or pass on what these commands print, beyond what is picked out here.

// AuthStatus is what "claude auth status" says of a login. It is what the
// machine has on file: a login that Anthropic ended shows as good until a
// session on it is turned away.
type AuthStatus struct {
	LoggedIn   bool
	AuthMethod string // "claude.ai", "none", an API key's source, …
	Email      string
	OrgID      string
	Org        string
	Plan       string
	ExpiresAt  time.Time
}

// ReadAuthStatus asks claude about the account in dir.
func ReadAuthStatus(ctx context.Context, claudePath, dir string) (AuthStatus, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	cmd := authCommand(ctx, claudePath, dir, "status")
	// It exits 1 when there is no login, having said so all the same.
	out, runErr := cmd.Output()
	var s struct {
		LoggedIn     *bool  `json:"loggedIn"`
		AuthMethod   string `json:"authMethod"`
		Email        string `json:"email"`
		OrgID        string `json:"orgId"`
		OrgName      string `json:"orgName"`
		Subscription string `json:"subscriptionType"`
		ExpiresAt    string `json:"loginExpiresAt"`
	}
	if i := bytes.IndexByte(out, '{'); i < 0 || json.Unmarshal(out[i:], &s) != nil || s.LoggedIn == nil {
		if runErr == nil {
			runErr = errors.New("no status in its answer")
		}
		return AuthStatus{}, errors.New("claude auth status: " + runErr.Error())
	}
	st := AuthStatus{LoggedIn: *s.LoggedIn, AuthMethod: s.AuthMethod, Email: s.Email, OrgID: s.OrgID, Org: s.OrgName, Plan: s.Subscription}
	st.ExpiresAt, _ = time.Parse(time.RFC3339, s.ExpiresAt)
	return st, nil
}

// Logout logs the account in dir out, ending its login at Anthropic too;
// revoked is false when that was not confirmed.
func Logout(ctx context.Context, claudePath, dir string) (revoked bool, err error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	out, err := authCommand(ctx, claudePath, dir, "logout").CombinedOutput()
	if err != nil {
		return false, errors.New("claude auth logout: " + err.Error())
	}
	return bytes.Contains(out, []byte("Successfully logged out")), nil
}

// StopDaemon ends the background service of the account in dir, if one
// runs: each config dir has its own, and it would write there again.
func StopDaemon(ctx context.Context, claudePath, dir string) error {
	if _, err := os.Stat(filepath.Join(dir, "daemon", "roster.json")); dir == "" || err != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, claudePath, "daemon", "stop", "--any")
	cmd.Env = Environ(dir)
	cmd.WaitDelay = 2 * time.Second
	if err := cmd.Run(); err != nil {
		return errors.New("claude daemon stop: " + err.Error())
	}
	return nil
}

func authCommand(ctx context.Context, claudePath, dir, what string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, claudePath, append([]string{"auth", what}, args...)...)
	// BROWSER: the page is for the app's user, not for the machine's screen.
	cmd.Env = append(Environ(dir), "BROWSER=true")
	cmd.WaitDelay = 2 * time.Second
	return cmd
}

// Login is a "claude auth login" waiting for the code its user gets from
// the page at URL.
type Login struct {
	URL string

	cancel context.CancelFunc
	stdin  io.WriteCloser
	done   chan struct{} // closed once claude has exited
	err    error         // how; read after done

	mu     sync.Mutex
	failed string // the line that says why it did not work
}

var (
	loginURL   = regexp.MustCompile(`https://\S+/oauth/authorize\?\S+`)
	loginError = "Couldn't log in:"
	// ErrLoginCode is a code that cannot be one.
	ErrLoginCode = errors.New("not a login code")
)

// StartLogin starts a login into the account in dir, with email filled in
// on the page if given. A login there already is stays until this one
// succeeds.
func StartLogin(claudePath, dir, email string) (*Login, error) {
	ctx, cancel := context.WithCancel(context.Background())
	var args []string
	if email != "" {
		args = []string{"--email", email}
	}
	cmd := authCommand(ctx, claudePath, dir, "login", args...)
	l := &Login{cancel: cancel, done: make(chan struct{})}
	var err error
	if l.stdin, err = cmd.StdinPipe(); err != nil {
		cancel()
		return nil, err
	}
	r, w := io.Pipe()
	cmd.Stdout, cmd.Stderr = w, w
	if err := cmd.Start(); err != nil {
		cancel()
		return nil, err
	}
	read := make(chan struct{})
	url := make(chan string, 1)
	go func() {
		defer close(read)
		sc := bufio.NewScanner(r)
		for sc.Scan() {
			line := sc.Text()
			if u := loginURL.FindString(line); u != "" {
				select {
				case url <- u:
				default:
				}
			}
			if _, why, ok := strings.Cut(line, loginError); ok {
				l.mu.Lock()
				l.failed = strings.TrimSpace(why)
				l.mu.Unlock()
			}
		}
		_, _ = io.Copy(io.Discard, r) // a line past the scanner's limit
	}()
	go func() {
		if l.err = cmd.Wait(); errors.Is(l.err, exec.ErrWaitDelay) {
			l.err = nil // it succeeded; something it left behind holds the pipe
		}
		_ = w.Close()
		<-read
		cancel()
		close(l.done)
	}()
	select {
	case l.URL = <-url:
		return l, nil
	case <-l.done:
		if why := l.reason(""); why != "" {
			return nil, errors.New(why)
		}
		return nil, errors.New("Claude Code가 로그인 주소를 알려 주지 않고 끝났습니다. 서버의 Claude Code를 업데이트해 보세요")
	case <-time.After(30 * time.Second):
		l.Cancel()
		return nil, errors.New("Claude Code가 로그인 주소를 알려 주지 않았습니다. 서버의 인터넷 연결을 확인하세요")
	}
}

// Finish gives claude the code and waits for the login to end. Any error
// but ErrLoginCode ends the login: a code works once, for one URL.
func (l *Login) Finish(code string) error {
	code = strings.TrimSpace(code)
	if code == "" || len(code) > 4096 || strings.ContainsFunc(code, func(r rune) bool { return r <= ' ' || r == 0x7f }) {
		return ErrLoginCode
	}
	if _, err := io.WriteString(l.stdin, code+"\n"); err != nil {
		l.Cancel()
		return errors.New("the login has already ended")
	}
	select {
	case <-l.done:
	case <-time.After(45 * time.Second):
		l.Cancel()
		return errors.New("Anthropic did not answer in time")
	}
	if l.err == nil {
		return nil
	}
	if why := l.reason(code); why != "" {
		return errors.New(why)
	}
	return errors.New("Claude Code ended the login without a reason")
}

// Cancel ends the login and waits until claude is gone.
func (l *Login) Cancel() {
	l.cancel()
	<-l.done
}

// Done is closed when the login has ended, by itself or not.
func (l *Login) Done() <-chan struct{} { return l.done }

var secretish = regexp.MustCompile(`sk-ant-\S+|[A-Za-z0-9_-]{40,}`)

// reason is claude's own account of what went wrong, without anything
// that might be a code or a token.
func (l *Login) reason(code string) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	why := l.failed
	if code != "" {
		why = strings.ReplaceAll(why, code, "…")
	}
	why = secretish.ReplaceAllString(why, "…")
	if len(why) > 400 {
		why = strings.ToValidUTF8(why[:400], "") + "…"
	}
	return why
}
