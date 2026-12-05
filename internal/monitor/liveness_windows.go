//go:build windows

package monitor

import (
	"os"
	"syscall"
	"unsafe"
)

var (
	kernel32DLL        = syscall.NewLazyDLL("kernel32.dll")
	procGetExitCode    = kernel32DLL.NewProc("GetExitCodeProcess")
)

const (
	winProcessQueryLimitedInfo = 0x1000
	winStillActive             = 259
	winErrorAccessDenied       = 5
)

// IsPIDAlive checks whether pid refers to a live OS process on Windows.
func IsPIDAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	handle, err := syscall.OpenProcess(winProcessQueryLimitedInfo, false, uint32(pid))
	if err != nil {
		if errno, ok := err.(syscall.Errno); ok && uintptr(errno) == winErrorAccessDenied {
			return true
		}
		return false
	}
	defer syscall.CloseHandle(handle)

	var exitCode uint32
	r1, _, _ := procGetExitCode.Call(uintptr(handle), uintptr(unsafe.Pointer(&exitCode)))
	if r1 == 0 {
		return false
	}
	return exitCode == winStillActive
}

// ResolveHookOwnerPID returns the parent PID on Windows.
func ResolveHookOwnerPID(startPID int, _ string) int {
	if startPID <= 0 {
		return os.Getppid()
	}
	return startPID
}
