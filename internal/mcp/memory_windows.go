//go:build windows

package mcp

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	modKernel32               = windows.NewLazySystemDLL("kernel32.dll")
	procK32GetProcessMemInfo  = modKernel32.NewProc("K32GetProcessMemoryInfo")
	modPsapi                  = windows.NewLazySystemDLL("psapi.dll")
	procPsapiGetProcessMemInf = modPsapi.NewProc("GetProcessMemoryInfo")
)

type processMemoryCountersEx struct {
	CB                         uint32
	PageFaultCount             uint32
	PeakWorkingSetSize         uintptr
	WorkingSetSize             uintptr
	QuotaPeakPagedPoolUsage    uintptr
	QuotaPagedPoolUsage        uintptr
	QuotaPeakNonPagedPoolUsage uintptr
	QuotaNonPagedPoolUsage     uintptr
	PagefileUsage              uintptr
	PeakPagefileUsage          uintptr
	PrivateUsage               uintptr
}

func captureProcessTreeSnapshot() *processTreeSnapshot {
	snap := &processTreeSnapshot{
		alive:    make(map[int]struct{}, 128),
		children: make(map[int][]int, 128),
	}
	h, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return snap
	}
	defer windows.CloseHandle(h)

	var entry windows.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	if err := windows.Process32First(h, &entry); err != nil {
		return snap
	}
	for {
		pid := int(entry.ProcessID)
		ppid := int(entry.ParentProcessID)
		if pid > 0 {
			snap.alive[pid] = struct{}{}
			if ppid > 0 {
				snap.children[ppid] = append(snap.children[ppid], pid)
			}
		}
		if err := windows.Process32Next(h, &entry); err != nil {
			break
		}
	}
	return snap
}

func readProcessMemoryBytes(_ *processTreeSnapshot, pid int) (int64, bool) {
	if pid <= 0 {
		return 0, false
	}
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return 0, false
	}
	defer windows.CloseHandle(h)

	var pmc processMemoryCountersEx
	pmc.CB = uint32(unsafe.Sizeof(pmc))

	proc := procK32GetProcessMemInfo
	if err := proc.Find(); err != nil {
		proc = procPsapiGetProcessMemInf
		if err := proc.Find(); err != nil {
			return 0, false
		}
	}
	r1, _, _ := proc.Call(uintptr(h), uintptr(unsafe.Pointer(&pmc)), uintptr(pmc.CB))
	if r1 == 0 {
		return 0, false
	}
	if pmc.PrivateUsage > 0 {
		return int64(pmc.PrivateUsage), true
	}
	return int64(pmc.WorkingSetSize), true
}
