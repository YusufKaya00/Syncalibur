package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestMain gives every test the same surroundings: the developer's own config, proxies and Syncalibur settings
// must not decide whether the suite is green.
func TestMain(m *testing.M) {
	if os.Getenv("TEST_ACT_AS_SUPERVISOR") != "" { // a supervisor needs a process of its own, see supervisor_test.go
		minRestartPause = 50 * time.Millisecond
		os.Exit(runDaemonSupervisor(os.Args[1]))
	}
	os.Exit(runIsolated(m))
}

func runIsolated(m *testing.M) int {
	// Child `go build`s keep the real caches, HOME is about to change
	if out, err := exec.Command("go", "env", "GOCACHE", "GOPATH", "GOMODCACHE").Output(); err == nil {
		for i, v := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			os.Setenv([]string{"GOCACHE", "GOPATH", "GOMODCACHE"}[i], strings.TrimSpace(v))
		}
	}
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		upper := strings.ToUpper(name)
		for _, prefix := range []string{"SYNCALIBUR_", "AUTO_SYNC_", "GIT_", "GH_", "GITHUB_", "GITLAB_", "NO_COLOR", "COLORTERM",
			"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "XDG_"} {
			if strings.HasPrefix(upper, prefix) {
				os.Unsetenv(name)
			}
		}
	}
	home, err := os.MkdirTemp("", "syncalibur-test-home-")
	if err != nil {
		panic(err)
	}
	defer os.RemoveAll(home)
	gitconfig := "[user]\n\tname = Test\n\temail = test@example.invalid\n[init]\n\tdefaultBranch = main\n"
	if err := os.WriteFile(filepath.Join(home, ".gitconfig"), []byte(gitconfig), 0o644); err != nil {
		panic(err)
	}
	os.Setenv("HOME", home)
	os.Setenv("USERPROFILE", home)
	os.Setenv("GIT_CONFIG_NOSYSTEM", "1")
	os.Setenv("GIT_TERMINAL_PROMPT", "0")
	return m.Run()
}

// gitT runs git in dir and fails the test when git fails.
func gitT(t *testing.T, dir string, args ...string) string {
	t.Helper()
	out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

// newRepo creates a repository on main with one commit.
func newRepo(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	gitT(t, dir, "init", "-q", "-b", "main")
	gitT(t, dir, "commit", "-q", "--allow-empty", "-m", "init")
	return dir
}

func writeT(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func chdirT(t *testing.T, dir string) {
	t.Helper()
	old, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(dir); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(old) })
}

// newClone returns a clone on main that is in sync with its remote.
func newClone(t *testing.T) string {
	t.Helper()
	src := newRepo(t)
	bare := filepath.Join(t.TempDir(), "remote.git")
	gitT(t, src, "clone", "-q", "--bare", src, bare)
	dir := filepath.Join(t.TempDir(), "clone")
	gitT(t, src, "clone", "-q", bare, dir)
	dir, _ = filepath.EvalSymlinks(dir)
	return dir
}
