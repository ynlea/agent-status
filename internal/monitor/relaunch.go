package monitor

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

const (
	// EnvSupervised 标记当前监测端进程是否由外部托管器（如 systemd 或桌面客户端）负责自动拉起。
	EnvSupervised = "AGENT_STATUS_SUPERVISED"
	// EnvPIDFile 可选记录当前监测端 PID 的文件路径，独立自拉起新版本时会同步更新。
	EnvPIDFile = "AGENT_STATUS_PID_FILE"
)

// IsSupervised 判断当前进程是否由外部托管器守护重启。
// 托管模式下自更新完成后只需正常退出，避免与托管器重复拉起双进程。
func IsSupervised() bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(EnvSupervised)))
	if v == "1" || v == "true" || v == "yes" {
		return true
	}
	// Linux systemd 启动服务时会自动注入 INVOCATION_ID。
	return strings.TrimSpace(os.Getenv("INVOCATION_ID")) != ""
}

// NeedsNonZeroExitForRestart 判断是否运行在早期未配置 Restart=always 的 systemd 服务单元下
//（仅检测到 INVOCATION_ID 而未显式设置 AGENT_STATUS_SUPERVISED）。
func NeedsNonZeroExitForRestart() bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(EnvSupervised)))
	if v == "1" || v == "true" || v == "yes" {
		return false
	}
	return strings.TrimSpace(os.Getenv("INVOCATION_ID")) != ""
}

// ResolveStartupExecutable 在进程启动初期解析当前可执行文件绝对路径，
// 避免自更新把原文件重命名为 .bak 之后再调用 os.Executable() 拿到旧路径。
func ResolveStartupExecutable() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	if realPath, err := filepath.EvalSymlinks(exe); err == nil {
		exe = realPath
	}
	return exe
}

// CleanupOldBackup 清理上一次自更新留下的 .bak 备份文件（失败忽略，不影响启动）。
func CleanupOldBackup(exePath string) {
	p := strings.TrimSpace(exePath)
	if p == "" {
		return
	}
	_ = os.Remove(p + ".bak")
}

// SpawnDetached 在无托管器的独立部署场景下，自更新完成后拉起替换好的新版本进程。
func SpawnDetached(exePath string, args []string) (int, error) {
	exePath = strings.TrimSpace(exePath)
	if exePath == "" {
		return 0, fmt.Errorf("empty executable path")
	}
	cmd := exec.Command(exePath, args...)
	cmd.Env = os.Environ()
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.SysProcAttr = detachedSysProcAttr()
	if err := cmd.Start(); err != nil {
		return 0, fmt.Errorf("spawn updated monitor: %w", err)
	}
	pid := cmd.Process.Pid
	if pidFile := strings.TrimSpace(os.Getenv(EnvPIDFile)); pidFile != "" {
		_ = os.WriteFile(pidFile, []byte(strconv.Itoa(pid)+"\n"), 0o644)
	}
	_ = cmd.Process.Release()
	return pid, nil
}
