package monitor

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const (
	// EnvUpgradeReadyFile 独立模式下旧进程传给新进程的就绪信号文件路径，新进程首次上报成功后写入该文件。
	EnvUpgradeReadyFile = "AGENT_STATUS_UPGRADE_READY_FILE"
	// EnvUpgradeVerifyTimeoutSec 可选覆盖升级启动观察期秒数（默认 30 秒，测试可缩短）。
	EnvUpgradeVerifyTimeoutSec = "AGENT_STATUS_UPGRADE_VERIFY_TIMEOUT_SEC"
	// UpgradeStartupMaxBoots 托管模式下新版本连续未能成功上报的最大启动次数，超过后自动回滚旧版。
	UpgradeStartupMaxBoots = 2
)

// UpgradeMarker 记录一次进行中或刚触发回滚的自更新事务，保存在可执行文件同级的 .upgrade.json。
type UpgradeMarker struct {
	CommandID   string    `json:"command_id"`
	MachineID   string    `json:"machine_id"`
	FromVersion string    `json:"from_version"`
	ToVersion   string    `json:"to_version"`
	FromSHA256  string    `json:"from_sha256,omitempty"`
	ToSHA256    string    `json:"to_sha256,omitempty"`
	BackupPath  string    `json:"backup_path"`
	StartedAt   time.Time `json:"started_at"`
	BootCount   int       `json:"boot_count"`
	RolledBack  bool      `json:"rolled_back,omitempty"`
	RollbackErr string    `json:"rollback_err,omitempty"`
}

// UpgradeMarkerPath returns the marker file path adjacent to exePath.
func UpgradeMarkerPath(exePath string) string {
	p := strings.TrimSpace(exePath)
	if p == "" {
		return ""
	}
	return p + ".upgrade.json"
}

// UpgradeVerifyTimeout returns how long a newly started binary has to complete its first healthy report.
func UpgradeVerifyTimeout() time.Duration {
	if raw := strings.TrimSpace(os.Getenv(EnvUpgradeVerifyTimeoutSec)); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			return time.Duration(n) * time.Second
		}
	}
	return 30 * time.Second
}

// LoadUpgradeMarker reads .upgrade.json if present.
func LoadUpgradeMarker(exePath string) (*UpgradeMarker, error) {
	p := UpgradeMarkerPath(exePath)
	if p == "" {
		return nil, nil
	}
	raw, err := os.ReadFile(p)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	var m UpgradeMarker
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil, err
	}
	return &m, nil
}

