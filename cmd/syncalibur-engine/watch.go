package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"strings"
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
	case kindPushed, kindPull, kindRebase:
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
	out[0] = paint(cBold+cGold, fmt.Sprintf("✦ Syncalibur · %s · %s · %s · %s", st.Repo, st.Branch, mode, st.Mode))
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
	out[height-1] = paint(cBgBar+cWhite, fmt.Sprintf("daemon %s · ahead %s · behind %s · HEAD %s · last push %s · %s", daemon, ahead, behind, st.Head, push, tail))
	return out
}
