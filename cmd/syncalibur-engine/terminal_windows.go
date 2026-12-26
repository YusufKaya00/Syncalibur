//go:build windows

package main

import (
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var (
	procGetConsoleScreenBufferInfo = syscall.NewLazyDLL("kernel32.dll").NewProc("GetConsoleScreenBufferInfo")

	sttySizeRows, sttySizeCols int
	sttySizeAt                 time.Time
)

func getTerminalSize() (int, int) {
	var info struct {
		Size, Cursor             struct{ X, Y int16 }
		Attributes               uint16
		Left, Top, Right, Bottom int16
		MaxX, MaxY               int16
	}
	if ok, _, _ := procGetConsoleScreenBufferInfo.Call(os.Stdout.Fd(), uintptr(unsafe.Pointer(&info))); ok != 0 {
		if rows, cols := int(info.Bottom-info.Top)+1, int(info.Right-info.Left)+1; rows > 0 && cols > 0 {
			return rows, cols
		}
	}
	// Git Bash's own terminal isn't a Windows console; asking stty starts a process, so not for every frame
	if time.Since(sttySizeAt) > 2*time.Second {
		sttySizeAt, sttySizeRows, sttySizeCols = time.Now(), 24, 80
		if f := strings.Fields(stty("size")); len(f) == 2 {
			r, err1 := strconv.Atoi(f[0])
			c, err2 := strconv.Atoi(f[1])
			if err1 == nil && err2 == nil && r > 0 && c > 0 {
				sttySizeRows, sttySizeCols = r, c
			}
		}
	}
	return sttySizeRows, sttySizeCols
}

func notifyResize(ch chan os.Signal) {
	// Windows handles resize without SIGWINCH
}
