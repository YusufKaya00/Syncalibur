package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// ==============================================================================
// 7. Interactive Live TUI with Scrollable Logs (`syncalibur ui`)
// ==============================================================================

const (
	cockpitMinCols = 60
	cockpitMinRows = 14
	logoCols       = 44
	logoRows       = 21
	confirmWithin  = 3 * time.Second
)

// cockpitState is all that renderCockpit draws and handleKeys changes; neither touches the terminal, git or files.
type cockpitState struct {
	T       telemetry
	Loaded  bool // T holds real data
	Now     time.Time
	LogFile string
	Logs    []string
	Logo    []string // nil: no emblem (no colours, or switched off)

	Compact   bool
	Help      bool
	Searching bool
	Query     string
	Scroll    int // lines above the newest one; 0 follows the log
	Pan       int
	Busy      string // command that is running

	Flash      string
	FlashColor string
	FlashUntil time.Time

	Confirm      string // command that a second press will run
	ConfirmUntil time.Time

	keys keyDecoder
}

func (st *cockpitState) flash(color, text string, d time.Duration) {
	st.Flash, st.FlashColor, st.FlashUntil = text, color, st.Now.Add(d)
}

func (st *cockpitState) matchingLogs() []string {
	if st.Query == "" {
		return st.Logs
	}
	q := strings.ToLower(st.Query)
	var out []string
	for _, l := range st.Logs {
		if strings.Contains(strings.ToLower(l), q) {
			out = append(out, l)
		}
	}
	return out
}

var cockpitKeys = []struct{ keys, short, text string }{
	{"q Esc", "Quit", "Quit"},
	{"s", "Sync now", "Sync now: commit and push"},
	{"p", "Pause / resume", "Pause / resume syncing"},
	{"b", "Pull", "Pull from the remote"},
	{"m", "Mode", "Mode: autopilot / manual"},
	{"z", "Undo", "Undo the last commit (press twice)"},
	{"y", "Redo", "Redo what was undone"},
	{"a", "Abort merge", "Abort a merge or rebase (press twice)"},
	{"x", "Shields", "Shields on / off"},
	{"c", "Check files", "Check files (syntax, secrets)"},
	{"d", "Doctor", "Doctor: full diagnosis"},
	{"u", "Update", "Look for a Syncalibur update"},
	{"/", "Filter log", "Filter the log (Esc clears)"},
	{"↑ ↓", "Scroll", "Scroll the log (PgUp, PgDn)"},
	{"← → 0", "Sideways", "Log sideways / back"},
	{"g G f", "Follow", "Oldest / newest / follow the log"},
	{"t", "Emblem", "Emblem on / off"},
}

// joinFitting joins the segments that fit in width; one that doesn't fit is left out instead of being cut.
func joinFitting(width int, segments ...string) string {
	const sep = "  •  "
	out, used := "", 0
	for _, s := range segments {
		w := cellWidth(s)
		switch {
		case s == "":
			continue
		case out == "":
			out, used = cutCells(s, 0, width), min(w, width)
		case used+len("  *  ")+w <= width:
			out += cSlate + sep + cReset + s
			used += len("  *  ") + w
		}
	}
	return out
}

