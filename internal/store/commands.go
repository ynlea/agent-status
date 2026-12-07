package store

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// Default command timeouts (seconds).
const (
	CommandQueuedTimeoutSec      = 120
	CommandRunningTimeoutSec     = 60
	CommandLeaseSec              = 60
	SelfUpdateLeaseSec           = 90
	SelfUpdateAwaitingOnlineSec  = 90
	SelfUpdateMaxRunningTotalSec = 600 // 即使持续续租，单次升级最长不超过 10 分钟
)

func newCommandID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("cmd-%d", time.Now().UnixNano())
	}
	return "cmd-" + hex.EncodeToString(b[:])
}

func validateEnqueue(machineID string, req apitypes.EnqueueCommandRequest) error {
	if strings.TrimSpace(machineID) == "" {
		return fmt.Errorf("machine_id required")
	}
	if !apitypes.ValidCommandType(req.Type) {
		return fmt.Errorf("unsupported command type")
	}
	app := strings.TrimSpace(req.App)
	if app != "" && app != apitypes.CommandAppMonitor {
		return fmt.Errorf("app must be monitor")
	}
	if req.Type == apitypes.CommandTypeUpdateUsageConfig && req.Payload.UsageWSLMode != nil {
		mode := strings.ToLower(strings.TrimSpace(*req.Payload.UsageWSLMode))
		switch mode {
		case "", "both", "native-only", "wsl-only", "wsl-first", "native-first", "auto", "off", "native", "wsl":
		default:
			return fmt.Errorf("usage_wsl_mode must be both|native-only|wsl-only|wsl-first|native-first")
		}
	}
	return nil
}

func truncateResultJSON(raw string) string {
	raw = strings.TrimSpace(raw)
	const maxLen = 65536
	if len(raw) > maxLen {
		return raw[:maxLen]
	}
	return raw
}

func sanitizeResultStatus(status string) (string, error) {
	switch status {
	case apitypes.CommandStatusSucceeded, apitypes.CommandStatusFailed, apitypes.CommandStatusRolledBack:
		return status, nil
	default:
		return "", fmt.Errorf("status must be succeeded|failed|rolled_back")
	}
}

func truncateStageMessage(msg string) string {
	msg = strings.TrimSpace(msg)
	const maxLen = 300
	if len(msg) > maxLen {
		return msg[:maxLen]
	}
	return msg
}

func clampProgress(p int) int {
	if p < 0 {
		return 0
	}
	if p > 100 {
		return 100
	}
	return p
}

func clampExtendSec(stage string, sec int) int {
	if sec <= 0 {
		if stage == apitypes.CommandStageAwaitingOnline {
			return SelfUpdateAwaitingOnlineSec
		}
		return SelfUpdateLeaseSec
	}
	if sec < 30 {
		return 30
	}
	if sec > 180 {
		return 180
	}
	return sec
}

// selfUpdateResultMeta extracts version / sha256 metadata embedded in self_update result_json.
type selfUpdateResultMeta struct {
	FromVersion      string `json:"from_version"`
	ToVersion        string `json:"to_version"`
	FromSHA256       string `json:"from_sha256"`
	SHA256           string `json:"sha256"`
	RestartScheduled bool   `json:"restart_scheduled"`
}

func parseSelfUpdateResultMeta(raw string) selfUpdateResultMeta {
	var meta selfUpdateResultMeta
	if strings.TrimSpace(raw) == "" {
		return meta
	}
	_ = json.Unmarshal([]byte(raw), &meta)
	return meta
}

func normalizeVersionTag(v string) string {
	v = strings.TrimSpace(v)
	v = strings.TrimPrefix(v, "v")
	v = strings.TrimPrefix(v, "V")
	return v
}

// matchesSelfUpdateTarget verifies whether a machine report came from the upgraded binary rather than a stale heartbeat.
func matchesSelfUpdateTarget(cmd apitypes.MachineCommand, reportVersion, reportSHA string) bool {
	meta := parseSelfUpdateResultMeta(cmd.ResultJSON)
	reportSHA = strings.ToLower(strings.TrimSpace(reportSHA))
	reportVersion = strings.TrimSpace(reportVersion)

	wantSHA := strings.ToLower(strings.TrimSpace(meta.SHA256))
	if wantSHA == "" {
		wantSHA = strings.ToLower(strings.TrimSpace(cmd.Payload.SHA256))
	}
	if wantSHA != "" && reportSHA != "" {
		return reportSHA == wantSHA
	}

	wantVer := strings.TrimSpace(meta.ToVersion)
	if wantVer == "" || strings.EqualFold(wantVer, "latest") {
		wantVer = strings.TrimSpace(cmd.Payload.TargetVersion)
	}
	if wantVer != "" && !strings.EqualFold(wantVer, "latest") && reportVersion != "" {
		if normalizeVersionTag(reportVersion) == normalizeVersionTag(wantVer) {
			return true
		}
	}

	// 若目标 SHA/版本不完整，则仅当校验和或版本号明确不同于旧版本时视为新版本上线。
	fromSHA := strings.ToLower(strings.TrimSpace(meta.FromSHA256))
	if fromSHA != "" && reportSHA != "" && reportSHA != fromSHA {
		return true
	}
	fromVer := strings.TrimSpace(meta.FromVersion)
	if fromVer != "" && reportVersion != "" && normalizeVersionTag(reportVersion) != normalizeVersionTag(fromVer) {
		return true
	}
	return false
}

func shouldDeferSelfUpdateToOnline(cmd apitypes.MachineCommand, req apitypes.CommandResultRequest, resJSON string) bool {
	if cmd.Type != apitypes.CommandTypeSelfUpdate {
		return false
	}
	if req.Status != apitypes.CommandStatusSucceeded {
		return false
	}
	// 兼容旧版监测端：旧版在替换文件后会直接上报 succeeded + restart_scheduled=true，
	// 后端将其转为 awaiting_online，等新版本心跳上来后再标记完成。
	if strings.TrimSpace(req.Stage) == apitypes.CommandStageCompleted {
		return false
	}
	meta := parseSelfUpdateResultMeta(resJSON)
	return meta.RestartScheduled
}

func runningTimedOut(cmd apitypes.MachineCommand, now time.Time) (bool, string) {
	if cmd.Status != apitypes.CommandStatusRunning {
		return false, ""
	}
	if cmd.Type == apitypes.CommandTypeSelfUpdate {
		if cmd.LeaseUntil != nil && cmd.LeaseUntil.Before(now) {
			if cmd.Stage == apitypes.CommandStageAwaitingOnline || cmd.Stage == apitypes.CommandStageRestarting {
				return true, "等待新版本上线超时，设备可能启动异常或网络中断"
			}
			return true, "升级执行超时"
		}
		if cmd.StartedAt != nil && cmd.StartedAt.Before(now.Add(-time.Duration(SelfUpdateMaxRunningTotalSec)*time.Second)) {
			return true, "升级总耗时超时"
		}
		if cmd.LeaseUntil == nil && cmd.StartedAt != nil && cmd.StartedAt.Before(now.Add(-time.Duration(CommandRunningTimeoutSec)*time.Second)) {
			return true, "running timeout"
		}
		return false, ""
	}
	runningCut := now.Add(-time.Duration(CommandRunningTimeoutSec) * time.Second)
	if (cmd.StartedAt != nil && cmd.StartedAt.Before(runningCut)) || (cmd.LeaseUntil != nil && cmd.LeaseUntil.Before(now)) {
		return true, "running timeout"
	}
	return false, ""
}
