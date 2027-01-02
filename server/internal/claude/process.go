// Package claude runs interactive Claude Code sessions in pseudo-terminals
// and reads what they record in their transcripts.
package claude

import (
	"bytes"
	"errors"
	"fmt"
	"maps"
	"os"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
)

const (
	DefaultCols = 120
	DefaultRows = 40
	// scrollback is how much raw terminal output is kept for a client that
	// attaches to the terminal view later.
	scrollback = 512 << 10
	// A recent replay, including terminal modes, fits in the 64 KiB
	// resumable stream window. Tolerate ordinary bursts before resetting.
	recentReplay = 60 << 10
	recentLag    = 192 << 10
	// kept is how far behind a terminal may be and still get all of the
	// output (see Follower): a burst on a slow connection, say.
	kept = 1 << 20
)

// Keys are the named keys clients may send.
var Keys = map[string]string{
	"enter":     "\r",
	"esc":       "\x1b",
	"up":        "\x1b[A",
	"down":      "\x1b[B",
	"right":     "\x1b[C",
	"left":      "\x1b[D",
	"tab":       "\t",
	"shift-tab": "\x1b[Z",
	"backspace": "\x7f",
	"ctrl-c":    "\x03",
	"ctrl-d":    "\x04",
	"ctrl-l":    "\x0c",
}

type Spec struct {
	Path string // claude executable
	Args []string
	Dir  string
	Env  []string // added to the daemon's environment
	Cols int
	Rows int

	// Account is the config dir of the Claude account to run on
	// (account.go); empty: the machine's own.
	Account string
}

// Process is one claude TUI running in a PTY.
type Process struct {
	pty tty

	// writeMu guards every use of the PTY's descriptor other than the
	// read loop's, and closed, so none races with the close.
	writeMu sync.Mutex
	closed  bool

	mu         sync.Mutex
	buf        []byte // the output kept
	generation string
	start      int64 // where in all the output buf starts
	base       modes // the terminal modes where buf starts
	subs       map[int]func([]byte)
	followers  map[*Follower]func()
	nextSub    int
	cols       int
	rows       int
	resized    time.Time   // when the size last changed
	settle     *time.Timer // repaints once the size has settled (see Resize)

	done     chan struct{}
	exitErr  error
	stopping atomic.Bool
}

func Start(s Spec) (*Process, error) {
	if s.Cols <= 0 {
		s.Cols = DefaultCols
	}
	if s.Rows <= 0 {
		s.Rows = DefaultRows
	}
	env := append(AccountEnv(cleanEnv(os.Environ()), s.Account), "TERM=xterm-256color", "COLORTERM=truecolor")
	env = append(env, s.Env...)
	t, err := startTTY(s.Path, s.Args, s.Dir, env, s.Cols, s.Rows)
	if err != nil {
		return nil, err
	}
	p := &Process{
		pty: t, subs: map[int]func([]byte){}, followers: map[*Follower]func(){},
		cols: s.Cols, rows: s.Rows, done: make(chan struct{}),
	}
	go p.readLoop()
	return p, nil
}

// sessionEnv are variables a running Claude Code sets for its own
// children. Inherited (when sailboat itself was started from inside Claude
// Code), they make claude act as a child session that writes no
// transcript of its own.
var sessionEnv = map[string]bool{
	"CLAUDECODE":                   true,
	"CLAUDE_PID":                   true,
	"CLAUDE_EFFORT":                true,
	"CLAUDE_CODE_ENTRYPOINT":       true,
	"CLAUDE_CODE_EXECPATH":         true,
	"CLAUDE_CODE_SESSION_ID":       true,
	"CLAUDE_CODE_CHILD_SESSION":    true,
	"CLAUDE_CODE_SESSION_ATTENDED": true,
	"CLAUDE_CODE_MESSAGING_SOCKET": true,
	"CLAUDE_CODE_MESSAGING_TOKEN":  true,
	// Set by hosts that embed Claude Code (its desktop app, the SDK).
	"CLAUDE_CODE_BRIDGE_SESSION_ID":   true,
	"CLAUDE_CODE_HOST_SESSION_ID":     true,
	"CLAUDE_CODE_DESKTOP_APP_VERSION": true,
	"CLAUDE_AGENT_SDK_VERSION":        true,
	// A background job's worker: hooks inherited with it stay quiet.
	"CLAUDE_JOB_DIR": true,
}