// stateLines are the facts shown in both layouts, already coloured.
func (st *cockpitState) stateLines(width int) (daemon []string, sync, repo, commits, shields string) {
	t := st.T
	field := func(name string) string { return cGold + "◈ " + fitCells(name, 8) + cReset + " " }
	if !st.Loaded {
		return []string{cSlate + "○ reading the repository..." + cReset}, "", field("Repo") + cutLeft(cleanText(t.Root), width-11), "", ""
	}
	mode := cCyan + "⚡ Autopilot" + cReset
	if t.Mode == "manual" {
		mode = cGold + "⏸ Manual" + cReset
	}
	running := cRed + "○ DAEMON OFF" + cReset
	if t.Daemon {
		running = cGreen + "● DAEMON ON" + cReset
		if t.DaemonPID > 0 {
			running += fmt.Sprintf(" %s(PID %d)%s", cSlate, t.DaemonPID, cReset)
		}
	}
	paused := ""
	if t.Paused {
		paused = cAmber + cBold + "⏸ PAUSED" + cReset
	}
	daemon = []string{running, paused, mode}

	l := t.label()
	unpushed, behind, last := "", "", ""
	switch {
	case t.Ahead < 0 && l.Key != "UNKNOWN":
		unpushed = cAmber + "unpushed ?" + cReset
	case t.Ahead > 0 && l.Key != "QUEUED":
		unpushed = fmt.Sprintf("%s%d unpushed%s", cAmber, t.Ahead, cReset)
	}
	if t.Behind > 0 {
		behind = fmt.Sprintf("%s%d behind%s", cAmber, t.Behind, cReset)
	}
	if t.LastPush != "" {
		last = cSlate + "last push " + t.LastPush + cReset
	}
	sync = field("Sync") + joinFitting(width-11, l.ansi()+cBold+l.Icon+" "+l.Text+cReset, unpushed, behind, last)

	branch := t.Branch
	if branch == "" {
		branch = "detached HEAD"
	}
	tree := "?"
	if t.TreeKnown {
		tree = t.Tree.String()
	}
	place := cBold + cutCells(cleanText(branch), 0, max(12, width/4)) + cReset + cSlate + " (" + tree + ")" + cReset
	repo = field("Repo") + cutLeft(cleanText(t.Root), max(10, width-11-5-cellWidth(place))) + cSlate + "  •  " + cReset + place
	commits = field("Commits") + joinFitting(width-11, fmt.Sprintf("%s%d total%s", cGreen, t.TotalCommits, cReset),
		fmt.Sprintf("%s%d today%s", cGreen, t.Velocity.Today, cReset), t.Velocity.Sparkline)
	shields = cGreen + "✓ Syntax" + cSlate + "  •  " + cGreen + "✓ Secrets" + cReset
	if t.ShieldOff {
		shields = cRed + cBold + "⚠ SHIELDS OFF: secrets are not held back" + cReset
	}
	shields = field("Shields") + shields
	return
}

// message is the one line that tells what is going on or what to do next.
func (st *cockpitState) message() (color, text string) {
	switch {
	case st.Confirm != "" && st.Now.Before(st.ConfirmUntil):
		return cAmber, st.confirmQuestion()
	case st.Busy != "":
		return cCyan, "⇄ " + st.Busy + "..."
	case st.Flash != "" && st.Now.Before(st.FlashUntil):
		return st.FlashColor, st.Flash
	case !st.Loaded:
		return cSlate, ""
	}
	if f := st.T.Failure; f.Stage != "" && st.T.label().Key != "OFF" {
		text := "✕ " + f.Stage + ": " + f.Reason
		if f.Hint != "" && st.Now.Second()/5%2 == 1 { // both rarely fit in one line
			text = "→ " + f.Hint
		}
		return cRed, text
	}
	if l := st.T.label(); l.Detail != "" {
		return l.ansi(), l.Detail
	}
	if st.T.Subject != "" {
		return cSlate, "Last commit: " + st.T.Subject
	}
	return cSlate, ""
}

func (st *cockpitState) confirmQuestion() string {
	switch st.Confirm {
	case "undo":
		return "Press [z] again to undo commit " + st.T.Subject + " (your files stay as they are)"
	case "abort":
		return "Press [a] again to abort the " + st.T.GitOperation + ": conflict resolutions made so far are lost"
	case "shield":
		return "Press [x] again to switch the shields OFF: secrets could be committed and pushed"
	}
	return ""
}

