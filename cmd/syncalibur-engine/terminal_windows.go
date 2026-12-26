//go:build windows

package main

import (
	"os"
	"os/exec"
	"strconv"
	"strings"
)

func getTerminalSize() (int, int) {
	cmd := exec.Command("powershell", "-NoProfile", "-NonInteractive", "-Command", "$Host.UI.RawUI.WindowSize.Height; $Host.UI.RawUI.WindowSize.Width")
	if out, err := cmd.Output(); err == nil {
		lines := strings.Split(strings.TrimSpace(string(out)), "\n")
		if len(lines) >= 2 {
			r, err1 := strconv.Atoi(strings.TrimSpace(lines[0]))
			c, err2 := strconv.Atoi(strings.TrimSpace(lines[1]))
			if err1 == nil && err2 == nil && r > 0 && c > 0 {
				return r, c
			}
		}
	}
	return 24, 80
}

func notifyResize(ch chan os.Signal) {
	// Windows handles resize without SIGWINCH
}