// cleanEnv drops variables that would make the child think it is nested
// inside another Claude Code or Orca session.
func cleanEnv(env []string) []string {
	out := env[:0:0]
	for _, kv := range env {
		k, _, _ := strings.Cut(kv, "=")
		switch {
		case sessionEnv[k], k == "TERM", k == "COLORTERM":
		case strings.HasPrefix(k, "ORCA_"), strings.HasPrefix(k, "RCLD_"):
		default:
			out = append(out, kv)
		}
	}
	return out
}

// output is a chunk read from the PTY, for those subscribed when it was.
type output struct {
	chunk []byte
	subs  []func([]byte)
}

func (p *Process) readLoop() {
	// Subscribers read the screen, which takes longer than reading the PTY
	// and waits for the session's lock: on a goroutine of their own, they
	// do not hold up the output on its way to the terminals.
	outputs, handled := make(chan output, 256), make(chan struct{})
	go func() {
		defer close(handled)
		for o := range outputs {
			for _, fn := range o.subs {
				fn(o.chunk)
			}
		}
	}()
	b := make([]byte, 32<<10)
	for {
		n, err := p.pty.Read(b)
		if n > 0 {
			chunk := append([]byte(nil), b[:n]...)
			p.mu.Lock()
			p.buf = append(p.buf, chunk...)
			if len(p.buf) > kept*5/4 {
				// More than needed goes, so this is not a copy per read once
				// there is enough.
				cut := p.cutLocked(kept)
				p.base.scan(p.buf[:cut])
				p.buf = append([]byte(nil), p.buf[cut:]...)
				p.start += int64(cut)
			}
			subs := make([]func([]byte), 0, len(p.subs))
			for _, fn := range p.subs {
				subs = append(subs, fn)
			}
			for _, notify := range p.followers {
				notify()
			}
			p.mu.Unlock()
			outputs <- output{chunk, subs}
		}
		if err != nil {
			break
		}
	}
	close(outputs)
	<-handled
	err := p.pty.Wait()
	p.writeMu.Lock()
	p.closed = true
	p.pty.Close()
	p.writeMu.Unlock()
	if p.stopping.Load() {
		err = nil // we asked it to go
	}
	p.exitErr = err
	close(p.done)
}

// cutLocked is where the last most bytes of the output kept start, or a
// little later: at an escape, not inside one.
func (p *Process) cutLocked(most int) int {
	cut := max(len(p.buf)-most, 0)
	if cut > 0 {
		if i := bytes.IndexByte(p.buf[cut:min(cut+256, len(p.buf))], 0x1b); i >= 0 {
			cut += i
		}
	}
	return cut
}

// replayLocked returns the scrollback, and the terminal modes it starts in.
func (p *Process) replayLocked(limit int) ([]byte, modes) {
	cut := p.cutLocked(limit)
	m := maps.Clone(p.base)
	m.scan(p.buf[:cut])
	return p.buf[cut:], m
}

// Subscribe calls fn with every chunk of output, in order, and returns the
// scrollback accumulated so far. Whoever cannot take all of it as it comes
// follows the output instead (see Follow).
func (p *Process) Subscribe(fn func([]byte)) (snapshot []byte, cancel func()) {
	p.mu.Lock()
	defer p.mu.Unlock()
	id := p.nextSub
	p.nextSub++
	p.subs[id] = fn
	// The modes set in output since dropped (the alternate screen, mouse
	// reporting, bracketed paste) come first, or a terminal attached late
	// would not have them.
	buf, m := p.replayLocked(scrollback)
	return append(m.sequence(), buf...), func() {
		p.mu.Lock()
		delete(p.subs, id)
		p.mu.Unlock()
	}
}

// Watch calls fn with all of the output, in order: what there is already,
// before Watch returns, and then every chunk as it comes. A dialog drawn
// before anyone watched would otherwise never be seen.
func (p *Process) Watch(fn func([]byte)) {
	var first sync.Mutex // held until fn has had what there was
	first.Lock()
	defer first.Unlock()
	snap, _ := p.Subscribe(func(b []byte) {
		first.Lock()
		first.Unlock()
		fn(b)
	})
	if len(snap) > 0 {
		fn(snap)
	}
}

// Follower reads a process's output at its own pace, from what is kept of it:
// however far behind it is, it holds up neither the process nor anyone
// else, and nothing piles up for it.
type Follower struct {
	p          *Process
	recent     bool
	pos        int64 // in all the output; -1 before the first read
	generation string
}

