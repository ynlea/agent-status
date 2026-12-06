package apitypes

import "time"

// 订阅额度快照状态枚举。
const (
	QuotaStatusOK          = "ok"
	QuotaStatusStale       = "stale"
	QuotaStatusAuthExpired = "auth_expired"
	QuotaStatusRateLimited = "rate_limited"
	QuotaStatusUnavailable = "unavailable"
	QuotaStatusError       = "error"
)

// 订阅额度窗口类型。
const (
	QuotaWindow5h      = "5h"
	QuotaWindowDaily   = "daily"
	QuotaWindowWeekly  = "weekly"
	QuotaWindowMonthly = "monthly"
	QuotaWindowCredits = "credits"
	QuotaWindowOther   = "other"
)

// QuotaBucket 描述单个限额窗口（如 5 小时滚动限额、7 天周限额、月度额度池等）。
type QuotaBucket struct {
	ID            string     `json:"id"`
	Group         string     `json:"group,omitempty"`
	Label         string     `json:"label"`
	Window        string     `json:"window"`
	WindowMinutes int        `json:"window_minutes,omitempty"`
	RemainingPct  *float64   `json:"remaining_pct,omitempty"`
	UsedPct       *float64   `json:"used_pct,omitempty"`
	UsedValue     *float64   `json:"used_value,omitempty"`
	LimitValue    *float64   `json:"limit_value,omitempty"`
	Unit          string     `json:"unit,omitempty"`
	ResetsAt      *time.Time `json:"resets_at,omitempty"`
	ResetText     string     `json:"reset_text,omitempty"`
	Idle          bool       `json:"idle,omitempty"`
}

// AgentQuotaSnapshot 表示某台机器上单个已登录代理的订阅额度快照。
// 主键为 (machine_id, agent, account_key)。
type AgentQuotaSnapshot struct {
	MachineID     string        `json:"machine_id"`
	MachineName   string        `json:"machine_name,omitempty"`
	MachineOnline bool          `json:"machine_online,omitempty"`
	Agent         string        `json:"agent"`
	AccountKey    string        `json:"account_key"`
	AccountLabel  string        `json:"account_label,omitempty"`
	PlanTier      string        `json:"plan_tier,omitempty"`
	Source        string        `json:"source"`
	Status        string        `json:"status"`
	ErrorReason   string        `json:"error_reason,omitempty"`
	Buckets       []QuotaBucket `json:"buckets"`
	CapturedAt    time.Time     `json:"captured_at"`
	UpdatedAt     time.Time     `json:"updated_at"`
}

// QuotaDiagnostic 记录单台机器上单个代理的本地登录探测与采集诊断信息。
type QuotaDiagnostic struct {
	Agent     string `json:"agent"`
	Installed bool   `json:"installed"`
	LoggedIn  bool   `json:"logged_in"`
	Disabled  bool   `json:"disabled,omitempty"`
	Source    string `json:"source,omitempty"`
	Status    string `json:"status"`
	Message   string `json:"message,omitempty"`
}

// QuotaReportRequest 是监测端上报本机已登录代理额度的请求体。
type QuotaReportRequest struct {
	MachineID    string               `json:"machine_id"`
	MachineName  string               `json:"machine_name"`
	Platform     string               `json:"platform"`
	ReportedAt   time.Time            `json:"reported_at"`
	FullSnapshot bool                 `json:"full_snapshot,omitempty"`
	Snapshots    []AgentQuotaSnapshot `json:"snapshots"`
	Diagnostics  []QuotaDiagnostic    `json:"diagnostics,omitempty"`
}

// QuotaReportResponse 是额度上报响应。
type QuotaReportResponse struct {
	OK      bool `json:"ok"`
	Updated int  `json:"updated"`
}

// QuotaQuery 过滤 GET /api/v1/quotas 查询结果。
type QuotaQuery struct {
	MachineID string
	Agent     string
}

// QuotaListResponse 是 GET /api/v1/quotas 的返回体。
type QuotaListResponse struct {
	Quotas      []AgentQuotaSnapshot         `json:"quotas"`
	Diagnostics map[string][]QuotaDiagnostic `json:"diagnostics,omitempty"`
}

// QuotaUpdatedPayload 通过 WebSocket 通知前端额度快照已刷新。
type QuotaUpdatedPayload struct {
	MachineID string    `json:"machine_id"`
	Agents    []string  `json:"agents,omitempty"`
	Count     int       `json:"count"`
	At        time.Time `json:"at"`
}

// ValidQuotaStatus 校验状态字段是否在约定枚举范围内。
func ValidQuotaStatus(status string) bool {
	switch status {
	case QuotaStatusOK, QuotaStatusStale, QuotaStatusAuthExpired,
		QuotaStatusRateLimited, QuotaStatusUnavailable, QuotaStatusError:
		return true
	default:
		return false
	}
}
