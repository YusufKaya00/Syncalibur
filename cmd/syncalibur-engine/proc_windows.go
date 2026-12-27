//go:build windows

package main

import (
	"errors"
	"os"
	"os/exec"
	"syscall"
)

func setupProcessGroup(cmd *exec.Cmd) {
	// On Windows, process lifecycle is managed via native console/job objects
}

func killProcessGroup(cmd *exec.Cmd, sig os.Signal) {
	if cmd != nil && cmd.Process != nil {
		if err := cmd.Process.Signal(sig); err != nil {
			_ = cmd.Process.Kill()
		}
	}
}

func isProcessAlive(pid int) bool {
	const processQueryLimitedInformation = 0x1000
	h, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(pid))
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(h)
	var exitCode uint32
	if err := syscall.GetExitCodeProcess(h, &exitCode); err != nil {
		return false
	}
	const stillActive = 259
	return exitCode == stillActive
}

func processName(int) string { return "" }

func lockIsHeld(string) (held, known bool) { return false, false }

func exitSignal(*os.ProcessState) string { return "" }

func replaceSelf(string, []string) error { return errors.New("not supported on Windows") }
