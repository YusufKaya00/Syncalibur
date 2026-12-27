package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Event kinds produced by parseLogLine.
const (
	kindSettle = "settle"
	kindBatch  = "batch"
	kindCommit = "commit"
	kindPush   = "push"
	kindPushed = "pushed"
	kindPull   = "pull"
	kindRebase = "rebase"
	kindClash  = "clash"
	kindWarn   = "warn"
	kindError  = "error"
	kindInfo   = "info"
)

// Event is one daemon log line; Count > 1 only for collapsed settle events.
type Event struct {
	Time  time.Time
	Kind  string
	Text  string
	Count int
}

const logTimeLayout = "2006-01-02 15:04:05"

// parseLogLine parses "[YYYY-MM-DD HH:MM:SS] <glyph> <text>"; lines without a timestamp (git output) are dropped.
func parseLogLine(line string) (Event, bool) {
	const prefixLen = len("[") + len(logTimeLayout) + len("] ")
	if len(line) < prefixLen || line[0] != '[' || line[prefixLen-2:prefixLen] != "] " {
		return Event{}, false
	}
	ts, err := time.ParseInLocation(logTimeLayout, line[1:prefixLen-2], time.Local)
	if err != nil {
		return Event{}, false
	}
	text := cleanText(line[prefixLen:])
	return Event{Time: ts, Kind: classify(text), Text: text, Count: 1}, true
}

func classify(text string) string {
	has := func(s string) bool { return strings.Contains(text, s) }
	switch {
	case strings.HasPrefix(text, "✦"):
		return kindSettle
	case strings.HasPrefix(text, "⏳"):
		return kindBatch
	case strings.HasPrefix(text, "↗"):
		return kindPush
	case strings.HasPrefix(text, "↙"):
		return kindPull
	case strings.HasPrefix(text, "⇄"):
		return kindRebase
	case strings.HasPrefix(text, "⛨"):
		return kindClash
	case strings.HasPrefix(text, "▲"):
		return kindWarn
	case strings.HasPrefix(text, "✕"):
		return kindError
	case strings.HasPrefix(text, "✓") && has("Push succeeded"):
		return kindPushed
	case strings.HasPrefix(text, "✓") && has("Committed"):
		return kindCommit
	case strings.HasPrefix(text, "✓") && has("Fast-forward pull"):
		return kindPull
	case strings.HasPrefix(text, "✓") && has("Rebase succeeded"):
		return kindRebase
	}
	return kindInfo
}

// appendEvent appends e, merging consecutive settle events, and keeps the newest max events.
func appendEvent(evs []Event, e Event, max int) []Event {
	if n := len(evs); n > 0 && e.Kind == kindSettle && evs[n-1].Kind == kindSettle {
		evs[n-1].Count++
		evs[n-1].Time = e.Time
		return evs
	}
	evs = append(evs, e)
	if len(evs) > max {
		evs = evs[len(evs)-max:]
	}
	return evs
}

// logTail follows an append-only log, returning only complete new lines.
type logTail struct {
	path    string
	off     int64
	partial string
	seen    []string // the last few lines, to find the place again after trim_log rewrote the file
	lost    int      // reads since the place was lost
}

const (
	tailMemory    = 3
	tailLostTries = 4
)

func (t *logTail) remember(lines []string) {
	t.seen = append(t.seen, lines...)
	if extra := len(t.seen) - tailMemory; extra > 0 {
		t.seen = append([]string(nil), t.seen[extra:]...)
	}
}

// readNew returns complete lines appended since the last call. A missing file yields nil, nil. A file that shrank was
// trimmed to its newest part (trim_log): reading goes on after the last line already seen, so nothing is reported twice.
func (t *logTail) readNew() ([]string, error) {
	f, err := os.Open(t.path)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if fi.Size() < t.off || t.lost > 0 {
		return t.findPlace(f, fi.Size())
	}
	if fi.Size() == t.off {
		return nil, nil
	}
	const maxLogTailRead = 2 << 20
	if fi.Size()-t.off > maxLogTailRead {
		t.off = fi.Size() - maxLogTailRead
		t.partial = ""
	}
	if _, err := f.Seek(t.off, io.SeekStart); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(f, maxLogTailRead))
	if err != nil {
		return nil, err
	}
	t.off += int64(len(data))
	return t.complete(t.partial + string(data)), nil
}