// renderCockpit returns at most rows lines, none wider than cols cells.
func renderCockpit(st *cockpitState, cols, rows int) []string {
	var out []string
	add := func(line string) {
		if len(out) < rows {
			out = append(out, cutCells(line, 0, cols))
		}
	}
	if cols < cockpitMinCols || rows < cockpitMinRows {
		add(fmt.Sprintf("enlarge the terminal (%dx%d)", cockpitMinCols, cockpitMinRows))
		l := st.T.label()
		if st.Loaded {
			add(l.ansi() + l.Icon + " " + l.Text + cReset)
		}
		add("[q] quit")
		return out
	}
	if st.Help {
		return renderCockpitHelp(cols, rows)
	}

	name := "◆ SYNCALIBUR COCKPIT "
	if cols < 96 {
		name = "◆ SYNCALIBUR "
	}
	title := cCyan + cBold + name + cGold + "[" + SyncaliburVersion + "]" + cReset
	msgColor, msg := st.message()
	msg = msgColor + msg + cReset

	if st.Logo != nil && !st.Compact && cols >= 96 && rows >= 28 {
		inner := min(76, cols-logoCols-6) - 4
		daemon, sync, repo, commits, shields := st.stateLines(inner)
		rule := "├" + strings.Repeat("─", inner+2) + "┤"
		body := []string{title, joinFitting(inner, daemon...), "", sync, repo, commits, shields, rule, msg, rule}
		for i := 0; i+1 < len(cockpitKeys) && len(body) < logoRows-2; i += 2 {
			half := (inner - 2) / 2
			body = append(body, fitCells(keyHint(i, true), half)+"  "+fitCells(keyHint(i+1, true), half))
		}
		for len(body) < logoRows-2 {
			body = append(body, "")
		}
		box := []string{"╭" + strings.Repeat("─", inner+2) + "╮"}
		for _, l := range body {
			if l == rule {
				box = append(box, l)
			} else {
				box = append(box, "│ "+fitCells(l, inner)+" "+cGold+"│")
			}
		}
		box = append(box, "╰"+strings.Repeat("─", inner+2)+"╯")
		for i, l := range box {
			add("  " + st.Logo[i] + cReset + "  " + cGold + l + cReset)
		}
	} else {
		inner := min(116, cols-4) - 4
		daemon, sync, repo, commits, shields := st.stateLines(inner)
		body := []string{joinFitting(inner, append([]string{title}, daemon...)...), sync, repo, commits}
		if rows >= 20 {
			body = append(body, shields)
		} else if st.T.ShieldOff {
			body[3] = shields
		}
		body = append(body, msg)
		add("  " + cGold + "╭" + strings.Repeat("─", inner+2) + "╮" + cReset)
		for _, l := range body {
			add("  " + cGold + "│" + cReset + " " + fitCells(l, inner) + " " + cGold + "│" + cReset)
		}
		add("  " + cGold + "╰" + strings.Repeat("─", inner+2) + "╯" + cReset)
	}

	logs := st.matchingLogs()
	logRows := rows - len(out) - 3
	scroll := min(max(0, st.Scroll), max(0, len(logs)-logRows))
	st.Scroll = scroll // so that Down works at once after Home
	follow := cGreen + "✓ following" + cReset
	if scroll > 0 {
		follow = fmt.Sprintf("%s▲ %d lines up, [f] follows again%s", cAmber, scroll, cReset)
	}
	filter, pan := "", ""
	if st.Searching {
		filter = cAmber + "Filter: " + cutLeft(st.Query, 30) + "_" + cReset
	} else if st.Query != "" {
		filter = cAmber + "Filter: '" + cutLeft(st.Query, 24) + "' (Esc clears)" + cReset
	}
	if st.Pan > 0 {
		pan = fmt.Sprintf("%s→ +%d ([0] resets)%s", cCyan, st.Pan, cReset)
	}
	add("  " + joinFitting(cols-4, cCyan+cBold+"› LOG"+cReset, filter, follow, pan, fmt.Sprintf("%s%d lines%s", cSlate, len(logs), cReset)))
	add("  " + cSlate + strings.Repeat("─", cols-4) + cReset)

	end := len(logs) - scroll
	for i := max(0, end-logRows); i < end; i++ {
		add("  " + cutCells(colorLogLine(logs[i]), st.Pan, cols-4))
	}
	if len(logs) == 0 {
		switch {
		case st.Query != "":
			add("    " + cSlate + "nothing in the log matches" + cReset)
		default:
			add("    " + cSlate + "○ no activity yet; the daemon writes to " + cleanText(st.LogFile) + cReset)
		}
	}
	for len(out) < rows-1 {
		add("")
	}
	add("  " + footerKeys(cols-4))
	return out
}

func keyHint(i int, short bool) string {
	text := cockpitKeys[i].text
	if short {
		text = cockpitKeys[i].short
	}
	return cCyan + "[" + cockpitKeys[i].keys + "]" + cReset + " " + text
}

