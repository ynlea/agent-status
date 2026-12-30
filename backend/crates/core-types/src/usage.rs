use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::common::TimestampMs;
use crate::session::SessionHistoryItem;

/// 活动热力图固定展示周期：24 周（168 天）。
pub const HEATMAP_WEEKS: usize = 24;
pub const RHYTHM_WEEKDAYS: usize = 7;
pub const RHYTHM_HOURS: usize = 24;

/// 吞吐速度计算口径：`stream` 基于流式生成阶段，`whole` 基于整次请求总耗时。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum TpsMode {
    Stream,
    Whole,
}

/// 费用数据来源口径。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum CostSource {
    Reported,
    Estimated,
    Unpriced,
}

/// 会话上下文窗口明细的数据口径。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum ContextBreakdownSource {
    Exact,
    Hybrid,
    #[default]
    Estimated,
}

/// 五维词元构成（输入、输出、缓存读取、缓存写入、推理词元）与派生吞吐/费用聚合指标。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageMetrics {
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub reasoning_tokens: i64,
    pub cache_write_tokens: i64,
    #[serde(default, skip_serializing_if = "is_zero_i64")]
    pub cache_write_1h_tokens: i64,
    #[serde(alias = "cache_hit_tokens")]
    pub cache_read_tokens: i64,
    pub real_usage: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_hit_rate: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_saved_usd: Option<f64>,
    pub event_count: i64,
    #[serde(default)]
    pub priced: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avg_ttft_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p50_ttft_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p90_ttft_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "is_zero_i64")]
    pub ttft_count: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avg_tps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_tps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tps_mode: Option<TpsMode>,
    #[serde(default, skip_serializing_if = "is_zero_i64")]
    pub tps_count: i64,
    #[serde(default, skip_serializing_if = "is_zero_i64")]
    pub total_duration_ms: i64,
}

impl UsageMetrics {
    /// 根据五维计数器刷新 `real_usage` 与 `cache_hit_rate`（推理词元独立计量，不重复折入 `real_usage`）。
    pub fn fill_derived(&mut self) {
        self.real_usage = self
            .input_tokens
            .saturating_add(self.output_tokens)
            .saturating_add(self.cache_write_tokens)
            .saturating_add(self.cache_read_tokens);
        let denom = self
            .cache_read_tokens
            .saturating_add(self.cache_write_tokens)
            .saturating_add(self.input_tokens);
        if denom > 0 {
            self.cache_hit_rate = Some(self.cache_read_tokens as f64 / denom as f64);
        } else {
            self.cache_hit_rate = None;
        }
    }

    /// 累加另一组词元与调用次数计数。
    pub fn accumulate(&mut self, other: &Self) {
        self.input_tokens = self.input_tokens.saturating_add(other.input_tokens);
        self.output_tokens = self.output_tokens.saturating_add(other.output_tokens);
        self.reasoning_tokens = self.reasoning_tokens.saturating_add(other.reasoning_tokens);
        self.cache_write_tokens = self
            .cache_write_tokens
            .saturating_add(other.cache_write_tokens);
        self.cache_write_1h_tokens = self
            .cache_write_1h_tokens
            .saturating_add(other.cache_write_1h_tokens);
        self.cache_read_tokens = self
            .cache_read_tokens
            .saturating_add(other.cache_read_tokens);
        self.event_count = self.event_count.saturating_add(other.event_count);
        self.total_duration_ms = self
            .total_duration_ms
            .saturating_add(other.total_duration_ms);
    }
}

/// 采集端上报的单条归一化模型调用原子事件。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageEvent {
    pub dedupe_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking_level: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub occurred_at_ms: TimestampMs,
    pub input_tokens: i64,
    pub output_tokens: i64,
    #[serde(default)]
    pub reasoning_tokens: i64,
    #[serde(default)]
    pub cache_write_tokens: i64,
    #[serde(default)]
    pub cache_write_1h_tokens: i64,
    #[serde(default, alias = "cache_hit_tokens")]
    pub cache_read_tokens: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reported_cost_usd: Option<f64>,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default)]
    pub ttft_ms: i64,
    #[serde(default)]
    pub streaming_ms: i64,
    #[serde(default)]
    pub is_turn_start: bool,
}

/// 可选本地 OTel 遥测计时补丁，仅回填既有记录耗时，绝不产生重复扣费事件。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageTimingPatch {
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub occurred_at_ms: TimestampMs,
    #[serde(default)]
    pub input_tokens: i64,
    #[serde(default)]
    pub output_tokens: i64,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default)]
    pub ttft_ms: i64,
    #[serde(default)]
    pub streaming_ms: i64,
}

