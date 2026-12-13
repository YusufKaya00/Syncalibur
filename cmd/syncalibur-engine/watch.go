package main

import (
	"bytes"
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
	text := line[prefixLen:]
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
}

// readNew returns complete lines appended since the last call. A missing file
// yields nil, nil; a file shorter than off is treated as truncated and re-read.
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
	if fi.Size() < t.off {
		t.off, t.partial = 0, ""
	}
	if _, err := f.Seek(t.off, io.SeekStart); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return nil, err
	}
	t.off += int64(len(data))
	// Split on bytes so multibyte runes are never cut; the tail after the last '\n' stays partial.
	buf := t.partial + string(data)
	i := strings.LastIndexByte(buf, '\n')
	if i < 0 {
		t.partial = buf
		return nil, nil
	}
	t.partial = buf[i+1:]
	return strings.Split(buf[:i], "\n"), nil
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
	Repo, Branch, Mode, Head string
	Remotes                  []string
	TwoWay                   bool
	PullInterval             int
	Ahead, Behind            int
	Stale                    bool // git state unknown → "ahead ? · behind ?"
	DaemonAlive              bool
	LastPush                 time.Time // zero → "last push —"
	Events                   []Event
	PacketRow                int // 0 push row, 1 pull row
	PacketFrame              int // -1 none, 0..11 position
	ErrUntil                 time.Time
	Now                      time.Time
	Notice                   string // replaces the key hints in the status bar
}

// truncRunes cuts plain text (no escape codes) to n runes, ending in "…".
// shortcut: every rune counts as width 1 (the glyphs used render single-width); upgrade if wide glyphs appear.
func truncRunes(s string, n int) string {
	r := []rune(s)
	if n <= 0 {
		return ""
	}
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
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
			out[0] = truncRunes("enlarge the terminal (60x16)", width)
		}
		return out
	}
	paint := func(col, s string) string { return col + truncRunes(s, width) + cReset }
	rule := paint(cDark, strings.Repeat("─", width))

	mode := "one-way"
	if st.TwoWay {
		mode = "two-way"
	}
	out[0] = paint(cBold+cGold, fmt.Sprintf("Syncalibur watch · %s · %s · %s · %s", st.Repo, st.Branch, mode, st.Mode))
	out[1] = rule

	laneCol := func(c string) string {
		if st.Now.Before(st.ErrUntil) {
			return cRed
		}
		return c
	}
	remotes := strings.Join(st.Remotes, " · ")
	track := min(30, max(4, width-len("  this machine  ")-3-len([]rune(remotes))))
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
		text := truncRunes(e.Text, width-10-len([]rune(suffix)))
		out[5+rows-len(evs)+i] = paint(eventColor(e.Kind), e.Time.Format("15:04:05")+"  "+text+suffix)
	}
	out[height-2] = rule

	daemon, ahead, behind, push := "stopped", fmt.Sprint(st.Ahead), fmt.Sprint(st.Behind), "—"
	if st.DaemonAlive {
		daemon = "running"
	}
	if st.Stale {
		ahead, behind = "?", "?"
	}
	if !st.LastPush.IsZero() {
		push = st.LastPush.Format("15:04:05")
	}
	tail := "q quit  s sync  p pause"
	if st.Notice != "" {
		tail = st.Notice
	}
	out[height-1] = paint(cBgBar+cWhite, fmt.Sprintf("%s · daemon %s · ahead %s · behind %s · HEAD %s · last push %s", tail, daemon, ahead, behind, st.Head, push))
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

