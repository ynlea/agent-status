package apitypes

import "time"

// UsageEvent is one normalized token usage atom from a monitor.
// input_tokens must already be channel-normalized (Codex: raw - cached).
type UsageEvent struct {
	DedupeKey          string    `json:"dedupe_key"`
	MachineID          string    `json:"machine_id,omitempty"`
	Agent              string    `json:"agent"` // canonical agent slug, e.g. claude | codex | pi | opencode | ...
	AccountKey         string    `json:"account_key,omitempty"`
	Model              string    `json:"model,omitempty"`
	ResponseModel      string    `json:"response_model,omitempty"`
	SessionID          string    `json:"session_id,omitempty"`
	ParentSessionID    string    `json:"parent_session_id,omitempty"`
	SessionTitle       string    `json:"session_title,omitempty"`
	Cwd                string    `json:"cwd,omitempty"`
	OccurredAt         time.Time `json:"occurred_at"`
	InputTokens        int64     `json:"input_tokens"`
	OutputTokens       int64     `json:"output_tokens"`
	ReasoningTokens    int64     `json:"reasoning_tokens,omitempty"`
	CacheWriteTokens   int64     `json:"cache_write_tokens,omitempty"`
	CacheWrite1hTokens int64     `json:"cache_write_1h_tokens,omitempty"`
	CacheHitTokens     int64     `json:"cache_hit_tokens,omitempty"`
	ReportedCostUSD    *float64  `json:"reported_cost_usd,omitempty"`
	DurationMs         int64     `json:"duration_ms,omitempty"`
	TTFTMs             int64     `json:"ttft_ms,omitempty"`
	StreamingMs        int64     `json:"streaming_ms,omitempty"`
	IsTurnStart        bool      `json:"is_turn_start,omitempty"`
}

// UsageTimingPatch 仅用于将可选本地 OTel 遥测的计时字段绑定回填到既有调用记录，绝不新增扣费事件。
type UsageTimingPatch struct {
	Agent         string    `json:"agent"`
	Model         string    `json:"model,omitempty"`
	ResponseModel string    `json:"response_model,omitempty"`
	SessionID     string    `json:"session_id,omitempty"`
	OccurredAt   time.Time `json:"occurred_at"`
	InputTokens  int64     `json:"input_tokens,omitempty"`
	OutputTokens int64     `json:"output_tokens,omitempty"`
	DurationMs   int64     `json:"duration_ms,omitempty"`
	TTFTMs       int64     `json:"ttft_ms,omitempty"`
	StreamingMs  int64     `json:"streaming_ms,omitempty"`
}

// ContextBreakdownSource 标识会话上下文窗口明细的数据口径。
const (
	ContextBreakdownExact     = "exact"     // 代理本地数据库原生记录的分类明细（如 Antigravity）
	ContextBreakdownHybrid    = "hybrid"    // 原生系统开销报告 + 对话正文估算（如 OpenClaw）
	ContextBreakdownEstimated = "estimated" // 本机日志正文估算并按实报总输入校准
)

// SessionContextBreakdown 描述单会话最新有效上下文窗口的语义词元构成。
// 所有正文估算均在本机监测端完成，服务端仅保存分类词元计数，不存储对话原文。
type SessionContextBreakdown struct {
	Agent             string    `json:"agent"`
	SessionID         string    `json:"session_id"`
	Model             string    `json:"model,omitempty"`
	ContextUsed       int64     `json:"context_used"`
	ContextLimit      int64     `json:"context_limit,omitempty"`
	RequestBudget     int64     `json:"request_budget,omitempty"`
	Source            string    `json:"source"` // exact | hybrid | estimated
	UpdatedAt         time.Time `json:"updated_at"`
	ToolResults       int64     `json:"tool_results,omitempty"`
	AssistantReplies  int64     `json:"assistant_replies,omitempty"`
	SubagentNotices   int64     `json:"subagent_notices,omitempty"`
	SystemTools       int64     `json:"system_tools,omitempty"`
	UserRules         int64     `json:"user_rules,omitempty"`
	SystemPrompt      int64     `json:"system_prompt,omitempty"`
	CompactionSummary int64     `json:"compaction_summary,omitempty"`
	Skills            int64     `json:"skills,omitempty"`
	MCPTools          int64     `json:"mcp_tools,omitempty"`
	UserMessages      int64     `json:"user_messages,omitempty"`
	SystemOverhead    int64     `json:"system_overhead,omitempty"`
}

