package apitypes

import "time"

// UsageEvent is one normalized token usage atom from a monitor.
// input_tokens must already be channel-normalized (Codex: raw - cached).
type UsageEvent struct {
	DedupeKey          string    `json:"dedupe_key"`
	MachineID          string    `json:"machine_id,omitempty"`
	Agent              string    `json:"agent"` // canonical agent slug, e.g. claude | codex | pi | opencode | ...
	Model              string    `json:"model,omitempty"`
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
	IsTurnStart        bool      `json:"is_turn_start,omitempty"`
}

// UsageReportRequest is a batch upsert from one machine.
type UsageReportRequest struct {
	MachineID   string       `json:"machine_id"`
	MachineName string       `json:"machine_name"`
	Platform    string       `json:"platform"`
	ReportedAt  time.Time    `json:"reported_at"`
	Events      []UsageEvent `json:"events"`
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
	RealUsage         int64    `json:"real_usage"`
	CacheHitRate      *float64 `json:"cache_hit_rate"`
	EstimatedCostUSD  *float64 `json:"estimated_cost_usd"`
	EventCount        int64    `json:"event_count"`
	Priced            bool     `json:"priced"`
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
	Sort            string // last_at (default) | real_usage | cost | duration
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
	GroupBy     string // agent | model | machine | day | hour | project | session | day_agent | hour_agent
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

// SessionUsageResponse is GET /api/v1/usage/session.
type SessionUsageResponse struct {
	MachineID     string                 `json:"machine_id"`
	Agent         string                 `json:"agent,omitempty"`
	SessionID     string                 `json:"session_id"`
	BucketMinutes int                    `json:"bucket_minutes"`
	Meta          *UsageSessionMeta      `json:"meta,omitempty"`
	Summary       UsageMetrics           `json:"summary"`
	Models        []UsageBreakdownGroup  `json:"models"`
	Subagents     []SessionSubagentUsage `json:"subagents,omitempty"`
	Series        []SessionUsagePoint    `json:"series"`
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
	CacheHitRate       *float64  `json:"cache_hit_rate"`
	EstimatedCostUSD   *float64  `json:"estimated_cost_usd"`
	CostSource         string    `json:"cost_source,omitempty"` // reported | estimated | unpriced
	Priced             bool      `json:"priced"`
	PromptTier         int       `json:"prompt_tier,omitempty"` // 0 | 1 (>128k) | 2 (>200k)
	DurationMs         int64     `json:"duration_ms,omitempty"`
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
