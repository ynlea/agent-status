use std::collections::BTreeSet;
use std::sync::Arc;

use axum::extract::State;
use axum::Json;
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{
    QuotaListResponse, QuotaQuery, QuotaReportRequest, QuotaReportResponse, QuotaStatus,
    QuotaWindowUsageRequest, QuotaWindowUsageResponse,
};
use core_types::usage::{
    ModelPricingResponse, SessionUsageQuery, SessionUsageResponse, UsageBreakdownResponse,
    UsageEventsQuery, UsageEventsResponse, UsageGroupBy, UsageHeatmapQuery, UsageHeatmapResponse,
    UsageInsightKind, UsageInsightQuery, UsageInsightResponse, UsagePeriod, UsageQuery,
    UsageRankingDim, UsageRankingsQuery, UsageRankingsResponse, UsageReportRequest,
    UsageReportResponse, UsageRhythmQuery, UsageRhythmResponse, UsageSummaryResponse,
    UsageTrendsQuery, UsageTrendsResponse,
};
use core_types::ws::{QuotaAlertPayload, QuotaUpdatedPayload, UsageUpdatedPayload, WsEvent};
use serde::Deserialize;

use crate::error::ApiError;
use crate::handlers::{parse_bool_flag, parse_query_timestamp_ms, ApiJson, ApiQuery};
use crate::state::AppState;

const SEVEN_DAYS_MS: i64 = 7 * 24 * 3600 * 1000;
const QUOTA_LOW_ALERT_THRESHOLD_PCT: f64 = 15.0;

fn default_range(
    from: Option<TimestampMs>,
    to: Option<TimestampMs>,
) -> (TimestampMs, TimestampMs) {
    let end = to.unwrap_or_else(now_timestamp_ms);
    let start = from.unwrap_or_else(|| end.saturating_sub(SEVEN_DAYS_MS));
    if start > end {
        (end, start)
    } else {
        (start, end)
    }
}

/// `POST /api/v2/usage/report` 幂等批量写入用量原子事件、遥测计时补丁与上下文构成快照。
pub async fn report_usage(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<UsageReportRequest>,
) -> Result<Json<UsageReportResponse>, ApiError> {
    let machine_id = req.machine_id.trim().to_owned();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = machine_id.clone();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }

    let mut agents = BTreeSet::new();
    for ev in &req.events {
        let trimmed = ev.agent.trim();
        if !trimmed.is_empty() {
            agents.insert(trimmed.to_owned());
        }
    }

    let resp = state.store.apply_usage_report(&req)?;
    if resp.accepted > 0 || !req.context_snapshots.is_empty() || !req.timing_patches.is_empty() {
        state.broadcast_event(WsEvent::UsageUpdated(UsageUpdatedPayload {
            machine_id,
            agents: agents.into_iter().collect(),
            accepted: resp.accepted,
            at_ms: now_ms,
        }));
    }

    Ok(Json(resp))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsageRangeQueryParams {
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub project: Option<String>,
    #[serde(default, alias = "granularity")]
    pub group_by: Option<UsageGroupBy>,
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
}

fn build_usage_query(raw: UsageRangeQueryParams) -> Result<UsageQuery, ApiError> {
    let from = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let (from_ms, to_ms) = default_range(from, to);
    Ok(UsageQuery {
        from_ms,
        to_ms,
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        model: raw.model.filter(|s| !s.trim().is_empty()),
        project: raw.project.filter(|s| !s.trim().is_empty()),
        group_by: raw.group_by.unwrap_or_default(),
        tz_offset_min: raw.tz_offset_min.unwrap_or(0),
    })
}

