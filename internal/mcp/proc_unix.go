//go:build !windows

package mcp

import (
	"io"
	"os/exec"
	"sync"
	"syscall"
	"time"
)

type procHandle struct {
	mu     sync.Mutex
	pid    int
	pgid   int
	closed bool
}

// configureProcAttr 为子进程创建独立进程组，便于后续整棵进程树清理。
func configureProcAttr(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Setpgid: true,
	}
}

// attachProcessControl 记录启动后的子进程 PID 与进程组 ID。
func attachProcessControl(cmd *exec.Cmd) (*procHandle, error) {
	if cmd == nil || cmd.Process == nil {
		return &procHandle{}, nil
	}
	pid := cmd.Process.Pid
	pgid := pid
	if g, err := syscall.Getpgid(pid); err == nil && g > 0 {
		pgid = g
	}
	return &procHandle{
		pid:  pid,
		pgid: pgid,
	}, nil
}

// buildPlatformCommand 在 Unix 平台上直接返回原始命令与参数。
func buildPlatformCommand(command string, args []string) (string, []string, error) {
	return command, args, nil
}

// gracefulStopProc 先关闭 stdin，再向整个进程组发 SIGTERM，等待宽限期后升级 SIGKILL。
func gracefulStopProc(h *procHandle, stdin io.Closer, waitDone <-chan struct{}, grace time.Duration) {
	if stdin != nil {
		_ = stdin.Close()
	}
	if waitDone != nil {
		select {
		case <-waitDone:
			h.closeHandle()
			return
		default:
		}
	}
	if grace <= 0 {
		grace = 5 * time.Second
	}
	if grace > 120*time.Second {
		grace = 120 * time.Second
	}

	pgid := 0
	pid := 0
	if h != nil {
		h.mu.Lock()
		pgid = h.pgid
		pid = h.pid
		h.mu.Unlock()
	}

	if pgid > 0 {
		_ = syscall.Kill(-pgid, syscall.SIGTERM)
	} else if pid > 0 {
		_ = syscall.Kill(pid, syscall.SIGTERM)
	}

	if waitDone != nil {
		timer := time.NewTimer(grace)
		defer timer.Stop()
		select {
		case <-waitDone:
			h.closeHandle()
			return
		case <-timer.C:
		}
	}

	if pgid > 0 {
		_ = syscall.Kill(-pgid, syscall.SIGKILL)
	} else if pid > 0 {
		_ = syscall.Kill(pid, syscall.SIGKILL)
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
	h.closed = true
	h.mu.Unlock()
}
