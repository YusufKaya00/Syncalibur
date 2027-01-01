package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// repoState is the single answer to "how is this repository doing?". The prompt, the cockpit, watch and the fleet
// table all show it, so they can't contradict each other.
type repoState struct {
	Root, GitDir string
	Managed      bool // Syncalibur has worked in this repository
	Daemon       bool
	DaemonPID    int // 0 when unknown
	Paused       bool
	OfflineFlag  bool
	GitOperation string // merge, rebase, cherry-pick or revert in progress
	PushState    string // see record_push_state in syncalibur.sh
	PushDetails  string
	PushTime     time.Time
	Failure      failureReport
	Mode         string
	LastPush     string // HH:MM:SS

	Branch        string // "" when detached
	Head          string
	Ahead, Behind int // -1 = unknown: nothing on a remote to compare with
	TimedOut      bool
}

type failureReport struct {
	When, Stage, Reason, Hint string
}

// readRepoState reads the marker files only; loadRefs adds what needs git.
func readRepoState(root, fleetMode string) repoState {
	st := repoState{Root: root, GitDir: resolveGitDirFast(root), Ahead: -1, Behind: -1}
	if st.GitDir == "" {
		return st
	}
	marker := func(name string) string { return filepath.Join(st.GitDir, name) }
	for _, name := range []string{"syncalibur.log", "syncalibur.pid", "syncalibur.lock", "syncalibur.push_state"} {
		if fileExists(marker(name)) {
			st.Managed = true
			break
		}
	}
	st.Daemon, st.DaemonPID = daemonStatus(st.GitDir)
	st.Paused = fileExists(marker("syncalibur.pause"))
	st.OfflineFlag = fileExists(marker("syncalibur.offline"))
	for _, op := range [][2]string{{"rebase-merge", "rebase"}, {"rebase-apply", "rebase"}, {"MERGE_HEAD", "merge"},
		{"CHERRY_PICK_HEAD", "cherry-pick"}, {"REVERT_HEAD", "revert"}} {
		if fileExists(marker(op[0])) {
			st.GitOperation = op[1]
			break
		}
	}
	if data, err := os.ReadFile(marker("syncalibur.push_state")); err == nil {
		line, _, _ := strings.Cut(string(data), "\n")
		f := strings.SplitN(line, "|", 4)
		st.PushState = strings.TrimSpace(f[0])
		if len(f) > 1 {
			if sec, err := strconv.ParseInt(f[1], 10, 64); err == nil {
				st.PushTime = time.Unix(sec, 0)
			}
		}
		if len(f) > 3 {
			st.PushDetails = cleanText(f[3])
		}
	}
	if data, err := os.ReadFile(marker("syncalibur.last_push")); err == nil {
		if f := strings.Split(string(data), "|"); len(f) > 1 {
			st.LastPush = cleanText(f[1])
		}
	}
	// record_sync_failure: time, stage, target, reason, hint, then git's raw output
	if data, err := os.ReadFile(marker("syncalibur.failure")); err == nil {
		l := append(strings.SplitN(string(data), "\n", 6), "", "", "", "", "")
		st.Failure = failureReport{When: cleanText(l[0]), Stage: cleanText(l[1]), Reason: cleanText(l[3]), Hint: cleanText(l[4])}
		if st.Failure.Stage == "" {
			st.Failure.Stage = "SYNC"
		}
	}
	st.Mode = resolveEffectiveRepoMode(root, fleetMode)
	return st
}

