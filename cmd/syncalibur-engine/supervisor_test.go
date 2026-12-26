//go:build !windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestRestartPolicy(t *testing.T) {
	p := defaultRestartPolicy()
	step := func(what string, code int, signaled bool, lived time.Duration, wantAgain, wantReport bool) time.Duration {
		t.Helper()
		again, delay, report := p.next(code, signaled, lived)
		if again != wantAgain || report != wantReport {
			t.Errorf("%s: again=%v report=%v; want %v %v", what, again, report, wantAgain, wantReport)
		}
		return delay
	}
	step("normal stop", 0, false, time.Hour, false, false)
	step("refusal at the start", 1, false, time.Second, false, false)
	d1 := step("killed", -1, true, time.Second, true, true)
	d2 := step("killed again", -1, true, time.Second, true, false)
	if d2 <= d1 {
		t.Errorf("no backoff: %v then %v", d1, d2)
	}
	step("refused while the old lock is released", 1, false, time.Second, true, false)
	for i := 0; i < 40; i++ {
		if d := step("crash loop", 139, false, time.Minute, true, false); d <= 0 || d > p.maxDelay {
			t.Fatalf("delay %v", d)
		}
	}
	if d := step("crash after a stable day", 139, false, 24*time.Hour, true, true); d != p.firstDelay {
		t.Errorf("backoff not reset: %v", d)
	}
}

type supervised struct {
	cmd *exec.Cmd
	dir string
}

// supervise runs this test binary as the supervisor of a bash script. $D is a scratch directory, $1 the supervisor.
func supervise(t *testing.T, script string) *supervised {
	t.Helper()
	dir := newRepo(t)
	writeT(t, filepath.Join(dir, ".git", "syncalibur.log"), "")
	file := filepath.Join(dir, "daemon.sh")
	writeT(t, file, "echo \"$PPID $$\" >> \"$D/runs\"\nn=$(wc -l < \"$D/runs\")\n"+script)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, file)
	cmd.Env = append(os.Environ(), "TEST_ACT_AS_SUPERVISOR=1", "D="+dir, "ENGINE="+exe, "SYNCALIBUR_REPO_PATH="+dir)
	setupProcessGroup(cmd)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) })
	return &supervised{cmd, dir}
}

func (s *supervised) wait(t *testing.T) int {
	t.Helper()
	done := make(chan struct{})
	go func() { _ = s.cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("the supervisor did not end")
	}
	return s.cmd.ProcessState.ExitCode()
}

func (s *supervised) runs() [][2]int {
	data, _ := os.ReadFile(filepath.Join(s.dir, "runs"))
	var out [][2]int
	for _, l := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		var r [2]int
		if n, _ := fmt.Sscan(l, &r[0], &r[1]); n == 2 {
			out = append(out, r)
		}
	}
	return out
}

func TestSupervisorRestartsACrashedDaemon(t *testing.T) {
	s := supervise(t, `(( n < 3 )) && kill -KILL $$; exit 0`)
	if code := s.wait(t); code != 0 {
		t.Errorf("exit code %d", code)
	}
	if runs := s.runs(); len(runs) != 3 {
		t.Errorf("daemon ran %d times, want 3", len(runs))
	}
	log, _ := os.ReadFile(filepath.Join(s.dir, ".git", "syncalibur.log"))
	if n := strings.Count(string(log), "stopped unexpectedly (killed)"); n != 1 {
		t.Errorf("crash reported %d times, want 1:\n%s", n, log)
	}
}

func TestSupervisorPassesOnARefusal(t *testing.T) {
	s := supervise(t, `exit 3`)
	if code := s.wait(t); code != 3 || len(s.runs()) != 1 {
		t.Errorf("exit code %d after %d runs", code, len(s.runs()))
	}
}

// Self-update: neither the restart code nor the old way (exec a new supervisor) may add processes.
func TestSupervisorRestartKeepsOneProcess(t *testing.T) {
	for name, ask := range map[string]string{
		"exit code": fmt.Sprintf("exit %d", exitRestart),
		"exec":      `exec "$ENGINE" "$0"`,
	} {
		s := supervise(t, "(( n < 4 )) && "+ask+"\nexit 0")
		if code := s.wait(t); code != 0 {
			t.Errorf("%s: exit code %d", name, code)
		}
		runs := s.runs()
		if len(runs) != 4 {
			t.Errorf("%s: %d runs, want 4", name, len(runs))
		}
		for _, r := range runs {
			if r[0] != s.cmd.Process.Pid {
				t.Errorf("%s: daemon runs under %d, want the first supervisor %d", name, r[0], s.cmd.Process.Pid)
			}
		}
	}
}

func TestSupervisorForwardsStop(t *testing.T) {
	s := supervise(t, `trap 'echo stopped > "$D/stopped"; exit 0' TERM; echo > "$D/ready"; sleep 60 & wait`)
	waitUntil(t, "daemon runs", func() bool { return fileExists(filepath.Join(s.dir, "ready")) })
	_ = s.cmd.Process.Signal(syscall.SIGTERM)
	if code := s.wait(t); code != 0 || !fileExists(filepath.Join(s.dir, "stopped")) || len(s.runs()) != 1 {
		t.Errorf("exit code %d, %d runs", code, len(s.runs()))
	}
}

func TestDaemonEndsWithItsSupervisor(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("needs a parent-death signal")
	}
	s := supervise(t, `trap 'exit 0' TERM; echo > "$D/ready"; while :; do sleep 0.1; done`)
	waitUntil(t, "daemon runs", func() bool { return fileExists(filepath.Join(s.dir, "ready")) })
	daemon := s.runs()[0][1]
	defer syscall.Kill(daemon, syscall.SIGKILL)
	_ = s.cmd.Process.Kill()
	_ = s.cmd.Wait()
	waitUntil(t, "daemon ends after its supervisor was killed", func() bool { return !processRuns(daemon) })
}

// processRuns is false for zombies too: in a container nobody may collect them.
func processRuns(pid int) bool {
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return isProcessAlive(pid)
	}
	rest := string(data[strings.LastIndexByte(string(data), ')')+1:])
	return !strings.HasPrefix(strings.TrimSpace(rest), "Z")
}

func waitUntil(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(15 * time.Second); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatal("timed out: " + what)
}
