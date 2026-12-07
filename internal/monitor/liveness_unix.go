//go:build !windows

package monitor

import (
	"errors"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"strings"
	"syscall"
)

// IsPIDAlive checks whether pid refers to a live OS process on Unix systems.
func IsPIDAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	if err == nil {
		return true
	}
	return errors.Is(err, syscall.EPERM)
}

// ResolveHookOwnerPID walks past intermediate `sh -c` wrappers on Linux to find
// the actual host agent PID that spawned this hook process.
func ResolveHookOwnerPID(startPID int, agent string) int {
	if startPID <= 1 {
		startPID = os.Getppid()
	}
	if startPID <= 1 {
		return 0
	}
	if runtime.GOOS != "linux" {
		if !IsPIDAlive(startPID) {
			return 0
		}
		return startPID
	}
	return walkOwnerPID(startPID, agent, readLinuxProcParentAndComm)
}

// readLinuxProcParentAndComm parses /proc/<pid>/stat safely even when comm contains spaces or parentheses.
func readLinuxProcParentAndComm(pid int) (int, string, bool) {
	raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, "", false
	}
	s := string(raw)
	lp := strings.IndexByte(s, '(')
	rp := strings.LastIndexByte(s, ')')
	if lp < 0 || rp <= lp || rp+2 >= len(s) {
		return 0, "", false
	}
	comm := s[lp+1 : rp]
	fields := strings.Fields(s[rp+2:])
	// fields[0] = state, fields[1] = ppid
	if len(fields) < 2 {
		return 0, comm, false
	}
	ppid, err := strconv.Atoi(fields[1])
	if err != nil {
		return 0, comm, false
	}
	return ppid, comm, true
}