// Follow returns a reader of the output, scrollback first. notify is called
// when there is more to read; it must not block or call p.
func (p *Process) Follow(notify func()) *Follower {
	f, _ := p.FollowFrom(notify, "", 0)
	return f
}

// FollowFrom resumes a checkpoint only while its process and output still exist.
func (p *Process) FollowFrom(notify func(), generation string, offset int64) (*Follower, bool) {
	return p.followFrom(notify, generation, offset, false)
}

// FollowRecent limits both initial replay and catch-up after a long pause.
func (p *Process) FollowRecent(notify func(), generation string, offset int64) (*Follower, bool) {
	return p.followFrom(notify, generation, offset, true)
}

func (p *Process) followFrom(notify func(), generation string, offset int64, recent bool) (*Follower, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.generation == "" {
		p.generation = uuid.NewString()
	}
	f := &Follower{p: p, pos: -1, generation: p.generation, recent: recent}
	resumed := generation == p.generation && offset >= p.start && offset <= p.start+int64(len(p.buf))
	if recent && p.start+int64(len(p.buf))-offset > recentLag {
		resumed = false
	}
	if resumed {
		f.pos = offset
	}
	p.followers[f] = notify
	return f, resumed
}

// Cursor is the next output offset after Next. The follower has one reader.
func (f *Follower) Cursor() (string, int64) {
	return f.generation, f.pos
}

// replayLimitLocked returns zero for a contiguous read. Caller holds p.mu.
func (f *Follower) replayLimitLocked() int {
	if f.recent && (f.pos < f.p.start || f.p.start+int64(len(f.p.buf))-f.pos > recentLag) {
		return recentReplay
	}
	if f.pos < f.p.start {
		return scrollback
	}
	return 0
}

// Pending is how much output there is to read, and whether the next read
// is a replay.
func (f *Follower) Pending() (n int, replay bool) {
	f.p.mu.Lock()
	defer f.p.mu.Unlock()
	if limit := f.replayLimitLocked(); limit > 0 {
		return min(len(f.p.buf), limit), true
	}
	return int(f.p.start + int64(len(f.p.buf)) - f.pos), false
}

// Next returns the output that follows what was last returned, at most
// most bytes of it. The first read, and one after falling so far behind
// that the output is no longer kept, is a replay of the selected scrollback for
// a terminal cleared first.
func (f *Follower) Next(most int) (b []byte, replay bool) {
	p := f.p
	p.mu.Lock()
	defer p.mu.Unlock()
	end := p.start + int64(len(p.buf))
	if limit := f.replayLimitLocked(); limit > 0 {
		buf, m := p.replayLocked(limit)
		seq := m.sequence()
		if f.pos >= 0 {
			// The terminal was left in the middle of something.
			seq = m.restore()
		}
		f.pos = end
		return append(seq, buf...), true
	}
	b = p.buf[f.pos-p.start:]
	b = append([]byte(nil), b[:min(len(b), most)]...)
	f.pos += int64(len(b))
	return b, false
}

// Close ends the notifications.
func (f *Follower) Close() {
	f.p.mu.Lock()
	delete(f.p.followers, f)
	f.p.mu.Unlock()
}

var ErrExited = errors.New("claude has exited")

func (p *Process) Write(b []byte) error {
	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	if p.closed {
		return ErrExited
	}
	_, err := p.pty.Write(b)
	return err
}

// setsize gives the PTY the size last asked for, read under writeMu so that
// of two calls at once the later one never leaves an older size; nudged
// makes it a row off.
func (p *Process) setsize(nudged bool) error {
	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	if p.closed {
		return ErrExited
	}
	cols, rows := p.Size()
	if nudged {
		if rows > 1 {
			rows--
		} else {
			rows++
		}
	}
	return p.pty.Resize(cols, rows)
}

// SendText types a prompt and submits it.
//
// It is typed, not pasted: Claude Code wraps a pasted prompt of several
// lines in <pasted_content> and shows it folded, as if the user had
// pasted it. Line breaks go in as LF, which Claude Code's input takes as a
// new line (CR submits), and the text goes in small pieces with a pause
// between them, since a large piece arriving at once is taken for a paste
// too. The Enter that submits follows separately.
func (p *Process) SendText(text string) error { return TypeText(p, text) }

// TypeText is SendText to any terminal input w.
func TypeText(w interface{ Write([]byte) error }, text string) error {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	if text == "" {
		return w.Write([]byte("\r"))
	}
	for i, piece := range typingPieces(text) {
		if i > 0 {
			time.Sleep(10 * time.Millisecond)
		}
		if err := w.Write([]byte(piece)); err != nil {
			return err
		}
	}
	time.Sleep(150 * time.Millisecond)
	return w.Write([]byte("\r"))
}

