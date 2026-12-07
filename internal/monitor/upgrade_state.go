package monitor

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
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
	BootCount      int       `json:"boot_count"`
	RolledBack     bool      `json:"rolled_back,omitempty"`
	RollbackFailed bool      `json:"rollback_failed,omitempty"`
	RollbackErr    string    `json:"rollback_err,omitempty"`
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
	RemoveUpgradeMarker(p)
	_ = os.Remove(p + ".bak")
	_ = os.Remove(p + ".broken")
	_ = os.Remove(p + ".new")
}

// CleanupUpgradeArtifactsAsync removes the upgrade marker immediately and removes .bak/.broken/.new
// with bounded background retries to tolerate Windows handle-release races while the old binary exits.
func CleanupUpgradeArtifactsAsync(ctx context.Context, exePath string) {
	p := strings.TrimSpace(exePath)
	if p == "" {
		return
	}
	RemoveUpgradeMarker(p)
	targets := []string{p + ".bak", p + ".broken", p + ".new"}
	var remaining []string
	for _, f := range targets {
		if err := os.Remove(f); err != nil && !os.IsNotExist(err) {
			remaining = append(remaining, f)
		}
	}
	if len(remaining) == 0 {
		return
	}
	go func() {
		ticker := time.NewTicker(500 * time.Millisecond)
		defer ticker.Stop()
		for attempt := 0; attempt < 30 && len(remaining) > 0; attempt++ {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
			next := remaining[:0]
			for _, f := range remaining {
				if err := os.Remove(f); err != nil && !os.IsNotExist(err) {
					next = append(next, f)
				}
			}
			remaining = next
		}
	}()
}

// UpgradeCommandReporter abstracts command completion reporting for upgrade rollback/failure paths.
type UpgradeCommandReporter interface {
	CompleteCommandWithDetails(id, status, stage, stageMsg, errMsg, resultJSON string) error
}

// ManagedUpgradeGuard coordinates startup boot counting, watchdog timeout rollback,
// and first-healthy-report cleanup under a single mutex to prevent races and exit-43 loops.
type ManagedUpgradeGuard struct {
	exePath         string
	supervisedChild bool
	logger          *slog.Logger

	mu              sync.Mutex
	rep             UpgradeCommandReporter
	marker          *UpgradeMarker
	firstReportOK   bool
	rollbackHandled bool
	cleanupDone     bool

	// Injectable hooks for deterministic unit testing.
	onExit        func(code int)
	restoreFn     func(exePath, bakPath string) error
	signalReadyFn func()
	cleanupFn     func(ctx context.Context, exePath string)
}

// NewManagedUpgradeGuard initializes upgrade protection for the current process.
// Callers must pass trackUpgradeBoot=false for diagnostic/one-shot runs (-print-sessions, -once, etc.)
// so diagnostic invocations never increment BootCount or trigger rollbacks.
func NewManagedUpgradeGuard(exePath string, trackUpgradeBoot bool, logger *slog.Logger) *ManagedUpgradeGuard {
	if logger == nil {
		logger = slog.Default()
	}
	marker, _ := LoadUpgradeMarker(exePath)
	return &ManagedUpgradeGuard{
		exePath:         exePath,
		supervisedChild: trackUpgradeBoot,
		logger:          logger,
		marker:          marker,
		onExit:          os.Exit,
		restoreFn:       RestoreBackupBinary,
		signalReadyFn:   SignalUpgradeReady,
		cleanupFn:       CleanupUpgradeArtifactsAsync,
	}
}

// SetReporter attaches the server reporter once configuration is loaded.
func (g *ManagedUpgradeGuard) SetReporter(rep UpgradeCommandReporter) {
	if g == nil {
		return
	}
	g.mu.Lock()
	g.rep = rep
	g.mu.Unlock()
}

