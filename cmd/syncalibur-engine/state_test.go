//go:build !windows

package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// pretendDaemon holds the lock like acquire_single_instance_lock does.
func pretendDaemon(t *testing.T, repo string) {
	t.Helper()
	f, err := os.OpenFile(filepath.Join(repo, ".git", "syncalibur.lock"), os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
}

func TestPromptStates(t *testing.T) {
	repo := newClone(t)
	if got := renderPrompt(repo, "raw", false); got != "" {
		t.Errorf("a repository Syncalibur never touched shows %q", got)
	}
	if got := renderPrompt(t.TempDir(), "raw", false); got != "" {
		t.Errorf("outside a repository: %q", got)
	}
	writeT(t, filepath.Join(repo, ".git", "syncalibur.log"), "x\n")
	if got := renderPrompt(repo, "raw", false); got != "[⚡○ OFF]" {
		t.Errorf("no daemon: %q", got)
	}
	pretendDaemon(t, repo)

	now := strconv.FormatInt(time.Now().Unix(), 10)
	state := func(s, details string) map[string]string {
		return map[string]string{".git/syncalibur.push_state": s + "|" + now + "|12:00:00|" + details + "\n"}
	}
	ahead := func() { gitT(t, repo, "commit", "-q", "--allow-empty", "-m", "local") }
	cases := []struct {
		name  string
		files map[string]string
		do    func()
		want  string
	}{
		{"nothing special", nil, nil, "✓ IN SYNC"},
		{"in sync", state("IN_SYNC", ""), nil, "✓ IN SYNC"},
		{"conflict", state("BLOCKED_CONFLICT", "a.txt"), nil, "⚔ CONFLICT"},
		{"shield", state("BLOCKED_SHIELD", "a.txt"), nil, "⛨ SHIELD"},
		{"syntax", state("BLOCKED_SYNTAX", "a.txt"), nil, "▲ SYNTAX"},
		{"failed", state("FAILED", "rejected"), nil, "✕ FAILED"},
		{"busy", state("PAUSED", "detached HEAD"), nil, "⏸ WAITING"},
		{"pushing", state("PUSHING", ""), nil, "↗ PUSHING"},
		{"push died long ago", map[string]string{".git/syncalibur.push_state": "PUSHING|1000|12:00:00|\n"}, nil, "✓ IN SYNC"},
		{"failure report only", map[string]string{".git/syncalibur.failure": "t\nGIT PUSH\ntarget\nrejected\nhint\n"}, nil, "✕ FAILED"},
		{"stale offline flag", map[string]string{".git/syncalibur.offline": ""}, nil, "✓ IN SYNC"},
		{"stale offline state", state("OFFLINE", ""), nil, "✓ IN SYNC"},
		{"paused", map[string]string{".git/syncalibur.pause": ""}, nil, "⏸ PAUSED"},
		{"merge", map[string]string{".git/MERGE_HEAD": "x\n"}, nil, "⚔ MERGE"},
		{"manual", map[string]string{".syncalibur": "MODE=manual # note\n"}, nil, "⏸ MANUAL"},
		{"queued", state("IN_SYNC", ""), ahead, "↑ QUEUED 1"},
		{"offline", map[string]string{".git/syncalibur.offline": ""}, nil, "🌐 OFFLINE"},
	}
	for _, c := range cases {
		for name, body := range c.files {
			writeT(t, filepath.Join(repo, name), body)
		}
		if c.do != nil {
			c.do()
		}
		if got := renderPrompt(repo, "raw", false); got != "[⚡"+c.want+"]" {
			t.Errorf("%s: %q, want %q", c.name, got, c.want)
		}
		for name := range c.files {
			os.Remove(filepath.Join(repo, name))
		}
	}

	writeT(t, filepath.Join(repo, ".git", "syncalibur.push_state"), "FAILED|1|x|y")
	for format, want := range map[string]string{
		"raw": "[⚡✕]", "zsh": "%F{red}[⚡✕]%f", "tmux": "#[fg=red][⚡✕]#[default]", "starship": "\033[31m[⚡✕]\033[0m",
		"bash": "\\[\033[31m\\][⚡✕]\\[\033[0m\\]",
	} {
		if got := renderPrompt(repo, format, true); got != want {
			t.Errorf("%s: %q, want %q", format, got, want)
		}
	}
}

func TestDaemonStatusTrustsTheLock(t *testing.T) {
	if _, err := exec.LookPath("flock"); err != nil {
		t.Skip("flock not installed")
	}
	repo := newRepo(t)
	gitDir := filepath.Join(repo, ".git")
	stranger := exec.Command("sleep", "60")
	if err := stranger.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = stranger.Process.Kill(); _ = stranger.Wait() }()
	writeT(t, filepath.Join(gitDir, "syncalibur.pid"), strconv.Itoa(stranger.Process.Pid))

	if on, _ := daemonStatus(gitDir); on {
		t.Error("PID of an unrelated program counts as the daemon")
	}
	// PID reused by some shell: only the lock can tell
	writeT(t, filepath.Join(gitDir, "syncalibur.lock"), "")
	shell := exec.Command("bash", "-c", "sleep 60; :")
	setupProcessGroup(shell)
	if err := shell.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = syscall.Kill(-shell.Process.Pid, syscall.SIGKILL); _ = shell.Wait() }()
	writeT(t, filepath.Join(gitDir, "syncalibur.pid"), strconv.Itoa(shell.Process.Pid))
	if on, _ := daemonStatus(gitDir); on {
		t.Error("PID reused by a shell counts as the daemon")
	}

	pretendDaemon(t, repo)
	if on, pid := daemonStatus(gitDir); !on || pid != shell.Process.Pid {
		t.Errorf("held lock: %v %d", on, pid)
	}
	os.Remove(filepath.Join(gitDir, "syncalibur.pid"))
	if on, pid := daemonStatus(gitDir); !on || pid != 0 {
		t.Errorf("held lock without PID file: %v %d", on, pid)
	}
}