// TotalBucketTokens 返回所有语义分类桶的词元总和。
func (b SessionContextBreakdown) TotalBucketTokens() int64 {
	return b.ToolResults + b.AssistantReplies + b.SubagentNotices +
		b.SystemTools + b.UserRules + b.SystemPrompt +
		b.CompactionSummary + b.Skills + b.MCPTools +
		b.UserMessages + b.SystemOverhead
}

// UsageReportRequest is a batch upsert from one machine.
type UsageReportRequest struct {
	MachineID        string                    `json:"machine_id"`
	MachineName      string                    `json:"machine_name"`
	Platform         string                    `json:"platform"`
	ReportedAt       time.Time                 `json:"reported_at"`
	Events           []UsageEvent              `json:"events"`
	TimingPatches    []UsageTimingPatch        `json:"timing_patches,omitempty"`
	ContextSnapshots []SessionContextBreakdown `json:"context_snapshots,omitempty"`
}

// UsageReportResponse is the batch upsert result.
type UsageReportResponse struct {
	OK         bool `json:"ok"`
	Accepted   int  `json:"accepted"`
	Duplicates int  `json:"duplicates"`
}

// UsageMetrics is aggregated token volume + estimated cost.
type UsageMetrics struct {
	InputTokens       int64    `json:"input_tokens"`
	OutputTokens      int64    `json:"output_tokens"`
	ReasoningTokens   int64    `json:"reasoning_tokens"`
	CacheWriteTokens  int64    `json:"cache_write_tokens"`
	CacheHitTokens    int64    `json:"cache_hit_tokens"`
	RealUsage        int64    `json:"real_usage"`
	CacheHitRate     *float64 `json:"cache_hit_rate"`
	EstimatedCostUSD *float64 `json:"estimated_cost_usd"`
	CacheSavedUSD    *float64 `json:"cache_saved_usd,omitempty"`
	EventCount       int64    `json:"event_count"`
	Priced           bool     `json:"priced"`
	AvgTTFTMs        *int64   `json:"avg_ttft_ms,omitempty"`
	P50TTFTMs        *int64   `json:"p50_ttft_ms,omitempty"`
	P90TTFTMs        *int64   `json:"p90_ttft_ms,omitempty"`
	TTFTCount        int64    `json:"ttft_count,omitempty"`
	AvgTPS           *float64 `json:"avg_tps,omitempty"`
	PeakTPS          *float64 `json:"peak_tps,omitempty"`
	TPSMode          string   `json:"tps_mode,omitempty"` // stream | whole
	TPSCount         int64    `json:"tps_count,omitempty"`
	TotalDurationMs  int64    `json:"total_duration_ms,omitempty"`
}

// UsageSummaryResponse is GET /api/v1/usage/summary.
type UsageSummaryResponse struct {
	From time.Time `json:"from"`
	To   time.Time `json:"to"`
	UsageMetrics
}

// UsageSessionMeta carries session-level details when group_by=session or on session detail.
type UsageSessionMeta struct {
	MachineID       string    `json:"machine_id"`
	MachineName     string    `json:"machine_name,omitempty"`
	Agent           string    `json:"agent"`
	SessionID       string    `json:"session_id"`
	ParentSessionID string    `json:"parent_session_id,omitempty"`
	Title           string    `json:"title,omitempty"`
	Cwd             string    `json:"cwd,omitempty"`
	Models          []string  `json:"models,omitempty"`
	FirstAt         time.Time `json:"first_at,omitempty"`
	LastAt          time.Time `json:"last_at,omitempty"`
	DurationSec     int64     `json:"duration_sec,omitempty"`
	TurnCount       int64     `json:"turn_count,omitempty"`
	SubagentCount   int64     `json:"subagent_count,omitempty"`
}

// SessionHistoryQuery filters GET /api/v1/sessions/history.
type SessionHistoryQuery struct {
	Query           string
	MachineID       string
	Agent           string
	From            time.Time
	To              time.Time
	Sort            string // last_at (default) | real_usage | cost | duration | tps
	RollupSubagents bool
	Limit           int
	Offset          int
}

