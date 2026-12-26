package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

// An alert window outlives the daemon that opened it: it must not keep the
// single-instance lock, and it must not be joined by a second window.
func TestAlertWindowDoesNotHoldDaemonLock(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("ending the daemon by killing its supervisor needs a parent-death signal")
	}
	for _, bin := range []string{"bash", "git", "flock", "go"} {
		if _, err := exec.LookPath(bin); err != nil {
			t.Skipf("%s not installed", bin)
		}
	}
	dir := t.TempDir()
	repo, self, stubs := filepath.Join(dir, "repo"), filepath.Join(dir, "self"), filepath.Join(dir, "stubs")
	write := func(path, body string, mode os.FileMode) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), mode); err != nil {
			t.Fatal(err)
		}
	}
	run := func(name string, args ...string) {
		t.Helper()
		if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
			t.Fatalf("%s %v: %v\n%s", name, args, err, out)
		}
	}
	eventually := func(what string, ok func() bool) {
		t.Helper()
		for end := time.Now().Add(45 * time.Second); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
			if ok() {
				return
			}
		}
		log, _ := os.ReadFile(filepath.Join(repo, ".git", "syncalibur.log"))
		t.Fatalf("timed out: %s\n%s", what, log)
	}

	script, err := os.ReadFile(filepath.Join("..", "..", "syncalibur.sh"))
	if err != nil {
		t.Fatal(err)
	}
	write(filepath.Join(self, "syncalibur.sh"), string(script), 0o755)
	run("go", "build", "-o", filepath.Join(self, "bin", "syncalibur"), ".")

	run("git", "init", "-q", "-b", "main", repo)
	run("git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init")
	// Every commit fails, so the daemon raises an alert on each new change
	write(filepath.Join(repo, ".git", "hooks", "pre-commit"), "#!/bin/sh\nexit 1\n", 0o755)

	// Fake terminal: records its PID, then runs the alert command with stdin held open
	windows := filepath.Join(dir, "windows")
	write(filepath.Join(stubs, "gnome-terminal"), "#!/bin/bash\necho $$ >> '"+windows+"'\nshift 2\nmkfifo '"+windows+".in'\nexec \"$@\" 0<>'"+windows+".in'\n", 0o755)
	write(filepath.Join(stubs, "notify-send"), "#!/bin/sh\necho x >> '"+filepath.Join(dir, "notified")+"'\n", 0o755)
	// Identity probes must not reach the network: a slow or rate-limiting host would stall startup
	for _, name := range []string{"gh", "glab", "ssh", "curl"} {
		write(filepath.Join(stubs, name), "#!/bin/sh\nexit 1\n", 0o755)
	}
	cfg := filepath.Join(dir, "cfg.env")
	// The cooldown gives the first window time to claim its lock before the next alert
	write(cfg, "SYNCALIBUR_REPO_PATH=\""+repo+"\"\nSYNCALIBUR_ALERT_COOLDOWN=3\nSYNCALIBUR_ALERT_TERMINAL=\"true\"\n"+
		"SYNCALIBUR_SELF_AUTO_UPDATE=\"false\"\nSYNCALIBUR_AUTO_CREATE_REMOTE=\"false\"\n"+
		"SYNCALIBUR_POLL_INTERVAL=1\nSYNCALIBUR_DEBOUNCE_WAIT=1\n", 0o644)

	// Start the way self-update did before the fix: a shell holding the lock on fd 9 execs the supervisor
	lock := filepath.Join(repo, ".git", "syncalibur.lock")
	daemon := exec.Command("bash", "-c", `exec 9> "$1"; flock -n 9 || exit 7; exec "$2" daemon-exec "$3" run`,
		"_", lock, filepath.Join(self, "bin", "syncalibur"), filepath.Join(self, "syncalibur.sh"))
	daemon.Env = append(os.Environ(), "HOME="+dir, "DISPLAY=:99", "SYNCALIBUR_BACKGROUND=1", "SYNCALIBUR_CONFIG="+cfg,
		"PATH="+stubs+string(os.PathListSeparator)+os.Getenv("PATH"))
	if err := daemon.Start(); err != nil {
		t.Fatal(err)
	}
	lines := func(name string) int {
		b, _ := os.ReadFile(filepath.Join(dir, name))
		return strings.Count(string(b), "\n")
	}
	held := func(path string) bool { return exec.Command("flock", "-n", path, "true").Run() != nil }
	defer func() {
		_ = daemon.Process.Kill()
		// The alert window's own process group is the daemon's; everything the test started is in it
		b, _ := os.ReadFile(windows)
		for _, pid := range strings.Fields(string(b)) {
			if pgid, err := exec.Command("ps", "-o", "pgid=", "-p", pid).Output(); err == nil {
				_ = exec.Command("kill", "-KILL", "--", "-"+strings.TrimSpace(string(pgid))).Run()
			}
			_ = exec.Command("kill", "-KILL", pid).Run()
		}
	}()

	eventually("daemon takes over the lock its predecessor handed down", func() bool {
		log, _ := os.ReadFile(filepath.Join(repo, ".git", "syncalibur.log"))
		return strings.Contains(string(log), "Syncalibur started")
	})
	if !held(lock) {
		t.Fatal("running daemon does not hold its lock")
	}

	write(filepath.Join(repo, "a.txt"), "a\n", 0o644)
	eventually("alert window opens", func() bool { return held(filepath.Join(repo, ".git", "syncalibur.alert.lock")) })
	seen := lines("notified")
	// The same failure is reported only once, so this has to be another kind
	write(filepath.Join(repo, "b.json"), "{\n", 0o644)
	eventually("second failure is reported", func() bool { return lines("notified") > seen })
	time.Sleep(500 * time.Millisecond)
	if n := lines("windows"); n != 1 {
		t.Errorf("got %d alert windows, want 1", n)
	}

	// Killing the supervisor ends the daemon; the window stays open
	_ = daemon.Process.Kill()
	_ = daemon.Wait()
	eventually("lock is free after the daemon dies", func() bool { return !held(lock) })
	if !held(filepath.Join(repo, ".git", "syncalibur.alert.lock")) {
		t.Error("alert window died with the daemon; the lock check above proved nothing")
	}
}