// complete splits off the full lines. It works on bytes, so multibyte runes are never cut.
func (t *logTail) complete(text string) []string {
	i := strings.LastIndexByte(text, '\n')
	if i < 0 {
		t.partial = text
		return nil
	}
	t.partial = text[i+1:]
	lines := strings.Split(text[:i], "\n")
	t.remember(lines)
	return lines
}

func (t *logTail) findPlace(f *os.File, size int64) ([]string, error) {
	const maxLogTailRead = 2 << 20
	startOff := int64(0)
	if size > maxLogTailRead {
		startOff = size - maxLogTailRead
		if _, err := f.Seek(startOff, io.SeekStart); err != nil {
			return nil, err
		}
	}
	data, err := io.ReadAll(io.LimitReader(f, maxLogTailRead))
	if err != nil {
		return nil, err
	}
	text := string(data)
	after := -1
	if len(t.seen) > 0 {
		block := strings.Join(t.seen, "\n") + "\n"
		if i := strings.LastIndex("\n"+text, "\n"+block); i >= 0 {
			after = i + len(block)
		}
	}
	if after < 0 {
		// The file may be empty for a moment while it is rewritten. After that, a file without our lines is a new log.
		if t.lost++; t.lost < tailLostTries {
			return nil, nil
		}
		after = len(text)
	}
	t.lost, t.partial = 0, ""
	t.off = startOff + int64(len(data))
	return t.complete(text[after:]), nil
}

// lastLines returns the last n complete lines. size is the offset just after
// the final '\n', so a trailing unterminated fragment is left for readNew.
func lastLines(path string, n int) (lines []string, size int64, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, 0, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, 0, err
	}
	const chunk = 64 << 10
	start := fi.Size()
	var buf []byte
	// n+1 newlines guarantee n complete lines even if the first line is cut.
	for start > 0 && bytes.Count(buf, []byte{'\n'}) <= n {
		step := int64(chunk)
		if step > start {
			step = start
		}
		start -= step
		b := make([]byte, step)
		if _, err := f.ReadAt(b, start); err != nil {
			return nil, 0, err
		}
		buf = append(b, buf...)
	}
	i := bytes.LastIndexByte(buf, '\n')
	if i < 0 {
		return nil, start, nil
	}
	size = start + int64(i) + 1
	buf = buf[:i]
	if start > 0 { // first line may be partial
		j := bytes.IndexByte(buf, '\n')
		if j < 0 {
			return nil, size, nil
		}
		buf = buf[j+1:]
	}
	lines = strings.Split(string(buf), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return lines, size, nil
}

type watchState struct {
	Repo         string
	State        repoState
	Remotes      []string
	TwoWay       bool
	PullInterval int
	LastPush     time.Time // zero → "last push —"
	Events       []Event
	PacketRow    int // 0 push row, 1 pull row
	PacketFrame  int // -1 none, 0..11 position
	ErrUntil     time.Time
	Now          time.Time
	Notice       string // replaces the key hints in the status bar
}

func eventColor(kind string) string {
	switch kind {
	case kindCommit, kindPushed, kindPull, kindRebase:
		return cGreen
	case kindClash, kindError:
		return cRed
	case kindWarn:
		return cAmber
	case kindPush:
		return cGold
	}
	return cSlate
}

// laneRow draws prefix + track (packet at frame/11) + suffix; reverse flips the packet direction.
func laneRow(prefix string, track int, arrow string, arrowLeft bool, suffix string, frame int, reverse bool) string {
	t := []rune(strings.Repeat("─", track))
	if frame >= 0 {
		pos := frame * (track - 1) / 11
		if reverse {
			pos = track - 1 - pos
		}
		t[pos] = '●'
	}
	if arrowLeft {
		return prefix + arrow + string(t) + suffix
	}
	return prefix + string(t) + arrow + suffix
}

