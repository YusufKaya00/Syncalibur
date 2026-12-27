package main

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
)

// fullScreen switches the terminal to raw input and the alternate screen, and back.
type fullScreen struct {
	saved string
	on    bool
	rawOn bool
}

func stty(args ...string) string {
	cmd := exec.Command("stty", args...)
	cmd.Stdin = os.Stdin
	out, _ := cmd.Output()
	return strings.TrimSpace(string(out))
}

func (s *fullScreen) raw() {
	if s.saved == "" {
		s.saved = stty("-g")
	}
	// -isig: Ctrl+Z or Ctrl+\ would leave the shell in raw mode on the alternate screen
	stty("-icanon", "-echo", "-isig", "min", "1", "time", "0")
	s.rawOn = true
}

func (s *fullScreen) enter() {
	s.raw()
	s.on = true
	fmt.Print("\033[?1049h\033[?25l\033[?2004h")
}

func (s *fullScreen) leave() {
	if !s.on && !s.rawOn {
		return
	}
	if s.on {
		s.on = false
		fmt.Print("\033[?2004l\033[?1049l\033[?25h")
	}
	if s.rawOn {
		s.rawOn = false
		if s.saved != "" {
			stty(s.saved)
		} else {
			stty("sane")
		}
	}
}

// draw paints a frame over the previous one. A line that fills its row must not be followed by "erase to end of
// line": the cursor still stands on its last character.
func (s *fullScreen) draw(lines []string, cols, rows int) {
	var b strings.Builder
	b.WriteString("\033[H")
	for i, line := range lines {
		if i > 0 {
			b.WriteString("\r\n")
		}
		b.WriteString(line)
		if cellWidth(line) < cols {
			b.WriteString("\033[K")
			if i == len(lines)-1 && len(lines) < rows {
				b.WriteString("\033[J")
			}
		}
	}
	fmt.Print(b.String())
}

// readKeys delivers raw input; the channel closes when the terminal is gone.
func readKeys() <-chan []byte {
	ch := make(chan []byte, 32)
	go func() {
		defer close(ch)
		buf := make([]byte, 256)
		for {
			n, err := os.Stdin.Read(buf)
			if n > 0 {
				ch <- append([]byte{}, buf[:n]...)
			}
			if err != nil {
				return
			}
		}
	}()
	return ch
}

func endSignals() chan os.Signal {
	ch := make(chan os.Signal, 2)
	signal.Notify(ch, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT)
	return ch
}

// repoCommand runs syncalibur.sh for the repository on screen, whatever the current directory or the global config say.
func repoCommand(scriptPath, repoRoot string, args ...string) *exec.Cmd {
	cmd := exec.Command(findBash(), append([]string{"--", scriptPath}, args...)...)
	cmd.Dir = repoRoot
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		switch name {
		case "SYNCALIBUR_REPO_PATH", "SYNCALIBUR_REPO_DIR", "AUTO_SYNC_REPO_PATH", "SYNCALIBUR_WRAPPED", "SYNCALIBUR_SUPERVISOR_PID":
		default:
			cmd.Env = append(cmd.Env, kv)
		}
	}
	cmd.Env = append(cmd.Env, "SYNCALIBUR_REPO_PATH="+watchPathFor(scriptPath, repoRoot))
	return cmd
}

// watchPathFor keeps a configured subfolder of the repository, so the command doesn't widen what may be committed.
func watchPathFor(scriptPath, repoRoot string) string {
	configured := ""
	for _, name := range []string{"SYNCALIBUR_REPO_PATH", "SYNCALIBUR_REPO_DIR", "AUTO_SYNC_REPO_PATH"} {
		if configured == "" {
			configured = os.Getenv(name)
		}
	}
	if configured == "" {
		configured, _ = configValue(globalConfigFile(scriptPath), "SYNCALIBUR_REPO_PATH", "AUTO_SYNC_REPO_PATH")
	}
	configured = expandHome(configured)
	if configured != "" && isGitRepoDir(repoRoot) && fileExists(configured) && samePath(findRepoRootFast(configured), repoRoot) {
		return configured
	}
	return repoRoot
}

func samePath(a, b string) bool {
	fa, err1 := os.Stat(a)
	fb, err2 := os.Stat(b)
	return err1 == nil && err2 == nil && os.SameFile(fa, fb)
}

type commandResult struct {
	Verb string
	Err  error
	Line string // last line of output
}

// startCommand runs the command without blocking the screen. Closing the screen must not kill a running pull or push,
// hence the own process group and a file instead of a pipe for the output.
func startCommand(verb string, cmd *exec.Cmd, results chan<- commandResult) {
	out, err := os.CreateTemp("", "syncalibur-ui-*.out")
	if err != nil {
		go func() { results <- commandResult{Verb: verb, Err: err} }()
		return
	}
	_ = os.Remove(out.Name()) // no leftovers if the screen is closed first
	cmd.Stdout, cmd.Stderr = out, out
	setupProcessGroup(cmd)
	go func() {
		defer os.Remove(out.Name()) // Windows can't remove an open file
		defer out.Close()
		err := cmd.Run()
		text := make([]byte, 64<<10)
		size, _ := out.Seek(0, io.SeekEnd)
		n, _ := out.ReadAt(text, max(0, size-int64(len(text))))
		line := ""
		for _, l := range strings.Split(string(text[:n]), "\n") {
			if l = strings.TrimSpace(cleanText(l)); l != "" {
				line = l
			}
		}
		results <- commandResult{verb, err, line}
	}()
}

func (r commandResult) String() string {
	if r.Err == nil {
		if r.Line == "" {
			return r.Verb + ": done"
		}
		return r.Line
	}
	if exitErr, ok := r.Err.(*exec.ExitError); ok && r.Line != "" {
		return fmt.Sprintf("%s failed (exit %d): %s", r.Verb, exitErr.ExitCode(), r.Line)
	}
	return fmt.Sprintf("%s failed: %v", r.Verb, r.Err)
}