/// 单会话上下文窗口词元构成快照（仅存词元计数，不存任何对话原文）。
/// 规范化思考等级或推理强度标识（统一小写、限长 24 字符、仅保留 `[a-z0-9_-]`，过滤占位值）。
pub fn sanitize_thinking_level(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty()
        || trimmed.len() > 24
        || matches!(
            trimmed.as_str(),
            "null" | "undefined" | "unknown" | "default" | "<synthetic>"
        )
    {
        return None;
    }
    if !trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return None;
    }
    Some(trimmed)
}

/// 从模型名后缀或括号等级提取思考等级（供将等级编入模型名的渠道兜底使用）。
pub fn extract_thinking_level_from_model(model: &str) -> Option<String> {
    let trimmed = model.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(inner) = trimmed
        .strip_suffix(')')
        .and_then(|s| s.rsplit_once('('))
        .filter(|(prefix, _)| !prefix.trim().is_empty())
        .map(|(_, level)| level.trim())
    {
        if matches!(
            inner,
            "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
        ) {
            return Some(inner.to_owned());
        }
    }
    for sep in ['-', '_'] {
        if let Some((prefix, tail)) = trimmed.rsplit_once(sep) {
            if !prefix.is_empty()
                && matches!(
                    tail,
                    "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
                )
            {
                return Some(tail.to_owned());
            }
        }
    }
    None
}

/// 计时补丁与事件的会话标识兼容判断：允许 rollout 文件名（含会话 UUID 后缀）与 OTel 会话 UUID 相互匹配。
pub fn timing_session_ids_compatible(patch_sid: &str, event_sid: &str) -> bool {
    let patch = patch_sid.trim().to_ascii_lowercase();
    let event = event_sid.trim().to_ascii_lowercase();
    if patch.is_empty() || event.is_empty() || patch == event {
        return true;
    }
    if patch.len() >= 8 && event.ends_with(&patch) {
        return true;
    }
    if event.len() >= 8 && patch.ends_with(&event) {
        return true;
    }
    false
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionContextBreakdown {
    pub agent: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub context_used: i64,
    #[serde(default)]
    pub context_limit: i64,
    #[serde(default)]
    pub request_budget: i64,
    pub source: ContextBreakdownSource,
    pub updated_at_ms: TimestampMs,
    #[serde(default)]
    pub tool_results: i64,
    #[serde(default)]
    pub assistant_replies: i64,
    #[serde(default)]
    pub subagent_notices: i64,
    #[serde(default)]
    pub system_tools: i64,
    #[serde(default)]
    pub user_rules: i64,
    #[serde(default)]
    pub system_prompt: i64,
    #[serde(default)]
    pub compaction_summary: i64,
    #[serde(default)]
    pub skills: i64,
    #[serde(default)]
    pub mcp_tools: i64,
    #[serde(default)]
    pub user_messages: i64,
    #[serde(default)]
    pub system_overhead: i64,
}

impl SessionContextBreakdown {
    pub fn total_bucket_tokens(&self) -> i64 {
        self.tool_results
            .saturating_add(self.assistant_replies)
            .saturating_add(self.subagent_notices)
            .saturating_add(self.system_tools)
            .saturating_add(self.user_rules)
            .saturating_add(self.system_prompt)
            .saturating_add(self.compaction_summary)
            .saturating_add(self.skills)
            .saturating_add(self.mcp_tools)
            .saturating_add(self.user_messages)
            .saturating_add(self.system_overhead)
    }
}

/// 采集端批量用量上报请求（`POST /api/v2/usage/report`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageReportRequest {
    pub machine_id: String,
    pub machine_name: String,
    pub platform: String,
    pub reported_at_ms: TimestampMs,
    #[serde(default)]
    pub events: Vec<UsageEvent>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub timing_patches: Vec<UsageTimingPatch>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub context_snapshots: Vec<SessionContextBreakdown>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageReportResponse {
    pub ok: bool,
    pub accepted: usize,
    pub duplicates: usize,
}

/// 预设查询时间周期枚举。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum UsagePeriod {
    Today,
    #[default]
    Days7,
    Days30,
    Weeks24,
    All,
    Custom,
}

/// 多维分组聚合维度。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum UsageGroupBy {
    #[default]
    Day,
    Hour,
    Agent,
    Model,
    Machine,
    Project,
    Session,
    DayAgent,
    HourAgent,
    DayModel,
    HourModel,
    DayProject,
    HourProject,
    DayMachine,
    HourMachine,
}

/// 通用交叉过滤查询条件（支持设备、代理、模型、项目与客户端时区偏移）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageQuery {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    #[serde(default)]
    pub group_by: UsageGroupBy,
    #[serde(default)]
    pub tz_offset_min: i32,
}