func footerKeys(width int) string {
	const help = "[?] Help"
	line, used := "", 0
	for _, k := range []string{"[q] Quit", "[s] Sync", "[p] Pause", "[b] Pull", "[z] Undo", "[y] Redo", "[/] Filter", "[d] Doctor", "[m] Mode"} {
		if used+len(k)+2+len(help) > width {
			break
		}
		line += k + "  "
		used += len(k) + 2
	}
	return cSlate + line + help + cReset
}

func renderCockpitHelp(cols, rows int) []string {
	var out []string
	add := func(s string) { out = append(out, cutCells(s, 0, cols)) }
	add("")
	add("  " + cGold + cBold + "SYNCALIBUR COCKPIT KEYS" + cReset)
	add("")
	if rows >= len(cockpitKeys)+5 {
		for _, k := range cockpitKeys {
			add("  " + cCyan + fitCells(k.keys, 14) + cReset + k.text)
		}
	} else {
		half := (len(cockpitKeys) + 1) / 2
		width := (cols - 4) / 2
		for i := 0; i < half; i++ {
			right := ""
			if i+half < len(cockpitKeys) {
				right = keyHint(i+half, false)
			}
			add("  " + fitCells(keyHint(i, false), width) + "  " + cutCells(right, 0, width-2))
		}
	}
	add("")
	add("  " + cSlate + "Press any key to close this list" + cReset)
	return out[:min(len(out), rows)]
}

// handleKeys applies input to the state and returns the commands to run, in order.
func handleKeys(st *cockpitState, data []byte) []string {
	var commands []string
	for _, k := range st.keys.decode(data) {
		if c := st.handleKey(k); c != "" {
			commands = append(commands, c)
			if c == "quit" {
				break
			}
		}
	}
	return commands
}

func (st *cockpitState) handleKey(k key) string {
	if k.Name == "ctrl-c" {
		return "quit"
	}
	if st.Help { // any key closes the list, and does nothing else
		st.Help = false
		return ""
	}
	if st.Searching {
		switch k.Name {
		case "enter":
			st.Searching, st.Query = false, strings.TrimSpace(st.Query)
		case "esc":
			st.Searching, st.Query = false, ""
		case "ctrl-u":
			st.Query = ""
		case "backspace":
			if r := []rune(st.Query); len(r) > 0 {
				st.Query = string(r[:len(r)-1])
			}
		case "":
			st.Query += string(k.Rune)
		default:
			return ""
		}
		st.Scroll = 0
		return ""
	}
	if k.Pasted {
		return ""
	}

	confirmed := ""
	if st.Now.Before(st.ConfirmUntil) {
		confirmed = st.Confirm
	}
	st.Confirm = ""
	ask := func(command string) string {
		if confirmed == command {
			return command
		}
		st.Confirm, st.ConfirmUntil = command, st.Now.Add(confirmWithin)
		return ""
	}

	switch k.Name {
	case "esc":
		switch {
		case confirmed != "":
		case st.Query != "":
			st.Query, st.Scroll = "", 0
		default:
			return "quit"
		}
		return ""
	case "up":
		st.Scroll++
	case "down":
		st.Scroll--
	case "pgup":
		st.Scroll += 10
	case "pgdn":
		st.Scroll -= 10
	case "home":
		st.Scroll = len(st.Logs)
	case "end":
		st.Scroll = 0
	case "right":
		st.Pan += 10
	case "left":
		st.Pan = max(0, st.Pan-10)
	}

	switch k.Rune {
	case '?':
		st.Help = true
	case '/':
		st.Searching = true
	case 'q', 'Q':
		return "quit"
	case 'k', 'K':
		st.Scroll++
	case 'j', 'J':
		st.Scroll--
	case 'h', 'H':
		st.Pan = max(0, st.Pan-10)
	case 'l', 'L':
		st.Pan += 10
	case '0':
		st.Pan = 0
	case 'f', 'F', 'G':
		st.Scroll = 0
	case 'g':
		st.Scroll = len(st.Logs)
	case 't', 'T', 'e', 'E':
		st.Compact = !st.Compact
	case 's', 'S':
		return "sync"
	case 'p', 'P':
		return "pause"
	case 'b', 'B':
		return "pull"
	case 'm', 'M':
		return "mode"
	case 'y', 'Y':
		return "redo"
	case 'c', 'C':
		return "check"
	case 'd', 'D':
		return "doctor"
	case 'u', 'U':
		return "update"
	case 'x', 'X':
		if st.T.ShieldOff {
			return "shield"
		}
		return ask("shield")
	case 'z', 'Z':
		if st.T.Subject == "" {
			st.flash(cAmber, "There is no commit to undo.", 3*time.Second)
			return ""
		}
		return ask("undo")
	case 'a', 'A':
		if st.T.GitOperation == "" {
			st.flash(cSlate, "No merge or rebase is in progress.", 3*time.Second)
			return ""
		}
		return ask("abort")
	}
	st.Scroll = min(max(0, st.Scroll), len(st.Logs))
	return ""
}