// HandleConfigLoadFailure rolls back to backup if a newly upgraded supervised binary cannot load config.
// If backup restoration fails (unrecoverable), clears the upgrade marker and avoids exiting 43 to prevent crash loops.
func (g *ManagedUpgradeGuard) HandleConfigLoadFailure(loadErr error) {
	if g == nil {
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.supervisedChild || g.marker == nil || g.marker.RolledBack || g.marker.RollbackFailed {
		return
	}
	reason := "新版本加载配置文件失败: " + loadErr.Error()
	bakPath := strings.TrimSpace(g.marker.BackupPath)
	if bakPath == "" {
		bakPath = g.exePath + ".bak"
	}
	g.logger.Error("触发升级自动回滚", "原因", reason, "路径", g.exePath)
	if err := g.restoreFn(g.exePath, bakPath); err != nil {
		g.logger.Error("还原旧版本程序失败且无法恢复，清除升级标记以避免重启死循环", "错误", err)
		RemoveUpgradeMarker(g.exePath)
		g.marker = nil
		g.rollbackHandled = true
		return
	}
	g.marker.RolledBack = true
	g.marker.RollbackErr = reason
	_ = SaveUpgradeMarker(g.exePath, g.marker)
	g.rollbackHandled = true
	g.logger.Info("已还原旧版本程序，等待重新拉起并向服务端回报回滚结果")
	g.onExit(43)
}

// RecordBootOrRollback increments BootCount for a pending supervised upgrade and triggers rollback on overflow.
// Returns true if rollback succeeded and requested restart via exit 43.
func (g *ManagedUpgradeGuard) RecordBootOrRollback() bool {
	if g == nil {
		return false
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.supervisedChild || g.marker == nil || g.marker.RolledBack || g.marker.RollbackFailed {
		return false
	}
	g.marker.BootCount++
	_ = SaveUpgradeMarker(g.exePath, g.marker)
	if g.marker.BootCount > UpgradeStartupMaxBoots {
		return g.triggerRollbackLocked("新版本连续启动未能连回服务端，已自动回滚旧版")
	}
	return false
}

// StartWatchdog arms a startup observation timer for a pending supervised upgrade.
// Synchronized with HandleFirstHealthyReport so cleanup and rollback cannot race.
func (g *ManagedUpgradeGuard) StartWatchdog(ctx context.Context, timeout time.Duration) {
	if g == nil || timeout <= 0 {
		return
	}
	g.mu.Lock()
	shouldWatch := g.supervisedChild && g.marker != nil && !g.marker.RolledBack && !g.marker.RollbackFailed
	g.mu.Unlock()
	if !shouldWatch {
		return
	}
	go func() {
		timer := time.NewTimer(timeout)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			g.mu.Lock()
			defer g.mu.Unlock()
			if g.firstReportOK || g.rollbackHandled || g.marker == nil || g.marker.RolledBack || g.marker.RollbackFailed {
				return
			}
			g.triggerRollbackLocked(fmt.Sprintf("新版本启动后 %s 内未能连回服务端，已自动回滚旧版", timeout))
		}
	}()
}

// triggerRollbackLocked executes backup restore under g.mu.
// Only exits with code 43 when backup restoration succeeds; on unrecoverable restore failure,
// marks/clears the marker and keeps running (no exit-43 infinite crash loop).
func (g *ManagedUpgradeGuard) triggerRollbackLocked(reason string) bool {
	g.logger.Error("触发升级自动回滚", "原因", reason, "路径", g.exePath)
	g.rollbackHandled = true
	if g.marker == nil {
		return false
	}
	bakPath := strings.TrimSpace(g.marker.BackupPath)
	if bakPath == "" {
		bakPath = g.exePath + ".bak"
	}
	if err := g.restoreFn(g.exePath, bakPath); err != nil {
		g.logger.Error("还原旧版本程序失败，中止回滚退出以避免重启死循环", "错误", err)
		errDetail := reason + "; rollback: " + err.Error()
		stageMsg := "升级回滚失败: " + err.Error()
		if g.rep != nil && g.marker.CommandID != "" {
			if repErr := g.rep.CompleteCommandWithDetails(
				g.marker.CommandID,
				apitypes.CommandStatusFailed,
				apitypes.CommandStageRestarting,
				stageMsg,
				errDetail,
				"",
			); repErr == nil {
				RemoveUpgradeMarker(g.exePath)
				g.marker = nil
				return false
			}
			// 服务端当前不可达：标记 RollbackFailed 并保留 marker，待重连后补报失败结果且不再触发回滚循环。
			g.marker.RolledBack = true
			g.marker.RollbackFailed = true
			g.marker.RollbackErr = errDetail
			_ = SaveUpgradeMarker(g.exePath, g.marker)
			return false
		}
		RemoveUpgradeMarker(g.exePath)
		g.marker = nil
		return false
	}
	g.marker.RolledBack = true
	g.marker.RollbackErr = reason
	_ = SaveUpgradeMarker(g.exePath, g.marker)
	g.logger.Info("已还原旧版本程序，等待重新拉起并向服务端回报回滚结果")
	g.onExit(43)
	return true
}

// HandleFirstHealthyReport marks startup healthy, reports any pending rollback/failure marker
// (retaining the marker for retry if reporting fails), and triggers upgrade artifact cleanup.
func (g *ManagedUpgradeGuard) HandleFirstHealthyReport(ctx context.Context) {
	if g == nil {
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	g.firstReportOK = true
	if g.marker != nil && (g.marker.RolledBack || g.marker.RollbackFailed) {
		msg := strings.TrimSpace(g.marker.RollbackErr)
		status := apitypes.CommandStatusRolledBack
		stage := apitypes.CommandStageRolledBack
		if g.marker.RollbackFailed {
			status = apitypes.CommandStatusFailed
			stage = apitypes.CommandStageRestarting
			if msg == "" {
				msg = "新版本启动异常且自动回滚失败"
			}
		} else if msg == "" {
			msg = "新版本启动异常，已自动回滚至旧版本"
		}
		if g.marker.CommandID != "" && g.rep != nil {
			if err := g.rep.CompleteCommandWithDetails(
				g.marker.CommandID,
				status,
				stage,
				msg,
				msg,
				"",
			); err != nil {
				g.logger.Warn("回报升级回滚结果失败，将在下次健康上报重试", "命令标识", g.marker.CommandID, "错误", err)
				return
			}
			g.logger.Info("已向服务端回报升级回滚结果", "命令标识", g.marker.CommandID, "状态", status)
		}
		RemoveUpgradeMarker(g.exePath)
		_ = os.Remove(g.exePath + ".broken")
		g.marker = nil
		g.cleanupDone = true
		return
	}
	if !g.cleanupDone {
		g.cleanupDone = true
		g.signalReadyFn()
		g.cleanupFn(ctx, g.exePath)
	}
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

	handleEarlyExit := func(exitErr error) (int, error) {
		if readyFile != "" {
			_ = os.Remove(readyFile)
		}
		if exitErr != nil {
			return 0, fmt.Errorf("新版本进程启动后异常退出: %w", exitErr)
		}
		return 0, fmt.Errorf("新版本进程启动后提前退出")
	}

	deadline := time.Now().Add(timeout)
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()

	for {
		if readyFile != "" {
			if _, err := os.Stat(readyFile); err == nil {
				// 检测到就绪文件后再确认短稳态窗口内子进程未立即崩溃，避免写完 readyFile 立刻退出被误判成功。
				grace := 200 * time.Millisecond
				if timeout < grace {
					grace = timeout
				}
				select {
				case exitErr := <-waitCh:
					return handleEarlyExit(exitErr)
				case <-time.After(grace):
				}
				select {
				case exitErr := <-waitCh:
					return handleEarlyExit(exitErr)
				default:
				}
				if pidFile := strings.TrimSpace(os.Getenv(EnvPIDFile)); pidFile != "" {
					_ = os.WriteFile(pidFile, []byte(strconv.Itoa(pid)+"\n"), 0o644)
				}
				_ = os.Remove(readyFile)
				return pid, nil
			}
		}
		select {
		case exitErr := <-waitCh:
			return handleEarlyExit(exitErr)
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