// loadRefs fills Branch, Head, Ahead and Behind. The comparison falls back like unpushed_count in syncalibur.sh, so
// a branch that was never pushed counts as unpushed instead of "in sync".
func (st *repoState) loadRefs(ctx context.Context) {
	st.Branch, st.Head, st.Ahead, st.Behind = "", "", -1, -1
	head, err := os.ReadFile(filepath.Join(st.GitDir, "HEAD"))
	if err != nil {
		return
	}
	ref, symbolic := strings.CutPrefix(strings.TrimSpace(string(head)), "ref: ")
	if !symbolic {
		st.Head = ref
	} else if ref == "refs/heads/.invalid" { // reftable keeps the real HEAD elsewhere
		out, err := st.git(ctx, "symbolic-ref", "HEAD")
		if err != nil || out == "" {
			symbolic = false
			st.Head, _ = st.git(ctx, "rev-parse", "--verify", "HEAD")
		} else {
			ref = out
		}
	}
	args := []string{"for-each-ref", "--format=%(refname) %(objectname)", "--", "refs/remotes/*/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master"}
	if symbolic {
		st.Branch = strings.TrimPrefix(ref, "refs/heads/")
		args = append(args, ref, "refs/remotes/*/"+st.Branch)
	}
	out, err := st.git(ctx, args...)
	if err != nil {
		return
	}
	refs := map[string]string{}
	var remotes []string
	for _, line := range strings.Split(out, "\n") {
		name, sha, ok := strings.Cut(line, " ")
		if !ok {
			continue
		}
		refs[name] = sha
		if rest, ok := strings.CutPrefix(name, "refs/remotes/"); ok {
			remote, _, _ := strings.Cut(rest, "/")
			if len(remotes) == 0 || remotes[len(remotes)-1] != remote {
				remotes = append(remotes, remote)
			}
		}
	}
	if symbolic {
		st.Head = refs[ref]
	}
	if st.Head == "" {
		return
	}
	base := comparisonBase(refs, remotes, configuredRemote(st.Root), st.Branch)
	switch base {
	case "":
	case st.Head:
		st.Ahead, st.Behind = 0, 0
	default:
		out, err := st.git(ctx, "rev-list", "--left-right", "--count", base+"..."+st.Head)
		var behind, ahead int
		if f := strings.Fields(out); err == nil && len(f) == 2 {
			var err1, err2 error
			behind, err1 = strconv.Atoi(f[0])
			ahead, err2 = strconv.Atoi(f[1])
			if err1 == nil && err2 == nil {
				st.Ahead, st.Behind = ahead, behind
			}
		}
	}
}

func comparisonBase(refs map[string]string, remotes []string, configured, branch string) string {
	has := func(name string) bool {
		for _, r := range remotes {
			if r == name {
				return true
			}
		}
		return false
	}
	order := []string{configured, "all", "origin"}
	if configured == "" && !has("all") && !has("origin") && len(remotes) > 0 {
		order = remotes[:1]
	}
	for _, name := range []string{branch, "HEAD"} {
		for _, remote := range order {
			if sha := refs["refs/remotes/"+remote+"/"+name]; remote != "" && name != "" && sha != "" {
				return sha
			}
		}
	}
	if sha := refs["refs/remotes/origin/main"]; sha != "" {
		return sha
	}
	return refs["refs/remotes/origin/master"]
}

func configuredRemote(root string) string {
	if r := localConfigValue(root, "REMOTE", "SYNCALIBUR_REMOTE"); r != "" {
		return r
	}
	if r := os.Getenv("SYNCALIBUR_REMOTE"); r != "" {
		return r
	}
	if file := globalConfigFile(""); file != "" {
		r, _ := configValue(file, "REMOTE", "SYNCALIBUR_REMOTE")
		return r
	}
	return ""
}

// git runs a read-only git command that never takes a lock the user or the daemon may need.
func (st *repoState) git(ctx context.Context, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "git", append([]string{"--no-optional-locks", "-C", st.Root}, args...)...)
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if ctx.Err() != nil {
		st.TimedOut = true
	}
	return strings.TrimRight(string(out), "\n"), err
}

// stateLabel is one state as people see it. Key is stable; Color is one of the names the prompt formats know.
type stateLabel struct {
	Key, Icon, Text, Color, Detail string
}