// ClearLines empties Claude Code's input box of up to n lines, with the
// cursor at its end, and does not interrupt a turn as Ctrl+C or Esc
// would: Ctrl+U takes a line's text, Backspace the line break before it.
// Either does nothing in an empty box.
func ClearLines(w interface{ Write([]byte) error }, n int) error {
	for range n {
		for _, k := range []byte{0x15, 0x7f} {
			if err := w.Write([]byte{k}); err != nil {
				return err
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	return nil
}

// typingPieces cuts text into what SendText writes at a time: lines, and
// long lines in pieces of at most 200 bytes, never inside a character.
//
// A first character that switches Claude Code's input mode when typed
// ("#", "?") goes in as a paste of its own, which is taken as text, and a
// tab, which would start completion, as spaces.
func typingPieces(text string) []string {
	const most = 200
	text = strings.ReplaceAll(text, "\t", "    ")
	var out []string
	if r := text[0]; r == '#' || r == '?' {
		out = append(out, "\x1b[200~"+text[:1]+"\x1b[201~")
		text = text[1:]
	}
	for _, line := range strings.SplitAfter(text, "\n") {
		for len(line) > most {
			cut := most
			for cut > 0 && !utf8.RuneStart(line[cut]) {
				cut--
			}
			out = append(out, line[:cut])
			line = line[cut:]
		}
		if line != "" {
			out = append(out, line)
		}
	}
	return out
}

// SendNow sends the messages queued while Claude works, cutting its turn
// short: Ctrl+X then Ctrl+S, a chord Claude Code reads as two keys.
func (p *Process) SendNow() error {
	if err := p.Write([]byte{0x18}); err != nil {
		return err
	}
	time.Sleep(150 * time.Millisecond)
	return p.Write([]byte{0x13})
}

func (p *Process) Key(name string) error {
	seq, ok := Keys[name]
	if !ok {
		return fmt.Errorf("unknown key %q", name)
	}
	return p.Write([]byte(seq))
}

const (
	// resizeBurst is how close two size changes are for the program to
	// maybe see only the last of them.
	resizeBurst = time.Second
	// resizeSettle is how long after the last of them it repaints.
	resizeSettle = 250 * time.Millisecond
)

// Resize sets the terminal's size. A size that changes and comes back
// before the program looks (a pane laid out twice) is no change to it, and
// it goes on drawing only what differs from a screen that the app's
// terminal has meanwhile cut: after such a burst it is made to repaint.
func (p *Process) Resize(cols, rows int) error {
	if cols <= 0 || rows <= 0 {
		return nil
	}
	p.mu.Lock()
	if cols == p.cols && rows == p.rows {
		p.mu.Unlock()
		return nil
	}
	p.cols, p.rows = cols, rows
	now := time.Now()
	if now.Sub(p.resized) < resizeBurst {
		if p.settle != nil {
			p.settle.Stop()
		}
		p.settle = time.AfterFunc(resizeSettle, p.Repaint)
	}
	p.resized = now
	p.mu.Unlock()
	return p.setsize(false)
}

// Repaint is Redraw for a program that draws the whole screen (on the
// alternate one). A shell's prompt is left alone: the terminal wraps its
// lines again by itself.
func (p *Process) Repaint() {
	p.mu.Lock()
	m := maps.Clone(p.base)
	m.scan(p.buf)
	p.mu.Unlock()
	if m[1049] || m[1047] || m[47] {
		p.Redraw()
	}
}

// Redraw makes the TUI repaint, by nudging the window size, so that a
// newly attached terminal gets a clean screen.
func (p *Process) Redraw() {
	_ = p.setsize(true)
	time.Sleep(50 * time.Millisecond)
	// The size asked for by now, which may have changed meanwhile.
	_ = p.setsize(false)
}

func (p *Process) Size() (cols, rows int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.cols, p.rows
}

func (p *Process) Done() <-chan struct{} { return p.done }

// Err is why the process exited; valid after Done is closed.
func (p *Process) Err() error { return p.exitErr }

func (p *Process) Pid() int { return p.pty.Pid() }

// Stop asks claude to exit and kills it if it has not after a grace period.
func (p *Process) Stop() {
	select {
	case <-p.done:
		return
	default:
	}
	p.stopping.Store(true)
	_ = p.pty.Hangup()
	select {
	case <-p.done:
	case <-time.After(3 * time.Second):
		_ = p.pty.Kill()
		<-p.done
	}
}

// Screen watches terminal output for dialogs the hooks cannot see. Only
// the folder trust dialog matters today.
type Screen struct {
	text   []byte // normalized output since the last detection
	recent []byte // the last few KB of normalized output
	mode   string // permission mode from the footer, "" until seen
}

// modeMarkers are the footer texts for each permission mode, whitespace
// removed. Shift+Tab cycles default → acceptEdits → plan →
// bypassPermissions (when allowed) → auto.
var modeMarkers = map[string]string{
	"manualmodeon":        "default",
	"accepteditson":       "acceptEdits",
	"planmodeon":          "plan",
	"bypasspermissionson": "bypassPermissions",
	"automodeon":          "auto",
}

// Mode is the permission mode the footer last showed.
func (s *Screen) Mode() string { return s.mode }

func (s *Screen) scanMode(tail string) {
	best := -1
	for marker, mode := range modeMarkers {
		if i := strings.LastIndex(tail, marker); i > best {
			best, s.mode = i, mode
		}
	}
}

var (
	escapes    = regexp.MustCompile(`\x1b(\[[0-9;?<>=]*[ -/]*[@-~]|\][^\x07\x1b]*(\x07|\x1b\\)|[()][0-9A-Za-z]|[=>78MDEc])`)
	whitespace = regexp.MustCompile(`\s+`)
)

// Markers are matched with whitespace removed, because the TUI often
// positions words with cursor moves rather than spaces.
const (
	trustMarker   = "Yes,Itrustthisfolder"
	trustSelected = "❯Yes,Itrustthisfolder"
)

// Feed adds output and reports whether the trust dialog appeared in it.
func (s *Screen) Feed(b []byte) bool {
	clean := whitespace.ReplaceAll(escapes.ReplaceAll(b, nil), nil)
	s.text = append(s.text, clean...)
	if len(s.text) > 8<<10 {
		s.text = append([]byte(nil), s.text[len(s.text)-4<<10:]...)
	}
	s.recent = append(s.recent, clean...)
	if len(s.recent) > 8<<10 {
		s.recent = append([]byte(nil), s.recent[len(s.recent)-4<<10:]...)
	}
	// The footer can arrive split across chunks; look a little further back.
	from := len(s.recent) - len(clean) - 32
	if from < 0 {
		from = 0
	}
	s.scanMode(strings.ToLower(string(s.recent[from:])))
	if strings.Contains(string(s.text), trustMarker) {
		s.text = s.text[:0]
		return true
	}
	return false
}

// BtwPanel is what the screen shows of /btw: a side panel on a wide
// terminal, an overlay that takes all typing on a narrow one.
type BtwPanel int

const (
	BtwNone            BtwPanel = iota // neither
	BtwOverlay                         // overlay, the answer on its way
	BtwOverlayAnswered                 // overlay, c copies the answer
	BtwUnfocused                       // panel, typing goes to the main input
	BtwAnswering                       // panel focused, the answer on its way
	BtwAnswered                        // panel focused, ctrl+x c copies the answer
	BtwNoAnswer                        // panel focused, it got none
)

// ReadBtwPanel tells the state from the footer. The panel's names its copy
// key only when very wide, so that is not what is looked for there.
func ReadBtwPanel(screen string) BtwPanel {
	s := whitespace.ReplaceAllString(screen, "")
	switch {
	case strings.Contains(s, "ctocopy·ftofork"):
		return BtwOverlayAnswered
	case strings.Contains(s, "▔▔▔") && strings.Contains(s, "/btw") && strings.Contains(s, "esctoclose"):
		return BtwOverlay
	case strings.Contains(s, "ctrl+xtabtotypehere"):
		return BtwUnfocused
	case strings.Contains(s, "esctostop·ctrl+x"):
		return BtwAnswering
	case !strings.Contains(s, "esctogoback·ctrl+x"):
		return BtwNone
	case strings.Contains(s, "✘Noanswer"):
		return BtwNoAnswer
	}
	return BtwAnswered
}

// TrustYesSelected reports whether the latest drawing of the trust dialog
// has the cursor on "Yes".
func (s *Screen) TrustYesSelected() bool {
	r := string(s.recent)
	yes := strings.LastIndex(r, trustSelected)
	return yes >= 0 && yes >= strings.LastIndex(r, "❯No,exit")
}