// SessionHistoryItem is one row in GET /api/v1/sessions/history.
type SessionHistoryItem struct {
	MachineID       string    `json:"machine_id"`
	MachineName     string    `json:"machine_name"`
	Agent           string    `json:"agent"`
	SessionID       string    `json:"session_id"`
	ParentSessionID string    `json:"parent_session_id,omitempty"`
	Title           string    `json:"title"`
	Cwd             string    `json:"cwd,omitempty"`
	Models          []string  `json:"models,omitempty"`
	FirstAt         time.Time `json:"first_at"`
	LastAt          time.Time `json:"last_at"`
	DurationSec     int64     `json:"duration_sec"`
	TurnCount       int64     `json:"turn_count"`
	SubagentCount   int64     `json:"subagent_count"`
	UsageMetrics
}

// SessionHistoryResponse is GET /api/v1/sessions/history.
type SessionHistoryResponse struct {
	Items   []SessionHistoryItem `json:"items"`
	Total   int                  `json:"total"`
	Limit   int                  `json:"limit"`
	Offset  int                  `json:"offset"`
	HasMore bool                 `json:"has_more"`
}

// SessionSubagentUsage breaks down one rolled-up child session's spend inside SessionUsageResponse.
type SessionSubagentUsage struct {
	SessionID   string    `json:"session_id"`
	Title       string    `json:"title,omitempty"`
	Models      []string  `json:"models,omitempty"`
	FirstAt     time.Time `json:"first_at,omitempty"`
	LastAt      time.Time `json:"last_at,omitempty"`
	DurationSec int64     `json:"duration_sec,omitempty"`
	TurnCount   int64     `json:"turn_count,omitempty"`
	UsageMetrics
}

// UsageBreakdownGroup is one group row.
type UsageBreakdownGroup struct {
	Key         string            `json:"key"`
	SessionMeta *UsageSessionMeta `json:"session_meta,omitempty"`
	UsageMetrics
}

// UsageBreakdownResponse is GET /api/v1/usage/breakdown.
type UsageBreakdownResponse struct {
	From    time.Time             `json:"from"`
	To      time.Time             `json:"to"`
	GroupBy string                `json:"group_by"`
	Groups  []UsageBreakdownGroup `json:"groups"`
}

// UsageQuery filters summary/breakdown queries.
type UsageQuery struct {
	From        time.Time
	To          time.Time
	MachineID   string
	Agent       string
	Model       string
	GroupBy     string // agent | model | machine | day | hour | project | session | day_agent | hour_agent | day_model | hour_model | day_project | hour_project | day_machine | hour_machine
	TZOffsetMin int    // optional client timezone offset east of UTC in minutes (e.g. 480 for UTC+8)
}

// SessionUsageQuery queries detailed metrics and time series for one session.
type SessionUsageQuery struct {
	MachineID   string
	Agent       string
	SessionID   string
	TZOffsetMin int
}

// SessionUsagePoint is one aggregated time bucket within a session.
type SessionUsagePoint struct {
	Bucket string    `json:"bucket"`
	At     time.Time `json:"at"`
	UsageMetrics
}

// SessionContextPoint 记录会话内单次调用的上下文规模、速度及缓存异常跳变信息。
type SessionContextPoint struct {
	At             time.Time `json:"at"`
	Model          string    `json:"model"`
	ContextTokens  int64     `json:"context_tokens"`
	InputTokens    int64     `json:"input_tokens"`
	CacheHitTokens int64     `json:"cache_hit_tokens"`
	CacheHitRate   *float64  `json:"cache_hit_rate,omitempty"`
	PromptTier     int       `json:"prompt_tier,omitempty"`
	CacheAnomaly   bool      `json:"cache_anomaly,omitempty"`
	AnomalyReason  string    `json:"anomaly_reason,omitempty"`
	PrevCacheRate  *float64  `json:"prev_cache_rate,omitempty"`
	TTFTMs         int64     `json:"ttft_ms,omitempty"`
	TPS            *float64  `json:"tps,omitempty"`
	TPSMode        string    `json:"tps_mode,omitempty"`
}

