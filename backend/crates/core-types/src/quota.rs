use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::common::TimestampMs;
use crate::session::rfc3339_or_epoch_ms;

/// 15 渠道订阅额度快照与本地诊断状态枚举。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum QuotaStatus {
    #[default]
    Ok,
    Stale,
    AuthExpired,
    RateLimited,
    Unauthenticated,
    NotInstalled,
    NotLoggedIn,
    Disabled,
    Unavailable,
    Error,
}

/// 订阅限额时间窗类型枚举。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
pub enum QuotaWindowKind {
    #[serde(rename = "5h")]
    FiveHours,
    #[serde(rename = "daily")]
    Daily,
    #[serde(rename = "weekly")]
    Weekly,
    #[serde(rename = "monthly")]
    Monthly,
    #[serde(rename = "credits")]
    Credits,
    #[default]
    #[serde(rename = "other")]
    Other,
}

/// 单个订阅限额窗口桶（如 5 小时滚动限额、周限额、月度积分池）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct QuotaBucket {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    pub label: String,
    pub window: QuotaWindowKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_minutes: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remaining_pct: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_pct: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_value: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit_value: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reset_text: Option<String>,
    #[serde(default)]
    pub idle: bool,
}

impl QuotaBucket {
    pub fn from_used_pct(
        id: impl Into<String>,
        group: Option<String>,
        label: impl Into<String>,
        window: QuotaWindowKind,
        window_minutes: Option<u32>,
        used_pct: f64,
        resets_at_ms: Option<TimestampMs>,
    ) -> Self {
        let clamped_used = clamp_pct(used_pct);
        let remaining = clamp_pct(100.0 - clamped_used);
        Self {
            id: id.into(),
            group,
            label: label.into(),
            window,
            window_minutes,
            remaining_pct: Some(remaining),
            used_pct: Some(clamped_used),
            used_value: None,
            limit_value: None,
            unit: None,
            resets_at_ms,
            reset_text: None,
            idle: false,
        }
    }

    pub fn from_remaining_pct(
        id: impl Into<String>,
        group: Option<String>,
        label: impl Into<String>,
        window: QuotaWindowKind,
        window_minutes: Option<u32>,
        remaining_pct: f64,
        resets_at_ms: Option<TimestampMs>,
    ) -> Self {
        let clamped_rem = clamp_pct(remaining_pct);
        let used = clamp_pct(100.0 - clamped_rem);
        Self {
            id: id.into(),
            group,
            label: label.into(),
            window,
            window_minutes,
            remaining_pct: Some(clamped_rem),
            used_pct: Some(used),
            used_value: None,
            limit_value: None,
            unit: None,
            resets_at_ms,
            reset_text: None,
            idle: false,
        }
    }
}

fn clamp_pct(v: f64) -> f64 {
    if !v.is_finite() {
        0.0
    } else {
        v.clamp(0.0, 100.0)
    }
}

/// 单台设备上某个已登录代理账号的订阅额度快照，主键 `(machine_id, agent, account_key)`。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct AgentQuotaSnapshot {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default)]
    pub machine_online: bool,
    pub agent: String,
    pub account_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_tier: Option<String>,
    pub source: String,
    pub status: QuotaStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_reason: Option<String>,
    #[serde(default)]
    pub buckets: Vec<QuotaBucket>,
    pub captured_at_ms: TimestampMs,
    pub updated_at_ms: TimestampMs,
}

/// 单台机器上单个额度渠道的本地安装与登录探测诊断。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct QuotaDiagnostic {
    pub agent: String,
    pub installed: bool,
    pub logged_in: bool,
    #[serde(default)]
    pub disabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    pub status: QuotaStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// 采集端上报额度快照与诊断（`POST /api/v2/quotas/report`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct QuotaReportRequest {
    pub machine_id: String,
    pub machine_name: String,
    pub platform: String,
    pub reported_at_ms: TimestampMs,
    #[serde(default)]
    pub full_snapshot: bool,
    #[serde(default)]
    pub snapshots: Vec<AgentQuotaSnapshot>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub diagnostics: Vec<QuotaDiagnostic>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct QuotaReportResponse {
    pub ok: bool,
    pub updated: usize,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct QuotaQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct QuotaListResponse {
    pub quotas: Vec<AgentQuotaSnapshot>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub diagnostics: BTreeMap<String, Vec<QuotaDiagnostic>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct QuotaWindowUsageBucketSpec {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub window: QuotaWindowKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_minutes: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at_ms: Option<TimestampMs>,
    #[serde(default)]
    pub idle: bool,
}

/// 计算指定订阅限额窗口内实际消耗的词元与折算美元金额（`POST /api/v2/quotas/window-usage`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct QuotaWindowUsageRequest {
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_key: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub machine_ids: Vec<String>,
    pub buckets: Vec<QuotaWindowUsageBucketSpec>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub now_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct QuotaWindowBucketUsage {
    pub bucket_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_start_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_end_ms: Option<TimestampMs>,
    pub supported: bool,
    pub real_usage: i64,
    pub input_tokens: i64,
    pub output_tokens: i64,
    #[serde(default)]
    pub reasoning_tokens: i64,
    #[serde(default)]
    pub cache_write_tokens: i64,
    #[serde(default, alias = "cache_hit_tokens")]
    pub cache_read_tokens: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_cost_usd: Option<f64>,
    pub priced: bool,
    pub event_count: i64,
    #[serde(default)]
    pub account_matched: bool,
    #[serde(default)]
    pub fallback_matched: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct QuotaWindowUsageResponse {
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_key: Option<String>,
    pub buckets: Vec<QuotaWindowBucketUsage>,
}

/// `~/.agent-status/quota-push/<agent>.json` 状态栏纯同步被动额度推送文件结构。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct StatuslinePushPayload {
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_tier: Option<String>,
    pub buckets: Vec<QuotaBucket>,
    #[serde(with = "rfc3339_or_epoch_ms")]
    pub captured_at: TimestampMs,
}