func renderWatch(st watchState, width, height int) []string {
	out := make([]string, height)
	if width < 60 || height < 16 {
		if height > 0 {
			out[0] = cutCells("enlarge the terminal (60x16)", 0, width)
		}
		return out
	}
	paint := func(col, s string) string { return col + cutCells(s, 0, width) + cReset }
	rule := paint(cDark, strings.Repeat("─", width))

	mode := "one-way"
	if st.TwoWay {
		mode = "two-way"
	}
	branch := cleanText(st.State.Branch)
	if branch == "" {
		branch = "detached HEAD"
	}
	out[0] = paint(cBold+cGold, fmt.Sprintf("Syncalibur watch · %s · %s · %s · %s", cleanText(st.Repo), branch, mode, st.State.Mode))
	out[1] = rule

	laneCol := func(c string) string {
		if st.Now.Before(st.ErrUntil) {
			return cRed
		}
		return c
	}
	remotes := strings.Join(st.Remotes, " · ")
	track := min(30, max(4, width-len("  this machine  ")-3-cellWidth(remotes)))
	pf := func(row int) int {
		if st.PacketRow == row {
			return st.PacketFrame
		}
		return -1
	}
	out[2] = paint(laneCol(cGold), laneRow("  this machine  ", track, "▶", false, "  "+remotes, pf(0), false))
	if st.TwoWay {
		out[3] = paint(laneCol(cCyan), laneRow("                ", track, "◀", true, fmt.Sprintf("  pull every %ds", st.PullInterval), pf(1), true))
	} else {
		out[3] = paint(cDim, "                pull off")
	}
	out[4] = rule

	rows := height - 7
	evs := st.Events
	if len(evs) > rows {
		evs = evs[len(evs)-rows:]
	}
	for i, e := range evs {
		suffix := ""
		if e.Count > 1 {
			suffix = fmt.Sprintf(" · ×%d", e.Count)
		}
		text := cutCells(e.Text, 0, width-10-cellWidth(suffix))
		out[5+rows-len(evs)+i] = paint(eventColor(e.Kind), e.Time.Format("15:04:05")+"  "+text+suffix)
	}
	out[height-2] = rule

	label := st.State.label()
	state := label.Icon + " " + label.Text
	if label.Key == "OFF" {
		state = "daemon stopped"
	} else if !st.State.Daemon {
		state = "daemon stopped, " + state
	}
	push := "—"
	if !st.LastPush.IsZero() {
		push = st.LastPush.Format("15:04:05")
	}
	head := st.State.Head
	if len(head) > 7 {
		head = head[:7]
	}
	tail := "q quit  s sync  p pause"
	if st.Notice != "" {
		tail = st.Notice
	}
	out[height-1] = paint(cBgBar+cWhite, fmt.Sprintf("%s · %s · ahead %s · behind %s · HEAD %s · last push %s",
		tail, state, countText(st.State.Ahead), countText(st.State.Behind), head, push))
	return out
}

// applyEvent records e and starts the lane animation / error flash it implies.
func applyEvent(st *watchState, e Event) {
	st.Events = appendEvent(st.Events, e, 500)
	switch e.Kind {
	case kindPush:
		st.PacketRow, st.PacketFrame = 0, 0
	case kindPull, kindRebase:
		st.PacketRow, st.PacketFrame = 1, 0
	case kindPushed:
		st.LastPush = e.Time
	case kindClash, kindError:
		st.ErrUntil = st.Now.Add(time.Second)
	}
}

func formatPlain(e Event) string {
	s := e.Time.Format("15:04:05") + " " + e.Kind + " " + e.Text
	if e.Count > 1 {
		s += fmt.Sprintf(" ×%d", e.Count)
	}
	return s
}