/// 概览卡片汇总响应（`GET /api/v2/usage/summary`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageSummaryResponse {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_metrics: Option<UsageMetrics>,
}

/// 多周期趋势序列点。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageTrendPoint {
    pub bucket: String,
    pub bucket_start_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dimension_key: Option<String>,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageTrendsQuery {
    #[serde(default)]
    pub period: UsagePeriod,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_ms: Option<TimestampMs>,
    #[serde(default)]
    pub group_by: UsageGroupBy,
    #[serde(default)]
    pub include_previous: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    #[serde(default)]
    pub tz_offset_min: i32,
}

/// 多周期趋势响应（`GET /api/v2/usage/trends`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageTrendsResponse {
    pub period: UsagePeriod,
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub group_by: UsageGroupBy,
    pub series: Vec<UsageTrendPoint>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub previous_series: Vec<UsageTrendPoint>,
}

/// 24 周热力图单日单元格。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageHeatmapCell {
    pub date: String,
    pub day_start_ms: TimestampMs,
    /// `0..7`（周一为 `0`，周日为 `6`）。
    pub weekday: u8,
    /// `0..24` 周索引。
    pub week_index: u8,
    pub real_usage: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_cost_usd: Option<f64>,
    pub event_count: i64,
    /// 归一化热度等级 `0..=4`。
    pub intensity_level: u8,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageHeatmapQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weeks: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub tz_offset_min: i32,
}

/// 24 周活动热力图响应（`GET /api/v2/usage/heatmap`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageHeatmapResponse {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub weeks: usize,
    pub active_days: usize,
    pub max_daily_usage: i64,
    pub cells: Vec<UsageHeatmapCell>,
}

/// 7x24 作息节律矩阵单元格。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageRhythmCell {
    /// `0..7`（周一为 `0`，周日为 `6`）。
    pub weekday: u8,
    /// `0..24` 本地小时。
    pub hour: u8,
    pub real_usage: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_cost_usd: Option<f64>,
    pub event_count: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageRhythmQuery {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub tz_offset_min: i32,
}

/// 7x24 作息节律响应（`GET /api/v2/usage/rhythm`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageRhythmResponse {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub peak_weekday: Option<u8>,
    pub peak_hour: Option<u8>,
    pub cells: Vec<UsageRhythmCell>,
}