// SessionUsageResponse is GET /api/v1/usage/session.
type SessionUsageResponse struct {
	MachineID         string                 `json:"machine_id"`
	Agent             string                 `json:"agent,omitempty"`
	SessionID         string                 `json:"session_id"`
	BucketMinutes     int                    `json:"bucket_minutes"`
	Meta              *UsageSessionMeta      `json:"meta,omitempty"`
	Summary           UsageMetrics           `json:"summary"`
	Models            []UsageBreakdownGroup  `json:"models"`
	Subagents         []SessionSubagentUsage `json:"subagents,omitempty"`
	Series            []SessionUsagePoint      `json:"series"`
	ContextTrace      []SessionContextPoint    `json:"context_trace,omitempty"`
	ContextBreakdown  *SessionContextBreakdown `json:"context_breakdown,omitempty"`
	CacheAnomalyCount int                      `json:"cache_anomaly_count,omitempty"`
}

// UsageEventsQuery filters GET /api/v1/usage/events.
type UsageEventsQuery struct {
	From      time.Time
	To        time.Time
	MachineID string
	Agent     string
	Model     string
	SessionID string
	Query     string
	Limit     int
	Cursor    string
}

// UsageEventItem is one per-call record returned by GET /api/v1/usage/events.
type UsageEventItem struct {
	DedupeKey          string    `json:"dedupe_key"`
	MachineID          string    `json:"machine_id"`
	MachineName        string    `json:"machine_name"`
	Agent              string    `json:"agent"`
	Model              string    `json:"model"`
	ResponseModel      string    `json:"response_model,omitempty"`
	SessionID          string    `json:"session_id,omitempty"`
	ParentSessionID    string    `json:"parent_session_id,omitempty"`
	SessionTitle       string    `json:"session_title,omitempty"`
	Cwd                string    `json:"cwd,omitempty"`
	OccurredAt         time.Time `json:"occurred_at"`
	InputTokens        int64     `json:"input_tokens"`
	OutputTokens       int64     `json:"output_tokens"`
	ReasoningTokens    int64     `json:"reasoning_tokens"`
	CacheWriteTokens   int64     `json:"cache_write_tokens"`
	CacheWrite1hTokens int64     `json:"cache_write_1h_tokens,omitempty"`
	CacheHitTokens     int64     `json:"cache_hit_tokens"`
	RealUsage          int64     `json:"real_usage"`
	ContextTokens      int64     `json:"context_tokens"`
	EffectiveOutput    int64     `json:"effective_output"`
	CacheHitRate       *float64  `json:"cache_hit_rate"`
	EstimatedCostUSD   *float64  `json:"estimated_cost_usd"`
	CacheSavedUSD      *float64  `json:"cache_saved_usd,omitempty"`
	CostSource         string    `json:"cost_source,omitempty"` // reported | estimated | unpriced
	Priced             bool      `json:"priced"`
	PromptTier         int       `json:"prompt_tier,omitempty"` // 0 | 1 (>128k) | 2 (>200k)
	DurationMs         int64     `json:"duration_ms,omitempty"`
	TTFTMs             int64     `json:"ttft_ms,omitempty"`
	StreamingMs        int64     `json:"streaming_ms,omitempty"`
	TPS                *float64  `json:"tps,omitempty"`
	TPSMode            string    `json:"tps_mode,omitempty"` // stream | whole
	BufferedTail       bool      `json:"buffered_tail,omitempty"`
	IsTurnStart        bool      `json:"is_turn_start,omitempty"`
}

// UsageEventsResponse is GET /api/v1/usage/events.
// Total and Summary are populated on the initial page (empty cursor) and omitted on cursor continuation pages.
type UsageEventsResponse struct {
	Items      []UsageEventItem `json:"items"`
	Limit      int              `json:"limit"`
	HasMore    bool             `json:"has_more"`
	NextCursor string           `json:"next_cursor,omitempty"`
	Total      *int             `json:"total,omitempty"`
	Summary    *UsageMetrics    `json:"summary,omitempty"`
}

// FillDerived sets real_usage and cache_hit_rate from component counters.
// RealUsage aligns with cc-switch: fresh/billed input + output + cache write/read.
// Reasoning is kept as a separate counter and is not folded into real_usage volume.
func (m *UsageMetrics) FillDerived() {
	m.RealUsage = m.InputTokens + m.OutputTokens + m.CacheWriteTokens + m.CacheHitTokens
	den := m.CacheHitTokens + m.CacheWriteTokens + m.InputTokens
	if den > 0 {
		rate := float64(m.CacheHitTokens) / float64(den)
		m.CacheHitRate = &rate
	} else {
		m.CacheHitRate = nil
	}
}

