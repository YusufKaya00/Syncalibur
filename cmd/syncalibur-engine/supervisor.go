package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// ==============================================================================
// 0. Process Supervisor (`daemon-exec`)
// ==============================================================================

// exitRestart is how the daemon script asks for a fresh start (after a self-update, for example).
const exitRestart = 75

// supervisorProtocolEnv tells a script that its supervisor understands exitRestart.
const supervisorProtocolEnv = "SYNCALIBUR_SUPERVISOR_RESTART"

var minRestartPause = 5 * time.Second

// restartPolicy decides what an ended daemon means. An exit by itself with an error shortly after the start is a
// refusal (bad config, another instance) and is passed on; anything else is a crash.
type restartPolicy struct {
	refusalWithin time.Duration
	stableAfter   time.Duration
	firstDelay    time.Duration
	maxDelay      time.Duration
	maxRefusals   int

	crashes, refusals int
}

func defaultRestartPolicy() *restartPolicy {
	return &restartPolicy{refusalWithin: 30 * time.Second, stableAfter: 10 * time.Minute, firstDelay: time.Second, maxDelay: 5 * time.Minute, maxRefusals: 5}
}

// next returns whether to start again, after which delay, and whether this is the first crash of a series.
func (p *restartPolicy) next(code int, signaled bool, lived time.Duration) (again bool, delay time.Duration, report bool) {
	if code == 0 && !signaled {
		return false, 0, false
	}
	if lived >= p.stableAfter {
		p.crashes, p.refusals = 0, 0
	}
	if !signaled && lived < p.refusalWithin {
		// After a crash the new daemon may be refused for a while, by a lock that is just being released
		if p.refusals++; p.crashes == 0 || p.refusals > p.maxRefusals {
			return false, 0, false
		}
	} else {
		p.refusals = 0
	}
	p.crashes++
	delay = p.maxDelay
	if p.crashes < 16 {
		delay = min(p.maxDelay, p.firstDelay<<(p.crashes-1))
	}
	return true, delay, p.crashes == 1
}

func findBash() string {
	if bash, err := exec.LookPath("bash"); err == nil {
		return bash
	}
	if runtime.GOOS == "windows" {
		for _, candidate := range []string{`C:\Program Files\Git\bin\bash.exe`, `C:\Program Files\Git\usr\bin\bash.exe`, `C:\Git\bin\bash.exe`} {
			if fileExists(candidate) {
				return candidate
			}
		}
	}
	return "/bin/bash"
}

func runDaemonSupervisor(scriptPath string, extraArgs ...string) int {
	// A script from before exitRestart replaces itself with a new supervisor. Hand back to the one above instead of
	// adding a layer of processes with every update.
	if os.Getenv(supervisorProtocolEnv) == "1" && os.Getenv("SYNCALIBUR_SUPERVISOR_PID") == strconv.Itoa(os.Getppid()) {
		return exitRestart
	}
	return superviseDaemon(defaultRestartPolicy(), scriptPath, extraArgs...)
}