/// 交叉过滤排行榜目标维度。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum UsageRankingDim {
    #[default]
    Model,
    Agent,
    Project,
    Machine,
    Session,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageRankingsQuery {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    #[serde(default)]
    pub dimension: UsageRankingDim,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageRankingItem {
    pub rank: usize,
    pub key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub share_pct: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_meta: Option<UsageSessionMeta>,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
}

/// 多维交叉过滤排行榜响应（`GET /api/v2/usage/rankings`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageRankingsResponse {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub dimension: UsageRankingDim,
    pub items: Vec<UsageRankingItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageSessionMeta {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    pub agent: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<String>,
    pub first_at_ms: TimestampMs,
    pub last_at_ms: TimestampMs,
    pub duration_sec: i64,
    pub turn_count: i64,
    pub subagent_count: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageBreakdownGroup {
    pub key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_meta: Option<UsageSessionMeta>,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageBreakdownResponse {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub group_by: UsageGroupBy,
    pub groups: Vec<UsageBreakdownGroup>,
}

/// 单会话内的子代理消耗明细。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SessionSubagentUsage {
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<String>,
    pub first_at_ms: TimestampMs,
    pub last_at_ms: TimestampMs,
    pub duration_sec: i64,
    pub turn_count: i64,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionUsageQuery {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    pub session_id: String,
    #[serde(default)]
    pub tz_offset_min: i32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SessionUsagePoint {
    pub bucket: String,
    pub at_ms: TimestampMs,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
}

/// 会话内单次调用的上下文膨胀与缓存异常跳变追踪点。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SessionContextPoint {
    pub at_ms: TimestampMs,
    pub model: String,
    pub context_tokens: i64,
    pub input_tokens: i64,
    #[serde(alias = "cache_hit_tokens")]
    pub cache_read_tokens: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_hit_rate: Option<f64>,
    #[serde(default)]
    pub prompt_tier: u8,
    #[serde(default)]
    pub cache_anomaly: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub anomaly_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prev_cache_rate: Option<f64>,
    #[serde(default)]
    pub ttft_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tps_mode: Option<TpsMode>,
}

/// 单会话详情曲线与上下文剖析响应（`GET /api/v2/usage/session`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SessionUsageResponse {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    pub session_id: String,
    pub bucket_minutes: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub meta: Option<UsageSessionMeta>,
    pub summary: UsageMetrics,
    pub models: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub subagents: Vec<SessionSubagentUsage>,
    pub series: Vec<SessionUsagePoint>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub context_trace: Vec<SessionContextPoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_breakdown: Option<SessionContextBreakdown>,
    #[serde(default)]
    pub cache_anomaly_count: usize,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageEventsQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageEventItem {
    pub dedupe_key: String,
    pub machine_id: String,
    pub machine_name: String,
    pub agent: String,
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking_level: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub occurred_at_ms: TimestampMs,
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub reasoning_tokens: i64,
    pub cache_write_tokens: i64,
    #[serde(default)]
    pub cache_write_1h_tokens: i64,
    #[serde(alias = "cache_hit_tokens")]
    pub cache_read_tokens: i64,
    pub real_usage: i64,
    pub context_tokens: i64,
    pub effective_output: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_hit_rate: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_saved_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_source: Option<CostSource>,
    pub priced: bool,
    #[serde(default)]
    pub prompt_tier: u8,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default)]
    pub ttft_ms: i64,
    #[serde(default)]
    pub streaming_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tps_mode: Option<TpsMode>,
    #[serde(default)]
    pub buffered_tail: bool,
    #[serde(default)]
    pub is_turn_start: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageEventsResponse {
    pub items: Vec<UsageEventItem>,
    pub limit: usize,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<UsageMetrics>,
}

/// 单条模型公开价表条目（支持分层长上下文单价与 1 小时缓存写入单价）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct ModelPriceInfo {
    pub model_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    pub input_per_mtok: f64,
    pub output_per_mtok: f64,
    pub cache_read_per_mtok: f64,
    pub cache_write_per_mtok: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write_1h_per_mtok: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub long_ctx_threshold: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_above_per_mtok: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_above_per_mtok: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_read_above_per_mtok: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write_above_per_mtok: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_output_tokens: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub released_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deprecation_date: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub capabilities: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct ModelPricingResponse {
    pub models: Vec<ModelPriceInfo>,
}

/// 洞察下钻抽屉类型。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum UsageInsightKind {
    Model,
    Agent,
    Project,
    Machine,
    Day,
    Rhythm,
    Mover,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsagePromptTierStat {
    pub tier: u8,
    pub label: String,
    pub event_count: i64,
    pub real_usage: i64,
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub reasoning_tokens: i64,
    pub cache_write_tokens: i64,
    #[serde(default)]
    pub cache_write_1h_tokens: i64,
    #[serde(alias = "cache_hit_tokens")]
    pub cache_read_tokens: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_cost_usd: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageMoverFactors {
    pub events_curr: i64,
    pub events_prev: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub events_delta_pct: Option<f64>,
    pub tokens_per_event_curr: f64,
    pub tokens_per_event_prev: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tokens_per_event_delta_pct: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_rate_curr: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_rate_prev: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_rate_delta_pp: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_curr: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_prev: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_delta_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_delta_pct: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub primary_driver: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageInsightExtra {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub online: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seen_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_path: Option<String>,
    #[serde(default)]
    pub session_count: i64,
    #[serde(default)]
    pub active_days: i64,
    #[serde(default)]
    pub avg_session_turns: f64,
    #[serde(default)]
    pub avg_session_duration_sec: i64,
    #[serde(default)]
    pub subagent_tokens: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent_share: Option<f64>,
    #[serde(default)]
    pub cache_anomaly_count: usize,
    #[serde(default)]
    pub max_context_tokens: i64,
    #[serde(default)]
    pub cache_write_1h_tokens: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weekday: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hour: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mover_dim: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mover_factors: Option<UsageMoverFactors>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageInsightQuery {
    pub kind: UsageInsightKind,
    pub key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mover_dim: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weekday: Option<i8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hour: Option<i8>,
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prev_from_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prev_to_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default)]
    pub tz_offset_min: i32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct UsageInsightResponse {
    pub kind: UsageInsightKind,
    pub key: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub summary: UsageMetrics,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub baseline_summary: Option<UsageMetrics>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trend_group_by: Option<UsageGroupBy>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub trend: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub previous_trend: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub hour_profile: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub weekday_profile: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by_model: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by_agent: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by_project: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by_machine: Vec<UsageBreakdownGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub top_sessions: Vec<SessionHistoryItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_info: Option<ModelPriceInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub compare_models: Vec<ModelPriceInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub prompt_tiers: Vec<UsagePromptTierStat>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extra: Option<UsageInsightExtra>,
}

const fn is_zero_i64(v: &i64) -> bool {
    *v == 0
}