// setLogs keeps the lines on screen in place while the user is reading further up.
func (st *cockpitState) setLogs(lines []string) {
	if st.Scroll > 0 && len(st.Logs) > 0 && len(lines) > 0 {
		last := st.Logs[len(st.Logs)-1]
		for i := len(lines) - 1; i >= 0; i-- {
			if lines[i] == last {
				st.Scroll += len(lines) - 1 - i
				break
			}
		}
	}
	st.Logs = lines
}

func loadLogLines(logPath string, maxLines int) []string {
	f, err := os.Open(logPath)
	if err != nil {
		return nil
	}
	defer f.Close()

	fi, err := f.Stat()
	if err != nil {
		return nil
	}
	size := fi.Size()
	if size == 0 {
		return nil
	}

	const maxTailBytes = 256 * 1024
	offset := int64(0)
	if size > maxTailBytes {
		offset = size - maxTailBytes
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return nil
		}
	}

	data, err := io.ReadAll(f)
	if err != nil {
		return nil
	}
	if offset > 0 {
		// Discard potentially truncated first line if we seeked mid-file
		if idx := bytes.IndexByte(data, '\n'); idx >= 0 && idx < len(data)-1 {
			data = data[idx+1:]
		}
	}

	lines := strings.Split(string(data), "\n")
	var clean []string
	for _, l := range lines {
		l = cleanText(l)
		if strings.TrimSpace(l) != "" {
			clean = append(clean, l)
		}
	}
	if len(clean) > maxLines {
		clean = clean[len(clean)-maxLines:]
	}
	return clean
}

var emojiToLucideReplacer = strings.NewReplacer(
	"🎉", "✓",
	"🚀", "●",
	"🛑", "○",
	"⏸️", "▲",
	"⏸", "▲",
	"🔄", "⇄",
	"🔀", "⇄",
	"📤", "↗",
	"📥", "↙",
	"📝", "✦",
	"✨", "✦",
	"⚡", "✦",
	"🔍", "◇",
	"🎯", "◆",
	"👤", "◆",
	"⏱️", "◆",
	"⏱", "◆",
	"📋", "•",
	"🖥️", "•",
	"🖥", "•",
	"⚠️", "▲",
	"❌", "✕",
	"✅", "✓",
	"🚫", "▲",
	"🔁", "↻",
	"🛡️", "⛨",
	"🛡", "⛨",
	"⚙️", "✦",
	"⚙", "✦",
	"⚔️", "✦",
	"⚔", "✦",
	"ℹ️", "ℹ",
	"ℹ", "ℹ",
	"✔", "✓",
	"✖", "✕",
	"📡", "✦",
	"⏳", "▲",
	"★", "✓",
	"\ufe0f", "",
)

// colorLogLine colours a (cleaned) log line by what it reports.
func colorLogLine(line string) string {
	line = emojiToLucideReplacer.Replace(line)
	color := cSlate
	if e, ok := parseLogLine(line); ok {
		color = eventColor(e.Kind)
	} else if strings.Contains(line, "error") || strings.Contains(line, "failed") || strings.Contains(line, "rejected") {
		color = cRed
	}
	return color + line + cReset
}

// ---------------------------------------------------------------- the program around it