func superviseDaemon(policy *restartPolicy, scriptPath string, extraArgs ...string) int {
	// dieWithParent is tied to the thread that starts the daemon
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	self, _ := os.Executable() // before an update can replace the file

	wanted := []os.Signal{os.Interrupt, syscall.SIGTERM}
	if !signal.Ignored(syscall.SIGHUP) { // nohup: closing the terminal must not end the daemon
		wanted = append(wanted, syscall.SIGHUP)
	}
	signals := make(chan os.Signal, 4)
	signal.Notify(signals, wanted...)
	defer signal.Stop(signals)

	for {
		cmd := daemonCommand(scriptPath, extraArgs)
		started := time.Now()
		if err := cmd.Start(); err != nil {
			fmt.Fprintf(os.Stderr, "syncalibur supervisor start error: %v\n", err)
			return 1
		}
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()

		var err error
		stopping := false
		var overdue <-chan time.Time
		for running := true; running; {
			select {
			case sig := <-signals:
				stopping = true
				killProcessGroup(cmd, sig)
				if overdue == nil {
					overdue = time.After(30 * time.Second)
				}
			case <-overdue:
				killProcessGroup(cmd, syscall.SIGKILL)
			case err = <-done:
				running = false
			}
		}
		code, how := 0, ""
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			code = exitErr.ExitCode()
			how = exitSignal(exitErr.ProcessState)
		} else if err != nil {
			code = 1
		}
		if stopping {
			return max(0, code)
		}
		lived := time.Since(started)

		if code == exitRestart {
			if lived < 2*minRestartPause { // never a busy loop
				if waitOrStop(minRestartPause, signals) {
					return 0
				}
			}
			// The engine may be new as well: continue as the new file, under the same PID
			if err := replaceSelf(self, os.Args); err != nil && runtime.GOOS != "windows" {
				fmt.Fprintf(os.Stderr, "syncalibur supervisor: keeping the running engine: %v\n", err)
			}
			policy.crashes, policy.refusals = 0, 0
			continue
		}

		again, delay, report := policy.next(code, how != "", lived)
		if !again {
			return max(0, code)
		}
		// Watchers or a git push of the dead daemon would get in the way of the next one
		killProcessGroup(cmd, syscall.SIGTERM)
		if report {
			if how == "" {
				how = fmt.Sprintf("exit code %d", code)
			}
			supervisorLog(scriptPath, "▲ The sync daemon stopped unexpectedly ("+how+"); starting it again.")
		}
		if waitOrStop(delay, signals) {
			return 0
		}
	}
}

func daemonCommand(scriptPath string, extraArgs []string) *exec.Cmd {
	bash := findBash()
	name := "syncalibur"
	if runtime.GOOS == "windows" {
		name = bash
	}
	cmd := &exec.Cmd{
		Path: bash, Args: append([]string{name, "--", scriptPath}, extraArgs...),
		Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr,
		Env: append(os.Environ(), fmt.Sprintf("SYNCALIBUR_SUPERVISOR_PID=%d", os.Getpid()), "SYNCALIBUR_WRAPPED=1", supervisorProtocolEnv+"=1"),
	}
	setupProcessGroup(cmd)
	dieWithParent(cmd)
	return cmd
}

// waitOrStop returns true when the supervisor was told to stop meanwhile.
func waitOrStop(d time.Duration, signals <-chan os.Signal) bool {
	select {
	case <-signals:
		return true
	case <-time.After(d):
		return false
	}
}

// supervisorLog writes to the daemon's log file, and to stderr unless that is the same file.
func supervisorLog(scriptPath, text string) {
	line := "[" + time.Now().Format(logTimeLayout) + "] " + text + "\n"
	if f := openDaemonLog(scriptPath); f != nil {
		defer f.Close()
		_, _ = f.WriteString(line)
		logInfo, err1 := f.Stat()
		errInfo, err2 := os.Stderr.Stat()
		if err1 == nil && err2 == nil && os.SameFile(logInfo, errInfo) {
			return
		}
	}
	fmt.Fprint(os.Stderr, line)
}

func openDaemonLog(scriptPath string) *os.File {
	path := os.Getenv("SYNCALIBUR_REPO_PATH")
	if path == "" {
		path, _ = configValue(globalConfigFile(scriptPath), "SYNCALIBUR_REPO_PATH", "SYNCALIBUR_REPO_DIR", "AUTO_SYNC_REPO_PATH")
	}
	if path = expandHome(strings.TrimSpace(path)); !filepath.IsAbs(path) {
		return nil
	}
	root := findRepoRootFast(path)
	if !isGitRepoDir(root) {
		return nil
	}
	f, err := os.OpenFile(filepath.Join(resolveGitDir(root), "syncalibur.log"), os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		return nil
	}
	return f
}