// SaveUpgradeMarker atomically writes .upgrade.json next to exePath.
func SaveUpgradeMarker(exePath string, m *UpgradeMarker) error {
	p := UpgradeMarkerPath(exePath)
	if p == "" || m == nil {
		return fmt.Errorf("invalid upgrade marker path")
	}
	out, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

// RemoveUpgradeMarker removes .upgrade.json best-effort.
func RemoveUpgradeMarker(exePath string) {
	if p := UpgradeMarkerPath(exePath); p != "" {
		_ = os.Remove(p)
		_ = os.Remove(p + ".tmp")
	}
}

// RestoreBackupBinary swaps bakPath back over exePath, preserving atomicity on both Unix and Windows.
func RestoreBackupBinary(exePath, bakPath string) error {
	exePath = strings.TrimSpace(exePath)
	bakPath = strings.TrimSpace(bakPath)
	if exePath == "" {
		return fmt.Errorf("empty executable path")
	}
	if bakPath == "" {
		bakPath = exePath + ".bak"
	}
	if _, err := os.Stat(bakPath); err != nil {
		return fmt.Errorf("backup binary missing: %w", err)
	}
	brokenPath := exePath + ".broken"
	_ = os.Remove(brokenPath)
	if _, err := os.Stat(exePath); err == nil {
		if err := os.Rename(exePath, brokenPath); err != nil {
			return fmt.Errorf("move broken binary aside: %w", err)
		}
	}
	if err := os.Rename(bakPath, exePath); err != nil {
		// 尽最大努力恢复现场，避免两边都没有可执行文件。
		_ = os.Rename(brokenPath, exePath)
		return fmt.Errorf("restore backup binary: %w", err)
	}
	if runtime.GOOS != "windows" {
		_ = os.Chmod(exePath, 0o755)
	}
	_ = os.Remove(brokenPath)
	return nil
}

// CleanupUpgradeArtifacts removes backup, marker, and transient upgrade files once the new version reports healthy.
func CleanupUpgradeArtifacts(exePath string) {
	p := strings.TrimSpace(exePath)
	if p == "" {
		return
	}
	_ = os.Remove(p + ".bak")
	_ = os.Remove(p + ".broken")
	_ = os.Remove(p + ".new")
	RemoveUpgradeMarker(p)
}

// SignalUpgradeReady writes the standalone handoff ready file if configured via env.
func SignalUpgradeReady() {
	readyPath := strings.TrimSpace(os.Getenv(EnvUpgradeReadyFile))
	if readyPath == "" {
		return
	}
	tmp := readyPath + ".tmp"
	if err := os.WriteFile(tmp, []byte("ok\n"), 0o600); err == nil {
		if err := os.Rename(tmp, readyPath); err == nil {
			return
		}
		_ = os.Remove(tmp)
	}
	_ = os.WriteFile(readyPath, []byte("ok\n"), 0o600)
}

func mergeEnv(base []string, extra map[string]string) []string {
	if len(extra) == 0 {
		return base
	}
	out := make([]string, 0, len(base)+len(extra))
	for _, kv := range base {
		if idx := strings.IndexByte(kv, '='); idx > 0 {
			if _, skip := extra[kv[:idx]]; skip {
				continue
			}
		}
		out = append(out, kv)
	}
	for k, v := range extra {
		out = append(out, k+"="+v)
	}
	return out
}

// SpawnDetachedWithVerify starts the updated monitor detached and waits until it signals healthy startup
// via readyFile or exits prematurely / times out. If verification fails, the caller should roll back.
func SpawnDetachedWithVerify(exePath string, args []string, extraEnv map[string]string, readyFile string, timeout time.Duration) (int, error) {
	exePath = strings.TrimSpace(exePath)
	if exePath == "" {
		return 0, fmt.Errorf("empty executable path")
	}
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	if readyFile != "" {
		_ = os.Remove(readyFile)
	}

	cmd := exec.Command(exePath, args...)
	cmd.Env = mergeEnv(os.Environ(), extraEnv)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.SysProcAttr = detachedSysProcAttr()
	if err := cmd.Start(); err != nil {
		return 0, fmt.Errorf("启动新版本进程失败: %w", err)
	}
	pid := cmd.Process.Pid

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- cmd.Wait()
	}()

	deadline := time.Now().Add(timeout)
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()

	for {
		if readyFile != "" {
			if _, err := os.Stat(readyFile); err == nil {
				if pidFile := strings.TrimSpace(os.Getenv(EnvPIDFile)); pidFile != "" {
					_ = os.WriteFile(pidFile, []byte(strconv.Itoa(pid)+"\n"), 0o644)
				}
				_ = os.Remove(readyFile)
				return pid, nil
			}
		}
		select {
		case exitErr := <-waitCh:
			if readyFile != "" {
				if _, err := os.Stat(readyFile); err == nil {
					_ = os.Remove(readyFile)
					return pid, nil
				}
			}
			if exitErr != nil {
				return 0, fmt.Errorf("新版本进程启动后异常退出: %w", exitErr)
			}
			return 0, fmt.Errorf("新版本进程启动后提前退出")
		case <-ticker.C:
			if time.Now().After(deadline) {
				_ = cmd.Process.Kill()
				select {
				case <-waitCh:
				case <-time.After(2 * time.Second):
				}
				if readyFile != "" {
					_ = os.Remove(readyFile)
				}
				return 0, fmt.Errorf("等待新版本健康上线超时（%s）", timeout)
			}
		}
	}
}