func (st repoState) label() stateLabel {
	switch st.GitOperation {
	case "":
	case "rebase":
		return stateLabel{"GIT", "⚔", "REBASE", "red", "a rebase is in progress: finish it, or run 'syncalibur abort'"}
	default:
		return stateLabel{"GIT", "⚔", strings.ToUpper(st.GitOperation), "red", "a " + st.GitOperation + " is in progress: commit it, or run 'syncalibur abort'"}
	}
	if !st.Daemon && st.Mode != "manual" {
		return stateLabel{"OFF", "○", "OFF", "yellow", "the daemon is not running: " + daemonStartCommand(st.Root)}
	}
	if st.Paused {
		return stateLabel{"PAUSED", "⏸", "PAUSED", "yellow", "'syncalibur resume' continues"}
	}
	switch st.PushState {
	case "BLOCKED_CONFLICT":
		return stateLabel{st.PushState, "⚔", "CONFLICT", "red", st.PushDetails}
	case "BLOCKED_SHIELD":
		return stateLabel{st.PushState, "⛨", "SHIELD", "red", st.PushDetails}
	case "BLOCKED_SYNTAX":
		return stateLabel{st.PushState, "▲", "SYNTAX", "yellow", st.PushDetails}
	case "PAUSED":
		return stateLabel{"WAITING", "⏸", "WAITING", "yellow", st.PushDetails}
	}
	// Someone may have pushed by hand since the daemon noted that it was offline
	if (st.OfflineFlag || st.PushState == "OFFLINE") && st.Ahead != 0 {
		return stateLabel{"OFFLINE", "🌐", "OFFLINE", "cyan", "commits stay here until the network is back"}
	}
	if st.PushState == "FAILED" || st.Failure.Stage != "" {
		detail := st.Failure.Reason
		if detail == "" {
			detail = st.PushDetails
		}
		return stateLabel{"FAILED", "✕", "FAILED", "red", detail}
	}
	// A push that was killed leaves PUSHING behind
	if st.PushState == "PUSHING" && time.Since(st.PushTime) < 10*time.Minute {
		return stateLabel{"PUSHING", "↗", "PUSHING", "cyan", st.PushDetails}
	}
	if st.Mode == "manual" {
		return stateLabel{"MANUAL", "⏸", "MANUAL", "yellow", "syncs only when you run 'syncalibur save'"}
	}
	switch {
	case st.TimedOut:
		return stateLabel{"UNKNOWN", "?", "TIMEOUT", "yellow", "git took too long to answer"}
	case st.Ahead < 0:
		return stateLabel{"UNKNOWN", "?", "NOT PUSHED", "yellow", "no remote branch to compare with yet"}
	case st.Ahead > 0:
		return stateLabel{"QUEUED", "↑", "QUEUED " + strconv.Itoa(st.Ahead), "yellow", ""}
	}
	return stateLabel{"IN_SYNC", "✓", "IN SYNC", "green", ""}
}

// loadedLabel asks git only when the marker files alone don't settle the state.
func (st *repoState) loadedLabel(ctx context.Context) stateLabel {
	switch l := st.label(); l.Key {
	case "OFFLINE", "UNKNOWN", "QUEUED", "IN_SYNC":
		st.loadRefs(ctx)
		return st.label()
	default:
		return l
	}
}

func (l stateLabel) ansi() string {
	switch l.Color {
	case "green":
		return cGreen
	case "red":
		return cRed
	case "cyan":
		return cCyan
	}
	return cAmber
}

// daemonStatus: where flock exists, a running daemon holds syncalibur.lock (contract with acquire_single_instance_lock).
// A PID alone proves little: after a crash or reboot the number may belong to anything.
func daemonStatus(gitDir string) (bool, int) {
	pid := 0
	if data, err := os.ReadFile(filepath.Join(gitDir, "syncalibur.pid")); err == nil {
		pid, _ = strconv.Atoi(strings.TrimSpace(string(data)))
	}
	alive := pid > 0 && isProcessAlive(pid)
	held, known := lockIsHeld(filepath.Join(gitDir, "syncalibur.lock"))
	if held {
		if !alive {
			pid = 0
		}
		return true, pid
	}
	if known {
		// The lock file may be left from a time when flock was installed
		if _, err := exec.LookPath("flock"); err == nil {
			return false, 0
		}
	}
	if !alive {
		return false, 0
	}
	if name := processName(pid); name != "" && !strings.Contains(name, "syncalibur") && !strings.Contains(name, "bash") {
		return false, 0
	}
	return true, pid
}

// renderPrompt prints nothing outside a repository and for repositories Syncalibur never worked in.
func renderPrompt(repoPath, format string, short bool) string {
	st := readRepoState(repoPath, "")
	if !st.Managed {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	l := st.loadedLabel(ctx)

	content := "[⚡" + l.Icon + " " + l.Text + "]"
	if short {
		content = "[⚡" + l.Icon + "]"
	}
	// Not the palette: the prompt is captured by the shell, so stdout is never a terminal here
	ansi := map[string]string{"green": "\033[32m", "yellow": "\033[33m", "red": "\033[31m", "cyan": "\033[36m"}[l.Color]
	switch strings.ToLower(format) {
	case "zsh":
		return "%F{" + l.Color + "}" + content + "%f"
	case "bash":
		return `\[` + ansi + `\]` + content + `\[` + "\033[0m" + `\]`
	case "tmux":
		return "#[fg=" + l.Color + "]" + content + "#[default]"
	case "raw":
		return content
	}
	return ansi + content + "\033[0m"
}