func findLogo(scriptPath, repoRoot string) []string {
	if cReset == "" {
		return nil // the emblem is nothing but colours
	}
	for _, dir := range installDirs(scriptPath) {
		if file := filepath.Join(dir, "assets", "syncalibur-logo.ansi"); fileExists(file) {
			return loadLogoLines(file)
		}
	}
	return defaultEmbeddedLogoLines
}

// cockpitCommand returns the process for a command of handleKeys, or a message when there is nothing to start.
func cockpitCommand(command, scriptPath string, t telemetry) (cmd *exec.Cmd, name, message string) {
	switch command {
	case "check": // the engine itself; exit codes 0 clean, 2 syntax, 3 secrets, 4 advisory, 5 not scanned
		exe, err := os.Executable()
		if err != nil {
			return nil, "", "Cannot run the check: " + err.Error()
		}
		cmd = exec.Command(exe, "preflight", t.Root)
		cmd.Dir = t.Root
		return cmd, "check", ""
	case "sync":
		if t.Daemon && t.Paused {
			return nil, "", "⏸ Syncing is paused. Press [p] to resume."
		}
		if t.Daemon {
			if err := os.WriteFile(filepath.Join(t.GitDir, "syncalibur.sync"), []byte("1\n"), 0o644); err != nil {
				return nil, "", "✕ " + err.Error()
			}
			return nil, "", "⇄ Sync requested; the daemon commits and pushes now."
		}
	case "update":
		if !t.Daemon {
			return nil, "", "The daemon is not running. First: " + daemonStartCommand(t.Root)
		}
		if err := os.WriteFile(filepath.Join(t.GitDir, "syncalibur.upd"), []byte("1\n"), 0o644); err != nil {
			return nil, "", "✕ " + err.Error()
		}
		return nil, "", "⇄ Update check requested; the log shows the result."
	case "shield":
		file := filepath.Join(t.GitDir, "syncalibur.noshield")
		if !t.ShieldOff {
			if err := os.WriteFile(file, []byte("1\n"), 0o644); err != nil {
				return nil, "", "✕ " + err.Error()
			}
			return nil, "", "⚠ Shields are OFF: secrets are not held back. [x] switches them on."
		}
		_ = os.Remove(file)
		if areShieldsDisabled(t.Root) {
			return nil, "", "⚠ Shields stay off: a SYNCALIBUR_* setting disables them."
		}
		return nil, "", "✓ Shields are on."
	}

	if err := checkShellScript(scriptPath); err != nil {
		return nil, "", "✕ Cannot run syncalibur.sh: " + err.Error()
	}
	switch command {
	case "sync":
		return repoCommand(scriptPath, t.Root, "save"), "save", ""
	case "pause":
		verb := "pause"
		if t.Paused {
			verb = "resume"
		}
		return repoCommand(scriptPath, t.Root, verb, t.Root), verb, ""
	case "mode":
		next := "manual"
		if t.Mode == "manual" {
			next = "autopilot"
		}
		return repoCommand(scriptPath, t.Root, "mode", next), "mode " + next, "" // takes no path; cmd.Dir decides
	case "pull", "undo", "redo", "abort":
		return repoCommand(scriptPath, t.Root, command, t.Root), command, ""
	case "doctor":
		return repoCommand(scriptPath, t.Root, "doctor"), "doctor", ""
	}
	return nil, "", ""
}

func checkResult(r commandResult) (color, text string) {
	code := 0
	var exitErr *exec.ExitError
	if errors.As(r.Err, &exitErr) {
		code = exitErr.ExitCode()
	} else if r.Err != nil {
		return cRed, "✕ The check did not run: " + r.Err.Error()
	}
	switch code {
	case 0:
		return cGreen, "✓ Check passed: no syntax errors, no secrets."
	case 2:
		return cAmber, "▲ Syntax hold: " + r.Line
	case 3:
		return cRed, "⛨ Secret found: " + r.Line
	case 4:
		return cAmber, "▲ Advice: " + r.Line
	}
	return cRed, fmt.Sprintf("✕ The check did not finish (exit %d): %s", code, r.Line)
}