// Add accumulates another metrics row (no cost merge).
func (m *UsageMetrics) Add(o UsageMetrics) {
	m.InputTokens += o.InputTokens
	m.OutputTokens += o.OutputTokens
	m.ReasoningTokens += o.ReasoningTokens
	m.CacheWriteTokens += o.CacheWriteTokens
	m.CacheHitTokens += o.CacheHitTokens
	m.EventCount += o.EventCount
}

// ModelPriceInfo 描述单条模型定价、上下文窗口、发布时间与能力标签（供模型档案与替代账单试算使用）。
type ModelPriceInfo struct {
	ModelID              string   `json:"model_id"`
	DisplayName          string   `json:"display_name,omitempty"`
	Provider             string   `json:"provider,omitempty"`
	InputPerM            float64  `json:"input_per_mtok"`
	OutputPerM           float64  `json:"output_per_mtok"`
	CacheReadPerM        float64  `json:"cache_read_per_mtok"`
	CacheWritePerM       float64  `json:"cache_write_per_mtok"`
	CacheWrite1hPerM     float64  `json:"cache_write_1h_per_mtok,omitempty"`
	LongContextThreshold int64    `json:"long_ctx_threshold,omitempty"`
	InputAbovePerM       float64  `json:"input_above_per_mtok,omitempty"`
	OutputAbovePerM      float64  `json:"output_above_per_mtok,omitempty"`
	CacheReadAbovePerM   float64  `json:"cache_read_above_per_mtok,omitempty"`
	CacheWriteAbovePerM  float64  `json:"cache_write_above_per_mtok,omitempty"`
	ContextWindow        int64    `json:"context_window,omitempty"`
	MaxOutputTokens      int64    `json:"max_output_tokens,omitempty"`
	ReleasedAt           string   `json:"released_at,omitempty"`
	DeprecationDate      string   `json:"deprecation_date,omitempty"`
	Capabilities         []string `json:"capabilities,omitempty"`
	Source               string   `json:"source,omitempty"`
	UpdatedAt            string   `json:"updated_at,omitempty"`
}

// ModelPricingResponse is GET /api/v1/usage/pricing.
type ModelPricingResponse struct {
	Models []ModelPriceInfo `json:"models"`
}

// UsagePromptTierStat 统计单个长上下文档位（0=常规, 1=>128k, 2=>200k）的调用量与开销。
type UsagePromptTierStat struct {
	Tier             int      `json:"tier"`
	Label            string   `json:"label"`
	EventCount       int64    `json:"event_count"`
	RealUsage        int64    `json:"real_usage"`
	InputTokens      int64    `json:"input_tokens"`
	OutputTokens     int64    `json:"output_tokens"`
	ReasoningTokens  int64    `json:"reasoning_tokens"`
	CacheWriteTokens int64    `json:"cache_write_tokens"`
	CacheWrite1h     int64    `json:"cache_write_1h_tokens,omitempty"`
	CacheHitTokens   int64    `json:"cache_hit_tokens"`
	EstimatedCostUSD *float64 `json:"estimated_cost_usd,omitempty"`
}

// UsageMoverFactors 拆解周期异动的三个归因因子（调用量、单次词元、缓存命中率）。
type UsageMoverFactors struct {
	EventsCurr            int64    `json:"events_curr"`
	EventsPrev            int64    `json:"events_prev"`
	EventsDeltaPct        *float64 `json:"events_delta_pct,omitempty"`
	TokensPerEventCurr    float64  `json:"tokens_per_event_curr"`
	TokensPerEventPrev    float64  `json:"tokens_per_event_prev"`
	TokensPerEventDeltaPt *float64 `json:"tokens_per_event_delta_pct,omitempty"`
	CacheRateCurr         *float64 `json:"cache_rate_curr,omitempty"`
	CacheRatePrev         *float64 `json:"cache_rate_prev,omitempty"`
	CacheRateDeltaPP      *float64 `json:"cache_rate_delta_pp,omitempty"`
	CostCurr              *float64 `json:"cost_curr,omitempty"`
	CostPrev              *float64 `json:"cost_prev,omitempty"`
	CostDeltaUSD          *float64 `json:"cost_delta_usd,omitempty"`
	CostDeltaPct          *float64 `json:"cost_delta_pct,omitempty"`
	PrimaryDriver         string   `json:"primary_driver,omitempty"`
}

