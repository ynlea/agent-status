//go:build windows

package monitor

import "syscall"

const (
	winCreateNewProcessGroup = 0x00000200
	winDetachedProcess       = 0x00000008
	winCreateNoWindow        = 0x08000000
)

func detachedSysProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{
		HideWindow:    true,
		CreationFlags: winCreateNewProcessGroup | winDetachedProcess | winCreateNoWindow,
	}
}