// refreshRepoState reloads git and daemon state.
func refreshRepoState(st *watchState, repoRoot string) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	st.State = readRepoState(repoRoot, "")
	st.State.loadRefs(ctx)
	if r, err := st.State.git(ctx, "remote"); err == nil {
		st.Remotes = strings.Fields(r)
	}
}

// checkShellScript rejects an empty path or a file bash cannot run (e.g. the engine binary itself).
func checkShellScript(path string) error {
	if path == "" {
		return fmt.Errorf("script not found")
	}
	if strings.HasSuffix(path, ".sh") {
		return nil
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	head := make([]byte, 2)
	if _, err := io.ReadFull(f, head); err != nil || string(head) != "#!" {
		return fmt.Errorf("%s is not a shell script", filepath.Base(path))
	}
	return nil
}

func runWatch(scriptPath, repoRoot string, plain bool) {
	out, err := exec.Command("git", "-C", repoRoot, "rev-parse", "--absolute-git-dir").Output()
	if err != nil {
		fmt.Fprintf(os.Stderr, "syncalibur watch: %s is not a git repository\n", repoRoot)
		os.Exit(2)
	}
	gitDir := strings.TrimSpace(string(out))
	if abs, err := filepath.Abs(repoRootOf(repoRoot)); err == nil {
		repoRoot = abs
	}
	logPath := filepath.Join(gitDir, "syncalibur.log")

	interval, err := strconv.Atoi(os.Getenv("SYNCALIBUR_PULL_INTERVAL"))
	if err != nil {
		interval = 45
	}
	st := watchState{
		Repo: filepath.Base(repoRoot), PullInterval: interval,
		TwoWay: os.Getenv("SYNCALIBUR_BIDIRECTIONAL") != "false", PacketFrame: -1, Now: time.Now(),
	}

	tail := &logTail{path: logPath}
	backlog, size, err := lastLines(logPath, 200)
	if os.IsNotExist(err) {
		st.Notice = "waiting for the daemon to write its first event"
	} else if err != nil {
		st.Notice = "log: " + err.Error()
	}
	tail.off = size
	tail.remember(backlog)
	for _, l := range backlog {
		if e, ok := parseLogLine(l); ok {
			applyEvent(&st, e)
		}
	}
	st.PacketFrame, st.ErrUntil = -1, time.Time{} // history does not animate

	sigCh := endSignals()
	defer signal.Stop(sigCh)

	if plain || !stdoutIsTerminal() {
		signal.Ignore(syscall.SIGPIPE) // writes to a closed pipe return EPIPE instead of killing us
		emit := func(s string) {
			if _, err := fmt.Println(s); err != nil {
				os.Exit(0)
			}
		}
		evs := st.Events
		if len(evs) > 20 {
			evs = evs[len(evs)-20:]
		}
		for _, e := range evs {
			emit(formatPlain(e))
		}
		lastErr := ""
		if os.IsNotExist(err) {
			fmt.Fprintln(os.Stderr, "waiting for the daemon to write its first event")
		} else if err != nil {
			fmt.Fprintf(os.Stderr, "syncalibur watch: log: %v\n", err)
			lastErr = err.Error()
		}
		poll := time.NewTicker(250 * time.Millisecond)
		defer poll.Stop()
		for {
			select {
			case <-sigCh:
				return
			case <-poll.C:
				lines, rerr := tail.readNew()
				if rerr != nil && rerr.Error() != lastErr {
					fmt.Fprintf(os.Stderr, "syncalibur watch: log: %v\n", rerr)
				}
				lastErr = ""
				if rerr != nil {
					lastErr = rerr.Error()
				}
				for _, l := range lines {
					if e, ok := parseLogLine(l); ok {
						emit(formatPlain(e))
					}
				}
			}
		}
	}

	refreshRepoState(&st, repoRoot)

	var screen fullScreen
	screen.enter()
	defer screen.leave()

	winchCh := make(chan os.Signal, 1)
	notifyResize(winchCh)
	defer signal.Stop(winchCh)
	keyCh := readKeys()
	var decoder keyDecoder

	refreshed := make(chan watchState, 1)
	refreshing := false
	startRefresh := func() { // git can be slow; the screen and the keys must not wait for it
		if !refreshing {
			refreshing = true
			go func() {
				var fresh watchState
				refreshRepoState(&fresh, repoRoot)
				refreshed <- fresh
			}()
		}
	}
	results := make(chan commandResult, 1)
	busy := false

	var noticeUntil time.Time // zero → notice stays until replaced
	notify := func(msg string) { st.Notice, noticeUntil = msg, time.Now().Add(3*time.Second) }
	run := func(verb string) {
		if busy {
			notify("still busy")
			return
		}
		args := []string{verb}
		if verb != "save" { // save would take a path for part of its message in older versions; it uses cmd.Dir
			args = append(args, repoRoot)
		}
		if err := checkShellScript(scriptPath); err != nil {
			notify("cannot run syncalibur: " + err.Error())
			return
		}
		busy = true
		st.Notice, noticeUntil = verb+"...", time.Now().Add(5*time.Minute)
		startCommand(verb, repoCommand(scriptPath, repoRoot, args...), results)
	}
	draw := func() {
		rows, cols := getTerminalSize()
		screen.draw(renderWatch(st, cols, rows), cols, rows)
	}
	draw()

	frame := time.NewTicker(50 * time.Millisecond)
	defer frame.Stop()
	poll := time.NewTicker(250 * time.Millisecond)
	defer poll.Stop()
	refresh := time.NewTicker(5 * time.Second)
	defer refresh.Stop()
	for {
		dirty := false
		select {
		case <-sigCh:
			return
		case data, open := <-keyCh:
			if !open {
				return
			}
			for _, k := range decoder.decode(data) {
				if k.Name == "ctrl-c" {
					return
				}
				if k.Pasted {
					continue
				}
				switch k.Rune {
				case 'q', 'Q':
					return
				case 's', 'S':
					switch {
					case !st.State.Daemon:
						run("save")
					case st.State.Paused:
						notify("paused: press p to resume first")
					default:
						run("sync")
					}
				case 'p', 'P':
					if fileExists(filepath.Join(gitDir, "syncalibur.pause")) {
						run("resume")
					} else {
						run("pause")
					}
				default:
					continue
				}
				dirty = true
			}
		case r := <-results:
			busy = false
			if r.Err != nil {
				notify(r.String())
				noticeUntil = time.Now().Add(8 * time.Second)
			} else {
				notify(r.String())
			}
			startRefresh()
			dirty = true
		case fresh := <-refreshed:
			refreshing = false
			st.State, st.Remotes = fresh.State, fresh.Remotes
			dirty = true
		case <-frame.C:
			wasErr := st.Now.Before(st.ErrUntil)
			st.Now = time.Now()
			if st.PacketFrame >= 0 {
				if st.PacketFrame++; st.PacketFrame > 11 {
					st.PacketFrame = -1
				}
				dirty = true
			}
			if wasErr != st.Now.Before(st.ErrUntil) {
				dirty = true
			}
			if st.Notice != "" && !noticeUntil.IsZero() && st.Now.After(noticeUntil) {
				st.Notice, noticeUntil = "", time.Time{}
				dirty = true
			}
		case <-poll.C:
			lines, rerr := tail.readNew()
			if rerr != nil {
				if n := "log: " + rerr.Error(); st.Notice != n {
					st.Notice, noticeUntil, dirty = n, time.Time{}, true
				}
			} else if strings.HasPrefix(st.Notice, "log: ") {
				st.Notice, dirty = "", true
			}
			for _, l := range lines {
				if e, ok := parseLogLine(l); ok {
					if noticeUntil.IsZero() {
						st.Notice = "" // first event replaces the waiting notice
					}
					applyEvent(&st, e)
					dirty = true
				}
			}
		case <-refresh.C:
			startRefresh()
		case <-winchCh:
			dirty = true
		}
		if dirty {
			draw()
		}
	}
}