/// `GET /api/v2/usage/summary` 概览词元与费用汇总。
pub async fn usage_summary(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageRangeQueryParams>,
) -> Result<Json<UsageSummaryResponse>, ApiError> {
    let query = build_usage_query(raw)?;
    Ok(Json(state.store.usage_summary(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsageTrendsQueryParams {
    #[serde(default)]
    pub period: Option<UsagePeriod>,
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default, alias = "granularity")]
    pub group_by: Option<UsageGroupBy>,
    #[serde(default)]
    pub include_previous: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub project: Option<String>,
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
}

/// `GET /api/v2/usage/trends` 多周期趋势时间序列。
pub async fn usage_trends(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageTrendsQueryParams>,
) -> Result<Json<UsageTrendsResponse>, ApiError> {
    let from_ms = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to_ms = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let query = UsageTrendsQuery {
        period: raw.period.unwrap_or_default(),
        from_ms,
        to_ms,
        group_by: raw.group_by.unwrap_or_default(),
        include_previous: parse_bool_flag(raw.include_previous.as_deref()),
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        model: raw.model.filter(|s| !s.trim().is_empty()),
        project: raw.project.filter(|s| !s.trim().is_empty()),
        tz_offset_min: raw.tz_offset_min.unwrap_or(0),
    };
    Ok(Json(state.store.usage_trends(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsageHeatmapQueryParams {
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub end_ms: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub weeks: Option<usize>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
}

/// `GET /api/v2/usage/heatmap` 24 周活动热力图（同时支持 `from_ms` + `to_ms` 区间换算周数）。
pub async fn usage_heatmap(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageHeatmapQueryParams>,
) -> Result<Json<UsageHeatmapResponse>, ApiError> {
    let from_ms = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let end_ms = parse_query_timestamp_ms(
        raw.end_ms
            .as_deref()
            .or(raw.to_ms.as_deref())
            .or(raw.to.as_deref()),
    )?;
    let derived_weeks = raw.weeks.or_else(|| {
        let f = from_ms?;
        let e = end_ms.unwrap_or_else(now_timestamp_ms);
        if f <= 0 || e <= f {
            return None;
        }
        let span_days = (e.saturating_sub(f) + 86_400_000 - 1) / 86_400_000;
        let w = usize::try_from((span_days + 6) / 7).ok()?;
        Some(w.clamp(1, 52))
    });
    let query = UsageHeatmapQuery {
        end_ms,
        weeks: derived_weeks,
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        model: raw.model.filter(|s| !s.trim().is_empty()),
        tz_offset_min: raw.tz_offset_min.unwrap_or(0),
    };
    Ok(Json(state.store.usage_heatmap(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsageRhythmQueryParams {
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
}

/// `GET /api/v2/usage/rhythm` 7x24 作息节律矩阵（未指定范围时走存储层默认近 14 天）。
pub async fn usage_rhythm(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageRhythmQueryParams>,
) -> Result<Json<UsageRhythmResponse>, ApiError> {
    let from = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let (from_ms, to_ms) = match (from, to) {
        (None, None) => (0, 0),
        (Some(f), Some(t)) if f > t => (t, f),
        (f, t) => (f.unwrap_or(0), t.unwrap_or(0)),
    };
    let query = UsageRhythmQuery {
        from_ms,
        to_ms,
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        model: raw.model.filter(|s| !s.trim().is_empty()),
        tz_offset_min: raw.tz_offset_min.unwrap_or(0),
    };
    Ok(Json(state.store.usage_rhythm(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsageRankingsQueryParams {
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default, alias = "dim")]
    pub dimension: Option<UsageRankingDim>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub project: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// `GET /api/v2/usage/rankings` 多维交叉过滤排行榜。
pub async fn usage_rankings(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageRankingsQueryParams>,
) -> Result<Json<UsageRankingsResponse>, ApiError> {
    let from = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let (from_ms, to_ms) = default_range(from, to);
    let query = UsageRankingsQuery {
        from_ms,
        to_ms,
        dimension: raw.dimension.unwrap_or_default(),
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        model: raw.model.filter(|s| !s.trim().is_empty()),
        project: raw.project.filter(|s| !s.trim().is_empty()),
        limit: raw.limit,
    };
    Ok(Json(state.store.usage_rankings(&query)?))
}

/// `GET /api/v2/usage/breakdown` 五维词元拆分明细。
pub async fn usage_breakdown(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageRangeQueryParams>,
) -> Result<Json<UsageBreakdownResponse>, ApiError> {
    let query = build_usage_query(raw)?;
    Ok(Json(state.store.usage_breakdown(&query)?))
}

#[derive(Debug, Deserialize)]
pub struct UsageInsightQueryParams {
    pub kind: UsageInsightKind,
    #[serde(default)]
    pub key: String,
    #[serde(default)]
    pub mover_dim: Option<String>,
    #[serde(default)]
    pub weekday: Option<i8>,
    #[serde(default)]
    pub hour: Option<i8>,
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub prev_from_ms: Option<String>,
    #[serde(default)]
    pub prev_to_ms: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
}

/// `GET /api/v2/usage/insight` 7 类对象下钻洞察分析（未指定时间窗时交由存储层按类型推导默认窗口）。
pub async fn usage_insight(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageInsightQueryParams>,
) -> Result<Json<UsageInsightResponse>, ApiError> {
    let from = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let (from_ms, to_ms) = match (from, to) {
        (None, None) => (0, 0),
        (Some(f), Some(t)) if f > t => (t, f),
        (f, t) => (f.unwrap_or(0), t.unwrap_or(0)),
    };
    let prev_from_ms = parse_query_timestamp_ms(raw.prev_from_ms.as_deref())?;
    let prev_to_ms = parse_query_timestamp_ms(raw.prev_to_ms.as_deref())?;

    let query = UsageInsightQuery {
        kind: raw.kind,
        key: raw.key,
        mover_dim: raw.mover_dim.filter(|s| !s.trim().is_empty()),
        weekday: raw.weekday,
        hour: raw.hour,
        from_ms,
        to_ms,
        prev_from_ms,
        prev_to_ms,
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        tz_offset_min: raw.tz_offset_min.unwrap_or(0),
    };
    Ok(Json(state.store.usage_insight(&query)?))
}

/// `GET /api/v2/usage/session` 单会话曲线、子代理明细与上下文膨胀剖析。
pub async fn usage_session(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<SessionUsageQuery>,
) -> Result<Json<SessionUsageResponse>, ApiError> {
    if query.machine_id.trim().is_empty() || query.session_id.trim().is_empty() {
        return Err(ApiError::invalid_request(
            "machine_id and session_id are required",
        ));
    }
    Ok(Json(state.store.session_usage(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsageEventsQueryParams {
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, alias = "q")]
    pub query: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub cursor: Option<String>,
}

/// `GET /api/v2/usage/events` 游标分页查询原始模型调用明细事件。
pub async fn usage_events(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsageEventsQueryParams>,
) -> Result<Json<UsageEventsResponse>, ApiError> {
    let from_ms = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to_ms = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let query = UsageEventsQuery {
        from_ms,
        to_ms,
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        agent: raw.agent.filter(|s| !s.trim().is_empty()),
        model: raw.model.filter(|s| !s.trim().is_empty()),
        session_id: raw.session_id.filter(|s| !s.trim().is_empty()),
        query: raw.query.filter(|s| !s.trim().is_empty()),
        limit: raw.limit,
        cursor: raw.cursor.filter(|s| !s.trim().is_empty()),
    };
    Ok(Json(state.store.list_usage_events(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct UsagePricingQueryParams {
    #[serde(default)]
    pub model: Option<String>,
}

/// `GET /api/v2/usage/pricing` 获取当前合并价表（内建 43 模型 + LiteLLM + OpenRouter，支持可选 `?model=` 过滤）。
pub async fn usage_pricing(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<UsagePricingQueryParams>,
) -> Result<Json<ModelPricingResponse>, ApiError> {
    if let Some(model_raw) = raw.model.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(exact) = state.store.lookup_model_price(model_raw)? {
            return Ok(Json(ModelPricingResponse {
                models: vec![exact],
            }));
        }
        let needle = crate::pricing_sync::normalize_model_id(model_raw);
        let filtered = state
            .store
            .list_model_prices()?
            .into_iter()
            .filter(|m| {
                let id_l = m.model_id.to_ascii_lowercase();
                id_l == needle || id_l.contains(&needle)
            })
            .collect();
        return Ok(Json(ModelPricingResponse { models: filtered }));
    }
    let models = state.store.list_model_prices()?;
    Ok(Json(ModelPricingResponse { models }))
}

/// `POST /api/v2/quotas/report` 采集端上报 15 渠道订阅额度快照与本地诊断。
pub async fn report_quotas(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<QuotaReportRequest>,
) -> Result<Json<QuotaReportResponse>, ApiError> {
    let machine_id = req.machine_id.trim().to_owned();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = machine_id.clone();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }

    let updated = state.store.apply_quota_report(&req)?;

    let mut agents = BTreeSet::new();
    for snap in &req.snapshots {
        agents.insert(snap.agent.clone());
        if snap.status == QuotaStatus::Ok {
            for bucket in &snap.buckets {
                if bucket.idle {
                    continue;
                }
                if let Some(rem) = bucket.remaining_pct {
                    if rem <= QUOTA_LOW_ALERT_THRESHOLD_PCT {
                        state.broadcast_event(WsEvent::QuotaAlert(QuotaAlertPayload {
                            machine_id: machine_id.clone(),
                            agent: snap.agent.clone(),
                            account_key: snap.account_key.clone(),
                            account_label: snap.account_label.clone(),
                            bucket_id: bucket.id.clone(),
                            window: bucket.window,
                            remaining_pct: rem,
                            resets_at_ms: bucket.resets_at_ms,
                            at_ms: now_ms,
                        }));
                    }
                }
            }
        }
    }

    state.broadcast_event(WsEvent::QuotaUpdated(QuotaUpdatedPayload {
        machine_id,
        agents: agents.into_iter().collect(),
        count: updated,
        at_ms: now_ms,
    }));

    Ok(Json(QuotaReportResponse { ok: true, updated }))
}

/// `GET /api/v2/quotas` 查询全部或按设备/渠道过滤的最新订阅额度与诊断。
pub async fn list_quotas(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<QuotaQuery>,
) -> Result<Json<QuotaListResponse>, ApiError> {
    Ok(Json(state.store.list_quotas(&query)?))
}

/// `POST /api/v2/quotas/window-usage` 统计指定订阅额度窗口内对应的实测词元与折算美元金额。
pub async fn quota_window_usage(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<QuotaWindowUsageRequest>,
) -> Result<Json<QuotaWindowUsageResponse>, ApiError> {
    if req.agent.trim().is_empty() {
        return Err(ApiError::invalid_request("agent is required"));
    }
    Ok(Json(state.store.quota_window_usage(&req)?))
}
