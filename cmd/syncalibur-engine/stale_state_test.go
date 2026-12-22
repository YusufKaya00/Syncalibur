package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// runShellFuncs evaluates script with the named functions taken from syncalibur.sh.
func runShellFuncs(t *testing.T, gitDir, script string, funcs ...string) string {
	t.Helper()
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("bash not installed")
	}
	src, err := os.ReadFile("../../syncalibur.sh")
	if err != nil {
		t.Fatal(err)
	}
	prelude := "set -u\nSTAT_FLAVOR=gnu; stat --version >/dev/null 2>&1 || STAT_FLAVOR=bsd\nlog() { echo \"$*\"; }\n"
	for _, name := range funcs {
		_, rest, ok := strings.Cut(string(src), "\n"+name+"() {\n")
		body, _, end := strings.Cut(rest, "\n}\n")
		if !ok || !end {
			t.Fatalf("%s not found in syncalibur.sh", name)
		}
		prelude += name + "() {\n" + body + "\n}\n"
	}
	cmd := exec.Command("bash", "-c", prelude+script)
	cmd.Env = append(os.Environ(), "GIT_DIR="+gitDir)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	return string(out)
}

func TestHealStaleIndexLock(t *testing.T) {
	const race = `stat() { rm -f "${GIT_DIR}/index.lock"; return 1; }
is_lock_held_by_process() { : > "${GIT_DIR}/index.lock"; return 1; } # next git takes the lock
`
	const free = "is_lock_held_by_process() { return 1; }\n"
	for _, tc := range []struct {
		name, stub string
		age        time.Duration
		kept       bool
	}{
		{"abandoned lock is removed", free, time.Hour, false},
		{"fresh lock is kept", free, 0, true},
	} {
		dir := t.TempDir()
		lock := filepath.Join(dir, "index.lock")
		if err := os.WriteFile(lock, nil, 0o644); err != nil {
			t.Fatal(err)
		}
		when := time.Now().Add(-tc.age)
		if err := os.Chtimes(lock, when, when); err != nil {
			t.Fatal(err)
		}
		runShellFuncs(t, dir, tc.stub+"heal_stale_index_lock", "file_mtime_epoch", "heal_stale_index_lock")
		if _, err := os.Stat(lock); (err == nil) != tc.kept {
			t.Errorf("%s: kept=%v, want %v", tc.name, err == nil, tc.kept)
		}
	}

	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "index.lock"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if out := runShellFuncs(t, dir, race+"heal_stale_index_lock", "file_mtime_epoch", "heal_stale_index_lock"); out != "" {
		t.Errorf("a lock that vanished was reported stale: %s", out)
	}
}

func TestUpdateTriggerConsumedWhenAutoUpdateOff(t *testing.T) {
	dir := t.TempDir()
	trigger := filepath.Join(dir, "syncalibur.upd")
	if err := os.WriteFile(trigger, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	runShellFuncs(t, dir, `SELF_AUTO_UPDATE=false; UPD_TRIGGER_FILE="${GIT_DIR}/syncalibur.upd"; sync_and_update_self_repo`, "sync_and_update_self_repo")
	if _, err := os.Stat(trigger); err == nil {
		t.Error("trigger file left behind: the daemon would loop without waiting")
	}
}
