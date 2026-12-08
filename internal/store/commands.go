package store

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"strings"
	"time"
	"unicode"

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
	MaxCommandRecentSec          = 365 * 24 * 3600
)

func newCommandID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("cmd-%d", time.Now().UnixNano())
	}
	return "cmd-" + hex.EncodeToString(b[:])
}

// ValidateReleaseDownloadURL 严格校验远程升级 download_url 白名单：
// 仅允许空字符串或以 /api/v1/releases/download 开头的本站相对路径，拒绝任意协议/主机、双斜杠、路径穿越及控制/空白字符。
func ValidateReleaseDownloadURL(raw string) error {
	if raw == "" {
		return nil
	}
	for _, r := range raw {
		if r <= 0x20 || r == 0x7f || unicode.IsSpace(r) || unicode.IsControl(r) {
			return fmt.Errorf("download_url must not contain whitespace or control characters")
		}
	}
	if strings.HasPrefix(raw, "//") || strings.Contains(raw, `\`) {
		return fmt.Errorf("download_url must be a relative /api/v1/releases/download path")
	}
	if strings.Contains(raw, "..") || strings.Contains(strings.ToLower(raw), "%2e%2e") {
		return fmt.Errorf("download_url must not contain path traversal")
	}
	if raw != "/api/v1/releases/download" && !strings.HasPrefix(raw, "/api/v1/releases/download?") {
		return fmt.Errorf("download_url must start with /api/v1/releases/download")
	}
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("invalid download_url: %w", err)
	}
	if u.Scheme != "" || u.Host != "" || u.Opaque != "" || u.User != nil || u.Fragment != "" {
		return fmt.Errorf("download_url must not include scheme, host, userinfo, or fragment")
	}
	if u.Path != "/api/v1/releases/download" || u.RawPath != "" {
		return fmt.Errorf("download_url path must be /api/v1/releases/download")
	}
	if _, err := url.ParseQuery(u.RawQuery); err != nil {
		return fmt.Errorf("invalid download_url query: %w", err)
	}
	return nil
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
	if err := ValidateReleaseDownloadURL(req.Payload.DownloadURL); err != nil {
		return err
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

// truncateUTF8Bytes 按最大字节数做 UTF-8 字符边界安全截断，避免截断中文等多字节字符产生非法 UTF-8。
func truncateUTF8Bytes(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	if maxBytes <= 0 {
		return ""
	}
	lastValid := 0
	for i := range s {
		if i > maxBytes {
			break
		}
		lastValid = i
	}
	return s[:lastValid]
}

func truncateResultJSON(raw string) string {
	raw = strings.TrimSpace(raw)
	const maxLen = 262144
	return truncateUTF8Bytes(raw, maxLen)
}

func truncateErrorMessage(msg string) string {
	msg = strings.TrimSpace(msg)
	const maxLen = 500
	return truncateUTF8Bytes(msg, maxLen)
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
	return truncateUTF8Bytes(msg, maxLen)
}

func ClampCommandRecentSec(sec int) int {
	if sec <= 0 {
		return 0
	}
	if sec > MaxCommandRecentSec {
		return MaxCommandRecentSec
	}
	return sec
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
	if wantVer != "" && !strings.EqualFold(wantVer, "latest") {
		if reportVersion != "" {
			return normalizeVersionTag(reportVersion) == normalizeVersionTag(wantVer)
		}
		// 明确指定了目标版本但上报缺失版本号（且上方未能通过 SHA 匹配）时，绝不落入旧版本不等的宽松分支。
		if wantSHA == "" {
			return false
		}
		return false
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

func commandTimedOut(cmd apitypes.MachineCommand, now time.Time) (bool, string) {
	switch cmd.Status {
	case apitypes.CommandStatusQueued:
		queuedCut := now.Add(-time.Duration(CommandQueuedTimeoutSec) * time.Second)
		if cmd.CreatedAt.Before(queuedCut) {
			return true, "queued timeout"
		}
	case apitypes.CommandStatusRunning:
		return runningTimedOut(cmd, now)
	}
	return false, ""
}
