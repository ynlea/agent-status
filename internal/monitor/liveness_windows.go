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

type winProcInfo struct {
	ppid int
	comm string
}

// snapshotWindowsProcessTree 通过 Toolhelp32 抓取当前进程树，用于跳过 cmd.exe / pwsh.exe 等中间外壳。
func snapshotWindowsProcessTree() map[int]winProcInfo {
	snap, err := syscall.CreateToolhelp32Snapshot(syscall.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return nil
	}
	defer syscall.CloseHandle(snap)

	var entry syscall.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	if err := syscall.Process32First(snap, &entry); err != nil {
		return nil
	}
	procs := make(map[int]winProcInfo, 128)
	for {
		procs[int(entry.ProcessID)] = winProcInfo{
			ppid: int(entry.ParentProcessID),
			comm: syscall.UTF16ToString(entry.ExeFile[:]),
		}
		if err := syscall.Process32Next(snap, &entry); err != nil {
			break
		}
	}
	return procs
}

// ResolveHookOwnerPID walks past intermediate `cmd.exe` / `pwsh.exe` wrappers on Windows
// to bind hook markers to the long-lived host agent process instead of the short-lived shell.
func ResolveHookOwnerPID(startPID int, agent string) int {
	if startPID <= 1 {
		startPID = os.Getppid()
	}
	if startPID <= 1 {
		return 0
	}
	procs := snapshotWindowsProcessTree()
	if len(procs) == 0 {
		return 0
	}
	return walkOwnerPID(startPID, agent, func(pid int) (int, string, bool) {
		info, ok := procs[pid]
		return info.ppid, info.comm, ok
	})
}
