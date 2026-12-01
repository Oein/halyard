package session

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/store"
	"remotecl/server/internal/vt10x"
)

func TestAgentAlert(t *testing.T) {
	const (
		starting = proto.StateStarting
		idle     = proto.StateIdle
		working  = proto.StateWorking
		waiting  = proto.StateWaiting
	)
	for _, c := range []struct {
		name                string
		prev, next          string
		errPending, sawWork bool
		want                string
	}{
		{"turn done", working, idle, false, true, proto.AlertDone},
		{"sent, screen not caught up", working, idle, false, false, ""},
		{"approval needed", working, waiting, false, true, proto.AlertPermission},
		{"approval needed off the screen", working, waiting, false, false, proto.AlertPermission},
		{"approved and done", waiting, idle, false, true, proto.AlertDone},
		{"waiting, then idle without work", waiting, idle, false, false, ""},
		{"error", working, idle, true, true, proto.AlertError},
		{"error while idle", idle, idle, true, false, proto.AlertError},
		{"start up", starting, idle, false, false, ""},
		{"start up asking to trust", starting, waiting, false, false, ""},
		{"start up with an error", starting, idle, true, false, ""},
		{"still working", working, working, false, true, ""},
		{"idle to waiting", idle, waiting, false, false, ""},
		{"answered", waiting, working, false, true, ""},
	} {
		if got := agentAlert(c.prev, c.next, c.errPending, c.sawWork); got != c.want {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}
}

func TestProgramStatuses(t *testing.T) {
	b := []byte("x\x1b]7501;state=working:kind=turn\x07y\x1b]7501;kind=a:state=error\x1b\\z\x1b]7501;nothing\x07")
	if got := fmt.Sprint(programStatuses(b)); got != "[working error]" {
		t.Errorf("got %s", got)
	}
	if got := programStatuses([]byte("plain")); got != nil {
		t.Errorf("plain: %v", got)
	}
}

// agentScreen drives a live agent session as a TUI would, frame by frame.
type agentScreen struct {
	t   *testing.T
	l   *live
	rec *alertRecorder
}

func newAgentScreen(t *testing.T) *agentScreen {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	rec := &alertRecorder{}
	l := newLive(&Manager{store: st, n: rec}, store.Session{ID: "a1"}, "")
	l.term = vt10x.New(vt10x.WithSize(80, 24))
	l.state = proto.StateIdle
	// The reply streaming off the screen is Claude Code's; this live has
	// no process for it to look at.
	l.streamTimer = time.NewTimer(time.Hour)
	l.streamTimer.Stop()
	t.Cleanup(func() {
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.menuCheck != nil {
			l.menuCheck.Stop()
		}
	})
	return &agentScreen{t, l, rec}
}

// animate redraws a spinner every 50ms for d, as a turn's does.
func (a *agentScreen) animate(d time.Duration, line string) {
	for i, end := 0, time.Now().Add(d); time.Now().Before(end); i++ {
		a.l.watchAgentScreen([]byte(fmt.Sprintf("\x1b[H\x1b[2K%c %s", `|/-\`[i%4], line)))
		time.Sleep(50 * time.Millisecond)
	}
}

func (a *agentScreen) kinds() []string {
	a.rec.mu.Lock()
	defer a.rec.mu.Unlock()
	var out []string
	for _, c := range a.rec.calls {
		out = append(out, c.kind)
	}
	return out
}

func (a *agentScreen) settle() { time.Sleep(agentSettle + 200*time.Millisecond) }

func (a *agentScreen) want(kinds ...string) {
	a.t.Helper()
	if got, want := fmt.Sprint(a.kinds()), fmt.Sprint(kinds); got != want {
		a.t.Fatalf("alerts %s, want %s", got, want)
	}
}

// A TUI animates a spinner for the whole of its turn, so its screen does
// not settle until the turn is over: the turn is still seen, and its end
// alerted.
func TestAgentSpinnerTurn(t *testing.T) {
	a := newAgentScreen(t)
	a.l.setState(proto.StateWorking, false) // the prompt was sent
	a.animate(2500*time.Millisecond, "Thinking (esc to interrupt)")
	a.want() // nothing while it works, a forced read included
	a.l.watchAgentScreen([]byte("\x1b[H\x1b[2K> "))
	a.settle()
	a.want(proto.AlertDone)
}

// A frame drawn without its spinner, read before the screen settles, is
// not the end of the turn.
func TestAgentHalfDrawnFrame(t *testing.T) {
	a := newAgentScreen(t)
	a.l.setState(proto.StateWorking, false)
	for end := time.Now().Add(2500 * time.Millisecond); time.Now().Before(end); {
		a.l.watchAgentScreen([]byte("\x1b[H\x1b[2Kdrawing"))
		time.Sleep(50 * time.Millisecond)
	}
	a.l.mu.Lock()
	state := a.l.state
	a.l.mu.Unlock()
	if state != proto.StateWorking {
		t.Fatalf("state %s while still drawing", state)
	}
	a.want()
}

// An approval given in the terminal, and the work after it, end in a
// "done".
func TestAgentApprovedTurn(t *testing.T) {
	a := newAgentScreen(t)
	a.l.setState(proto.StateWorking, false)
	a.l.watchAgentScreen([]byte("\x1b]7501;state=working\x07"))
	a.animate(300*time.Millisecond, "Working (esc to interrupt)")
	a.l.watchAgentScreen([]byte("\x1b]7501;state=blocked\x07\x1b[H\x1b[2KAllow running ls? [y/n]"))
	a.settle()
	a.want(proto.AlertPermission)
	a.l.watchAgentScreen([]byte("\x1b]7501;state=working\x07"))
	a.animate(300*time.Millisecond, "Working (esc to interrupt)")
	a.l.watchAgentScreen([]byte("\x1b]7501;state=idle\x07\x1b[H\x1b[2K> "))
	a.settle()
	a.want(proto.AlertPermission, proto.AlertDone)
}

// Each turn's error is alerted, even right after another's, and even when
// the screen never settled in between.
func TestAgentErrors(t *testing.T) {
	a := newAgentScreen(t)
	a.l.setState(proto.StateWorking, false)
	a.l.watchAgentScreen([]byte("\x1b]7501;state=working\x07\x1b]7501;state=error\x07"))
	a.settle()
	a.want(proto.AlertError)
	a.l.setState(proto.StateWorking, false)
	a.l.watchAgentScreen([]byte("\x1b]7501;state=working\x07\x1b]7501;state=error\x07"))
	a.settle()
	a.want(proto.AlertError, proto.AlertError)
}

func TestQuestionText(t *testing.T) {
	in := json.RawMessage(`{"questions":[{"question":"Which database?\nPick one.","options":[{"label":"A"}]},{"question":"Second?"}]}`)
	if got := questionText(in); got != "Which database?" {
		t.Errorf("got %q", got)
	}
	for _, in := range []string{``, `{}`, `{"questions":[]}`, `not json`} {
		if got := questionText(json.RawMessage(in)); got != "" {
			t.Errorf("%q: got %q", in, got)
		}
	}
}

func TestDescribeToolDetail(t *testing.T) {
	if got := describeTool("Bash", json.RawMessage(`{"command":"go test ./...\nmore"}`)); got != "Bash: go test ./..." {
		t.Errorf("got %q", got)
	}
}

type alertCall struct{ id, kind, title, detail string }

type alertRecorder struct {
	Notifier // only Alert is called
	mu       sync.Mutex
	calls    []alertCall
}

func (r *alertRecorder) Alert(id, kind, title, detail string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.calls = append(r.calls, alertCall{id, kind, title, detail})
}

func (r *alertRecorder) last(t *testing.T) alertCall {
	t.Helper()
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.calls) == 0 {
		t.Fatal("no alert")
	}
	return r.calls[len(r.calls)-1]
}

// A finished turn's alert carries the turn's reply: from the Stop hook,
// from the transcript once it catches up, and never the last turn's.
func TestAlertDone(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "s1", Title: "Fix the bug"}); err != nil {
		t.Fatal(err)
	}
	rec := &alertRecorder{}
	l := &live{m: &Manager{store: st, n: rec}, id: "s1"}

	l.alertDone("All done.\nDetails follow.", 0)
	if got := rec.last(t); got != (alertCall{"s1", proto.AlertDone, "Fix the bug", "All done."}) {
		t.Fatalf("from the hook: %+v", got)
	}

	// The transcript has the reply only after the hook.
	l.mu.Lock()
	l.lastText, l.texts, l.textsAtPrompt = "old reply", 1, 1
	seen := l.texts
	l.mu.Unlock()
	go func() {
		time.Sleep(200 * time.Millisecond)
		l.mu.Lock()
		l.lastText, l.texts = "new reply", 2
		l.mu.Unlock()
	}()
	l.alertDone("", seen)
	if got := rec.last(t); got.detail != "new reply" {
		t.Fatalf("from the transcript: %+v", got)
	}

	// A turn with no text of its own: not the last turn's reply.
	l.mu.Lock()
	l.textsAtPrompt = l.texts
	seen = l.texts
	l.mu.Unlock()
	l.alertDone("", seen)
	if got := rec.last(t); got.detail != "" {
		t.Fatalf("no reply: %+v", got)
	}

	// The reply was read before the hook came.
	l.mu.Lock()
	l.lastText, l.texts = "quick reply", l.texts+1
	seen = l.texts
	l.mu.Unlock()
	l.alertDone("", seen)
	if got := rec.last(t); got.detail != "quick reply" {
		t.Fatalf("read before the hook: %+v", got)
	}
}

// A turn that ends with Claude's agents or workflows still running is not
// finished: its alert says so.
func TestAlertDoneWithBackground(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutSession(store.Session{ID: "s1", Title: "Big job"}); err != nil {
		t.Fatal(err)
	}
	rec := &alertRecorder{}
	l := &live{m: &Manager{store: st, n: rec}, id: "s1"}
	l.workflows = []proto.WorkflowRun{{ID: "wf_1", Running: true}}
	l.alertDone("Started the review.", 0)
	if got := rec.last(t); got.kind != proto.AlertBackground || got.detail != "Started the review." {
		t.Fatalf("with a workflow running: %+v", got)
	}
	l.workflows = []proto.WorkflowRun{{ID: "wf_1"}}
	l.agents = []proto.AgentInfo{{ID: "a1", Running: true}}
	l.alertDone("Waiting on the agent.", 0)
	if got := rec.last(t); got.kind != proto.AlertBackground {
		t.Fatalf("with an agent running: %+v", got)
	}
	l.agents = []proto.AgentInfo{{ID: "a1"}}
	l.alertDone("All done.", 0)
	if got := rec.last(t); got.kind != proto.AlertDone {
		t.Fatalf("all finished: %+v", got)
	}
}
