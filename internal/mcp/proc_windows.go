//go:build windows

package mcp

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

type procHandle struct {
	mu     sync.Mutex
	pid    int
	job    windows.Handle
	closed bool
}

// configureProcAttr 在 Windows 上禁用额外控制台窗口弹出。
func configureProcAttr(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{
		HideWindow:    true,
		CreationFlags: windows.CREATE_NO_WINDOW,
	}
}

// attachProcessControl 创建带 JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE 的 JobObject 并绑定子进程。
func attachProcessControl(cmd *exec.Cmd) (*procHandle, error) {
	if cmd == nil || cmd.Process == nil {
		return &procHandle{}, nil
	}
	pid := cmd.Process.Pid
	h := &procHandle{pid: pid}

	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return h, nil
	}
	var info windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, err = windows.SetInformationJobObject(
		job,
		windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)),
	)
	if err != nil {
		_ = windows.CloseHandle(job)
		return h, nil
	}

	proc, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(pid))
	if err != nil {
		_ = windows.CloseHandle(job)
		return h, nil
	}
	defer windows.CloseHandle(proc)

	if err := windows.AssignProcessToJobObject(job, proc); err != nil {
		_ = windows.CloseHandle(job)
		return h, nil
	}
	h.job = job
	return h, nil
}

// buildPlatformCommand 在 Windows 上绕过 npx/npm .cmd 批处理垫片并拦截命令注入元字符。
func buildPlatformCommand(command string, args []string) (string, []string, error) {
	resolved, err := exec.LookPath(command)
	if err != nil {
		resolved = command
	}
	ext := strings.ToLower(filepath.Ext(resolved))
	if ext != ".cmd" && ext != ".bat" {
		return command, args, nil
	}

	stem := strings.ToLower(strings.TrimSuffix(filepath.Base(resolved), ext))
	if stem == "npx" || stem == "npm" {
		dir := filepath.Dir(resolved)
		cliJS := filepath.Join(dir, "node_modules", "npm", "bin", stem+"-cli.js")
		if _, err := os.Stat(cliJS); err == nil {
			nodeExe := filepath.Join(dir, "node.exe")
			if _, err := os.Stat(nodeExe); err != nil {
				if p, err := exec.LookPath("node"); err == nil {
					nodeExe = p
				} else {
					nodeExe = "node"
				}
			}
			nextArgs := make([]string, 0, len(args)+1)
			nextArgs = append(nextArgs, cliJS)
			nextArgs = append(nextArgs, args...)
			return nodeExe, nextArgs, nil
		}
	}

	if err := validateBatchSafety(resolved); err != nil {
		return "", nil, err
	}
	for _, a := range args {
		if err := validateBatchSafety(a); err != nil {
			return "", nil, err
		}
	}
	return command, args, nil
}

func validateBatchSafety(s string) error {
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\r', '\n', '\x00', '&', '|', '<', '>', '^', '%', '!':
			return fmt.Errorf("rejected unsafe batch metacharacter %q in command argument", s[i])
		}
	}
	return nil
}

// gracefulStopProc 先关闭 stdin 等待短宽限，再终止整个 JobObject 进程树（兜底 taskkill /T /F）。
func gracefulStopProc(h *procHandle, stdin io.Closer, waitDone <-chan struct{}, grace time.Duration) {
	if stdin != nil {
		_ = stdin.Close()
	}
	if waitDone != nil {
		brief := 300 * time.Millisecond
		if grace > 0 && grace < brief {
			brief = grace
		}
		timer := time.NewTimer(brief)
		select {
		case <-waitDone:
			timer.Stop()
			h.closeHandle()
			return
		case <-timer.C:
		}
	}

	var job windows.Handle
	var pid int
	if h != nil {
		h.mu.Lock()
		job = h.job
		pid = h.pid
		h.mu.Unlock()
	}

	if job != 0 {
		_ = windows.TerminateJobObject(job, 1)
	} else if pid > 0 {
		cmd := exec.Command("taskkill", "/T", "/F", "/PID", strconv.Itoa(pid))
		configureProcAttr(cmd)
		_ = cmd.Run()
	}

	if waitDone != nil {
		timer := time.NewTimer(2 * time.Second)
		defer timer.Stop()
		select {
		case <-waitDone:
		case <-timer.C:
		}
	}
	h.closeHandle()
}

func (h *procHandle) PID() int {
	if h == nil {
		return 0
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.pid
}

func (h *procHandle) closeHandle() {
	if h == nil {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return
	}
	h.closed = true
	if h.job != 0 {
		_ = windows.CloseHandle(h.job)
		h.job = 0
	}
}