func TestLoadRefsComparesLikeTheDaemon(t *testing.T) {
	check := func(what, repo string, ahead, behind int) {
		t.Helper()
		st := readRepoState(repo, "")
		st.loadRefs(context.Background())
		if st.Ahead != ahead || st.Behind != behind {
			t.Errorf("%s: ahead %d behind %d; want %d %d", what, st.Ahead, st.Behind, ahead, behind)
		}
	}
	check("no remote", newRepo(t), -1, -1)

	repo := newClone(t)
	check("fresh clone", repo, 0, 0)
	gitT(t, repo, "checkout", "-q", "-b", "topic/new")
	gitT(t, repo, "commit", "-q", "--allow-empty", "-m", "a")
	check("branch that was never pushed", repo, 1, 0)
	gitT(t, repo, "push", "-q", "origin", "topic/new")
	check("pushed without upstream", repo, 0, 0)
	gitT(t, repo, "reset", "-q", "--hard", "HEAD~1")
	check("behind", repo, 0, 1)
	gitT(t, repo, "commit", "-q", "--allow-empty", "-m", "b")
	check("diverged", repo, 1, 1)
	gitT(t, repo, "pack-refs", "--all")
	check("packed refs", repo, 1, 1)

	trunk := newRepo(t)
	gitT(t, trunk, "branch", "-m", "trunk")
	trunkClone := filepath.Join(t.TempDir(), "clone")
	gitT(t, trunk, "clone", "-q", trunk, trunkClone)
	gitT(t, trunkClone, "checkout", "-q", "-b", "topic")
	gitT(t, trunkClone, "commit", "-q", "--allow-empty", "-m", "a")
	check("remote's default branch isn't main", trunkClone, 1, 0)

	wt := filepath.Join(t.TempDir(), "wt")
	gitT(t, repo, "worktree", "add", "-q", "-b", "other", wt, "origin/main")
	gitT(t, wt, "commit", "-q", "--allow-empty", "-m", "c")
	check("worktree", wt, 1, 0)
	gitT(t, repo, "checkout", "-q", "--detach")
	check("detached", repo, 1, 0)

	gitT(t, repo, "checkout", "-q", "main")
	gitT(t, repo, "remote", "add", "backup", gitT(t, repo, "remote", "get-url", "origin"))
	gitT(t, repo, "commit", "-q", "--allow-empty", "-m", "d")
	gitT(t, repo, "push", "-q", "backup", "main")
	check("default remote", repo, 1, 0)
	writeT(t, filepath.Join(repo, ".syncalibur"), "REMOTE=\"backup\" # nas\n")
	check("configured remote", repo, 0, 0)
}

func TestFleetTable(t *testing.T) {
	base := t.TempDir()
	add := func(name string) string {
		dir := filepath.Join(base, name)
		gitT(t, base, "clone", "-q", gitT(t, newClone(t), "remote", "get-url", "origin"), dir)
		return dir
	}
	clean, spaces, hash := add("clean"), add("my notes"), add("c#proj")
	gitT(t, spaces, "commit", "-q", "--allow-empty", "-m", "x")
	writeT(t, filepath.Join(hash, "new.txt"), "x")
	conflict, paused := add("a+b"), add("[x]")
	pretendDaemon(t, conflict)
	writeT(t, filepath.Join(conflict, ".git", "syncalibur.push_state"), "BLOCKED_CONFLICT|1|x|y")
	pretendDaemon(t, paused)
	writeT(t, filepath.Join(paused, ".git", "syncalibur.pause"), "")
	unpushed := newRepo(t)

	list := filepath.Join(base, "repos.list")
	writeT(t, list, strings.Join([]string{"# my fleet", clean, spaces + " [mode=manual]", hash + " # work", conflict, paused + " [mode=autopilot] [remote=origin]",
		unpushed, filepath.Join(base, "gone"), clean}, "\n")+"\n")
	configs, err := readFleetList(list)
	if err != nil || len(configs) != 7 {
		t.Fatalf("%d entries, %v", len(configs), err)
	}
	want := map[string]string{
		"clean": "In Sync", "my notes": "1 unpushed", "c#proj": "1 dirty, 0 unpushed", "a+b": "CONFLICT", "[x]": "PAUSED",
		filepath.Base(unpushed): "NOT PUSHED", "gone": "missing",
	}
	for _, cfg := range configs {
		row := inspectFleetRepo(cfg)
		if row.Sync.Text != want[row.Name] {
			t.Errorf("%s: %q, want %q", row.Name, row.Sync.Text, want[row.Name])
		}
		if row.Name == "my notes" && !strings.Contains(row.Mode, "manual") {
			t.Errorf("mode of the entry ignored: %q", row.Mode)
		}
	}
}