// UsageInsightExtra 承载不同维度洞察抽屉的专属附加指标。
type UsageInsightExtra struct {
	MachineID             string             `json:"machine_id,omitempty"`
	MachineName           string             `json:"machine_name,omitempty"`
	Platform              string             `json:"platform,omitempty"`
	Arch                  string             `json:"arch,omitempty"`
	Version               string             `json:"version,omitempty"`
	Online                *bool              `json:"online,omitempty"`
	LastSeen              *time.Time         `json:"last_seen,omitempty"`
	ProjectPath           string             `json:"project_path,omitempty"`
	SessionCount          int64              `json:"session_count,omitempty"`
	ActiveDays            int64              `json:"active_days,omitempty"`
	AvgSessionTurns       float64            `json:"avg_session_turns,omitempty"`
	AvgSessionDurationSec int64              `json:"avg_session_duration_sec,omitempty"`
	SubagentTokens        int64              `json:"subagent_tokens,omitempty"`
	SubagentShare         *float64           `json:"subagent_share,omitempty"`
	CacheAnomalyCount     int                `json:"cache_anomaly_count,omitempty"`
	MaxContextTokens      int64              `json:"max_context_tokens,omitempty"`
	CacheWrite1hTokens    int64              `json:"cache_write_1h_tokens,omitempty"`
	Weekday               *int               `json:"weekday,omitempty"`
	Hour                  *int               `json:"hour,omitempty"`
	MoverDim              string             `json:"mover_dim,omitempty"`
	MoverFactors          *UsageMoverFactors `json:"mover_factors,omitempty"`
}

// UsageInsightQuery filters GET /api/v1/usage/insight.
type UsageInsightQuery struct {
	Kind        string // model | agent | project | machine | day | rhythm | mover
	Key         string
	MoverDim    string // model | agent | project | machine (when Kind == mover)
	Weekday     int    // 0..6 (Mon..Sun), -1 = all (when Kind == rhythm)
	Hour        int    // 0..23, -1 = all (when Kind == rhythm)
	From        time.Time
	To          time.Time
	PrevFrom    time.Time
	PrevTo      time.Time
	MachineID   string
	Agent       string
	TZOffsetMin int
}

// UsageInsightResponse is GET /api/v1/usage/insight.
type UsageInsightResponse struct {
	Kind            string                `json:"kind"`
	Key             string                `json:"key"`
	Title           string                `json:"title"`
	Subtitle        string                `json:"subtitle,omitempty"`
	From            time.Time             `json:"from"`
	To              time.Time             `json:"to"`
	Summary         UsageMetrics          `json:"summary"`
	BaselineSummary *UsageMetrics         `json:"baseline_summary,omitempty"`
	TrendGroupBy    string                `json:"trend_group_by,omitempty"`
	Trend           []UsageBreakdownGroup `json:"trend,omitempty"`
	PreviousTrend   []UsageBreakdownGroup `json:"previous_trend,omitempty"`
	HourProfile     []UsageBreakdownGroup `json:"hour_profile,omitempty"`
	WeekdayProfile  []UsageBreakdownGroup `json:"weekday_profile,omitempty"`
	ByModel         []UsageBreakdownGroup `json:"by_model,omitempty"`
	ByAgent         []UsageBreakdownGroup `json:"by_agent,omitempty"`
	ByProject       []UsageBreakdownGroup `json:"by_project,omitempty"`
	ByMachine       []UsageBreakdownGroup `json:"by_machine,omitempty"`
	TopSessions     []SessionHistoryItem  `json:"top_sessions,omitempty"`
	ModelInfo       *ModelPriceInfo       `json:"model_info,omitempty"`
	CompareModels   []ModelPriceInfo      `json:"compare_models,omitempty"`
	PromptTiers     []UsagePromptTierStat `json:"prompt_tiers,omitempty"`
	Extra           *UsageInsightExtra    `json:"extra,omitempty"`
}
