package main

import (
	"os/exec"
	"syscall"
)

// dieWithParent makes the kernel end the child when the thread that starts it dies, so the caller has to stay locked
// to its thread (runtime.LockOSThread).
func dieWithParent(cmd *exec.Cmd) {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Pdeathsig = syscall.SIGTERM
}
