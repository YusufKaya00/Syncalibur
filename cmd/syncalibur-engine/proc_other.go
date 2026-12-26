//go:build !linux

package main

import "os/exec"

// dieWithParent has no equivalent here; the daemon loop itself watches SYNCALIBUR_SUPERVISOR_PID.
func dieWithParent(*exec.Cmd) {}