func runInteractiveTUI(scriptPath, repoRoot string) {
	if abs, err := filepath.Abs(repoRoot); err == nil {
		repoRoot = abs
	}
	gitDir := resolveGitDir(repoRoot)
	st := &cockpitState{Now: time.Now(), LogFile: filepath.Join(gitDir, "syncalibur.log"), Logo: findLogo(scriptPath, repoRoot)}
	st.T.Root = repoRoot

	signals := endSignals()
	defer signal.Stop(signals)
	var screen fullScreen
	screen.enter()
	defer screen.leave()
	resized := make(chan os.Signal, 1)
	notifyResize(resized)
	defer signal.Stop(resized)
	keys := readKeys()

	done := make(chan struct{})
	defer close(done)
	refresh := make(chan struct{}, 1)
	telemetries := make(chan telemetry)
	go func() {
		c := collector{root: repoRoot}
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		for force := false; ; {
			t := c.collect(time.Now(), force)
			select {
			case telemetries <- t:
			case <-done:
				return
			}
			select {
			case <-tick.C:
				force = false
			case <-refresh:
				force = true
			case <-done:
				return
			}
		}
	}()
	refreshNow := func() {
		select {
		case refresh <- struct{}{}:
		default:
		}
	}

	results := make(chan commandResult, 1)
	logKey := "-"
	draw := func() {
		st.Now = time.Now()
		rows, cols := getTerminalSize()
		if key := fingerprint(st.LogFile); key != logKey {
			logKey = key
			st.setLogs(loadLogLines(st.LogFile, 1000))
		}
		screen.draw(renderCockpit(st, cols, rows), cols, rows)
	}
	draw()

	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-signals:
			return
		case <-resized:
		case <-tick.C:
		case t := <-telemetries:
			if t.Root == "" {
				t.Root = repoRoot
			}
			st.T, st.Loaded = t, true
		case r := <-results:
			st.Busy, st.Now = "", time.Now()
			if r.Verb == "check" {
				color, text := checkResult(r)
				st.flash(color, text, 8*time.Second)
			} else if r.Err != nil {
				st.flash(cRed, "✕ "+r.String(), 10*time.Second)
			} else {
				text := r.String()
				if own := map[string]string{ // the script's last line is about something else
					"undo":        "✓ Undone, your files are unchanged. Syncing is paused: [p] resumes, [y] redoes.",
					"mode manual": "⏸ Manual mode: syncs only when you press [s] or run 'syncalibur save'.", "mode autopilot": "⚡ Autopilot: every change is committed and pushed.",
				}[r.Verb]; own != "" {
					text = own
				}
				st.flash(cGreen, text, 5*time.Second)
			}
			refreshNow()
		case data, open := <-keys:
			if !open {
				return
			}
			st.Now = time.Now()
			for _, command := range handleKeys(st, data) {
				if command == "quit" {
					return
				}
				if st.Busy != "" {
					st.flash(cAmber, "Still busy with '"+st.Busy+"'.", 3*time.Second)
					continue
				}
				cmd, name, message := cockpitCommand(command, scriptPath, st.T)
				switch {
				case cmd == nil:
					st.flash(cCyan, message, 4*time.Second)
					refreshNow()
				case command == "doctor":
					screen.leave()
					runDoctor(cmd)
					drainKeys(keys)
					screen.raw() // stay on the normal screen until a key is pressed
					fmt.Print("\nPress any key to return to the cockpit ")
					drainSignals(signals)
					select {
					case _, open := <-keys:
						if !open {
							return
						}
					case <-signals:
						return
					}
					screen.enter()
				default:
					st.Busy = name
					startCommand(name, cmd, results)
				}
			}
		}
		draw()
	}
}

func drainKeys(ch <-chan []byte) {
	for {
		select {
		case _, open := <-ch:
			if !open {
				return
			}
		default:
			return
		}
	}
}

func runDoctor(cmd *exec.Cmd) {
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if !errors.As(err, &exitErr) {
			fmt.Println("doctor:", err)
		}
	}
}

// drainSignals forgets a Ctrl+C that was meant for the program running in front.
func drainSignals(ch chan os.Signal) {
	for {
		select {
		case s := <-ch:
			if s != os.Interrupt && s != syscall.SIGQUIT {
				select {
				case ch <- s:
				default:
				}
				return
			}
		default:
			return
		}
	}
}