// refreshRepoState reloads git and daemon state; a git failure marks it Stale and keeps old values.
func refreshRepoState(st *watchState, repoRoot string) {
	git := func(args ...string) (string, error) {
		out, err := exec.Command("git", append([]string{"-C", repoRoot}, args...)...).Output()
		return strings.TrimSpace(string(out)), err
	}
	if b, err := git("rev-parse", "--abbrev-ref", "HEAD"); err == nil {
		st.Branch = b
	}
	if r, err := git("remote"); err == nil {
		st.Remotes = strings.Fields(r)
	}
	if h, err := git("rev-parse", "--short", "HEAD"); err == nil {
		st.Head = h
	}
	// No upstream (or any failure) only makes ahead/behind unknown.
	st.Stale = true
	if counts, err := git("rev-list", "--left-right", "--count", "@{u}...HEAD"); err == nil {
		if f := strings.Fields(counts); len(f) == 2 {
			behind, err1 := strconv.Atoi(f[0])
			ahead, err2 := strconv.Atoi(f[1])
			if err1 == nil && err2 == nil {
				st.Behind, st.Ahead, st.Stale = behind, ahead, false
			}
		}
	}
	pidData, err := os.ReadFile(filepath.Join(resolveGitDir(repoRoot), "syncalibur.pid"))
	pid, perr := strconv.Atoi(strings.TrimSpace(string(pidData)))
	st.DaemonAlive = err == nil && perr == nil && pid > 0 && isProcessAlive(pid)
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
	logPath := filepath.Join(gitDir, "syncalibur.log")

	mode := os.Getenv("SYNCALIBUR_MODE")
	if mode == "" {
		mode = "autopilot"
	}
	interval, err := strconv.Atoi(os.Getenv("SYNCALIBUR_PULL_INTERVAL"))
	if err != nil {
		interval = 45
	}
	st := watchState{
		Repo: filepath.Base(repoRoot), Mode: mode, PullInterval: interval,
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
	for _, l := range backlog {
		if e, ok := parseLogLine(l); ok {
			applyEvent(&st, e)
		}
	}
	st.PacketFrame, st.ErrUntil = -1, time.Time{} // history does not animate

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)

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

	sttyOrigCmd := exec.Command("stty", "-g")
	sttyOrigCmd.Stdin = os.Stdin
	sttyOrigOut, _ := sttyOrigCmd.Output()
	sttyOrig := strings.TrimSpace(string(sttyOrigOut))
	rawCmd := exec.Command("stty", "-icanon", "-echo", "min", "1", "time", "0")
	rawCmd.Stdin = os.Stdin
	_ = rawCmd.Run()
	cleanup := func() {
		c := exec.Command("stty", "sane")
		if sttyOrig != "" {
			c = exec.Command("stty", sttyOrig)
		}
		c.Stdin = os.Stdin
		_ = c.Run()
		fmt.Print("\033[?1049l\033[?25h")
	}
	defer cleanup()
	go func() {
		<-sigCh
		cleanup()
		os.Exit(0)
	}()
	fmt.Print("\033[?1049h\033[?25l")

	winchCh := make(chan os.Signal, 1)
	notifyResize(winchCh)
	keyCh := make(chan byte, 32)
	go func() {
		buf := make([]byte, 16)
		for {
			n, err := os.Stdin.Read(buf)
			if err != nil {
				return
			}
			for _, b := range buf[:n] {
				keyCh <- b
			}
		}
	}()

	var noticeUntil time.Time // zero → notice stays until replaced
	notify := func(msg string) { st.Notice, noticeUntil = msg, time.Now().Add(3*time.Second) }
	// runScript reports whether the daemon script was started; on failure it sets an error notice.
	runScript := func(verb string) bool {
		if err := checkShellScript(scriptPath); err != nil {
			notify("cannot run syncalibur: " + err.Error())
			return false
		}
		cmd := exec.Command("bash", scriptPath, verb, repoRoot) // nil Stdout/Stderr → discarded
		setupProcessGroup(cmd)                                  // own group: Ctrl-C must not SIGINT a running pull
		if err := cmd.Start(); err != nil {
			notify("cannot run syncalibur: " + err.Error())
			return false
		}
		go cmd.Wait()
		return true
	}
	draw := func() {
		rows, cols := getTerminalSize()
		fmt.Print("\033[H" + strings.Join(renderWatch(st, cols, rows), "\033[K\r\n") + "\033[K\033[J")
	}
	draw()

	frame := time.NewTicker(50 * time.Millisecond)
	poll := time.NewTicker(250 * time.Millisecond)
	refresh := time.NewTicker(5 * time.Second)
	for {
		dirty := false
		select {
		case k := <-keyCh:
			switch k {
			case 'q', 3:
				return
			case 's':
				if !st.TwoWay {
					notify("pull is off for this repo")
				} else if runScript("pull") {
					notify("sync requested")
				}
			case 'p':
				if _, err := os.Stat(filepath.Join(gitDir, "syncalibur.pause")); err == nil {
					if runScript("resume") {
						notify("resumed")
					}
				} else if runScript("pause") {
					notify("paused")
				}
			default:
				continue
			}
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
			refreshRepoState(&st, repoRoot)
			dirty = true
		case <-winchCh:
			dirty = true
		}
		if dirty {
			draw()
		}
	}
}
