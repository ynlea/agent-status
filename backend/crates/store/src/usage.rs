//! 幂等用量落库、按小时预聚合、会话物化与 `FTS5` 检索、多维分析查询与游标分页。

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use chrono::{Datelike, Duration, NaiveDate, NaiveDateTime, TimeZone, Timelike, Utc};
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::session::{
    HistoryEntry, HistoryListResponse, HistoryQuery, Session, SessionHistoryItem,
    SessionHistoryQuery, SessionHistoryResponse, SessionHistorySort,
};
use core_types::usage::{
    ContextBreakdownSource, CostSource, ModelPriceInfo, SessionContextBreakdown,
    SessionSubagentUsage, SessionUsagePoint, SessionUsageQuery, SessionUsageResponse, TpsMode,
    UsageBreakdownGroup, UsageBreakdownResponse, UsageEvent, UsageEventItem, UsageEventsQuery,
    UsageEventsResponse, UsageGroupBy, UsageHeatmapCell, UsageHeatmapQuery, UsageHeatmapResponse,
    UsageInsightQuery, UsageInsightResponse, UsageMetrics, UsagePeriod, UsageQuery,
    UsageRankingDim, UsageRankingItem, UsageRankingsQuery, UsageRankingsResponse,
    UsageReportRequest, UsageReportResponse, UsageRhythmCell, UsageRhythmQuery,
    UsageRhythmResponse, UsageSessionMeta, UsageSummaryResponse, UsageTrendPoint,
    UsageTrendsQuery, UsageTrendsResponse, HEATMAP_WEEKS, RHYTHM_HOURS, RHYTHM_WEEKDAYS,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{params, Connection, OptionalExtension};

use crate::devices::{
    cwd_base_name, fallback_session_title, list_history_impl, list_sessions_impl,
    load_machine_name_map, pick_best_session_title, short_session_label, upsert_session_project_tx,
};
use crate::insight::usage_insight_impl;
use crate::pricing::{
    estimate_bucket_cache_saved_usd, estimate_bucket_cost_usd, load_all_prices,
    normalize_model_id, prepare_merged_price, prompt_context_tier, rates_changed,
    validate_model_price_floats, write_price_row,
};
use crate::sqlite::SqliteStore;
use crate::timing::{
    build_session_context_trace, is_unknown_usage_model, merge_timing_triple,
    normalize_timing_triple, resolve_call_speed, round1, sanitize_response_model,
    sanitize_timing_patch, score_timing_patch_candidate, HourlyTimingSums, TimingAggregator,
    BOUNDED_TIMING_SAMPLE_LIMIT, MAX_EXACT_TIMING_SCAN_ROWS, TIMING_PATCH_MATCH_WINDOW_MS,
};
use crate::{SessionStore, StoreError, UsageStore};

pub const HOUR_MS: i64 = 3_600_000;
pub const DAY_MS: i64 = 86_400_000;
pub const PROJECT_KEY_SEP: &str = "\x1f";
const DEFAULT_USAGE_EVENTS_LIMIT: usize = 50;
const MAX_USAGE_EVENTS_LIMIT: usize = 200;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct RollupTargetKey {
    pub machine_id: String,
    pub agent: String,
    pub session_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct UsageCostKey {
    pub model: String,
    pub prompt_tier: u8,
    pub has_reported: bool,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct UsageCostBucket {
    pub model: String,
    pub prompt_tier: u8,
    pub has_reported: bool,
    pub reported_cost: f64,
    pub cache_write_1h: i64,
    pub metrics: UsageMetrics,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct HourlyWindowPlan {
    pub use_rollup: bool,
    pub has_from: bool,
    pub has_to: bool,
    pub full_start_hour_ms: i64,
    pub full_end_hour_ms: i64,
    pub has_start_edge: bool,
    pub start_edge_from_ms: i64,
    pub start_edge_lt_ms: i64,
    pub has_end_edge: bool,
    pub end_edge_gte_ms: i64,
    pub end_edge_to_ms: i64,
}

/// 将任意时间窗口精确拆分为「中间完整 UTC 整点小时物化表」+「首尾不足整点小时原始事件」三段无重叠分区。
pub fn plan_hourly_window(from_ms: TimestampMs, to_ms: TimestampMs) -> HourlyWindowPlan {
    let mut p = HourlyWindowPlan {
        has_from: from_ms > 0,
        has_to: to_ms > 0,
        ..HourlyWindowPlan::default()
    };
    if !p.has_from && !p.has_to {
        p.use_rollup = true;
        return p;
    }
    if p.has_from && p.has_to && to_ms.saturating_sub(from_ms) < HOUR_MS {
        return HourlyWindowPlan {
            use_rollup: false,
            ..HourlyWindowPlan::default()
        };
    }
    if p.has_from {
        let floor_from = floor_hour_ms(from_ms);
        if from_ms == floor_from {
            p.full_start_hour_ms = floor_from;
        } else {
            p.full_start_hour_ms = floor_from.saturating_add(HOUR_MS);
            p.has_start_edge = true;
            p.start_edge_from_ms = from_ms;
            p.start_edge_lt_ms = p.full_start_hour_ms;
        }
    }
    if p.has_to {
        let floor_to = floor_hour_ms(to_ms);
        p.full_end_hour_ms = floor_to;
        p.has_end_edge = true;
        p.end_edge_gte_ms = floor_to;
        p.end_edge_to_ms = to_ms;
    }
    if p.has_from && p.has_to && p.full_start_hour_ms >= p.full_end_hour_ms {
        return HourlyWindowPlan {
            use_rollup: false,
            ..HourlyWindowPlan::default()
        };
    }
    p.use_rollup = true;
    p
}

pub(crate) fn floor_hour_ms(ts_ms: TimestampMs) -> i64 {
    ts_ms.div_euclid(HOUR_MS).saturating_mul(HOUR_MS)
}

pub(crate) fn clamp_tz_offset_min(min: i32) -> i32 {
    min.clamp(-720, 840)
}

pub(crate) fn global_dedupe_key(machine_id: &str, key: &str) -> String {
    let k = key.trim();
    if k.is_empty() {
        return String::new();
    }
    let prefix = format!("{machine_id}:");
    if k.starts_with(&prefix) {
        k.to_owned()
    } else {
        format!("{prefix}{k}")
    }
}

pub(crate) fn is_valid_usage_agent(agent: &str) -> bool {
    let bytes = agent.as_bytes();
    if bytes.is_empty() || bytes.len() > 32 {
        return false;
    }
    let Some(&first) = bytes.first() else {
        return false;
    };
    if !first.is_ascii_lowercase() && !first.is_ascii_digit() {
        return false;
    }
    bytes
        .iter()
        .all(|&c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-' || c == b'_')
}

fn sanitize_usage_account_key(raw: Option<&str>) -> String {
    let Some(s) = raw.map(str::trim) else {
        return String::new();
    };
    if s.is_empty() || s.eq_ignore_ascii_case("default") {
        return String::new();
    }
    s.chars().take(128).collect()
}

pub(crate) fn sanitize_usage_event(machine_id: &str, raw: &UsageEvent) -> Option<UsageEvent> {
    let dk = global_dedupe_key(machine_id, &raw.dedupe_key);
    if dk.is_empty() {
        return None;
    }
    let agent = raw.agent.trim().to_ascii_lowercase();
    if !is_valid_usage_agent(&agent) {
        return None;
    }
    if raw.occurred_at_ms <= 0 {
        return None;
    }
    if raw.input_tokens < 0
        || raw.output_tokens < 0
        || raw.reasoning_tokens < 0
        || raw.cache_write_tokens < 0
        || raw.cache_read_tokens < 0
    {
        return None;
    }
    if raw.input_tokens == 0
        && raw.output_tokens == 0
        && raw.reasoning_tokens == 0
        && raw.cache_write_tokens == 0
        && raw.cache_read_tokens == 0
    {
        return None;
    }

    let sid = raw.session_id.as_deref().unwrap_or("").trim().to_owned();
    let mut parent_sid = raw
        .parent_session_id
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_owned();
    if parent_sid == sid {
        parent_sid.clear();
    }
    let title: String = raw
        .session_title
        .as_deref()
        .unwrap_or("")
        .trim()
        .chars()
        .take(120)
        .collect();
    let cwd: String = raw
        .cwd
        .as_deref()
        .unwrap_or("")
        .trim()
        .chars()
        .take(1024)
        .collect();
    let cw1h = raw.cache_write_1h_tokens.clamp(0, raw.cache_write_tokens);
    let (dur, ttft, stream) =
        normalize_timing_triple(raw.duration_ms, raw.ttft_ms, raw.streaming_ms);
    let reported_cost = raw
        .reported_cost_usd
        .filter(|&v| v.is_finite() && v > 0.0);
    let model_raw = raw.model.as_deref().unwrap_or("").trim();
    let model = if model_raw.is_empty() {
        String::from("unknown")
    } else {
        model_raw.to_owned()
    };
    let response_model = sanitize_response_model(raw.response_model.as_deref());
    let thinking_level = raw
        .thinking_level
        .as_deref()
        .and_then(core_types::usage::sanitize_thinking_level)
        .or_else(|| {
            (agent == "antigravity")
                .then(|| core_types::usage::extract_thinking_level_from_model(&model))
                .flatten()
        });
    let account_key = sanitize_usage_account_key(raw.account_key.as_deref());

    Some(UsageEvent {
        dedupe_key: dk,
        machine_id: Some(machine_id.to_owned()),
        agent,
        account_key: (!account_key.is_empty()).then_some(account_key),
        model: Some(model),
        response_model: (!response_model.is_empty()).then_some(response_model),
        thinking_level,
        session_id: (!sid.is_empty()).then_some(sid),
        parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
        session_title: (!title.is_empty()).then_some(title),
        cwd: (!cwd.is_empty()).then_some(cwd),
        occurred_at_ms: raw.occurred_at_ms,
        input_tokens: raw.input_tokens,
        output_tokens: raw.output_tokens,
        reasoning_tokens: raw.reasoning_tokens,
        cache_write_tokens: raw.cache_write_tokens,
        cache_write_1h_tokens: cw1h,
        cache_read_tokens: raw.cache_read_tokens,
        reported_cost_usd: reported_cost,
        duration_ms: dur,
        ttft_ms: ttft,
        streaming_ms: stream,
        is_turn_start: raw.is_turn_start,
    })
}

pub(crate) fn add_event_to_cost_map(
    dst: &mut HashMap<UsageCostKey, UsageCostBucket>,
    e: &UsageEvent,
) {
    let model = e
        .model
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or("unknown");
    let tier = prompt_context_tier(e.input_tokens, e.cache_read_tokens, e.cache_write_tokens);
    let rep = e.reported_cost_usd.filter(|&v| v > 0.0).unwrap_or(0.0);
    add_row_to_cost_map(
        dst,
        model,
        tier,
        rep > 0.0,
        rep,
        e.cache_write_1h_tokens,
        e.input_tokens,
        e.output_tokens,
        e.reasoning_tokens,
        e.cache_write_tokens,
        e.cache_read_tokens,
        1,
    );
}

#[expect(
    clippy::too_many_arguments,
    reason = "按 (model, prompt_tier, has_rep) 汇总五维词元与实报费用列"
)]
pub(crate) fn add_row_to_cost_map(
    dst: &mut HashMap<UsageCostKey, UsageCostBucket>,
    model: &str,
    prompt_tier: u8,
    has_rep: bool,
    rep_cost: f64,
    cw1h: i64,
    in_tok: i64,
    out_tok: i64,
    reason_tok: i64,
    cw_tok: i64,
    cr_tok: i64,
    event_count: i64,
) {
    let m = if model.is_empty() { "unknown" } else { model };
    let key = UsageCostKey {
        model: m.to_owned(),
        prompt_tier,
        has_reported: has_rep,
    };
    let b = dst.entry(key).or_insert_with(|| UsageCostBucket {
        model: m.to_owned(),
        prompt_tier,
        has_reported: has_rep,
        ..UsageCostBucket::default()
    });
    b.reported_cost += rep_cost;
    b.cache_write_1h = b.cache_write_1h.saturating_add(cw1h);
    b.metrics.input_tokens = b.metrics.input_tokens.saturating_add(in_tok);
    b.metrics.output_tokens = b.metrics.output_tokens.saturating_add(out_tok);
    b.metrics.reasoning_tokens = b.metrics.reasoning_tokens.saturating_add(reason_tok);
    b.metrics.cache_write_tokens = b.metrics.cache_write_tokens.saturating_add(cw_tok);
    b.metrics.cache_write_1h_tokens = b.metrics.cache_write_1h_tokens.saturating_add(cw1h);
    b.metrics.cache_read_tokens = b.metrics.cache_read_tokens.saturating_add(cr_tok);
    b.metrics.event_count = b.metrics.event_count.saturating_add(event_count);
}

pub(crate) fn finalize_metrics_from_cost_map<F>(
    lookup: &F,
    buckets: &HashMap<UsageCostKey, UsageCostBucket>,
) -> Option<UsageMetrics>
where
    F: Fn(&str) -> Option<ModelPriceInfo>,
{
    if buckets.is_empty() {
        return None;
    }
    let mut total = UsageMetrics::default();
    let mut cost_sum = 0.0_f64;
    let mut saved_sum = 0.0_f64;
    let mut all_priced = true;
    let mut any_saved = false;

    for b in buckets.values() {
        total.accumulate(&b.metrics);
        if let Some(c) = estimate_bucket_cost_usd(
            lookup,
            &b.model,
            b.prompt_tier,
            b.cache_write_1h,
            b.has_reported,
            b.reported_cost,
            &b.metrics,
        ) {
            cost_sum += c;
        } else {
            all_priced = false;
        }
        if let Some(sv) = estimate_bucket_cache_saved_usd(
            lookup,
            &b.model,
            b.prompt_tier,
            b.metrics.cache_read_tokens,
        ) {
            if sv > 0.0 {
                saved_sum += sv;
                any_saved = true;
            }
        }
    }
    total.fill_derived();
    if all_priced && total.event_count > 0 {
        total.estimated_cost_usd = Some(cost_sum);
        total.priced = true;
    } else if cost_sum > 0.0 {
        total.estimated_cost_usd = Some(cost_sum);
        total.priced = false;
    } else {
        total.estimated_cost_usd = None;
        total.priced = false;
    }
    if any_saved && saved_sum > 0.0 {
        total.cache_saved_usd = Some(saved_sum);
    }
    Some(total)
}

pub(crate) fn empty_metrics() -> UsageMetrics {
    UsageMetrics {
        estimated_cost_usd: Some(0.0),
        priced: true,
        ..UsageMetrics::default()
    }
}

pub(crate) fn is_time_bucket_group_by(gb: UsageGroupBy) -> bool {
    matches!(
        gb,
        UsageGroupBy::Day
            | UsageGroupBy::Hour
            | UsageGroupBy::DayAgent
            | UsageGroupBy::HourAgent
            | UsageGroupBy::DayModel
            | UsageGroupBy::HourModel
            | UsageGroupBy::DayProject
            | UsageGroupBy::HourProject
            | UsageGroupBy::DayMachine
            | UsageGroupBy::HourMachine
    )
}

pub(crate) fn project_group_key(machine_id: &str, machine_name: &str, cwd: &str) -> String {
    let host = if !machine_name.trim().is_empty() {
        machine_name.trim()
    } else if !machine_id.trim().is_empty() {
        machine_id.trim()
    } else {
        "unknown"
    };
    let path = if !cwd.trim().is_empty() {
        cwd.trim()
    } else {
        "未知项目"
    };
    format!("{host}{PROJECT_KEY_SEP}{path}")
}

pub(crate) fn session_breakdown_key(
    machine_name: &str,
    agent: &str,
    root_sid: &str,
    title: &str,
) -> String {
    let host = if machine_name.trim().is_empty() {
        "unknown"
    } else {
        machine_name.trim()
    };
    let ag = if agent.trim().is_empty() {
        "unknown"
    } else {
        agent.trim()
    };
    let sid = if root_sid.trim().is_empty() {
        "unknown"
    } else {
        root_sid.trim()
    };
    let label = if title.trim().is_empty() {
        short_session_label(sid)
    } else {
        title.trim().to_owned()
    };
    format!("{host}{PROJECT_KEY_SEP}{ag}{PROJECT_KEY_SEP}{sid}{PROJECT_KEY_SEP}{label}")
}

pub(crate) fn format_local_day(utc_ms: TimestampMs, tz_off_ms: i64) -> String {
    let local_ms = utc_ms.saturating_add(tz_off_ms);
    let dt = Utc
        .timestamp_millis_opt(local_ms)
        .single()
        .unwrap_or(chrono::DateTime::UNIX_EPOCH);
    dt.format("%Y-%m-%d").to_string()
}

pub(crate) fn format_local_hour(utc_ms: TimestampMs, tz_off_ms: i64) -> String {
    let local_ms = utc_ms.saturating_add(tz_off_ms);
    let dt = Utc
        .timestamp_millis_opt(local_ms)
        .single()
        .unwrap_or(chrono::DateTime::UNIX_EPOCH);
    dt.format("%Y-%m-%dT%H").to_string()
}

pub(crate) fn finalize_breakdown_from_cost_map<F>(
    lookup: &F,
    from_ms: TimestampMs,
    to_ms: TimestampMs,
    group_by: UsageGroupBy,
    groups: &HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    meta_by_key: Option<&HashMap<String, UsageSessionMeta>>,
) -> UsageBreakdownResponse
where
    F: Fn(&str) -> Option<ModelPriceInfo>,
{
    let mut out = Vec::with_capacity(groups.len());
    for (key, buckets) in groups {
        let metrics = finalize_metrics_from_cost_map(lookup, buckets).unwrap_or_default();
        let session_meta = meta_by_key.and_then(|m| m.get(key).cloned());
        out.push(UsageBreakdownGroup {
            key: key.clone(),
            session_meta,
            metrics,
        });
    }
    let time_ordered = is_time_bucket_group_by(group_by);
    out.sort_by(|a, b| {
        if time_ordered {
            a.key.cmp(&b.key)
        } else {
            b.metrics
                .real_usage
                .cmp(&a.metrics.real_usage)
                .then_with(|| a.key.cmp(&b.key))
        }
    });
    if group_by == UsageGroupBy::Session && out.len() > 100 {
        out.truncate(100);
    }
    UsageBreakdownResponse {
        from_ms,
        to_ms,
        group_by,
        groups: out,
    }
}

/// 在同一写事务内增量刷新受影响的 UTC 整点小时物化桶，确保明细与预聚合表完全一致。
pub(crate) fn refresh_hourly_rollups_tx(
    conn: &Connection,
    hours: &HashSet<i64>,
) -> Result<(), StoreError> {
    if hours.is_empty() {
        return Ok(());
    }
    #[derive(Hash, PartialEq, Eq)]
    struct HourlyKey {
        machine_id: String,
        agent: String,
        model: String,
        prompt_tier: i64,
        has_rep: i64,
    }
    #[derive(Default)]
    struct HourlyAgg {
        input_tokens: i64,
        output_tokens: i64,
        reasoning_tokens: i64,
        cache_write_tokens: i64,
        cache_write_1h_tokens: i64,
        cache_read_tokens: i64,
        reported_cost_usd: f64,
        event_count: i64,
        timing: HourlyTimingSums,
    }

    let mut del_stmt =
        conn.prepare("DELETE FROM usage_hourly_rollups WHERE hour_utc_ms = ?1")?;
    let mut sel_stmt = conn.prepare(
        "SELECT machine_id, agent, model, prompt_tier, reported_cost_usd,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                duration_ms, ttft_ms, streaming_ms
         FROM usage_events
         WHERE occurred_at_ms >= ?1 AND occurred_at_ms < ?2",
    )?;
    let mut ins_stmt = conn.prepare(
        "INSERT INTO usage_hourly_rollups(
           hour_utc_ms, machine_id, agent, model, prompt_tier, has_rep,
           input_tokens, output_tokens, reasoning_tokens,
           cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
           reported_cost_usd, event_count,
           genuine_ttft_sum_ms, genuine_ttft_count,
           buffered_ttft_sum_ms, buffered_ttft_count,
           stream_out_tokens, stream_ms_sum, stream_count,
           whole_out_tokens, whole_ms_sum, whole_count, total_duration_ms
         ) VALUES(
           ?1, ?2, ?3, ?4, ?5, ?6,
           ?7, ?8, ?9,
           ?10, ?11, ?12,
           ?13, ?14,
           ?15, ?16,
           ?17, ?18,
           ?19, ?20, ?21,
           ?22, ?23, ?24, ?25
         )",
    )?;

    for &hour_ms in hours {
        del_stmt.execute(params![hour_ms])?;
        let end_ms = hour_ms.saturating_add(HOUR_MS);
        let mut by_key: HashMap<HourlyKey, HourlyAgg> = HashMap::new();
        let rows = sel_stmt.query_map(params![hour_ms, end_ms], |row| {
            let rep: Option<f64> = row.get(4)?;
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
                rep.unwrap_or(0.0),
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
                row.get::<_, i64>(7)?,
                row.get::<_, i64>(8)?,
                row.get::<_, i64>(9)?,
                row.get::<_, i64>(10)?,
                row.get::<_, i64>(11)?,
                row.get::<_, i64>(12)?,
                row.get::<_, i64>(13)?,
            ))
        })?;
        for item in rows {
            let (mid, ag, model, tier, rep, in_t, out_t, reas_t, cw_t, cw1h_t, cr_t, dur, ttft, strm) =
                item?;
            let has_rep = i64::from(rep > 0.0);
            let k = HourlyKey {
                machine_id: mid,
                agent: ag,
                model,
                prompt_tier: tier,
                has_rep,
            };
            let agg = by_key.entry(k).or_default();
            agg.input_tokens = agg.input_tokens.saturating_add(in_t);
            agg.output_tokens = agg.output_tokens.saturating_add(out_t);
            agg.reasoning_tokens = agg.reasoning_tokens.saturating_add(reas_t);
            agg.cache_write_tokens = agg.cache_write_tokens.saturating_add(cw_t);
            agg.cache_write_1h_tokens = agg.cache_write_1h_tokens.saturating_add(cw1h_t);
            agg.cache_read_tokens = agg.cache_read_tokens.saturating_add(cr_t);
            if rep > 0.0 {
                agg.reported_cost_usd += rep;
            }
            agg.event_count = agg.event_count.saturating_add(1);
            agg.timing.add_call(out_t, reas_t, dur, ttft, strm);
        }

        for (k, agg) in by_key {
            ins_stmt.execute(params![
                hour_ms,
                k.machine_id,
                k.agent,
                k.model,
                k.prompt_tier,
                k.has_rep,
                agg.input_tokens,
                agg.output_tokens,
                agg.reasoning_tokens,
                agg.cache_write_tokens,
                agg.cache_write_1h_tokens,
                agg.cache_read_tokens,
                agg.reported_cost_usd,
                agg.event_count,
                agg.timing.genuine_ttft_sum_ms,
                agg.timing.genuine_ttft_count,
                agg.timing.buffered_ttft_sum_ms,
                agg.timing.buffered_ttft_count,
                agg.timing.stream_out_tokens,
                agg.timing.stream_ms_sum,
                agg.timing.stream_count,
                agg.timing.whole_out_tokens,
                agg.timing.whole_ms_sum,
                agg.timing.whole_count,
                agg.timing.total_duration_ms,
            ])?;
        }
    }
    Ok(())
}

fn delete_rollup_row_tx(
    conn: &Connection,
    fts_enabled: bool,
    kind: i64,
    k: &RollupTargetKey,
) -> Result<(), StoreError> {
    let existing: Option<(i64, String)> = conn
        .query_row(
            "SELECT rowid, search_text FROM session_rollups
             WHERE rollup_kind = ?1 AND machine_id = ?2 AND agent = ?3 AND session_id = ?4",
            params![kind, k.machine_id, k.agent, k.session_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    if let Some((rowid, old_search)) = existing {
        if fts_enabled {
            conn.execute(
                "INSERT INTO session_rollups_fts(session_rollups_fts, rowid, search_text)
                 VALUES('delete', ?1, ?2)",
                params![rowid, old_search],
            )?;
        }
        conn.execute(
            "DELETE FROM session_rollups WHERE rowid = ?1",
            params![rowid],
        )?;
    }
    Ok(())
}

fn lookup_session_meta_conn(
    conn: &Connection,
    machine_id: &str,
    agent: &str,
    session_id: &str,
) -> Result<(String, String, String), StoreError> {
    let mac_name: Option<String> = conn
        .query_row(
            "SELECT machine_name FROM machines WHERE machine_id = ?1",
            params![machine_id],
            |row| row.get(0),
        )
        .optional()?;
    let sp: Option<(String, String, String)> = conn
        .query_row(
            "SELECT machine_name, title, cwd FROM session_projects
             WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
            params![machine_id, agent, session_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()?;
    let ss: Option<(String, String, String)> = conn
        .query_row(
            "SELECT display_name, message, cwd FROM sessions
             WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
            params![machine_id, agent, session_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()?;

    let (sp_mname, sp_title, sp_cwd) = sp.unwrap_or_default();
    let (ss_disp, ss_msg, ss_cwd) = ss.unwrap_or_default();

    let machine_name = mac_name
        .filter(|s| !s.trim().is_empty())
        .or_else(|| (!sp_mname.trim().is_empty()).then_some(sp_mname))
        .unwrap_or_else(|| machine_id.to_owned());

    let cwd = if !sp_cwd.trim().is_empty() {
        sp_cwd
    } else {
        ss_cwd
    };
    let t1 = pick_best_session_title(&sp_title, &ss_msg, &cwd, session_id);
    let title = pick_best_session_title(&t1, &ss_disp, &cwd, session_id);
    Ok((machine_name, title, cwd))
}

fn recompute_one_rollup_tx<F>(
    conn: &Connection,
    fts_enabled: bool,
    lookup: &F,
    kind: i64,
    k: &RollupTargetKey,
) -> Result<(), StoreError>
where
    F: Fn(&str) -> Option<ModelPriceInfo>,
{
    if k.machine_id.is_empty() || k.agent.is_empty() || k.session_id.is_empty() {
        return Ok(());
    }
    let sql = if kind == 0 {
        "SELECT session_id, parent_session_id, model, cwd, occurred_at_ms,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start
         FROM usage_events
         WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3"
    } else {
        "SELECT session_id, parent_session_id, model, cwd, occurred_at_ms,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start
         FROM usage_events
         WHERE machine_id = ?1 AND agent = ?2
           AND (session_id = ?3 OR parent_session_id = ?3)"
    };

    let mut stmt = conn.prepare(sql)?;
    let rows = stmt.query_map(params![k.machine_id, k.agent, k.session_id], |row| {
        let rep: Option<f64> = row.get(11)?;
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, i64>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, i64>(6)?,
            row.get::<_, i64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            rep.unwrap_or(0.0),
            row.get::<_, i64>(12)?,
            row.get::<_, i64>(13)?,
            row.get::<_, i64>(14)?,
            row.get::<_, i64>(15)?,
            row.get::<_, i64>(16)?,
        ))
    })?;

    let mut buckets: HashMap<UsageCostKey, UsageCostBucket> = HashMap::new();
    let mut model_usage: HashMap<String, i64> = HashMap::new();
    let mut sub_ids: HashSet<String> = HashSet::new();
    let mut timing = TimingAggregator::default();
    let mut first_at_ms = i64::MAX;
    let mut last_at_ms = i64::MIN;
    let mut dur_ms_sum = 0_i64;
    let mut turn_sum = 0_i64;
    let mut event_sum = 0_i64;
    let mut parent_sid = String::new();
    let mut ev_cwd = String::new();

    for item in rows {
        let (
            sid,
            psid,
            model,
            cwd,
            at_ms,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cw1h_t,
            cr_t,
            rep,
            tier,
            dur,
            ttft,
            strm,
            is_turn,
        ) = item?;
        // kind=1 仅归并主会话及子代理；若当前 session 本身就是某主会话的子代理，不再单独生成 root 行。
        if kind == 1 && sid == k.session_id && !psid.is_empty() && psid != k.session_id {
            continue;
        }
        event_sum = event_sum.saturating_add(1);
        if at_ms < first_at_ms {
            first_at_ms = at_ms;
        }
        if at_ms > last_at_ms {
            last_at_ms = at_ms;
        }
        if kind == 0 && parent_sid.is_empty() && !psid.is_empty() && psid != k.session_id {
            parent_sid = psid;
        }
        if kind == 1 && !sid.is_empty() && sid != k.session_id {
            sub_ids.insert(sid);
        }
        if ev_cwd.is_empty() && !cwd.trim().is_empty() {
            ev_cwd = cwd;
        }
        let sp = resolve_call_speed(out_t, reas_t, dur, ttft, strm);
        dur_ms_sum = dur_ms_sum.saturating_add(sp.duration_ms);
        if is_turn != 0 {
            turn_sum = turn_sum.saturating_add(1);
        }
        if !model.is_empty() && !is_unknown_usage_model(&model) {
            let real = in_t
                .saturating_add(out_t)
                .saturating_add(cw_t)
                .saturating_add(cr_t);
            let entry = model_usage.entry(model.clone()).or_insert(0);
            *entry = entry.saturating_add(real);
        }
        add_row_to_cost_map(
            &mut buckets,
            &model,
            tier.clamp(0, 2) as u8,
            rep > 0.0,
            rep,
            cw1h_t,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            1,
        );
        timing.add(out_t, reas_t, dur, ttft, strm);
    }
    drop(stmt);

    delete_rollup_row_tx(conn, fts_enabled, kind, k)?;
    if event_sum == 0 {
        return Ok(());
    }

    let mut metrics = finalize_metrics_from_cost_map(lookup, &buckets).unwrap_or_default();
    timing.apply_to(&mut metrics);

    let (machine_name, meta_title, meta_cwd) =
        lookup_session_meta_conn(conn, &k.machine_id, &k.agent, &k.session_id)?;
    let cwd = if !meta_cwd.is_empty() {
        meta_cwd
    } else {
        ev_cwd
    };
    let display_name = fallback_session_title(&meta_title, &cwd, &k.session_id);

    let mut models_ranked: Vec<(String, i64)> = model_usage.into_iter().collect();
    models_ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let primary_model = models_ranked
        .first()
        .map(|(m, _)| m.clone())
        .unwrap_or_default();
    let models_list: Vec<String> = models_ranked.into_iter().map(|(m, _)| m).collect();
    let models_csv = models_list.join(",");
    let models_json = serde_json::to_string(&models_list)?;

    let span_ms = if last_at_ms >= first_at_ms {
        last_at_ms - first_at_ms
    } else {
        0
    };
    let duration_sec = if dur_ms_sum > 0 {
        (dur_ms_sum + 500) / 1_000
    } else {
        span_ms / 1_000
    };
    let turn_count = if turn_sum > 0 { turn_sum } else { event_sum };
    let search_text = format!(
        "{display_name} {cwd} {models_csv} {machine_name} {} {}",
        k.session_id, k.agent
    );
    let tps_mode_str = metrics.tps_mode.map(|m| match m {
        TpsMode::Stream => "stream",
        TpsMode::Whole => "whole",
    });

    conn.execute(
        "INSERT INTO session_rollups(
           rollup_kind, machine_id, machine_name, agent, session_id, parent_session_id,
           display_name, cwd, primary_model, models_csv, models_json, subagent_count,
           first_at_ms, last_at_ms, span_ms, duration_sec, turn_count,
           input_tokens, output_tokens, reasoning_tokens,
           cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
           real_usage, cache_hit_rate, estimated_cost_usd, cache_saved_usd, priced, event_count,
           avg_ttft_ms, p50_ttft_ms, p90_ttft_ms, ttft_count,
           avg_tps, peak_tps, tps_mode, tps_count, total_duration_ms, search_text
         ) VALUES(
           ?1, ?2, ?3, ?4, ?5, ?6,
           ?7, ?8, ?9, ?10, ?11, ?12,
           ?13, ?14, ?15, ?16, ?17,
           ?18, ?19, ?20,
           ?21, ?22, ?23,
           ?24, ?25, ?26, ?27, ?28, ?29,
           ?30, ?31, ?32, ?33,
           ?34, ?35, ?36, ?37, ?38, ?39
         )",
        params![
            kind,
            k.machine_id,
            machine_name,
            k.agent,
            k.session_id,
            parent_sid,
            display_name,
            cwd,
            primary_model,
            models_csv,
            models_json,
            sub_ids.len() as i64,
            first_at_ms,
            last_at_ms,
            span_ms,
            duration_sec,
            turn_count,
            metrics.input_tokens,
            metrics.output_tokens,
            metrics.reasoning_tokens,
            metrics.cache_write_tokens,
            metrics.cache_write_1h_tokens,
            metrics.cache_read_tokens,
            metrics.real_usage,
            metrics.cache_hit_rate,
            metrics.estimated_cost_usd,
            metrics.cache_saved_usd,
            i64::from(metrics.priced),
            metrics.event_count,
            metrics.avg_ttft_ms,
            metrics.p50_ttft_ms,
            metrics.p90_ttft_ms,
            metrics.ttft_count,
            metrics.avg_tps,
            metrics.peak_tps,
            tps_mode_str,
            metrics.tps_count,
            metrics.total_duration_ms,
            search_text,
        ],
    )?;
    if fts_enabled {
        let rowid = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO session_rollups_fts(rowid, search_text) VALUES(?1, ?2)",
            params![rowid, search_text],
        )?;
    }
    Ok(())
}

struct FullRollupAcc {
    buckets: HashMap<UsageCostKey, UsageCostBucket>,
    model_usage: HashMap<String, i64>,
    sub_ids: HashSet<String>,
    timing: TimingAggregator,
    first_at_ms: i64,
    last_at_ms: i64,
    dur_ms_sum: i64,
    turn_sum: i64,
    event_sum: i64,
    parent_sid: String,
    ev_cwd: String,
}

impl Default for FullRollupAcc {
    fn default() -> Self {
        Self {
            buckets: HashMap::new(),
            model_usage: HashMap::new(),
            sub_ids: HashSet::new(),
            timing: TimingAggregator::default(),
            first_at_ms: i64::MAX,
            last_at_ms: i64::MIN,
            dur_ms_sum: 0,
            turn_sum: 0,
            event_sum: 0,
            parent_sid: String::new(),
            ev_cwd: String::new(),
        }
    }
}

struct PreparedRollupRow {
    kind: i64,
    key: RollupTargetKey,
    machine_name: String,
    parent_sid: String,
    display_name: String,
    cwd: String,
    primary_model: String,
    models_csv: String,
    models_json: String,
    subagent_count: i64,
    first_at_ms: i64,
    last_at_ms: i64,
    span_ms: i64,
    duration_sec: i64,
    turn_count: i64,
    metrics: UsageMetrics,
    tps_mode_str: Option<&'static str>,
    search_text: String,
}

impl FullRollupAcc {
    #[expect(
        clippy::too_many_arguments,
        reason = "单次扫描事件聚合需要直接接收原始用量与耗时列，避免额外构造临时结构体"
    )]
    fn add_event(
        &mut self,
        kind: i64,
        sid: &str,
        psid: &str,
        model: &str,
        cwd: &str,
        at_ms: i64,
        in_t: i64,
        out_t: i64,
        reas_t: i64,
        cw_t: i64,
        cw1h_t: i64,
        cr_t: i64,
        rep: f64,
        tier: i64,
        dur: i64,
        ttft: i64,
        strm: i64,
        is_turn: i64,
    ) {
        self.event_sum = self.event_sum.saturating_add(1);
        if at_ms < self.first_at_ms {
            self.first_at_ms = at_ms;
        }
        if at_ms > self.last_at_ms {
            self.last_at_ms = at_ms;
        }
        let is_sub = !psid.is_empty() && psid != sid;
        if kind == 0 && self.parent_sid.is_empty() && is_sub {
            self.parent_sid = psid.to_owned();
        }
        if kind == 1 && is_sub {
            self.sub_ids.insert(sid.to_owned());
        }
        if self.ev_cwd.is_empty() && !cwd.trim().is_empty() {
            self.ev_cwd = cwd.to_owned();
        }
        let sp = resolve_call_speed(out_t, reas_t, dur, ttft, strm);
        self.dur_ms_sum = self.dur_ms_sum.saturating_add(sp.duration_ms);
        if is_turn != 0 {
            self.turn_sum = self.turn_sum.saturating_add(1);
        }
        if !model.is_empty() && !is_unknown_usage_model(model) {
            let real = in_t
                .saturating_add(out_t)
                .saturating_add(cw_t)
                .saturating_add(cr_t);
            let entry = self.model_usage.entry(model.to_owned()).or_insert(0);
            *entry = entry.saturating_add(real);
        }
        add_row_to_cost_map(
            &mut self.buckets,
            model,
            tier.clamp(0, 2) as u8,
            rep > 0.0,
            rep,
            cw1h_t,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            1,
        );
        self.timing.add(out_t, reas_t, dur, ttft, strm);
    }

    fn finalize<F>(
        self,
        kind: i64,
        key: RollupTargetKey,
        lookup: &F,
        machine_names: &HashMap<String, String>,
        proj_meta: &HashMap<RollupTargetKey, (String, String, String)>,
        sess_meta: &HashMap<RollupTargetKey, (String, String, String)>,
    ) -> Result<Option<PreparedRollupRow>, StoreError>
    where
        F: Fn(&str) -> Option<ModelPriceInfo>,
    {
        if self.event_sum == 0 {
            return Ok(None);
        }
        let mut metrics = finalize_metrics_from_cost_map(lookup, &self.buckets).unwrap_or_default();
        self.timing.apply_to(&mut metrics);

        let (sp_mname, sp_title, sp_cwd) = proj_meta
            .get(&key)
            .map(|(m, t, c)| (m.as_str(), t.as_str(), c.as_str()))
            .unwrap_or(("", "", ""));
        let (ss_disp, ss_msg, ss_cwd) = sess_meta
            .get(&key)
            .map(|(d, m, c)| (d.as_str(), m.as_str(), c.as_str()))
            .unwrap_or(("", "", ""));

        let machine_name = machine_names
            .get(&key.machine_id)
            .filter(|s| !s.trim().is_empty())
            .cloned()
            .or_else(|| (!sp_mname.trim().is_empty()).then(|| sp_mname.to_owned()))
            .unwrap_or_else(|| key.machine_id.clone());

        let meta_cwd = if !sp_cwd.trim().is_empty() {
            sp_cwd
        } else {
            ss_cwd
        };
        let cwd = if !meta_cwd.is_empty() {
            meta_cwd.to_owned()
        } else {
            self.ev_cwd
        };
        let t1 = pick_best_session_title(sp_title, ss_msg, &cwd, &key.session_id);
        let meta_title = pick_best_session_title(&t1, ss_disp, &cwd, &key.session_id);
        let display_name = fallback_session_title(&meta_title, &cwd, &key.session_id);

        let mut models_ranked: Vec<(String, i64)> = self.model_usage.into_iter().collect();
        models_ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        let primary_model = models_ranked
            .first()
            .map(|(m, _)| m.clone())
            .unwrap_or_default();
        let models_list: Vec<String> = models_ranked.into_iter().map(|(m, _)| m).collect();
        let models_csv = models_list.join(",");
        let models_json = serde_json::to_string(&models_list)?;

        let span_ms = if self.last_at_ms >= self.first_at_ms {
            self.last_at_ms - self.first_at_ms
        } else {
            0
        };
        let duration_sec = if self.dur_ms_sum > 0 {
            (self.dur_ms_sum + 500) / 1_000
        } else {
            span_ms / 1_000
        };
        let turn_count = if self.turn_sum > 0 {
            self.turn_sum
        } else {
            self.event_sum
        };
        let search_text = format!(
            "{display_name} {cwd} {models_csv} {machine_name} {} {}",
            key.session_id, key.agent
        );
        let tps_mode_str = metrics.tps_mode.map(|m| match m {
            TpsMode::Stream => "stream",
            TpsMode::Whole => "whole",
        });

        Ok(Some(PreparedRollupRow {
            kind,
            key,
            machine_name,
            parent_sid: self.parent_sid,
            display_name,
            cwd,
            primary_model,
            models_csv,
            models_json,
            subagent_count: self.sub_ids.len() as i64,
            first_at_ms: self.first_at_ms,
            last_at_ms: self.last_at_ms,
            span_ms,
            duration_sec,
            turn_count,
            metrics,
            tps_mode_str,
            search_text,
        }))
    }
}

pub(crate) fn recompute_session_rollups_tx<F>(
    conn: &Connection,
    fts_enabled: bool,
    lookup: &F,
    raw_targets: &HashSet<RollupTargetKey>,
    root_targets: &HashSet<RollupTargetKey>,
) -> Result<(), StoreError>
where
    F: Fn(&str) -> Option<ModelPriceInfo>,
{
    for k in raw_targets {
        recompute_one_rollup_tx(conn, fts_enabled, lookup, 0, k)?;
    }
    for k in root_targets {
        recompute_one_rollup_tx(conn, fts_enabled, lookup, 1, k)?;
    }
    Ok(())
}

fn upsert_context_snapshot_tx(
    conn: &Connection,
    machine_id: &str,
    raw: &SessionContextBreakdown,
    now_ms: TimestampMs,
) -> Result<bool, StoreError> {
    let agent = raw.agent.trim().to_ascii_lowercase();
    let sid = raw.session_id.trim();
    if !is_valid_usage_agent(&agent) || sid.is_empty() {
        return Ok(false);
    }
    let mut b = raw.clone();
    b.agent = agent;
    b.session_id = sid.to_owned();
    b.model = b
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    b.context_used = b.context_used.max(0);
    b.context_limit = b.context_limit.max(0);
    b.request_budget = b.request_budget.max(0);
    b.tool_results = b.tool_results.max(0);
    b.assistant_replies = b.assistant_replies.max(0);
    b.subagent_notices = b.subagent_notices.max(0);
    b.system_tools = b.system_tools.max(0);
    b.user_rules = b.user_rules.max(0);
    b.system_prompt = b.system_prompt.max(0);
    b.compaction_summary = b.compaction_summary.max(0);
    b.skills = b.skills.max(0);
    b.mcp_tools = b.mcp_tools.max(0);
    b.user_messages = b.user_messages.max(0);
    b.system_overhead = b.system_overhead.max(0);

    let sum = b.total_bucket_tokens();
    if b.context_used == 0 {
        b.context_used = sum;
    }
    if b.context_used == 0 && sum == 0 {
        return Ok(false);
    }
    if b.updated_at_ms <= 0 {
        b.updated_at_ms = now_ms;
    }

    let existing: Option<(i64, String)> = conn
        .query_row(
            "SELECT updated_at_ms, payload_json FROM session_context_snapshots
             WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
            params![machine_id, b.agent, b.session_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;

    if let Some((old_upd, old_json)) = existing {
        if b.updated_at_ms < old_upd {
            return Ok(false);
        }
        if let Ok(old) = serde_json::from_str::<SessionContextBreakdown>(&old_json) {
            if b.model.is_none() {
                b.model = old.model;
            }
            if b.context_limit == 0 {
                b.context_limit = old.context_limit;
            }
            if b.request_budget == 0 {
                b.request_budget = old.request_budget;
            }
        }
    }

    let source_str = match b.source {
        ContextBreakdownSource::Exact => "exact",
        ContextBreakdownSource::Hybrid => "hybrid",
        ContextBreakdownSource::Estimated => "estimated",
    };
    let payload_json = serde_json::to_string(&b)?;
    let n = conn.execute(
        "INSERT INTO session_context_snapshots(
           machine_id, agent, session_id, source, model, context_used,
           context_limit, request_budget, payload_json, updated_at_ms
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
         ON CONFLICT(machine_id, agent, session_id) DO UPDATE SET
           source = excluded.source,
           model = CASE WHEN excluded.model != '' THEN excluded.model ELSE session_context_snapshots.model END,
           context_used = excluded.context_used,
           context_limit = CASE WHEN excluded.context_limit > 0 THEN excluded.context_limit ELSE session_context_snapshots.context_limit END,
           request_budget = CASE WHEN excluded.request_budget > 0 THEN excluded.request_budget ELSE session_context_snapshots.request_budget END,
           payload_json = excluded.payload_json,
           updated_at_ms = excluded.updated_at_ms",
        params![
            machine_id,
            b.agent,
            b.session_id,
            source_str,
            b.model.as_deref().unwrap_or(""),
            b.context_used,
            b.context_limit,
            b.request_budget,
            payload_json,
            b.updated_at_ms,
        ],
    )?;
    Ok(n > 0)
}

pub(crate) fn append_common_usage_filters(
    where_parts: &mut Vec<&'static str>,
    args: &mut Vec<rusqlite::types::Value>,
    q: &UsageQuery,
) {
    if let Some(mid) = q
        .machine_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        where_parts.push("machine_id = ?");
        args.push(rusqlite::types::Value::Text(mid.to_owned()));
    }
    if let Some(ag) = q
        .agent
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        where_parts.push("agent = ?");
        args.push(rusqlite::types::Value::Text(ag.to_ascii_lowercase()));
    }
    if let Some(model) = q
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        where_parts.push("model = ?");
        args.push(rusqlite::types::Value::Text(model.to_owned()));
    }
}

fn aggregate_cost_buckets_raw(
    conn: &Connection,
    q: &UsageQuery,
) -> Result<HashMap<UsageCostKey, UsageCostBucket>, StoreError> {
    let mut where_parts: Vec<&'static str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if q.from_ms > 0 {
        where_parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(q.from_ms));
    }
    if q.to_ms > 0 {
        where_parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(q.to_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    let sql = format!(
        "SELECT model, prompt_tier,
                CASE WHEN COALESCE(reported_cost_usd, 0) > 0 THEN 1 ELSE 0 END AS has_rep,
                COALESCE(SUM(COALESCE(reported_cost_usd, 0)), 0),
                COALESCE(SUM(cache_write_1h_tokens), 0),
                COALESCE(SUM(input_tokens), 0),
                COALESCE(SUM(output_tokens), 0),
                COALESCE(SUM(reasoning_tokens), 0),
                COALESCE(SUM(cache_write_tokens), 0),
                COALESCE(SUM(cache_read_tokens), 0),
                COALESCE(COUNT(*), 0)
         FROM usage_events{where_clause}
         GROUP BY model, prompt_tier, has_rep"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, f64>(3)?,
            row.get::<_, i64>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, i64>(6)?,
            row.get::<_, i64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
        ))
    })?;
    let mut out = HashMap::new();
    for item in rows {
        let (model, tier, has_rep, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, n) = item?;
        add_row_to_cost_map(
            &mut out,
            &model,
            tier.clamp(0, 2) as u8,
            has_rep == 1,
            rep,
            cw1h,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            n,
        );
    }
    Ok(out)
}

pub(crate) fn aggregate_cost_buckets_fast_with_timing(
    conn: &Connection,
    q: &UsageQuery,
) -> Result<(HashMap<UsageCostKey, UsageCostBucket>, HourlyTimingSums, bool), StoreError> {
    if q.project
        .as_deref()
        .is_some_and(|p| !p.trim().is_empty())
    {
        return aggregate_cost_buckets_project_filtered(conn, q);
    }
    let plan = plan_hourly_window(q.from_ms, q.to_ms);
    if !plan.use_rollup {
        let buckets = aggregate_cost_buckets_raw(conn, q)?;
        return Ok((buckets, HourlyTimingSums::default(), false));
    }

    let mut out: HashMap<UsageCostKey, UsageCostBucket> = HashMap::new();
    let mut timing_total = HourlyTimingSums::default();

    // 1) 中间整点区间查询物化小时表 usage_hourly_rollups
    let mut where_parts: Vec<&'static str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if plan.has_from {
        where_parts.push("hour_utc_ms >= ?");
        args.push(rusqlite::types::Value::Integer(plan.full_start_hour_ms));
    }
    if plan.has_to {
        where_parts.push("hour_utc_ms < ?");
        args.push(rusqlite::types::Value::Integer(plan.full_end_hour_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    let sql = format!(
        "SELECT model, prompt_tier, has_rep,
                COALESCE(SUM(reported_cost_usd), 0), COALESCE(SUM(cache_write_1h_tokens), 0),
                COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0),
                COALESCE(SUM(reasoning_tokens), 0), COALESCE(SUM(cache_write_tokens), 0),
                COALESCE(SUM(cache_read_tokens), 0), COALESCE(SUM(event_count), 0),
                COALESCE(SUM(genuine_ttft_sum_ms), 0), COALESCE(SUM(genuine_ttft_count), 0),
                COALESCE(SUM(buffered_ttft_sum_ms), 0), COALESCE(SUM(buffered_ttft_count), 0),
                COALESCE(SUM(stream_out_tokens), 0), COALESCE(SUM(stream_ms_sum), 0), COALESCE(SUM(stream_count), 0),
                COALESCE(SUM(whole_out_tokens), 0), COALESCE(SUM(whole_ms_sum), 0), COALESCE(SUM(whole_count), 0),
                COALESCE(SUM(total_duration_ms), 0)
         FROM usage_hourly_rollups{where_clause}
         GROUP BY model, prompt_tier, has_rep"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, f64>(3)?,
            row.get::<_, i64>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, i64>(6)?,
            row.get::<_, i64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            HourlyTimingSums {
                genuine_ttft_sum_ms: row.get(11)?,
                genuine_ttft_count: row.get(12)?,
                buffered_ttft_sum_ms: row.get(13)?,
                buffered_ttft_count: row.get(14)?,
                stream_out_tokens: row.get(15)?,
                stream_ms_sum: row.get(16)?,
                stream_count: row.get(17)?,
                whole_out_tokens: row.get(18)?,
                whole_ms_sum: row.get(19)?,
                whole_count: row.get(20)?,
                total_duration_ms: row.get(21)?,
            },
        ))
    })?;
    for item in rows {
        let (model, tier, has_rep, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, n, ts) = item?;
        add_row_to_cost_map(
            &mut out,
            &model,
            tier.clamp(0, 2) as u8,
            has_rep == 1,
            rep,
            cw1h,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            n,
        );
        timing_total.add(ts);
    }
    drop(stmt);

    // 2) 首尾不足整点的边缘小时走索引精准补齐
    let mut scan_edge = |edge_where: Vec<&'static str>, edge_args: Vec<rusqlite::types::Value>| -> Result<(), StoreError> {
        let mut ew = edge_where;
        let mut ea = edge_args;
        append_common_usage_filters(&mut ew, &mut ea, q);
        let esql = format!(
            "SELECT model, prompt_tier, COALESCE(reported_cost_usd, 0), cache_write_1h_tokens,
                    input_tokens, output_tokens, reasoning_tokens,
                    cache_write_tokens, cache_read_tokens,
                    duration_ms, ttft_ms, streaming_ms
             FROM usage_events
             WHERE {}",
            ew.join(" AND ")
        );
        let mut estmt = conn.prepare(&esql)?;
        let erows = estmt.query_map(rusqlite::params_from_iter(ea.iter()), |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, f64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
                row.get::<_, i64>(7)?,
                row.get::<_, i64>(8)?,
                row.get::<_, i64>(9)?,
                row.get::<_, i64>(10)?,
                row.get::<_, i64>(11)?,
            ))
        })?;
        for item in erows {
            let (model, tier, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, dur, ttft, strm) = item?;
            add_row_to_cost_map(
                &mut out,
                &model,
                tier.clamp(0, 2) as u8,
                rep > 0.0,
                rep,
                cw1h,
                in_t,
                out_t,
                reas_t,
                cw_t,
                cr_t,
                1,
            );
            timing_total.add_call(out_t, reas_t, dur, ttft, strm);
        }
        Ok(())
    };

    if plan.has_start_edge {
        scan_edge(
            vec!["occurred_at_ms >= ?", "occurred_at_ms < ?"],
            vec![
                rusqlite::types::Value::Integer(plan.start_edge_from_ms),
                rusqlite::types::Value::Integer(plan.start_edge_lt_ms),
            ],
        )?;
    }
    if plan.has_end_edge {
        scan_edge(
            vec!["occurred_at_ms >= ?", "occurred_at_ms <= ?"],
            vec![
                rusqlite::types::Value::Integer(plan.end_edge_gte_ms),
                rusqlite::types::Value::Integer(plan.end_edge_to_ms),
            ],
        )?;
    }

    Ok((out, timing_total, true))
}

fn aggregate_cost_buckets_project_filtered(
    conn: &Connection,
    q: &UsageQuery,
) -> Result<(HashMap<UsageCostKey, UsageCostBucket>, HourlyTimingSums, bool), StoreError> {
    let target_proj = q.project.as_deref().unwrap_or("").trim();
    let machine_names = load_machine_name_map(conn)?;
    let (proj_meta, live_meta) = load_session_meta_maps(conn)?;

    let mut where_parts: Vec<&'static str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if q.from_ms > 0 {
        where_parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(q.from_ms));
    }
    if q.to_ms > 0 {
        where_parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(q.to_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    let sql = format!(
        "SELECT machine_id, agent, session_id, cwd, model, prompt_tier,
                COALESCE(reported_cost_usd, 0), cache_write_1h_tokens,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_read_tokens,
                duration_ms, ttft_ms, streaming_ms
         FROM usage_events{where_clause}"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, f64>(6)?,
            row.get::<_, i64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            row.get::<_, i64>(11)?,
            row.get::<_, i64>(12)?,
            row.get::<_, i64>(13)?,
            row.get::<_, i64>(14)?,
            row.get::<_, i64>(15)?,
        ))
    })?;
    let mut out = HashMap::new();
    let mut timing = HourlyTimingSums::default();
    for item in rows {
        let (mid, ag, sid, ev_cwd, model, tier, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, dur, ttft, strm) =
            item?;
        let (mname, cwd) =
            resolve_machine_and_cwd(&mid, &ag, &sid, &ev_cwd, &machine_names, &proj_meta, &live_meta);
        let pkey = project_group_key(&mid, &mname, &cwd);
        if pkey != target_proj && cwd != target_proj {
            continue;
        }
        add_row_to_cost_map(
            &mut out,
            &model,
            tier.clamp(0, 2) as u8,
            rep > 0.0,
            rep,
            cw1h,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            1,
        );
        timing.add_call(out_t, reas_t, dur, ttft, strm);
    }
    Ok((out, timing, true))
}

fn enrich_summary_timing(
    conn: &Connection,
    q: &UsageQuery,
    m: &mut UsageMetrics,
    known_timed_samples: i64,
    has_exact_averages: bool,
) -> Result<(), StoreError> {
    let target_proj = q
        .project
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let mut where_parts: Vec<&'static str> =
        vec!["(ttft_ms > 0 OR duration_ms > 0 OR streaming_ms > 0)"];
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if q.from_ms > 0 {
        where_parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(q.from_ms));
    }
    if q.to_ms > 0 {
        where_parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(q.to_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);

    let bounded_quantiles_only =
        has_exact_averages && known_timed_samples > MAX_EXACT_TIMING_SCAN_ROWS;
    let mut agg = TimingAggregator::default();

    if let Some(proj) = target_proj {
        let machine_names = load_machine_name_map(conn)?;
        let (proj_meta, live_meta) = load_session_meta_maps(conn)?;
        let sql = format!(
            "SELECT machine_id, agent, session_id, cwd,
                    output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
             FROM usage_events
             WHERE {}
             ORDER BY occurred_at_ms DESC",
            where_parts.join(" AND ")
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, i64>(6)?,
                row.get::<_, i64>(7)?,
                row.get::<_, i64>(8)?,
            ))
        })?;
        let mut matched = 0_usize;
        for item in rows {
            let (mid, ag, sid, ev_cwd, out_t, reas_t, dur, ttft, strm) = item?;
            let (mname, cwd) = resolve_machine_and_cwd(
                &mid,
                &ag,
                &sid,
                &ev_cwd,
                &machine_names,
                &proj_meta,
                &live_meta,
            );
            let pkey = project_group_key(&mid, &mname, &cwd);
            if pkey != proj && cwd != proj {
                continue;
            }
            agg.add(out_t, reas_t, dur, ttft, strm);
            matched += 1;
            if bounded_quantiles_only && matched >= BOUNDED_TIMING_SAMPLE_LIMIT {
                break;
            }
        }
    } else {
        let mut sql = format!(
            "SELECT output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
             FROM usage_events
             WHERE {}",
            where_parts.join(" AND ")
        );
        if bounded_quantiles_only {
            sql.push_str(&format!(
                " ORDER BY occurred_at_ms DESC LIMIT {BOUNDED_TIMING_SAMPLE_LIMIT}"
            ));
        }
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })?;
        for item in rows {
            let (out_t, reas_t, dur, ttft, strm) = item?;
            agg.add(out_t, reas_t, dur, ttft, strm);
        }
    }

    if bounded_quantiles_only {
        agg.apply_quantiles_and_peak_only(m);
    } else {
        agg.apply_to(m);
    }
    Ok(())
}

#[derive(Debug, Clone, Default)]
pub(crate) struct SessionMetaEntry {
    pub machine_name: String,
    pub cwd: String,
    pub title: String,
    pub parent_session_id: String,
}

pub(crate) type SessionMetaMap = HashMap<RollupTargetKey, SessionMetaEntry>;

pub(crate) fn load_session_meta_maps(
    conn: &Connection,
) -> Result<(SessionMetaMap, SessionMetaMap), StoreError> {
    let mut proj_map = HashMap::new();
    let mut stmt = conn.prepare(
        "SELECT machine_id, agent, session_id, machine_name, cwd, title, parent_session_id
         FROM session_projects",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            RollupTargetKey {
                machine_id: row.get(0)?,
                agent: row.get(1)?,
                session_id: row.get(2)?,
            },
            SessionMetaEntry {
                machine_name: row.get(3)?,
                cwd: row.get(4)?,
                title: row.get(5)?,
                parent_session_id: row.get(6)?,
            },
        ))
    })?;
    for item in rows {
        let (k, v) = item?;
        proj_map.insert(k, v);
    }
    drop(stmt);

    let mut live_map = HashMap::new();
    let mut lstmt = conn.prepare(
        "SELECT s.machine_id, s.agent, s.session_id,
                COALESCE(m.machine_name, ''), s.cwd, s.display_name, s.parent_session_id
         FROM sessions s
         LEFT JOIN machines m ON m.machine_id = s.machine_id",
    )?;
    let lrows = lstmt.query_map([], |row| {
        Ok((
            RollupTargetKey {
                machine_id: row.get(0)?,
                agent: row.get(1)?,
                session_id: row.get(2)?,
            },
            SessionMetaEntry {
                machine_name: row.get(3)?,
                cwd: row.get(4)?,
                title: row.get(5)?,
                parent_session_id: row.get(6)?,
            },
        ))
    })?;
    for item in lrows {
        let (k, v) = item?;
        live_map.insert(k, v);
    }
    Ok((proj_map, live_map))
}

pub(crate) fn resolve_machine_and_cwd(
    mid: &str,
    agent: &str,
    sid: &str,
    ev_cwd: &str,
    machine_names: &HashMap<String, String>,
    proj_meta: &HashMap<RollupTargetKey, SessionMetaEntry>,
    live_meta: &HashMap<RollupTargetKey, SessionMetaEntry>,
) -> (String, String) {
    let rk = RollupTargetKey {
        machine_id: mid.to_owned(),
        agent: agent.to_owned(),
        session_id: sid.to_owned(),
    };
    let sp = proj_meta.get(&rk);
    let ls = live_meta.get(&rk);
    let mname = machine_names
        .get(mid)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| sp.map(|m| &m.machine_name).filter(|s| !s.trim().is_empty()))
        .or_else(|| ls.map(|m| &m.machine_name).filter(|s| !s.trim().is_empty()))
        .cloned()
        .unwrap_or_else(|| {
            if mid.is_empty() {
                String::from("unknown")
            } else {
                mid.to_owned()
            }
        });
    let cwd = if !ev_cwd.trim().is_empty() {
        ev_cwd.trim().to_owned()
    } else if let Some(c) = sp.map(|m| m.cwd.trim()).filter(|c| !c.is_empty()) {
        c.to_owned()
    } else if let Some(c) = ls.map(|m| m.cwd.trim()).filter(|c| !c.is_empty()) {
        c.to_owned()
    } else {
        String::new()
    };
    (mname, cwd)
}

#[expect(
    clippy::too_many_arguments,
    reason = "按多维分组字段拼装 breakdown canonical 分组键"
)]
fn breakdown_group_key(
    group_by: UsageGroupBy,
    occurred_at_ms: TimestampMs,
    tz_off_ms: i64,
    machine_id: &str,
    machine_name: &str,
    agent: &str,
    model: &str,
    cwd: &str,
) -> String {
    fn non_empty(s: &str) -> &str {
        let t = s.trim();
        if t.is_empty() {
            "unknown"
        } else {
            t
        }
    }
    match group_by {
        UsageGroupBy::Day => format_local_day(occurred_at_ms, tz_off_ms),
        UsageGroupBy::Hour => format_local_hour(occurred_at_ms, tz_off_ms),
        UsageGroupBy::Agent => non_empty(agent).to_owned(),
        UsageGroupBy::Model => non_empty(model).to_owned(),
        UsageGroupBy::Machine => non_empty(machine_name).to_owned(),
        UsageGroupBy::Project => project_group_key(machine_id, machine_name, cwd),
        UsageGroupBy::Session => String::new(),
        UsageGroupBy::DayAgent => format!(
            "{}|{}",
            format_local_day(occurred_at_ms, tz_off_ms),
            non_empty(agent)
        ),
        UsageGroupBy::HourAgent => format!(
            "{}|{}",
            format_local_hour(occurred_at_ms, tz_off_ms),
            non_empty(agent)
        ),
        UsageGroupBy::DayModel => format!(
            "{}|{}",
            format_local_day(occurred_at_ms, tz_off_ms),
            non_empty(model)
        ),
        UsageGroupBy::HourModel => format!(
            "{}|{}",
            format_local_hour(occurred_at_ms, tz_off_ms),
            non_empty(model)
        ),
        UsageGroupBy::DayMachine => format!(
            "{}|{}",
            format_local_day(occurred_at_ms, tz_off_ms),
            non_empty(machine_name)
        ),
        UsageGroupBy::HourMachine => format!(
            "{}|{}",
            format_local_hour(occurred_at_ms, tz_off_ms),
            non_empty(machine_name)
        ),
        UsageGroupBy::DayProject => format!(
            "{}|{}",
            format_local_day(occurred_at_ms, tz_off_ms),
            project_group_key(machine_id, machine_name, cwd)
        ),
        UsageGroupBy::HourProject => format!(
            "{}|{}",
            format_local_hour(occurred_at_ms, tz_off_ms),
            project_group_key(machine_id, machine_name, cwd)
        ),
    }
}

fn breakdown_by_session(
    conn: &Connection,
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    q: &UsageQuery,
) -> Result<UsageBreakdownResponse, StoreError> {
    let machine_names = load_machine_name_map(conn)?;
    let (proj_meta, live_meta) = load_session_meta_maps(conn)?;
    let target_proj = q
        .project
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let mut where_parts: Vec<&'static str> = vec!["session_id != ''"];
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if q.from_ms > 0 {
        where_parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(q.from_ms));
    }
    if q.to_ms > 0 {
        where_parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(q.to_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let sql = format!(
        "SELECT machine_id, agent, session_id, parent_session_id, cwd, model,
                prompt_tier, COALESCE(reported_cost_usd, 0),
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                occurred_at_ms, duration_ms, ttft_ms, streaming_ms, is_turn_start
         FROM usage_events
         WHERE {}",
        where_parts.join(" AND ")
    );

    #[derive(Default)]
    struct RootSessAcc {
        machine_id: String,
        machine_name: String,
        agent: String,
        root_sid: String,
        title: String,
        cwd: String,
        first_at_ms: i64,
        last_at_ms: i64,
        dur_ms: i64,
        turns: i64,
        events: i64,
        models: HashSet<String>,
        sub_ids: HashSet<String>,
        buckets: HashMap<UsageCostKey, UsageCostBucket>,
        timing: TimingAggregator,
    }

    let mut by_root: HashMap<RollupTargetKey, RootSessAcc> = HashMap::new();
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, String>(5)?,
            row.get::<_, i64>(6)?,
            row.get::<_, f64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            row.get::<_, i64>(11)?,
            row.get::<_, i64>(12)?,
            row.get::<_, i64>(13)?,
            row.get::<_, i64>(14)?,
            row.get::<_, i64>(15)?,
            row.get::<_, i64>(16)?,
            row.get::<_, i64>(17)?,
            row.get::<_, i64>(18)?,
        ))
    })?;
    for item in rows {
        let (
            mid,
            ag,
            sid,
            mut psid,
            ev_cwd,
            model,
            tier,
            rep,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cw1h_t,
            cr_t,
            at_ms,
            dur,
            ttft,
            strm,
            is_turn,
        ) = item?;
        if psid.is_empty() {
            let rk = RollupTargetKey {
                machine_id: mid.clone(),
                agent: ag.clone(),
                session_id: sid.clone(),
            };
            if let Some(lm) = live_meta.get(&rk) {
                if !lm.parent_session_id.is_empty() && lm.parent_session_id != sid {
                    psid = lm.parent_session_id.clone();
                }
            }
        }
        if psid == sid {
            psid.clear();
        }
        let root_sid = if psid.is_empty() { sid.clone() } else { psid };
        let (mname, cwd) = resolve_machine_and_cwd(
            &mid,
            &ag,
            &root_sid,
            &ev_cwd,
            &machine_names,
            &proj_meta,
            &live_meta,
        );
        if let Some(tp) = target_proj {
            let pkey = project_group_key(&mid, &mname, &cwd);
            if pkey != tp && cwd != tp {
                continue;
            }
        }

        let root_key = RollupTargetKey {
            machine_id: mid.clone(),
            agent: ag.clone(),
            session_id: root_sid.clone(),
        };
        let acc = by_root.entry(root_key.clone()).or_insert_with(|| {
            let title = proj_meta
                .get(&root_key)
                .map(|m| m.title.as_str())
                .filter(|t| !t.is_empty())
                .or_else(|| {
                    live_meta
                        .get(&root_key)
                        .map(|m| m.title.as_str())
                        .filter(|t| !t.is_empty())
                })
                .unwrap_or("");
            RootSessAcc {
                machine_id: mid.clone(),
                machine_name: mname.clone(),
                agent: ag.clone(),
                root_sid: root_sid.clone(),
                title: fallback_session_title(title, &cwd, &root_sid),
                cwd: cwd.clone(),
                first_at_ms: i64::MAX,
                last_at_ms: i64::MIN,
                ..RootSessAcc::default()
            }
        });
        if acc.cwd.is_empty() && !cwd.is_empty() {
            acc.cwd = cwd;
        }
        if at_ms < acc.first_at_ms {
            acc.first_at_ms = at_ms;
        }
        if at_ms > acc.last_at_ms {
            acc.last_at_ms = at_ms;
        }
        let sp = resolve_call_speed(out_t, reas_t, dur, ttft, strm);
        acc.dur_ms = acc.dur_ms.saturating_add(sp.duration_ms);
        if is_turn != 0 {
            acc.turns = acc.turns.saturating_add(1);
        }
        acc.events = acc.events.saturating_add(1);
        if !model.is_empty() && !is_unknown_usage_model(&model) {
            acc.models.insert(model.clone());
        }
        if sid != root_sid {
            acc.sub_ids.insert(sid);
        }
        add_row_to_cost_map(
            &mut acc.buckets,
            &model,
            tier.clamp(0, 2) as u8,
            rep > 0.0,
            rep,
            cw1h_t,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            1,
        );
        acc.timing.add(out_t, reas_t, dur, ttft, strm);
    }

    let mut groups: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>> = HashMap::new();
    let mut meta_by_key: HashMap<String, UsageSessionMeta> = HashMap::new();
    let mut timing_by_key: HashMap<String, TimingAggregator> = HashMap::new();

    for acc in by_root.into_values() {
        let gkey = session_breakdown_key(&acc.machine_name, &acc.agent, &acc.root_sid, &acc.title);
        let mut models: Vec<String> = acc.models.into_iter().collect();
        models.sort();
        let dur_sec = if acc.dur_ms > 0 {
            (acc.dur_ms + 500) / 1_000
        } else if acc.last_at_ms > acc.first_at_ms {
            (acc.last_at_ms - acc.first_at_ms) / 1_000
        } else {
            0
        };
        let turns = if acc.turns > 0 { acc.turns } else { acc.events };
        meta_by_key.insert(
            gkey.clone(),
            UsageSessionMeta {
                machine_id: acc.machine_id,
                machine_name: Some(acc.machine_name),
                agent: acc.agent,
                session_id: acc.root_sid,
                parent_session_id: None,
                title: Some(acc.title),
                cwd: (!acc.cwd.is_empty()).then_some(acc.cwd),
                models,
                first_at_ms: acc.first_at_ms,
                last_at_ms: acc.last_at_ms,
                duration_sec: dur_sec,
                turn_count: turns,
                subagent_count: acc.sub_ids.len() as i64,
            },
        );
        groups.insert(gkey.clone(), acc.buckets);
        timing_by_key.insert(gkey, acc.timing);
    }

    let mut resp = finalize_breakdown_from_cost_map(
        lookup,
        q.from_ms,
        q.to_ms,
        UsageGroupBy::Session,
        &groups,
        Some(&meta_by_key),
    );
    for g in &mut resp.groups {
        if let Some(ta) = timing_by_key.get(&g.key) {
            ta.apply_to(&mut g.metrics);
        }
    }
    Ok(resp)
}

fn breakdown_fast_hourly(
    conn: &Connection,
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    q: &UsageQuery,
) -> Result<Option<UsageBreakdownResponse>, StoreError> {
    let tz_min = clamp_tz_offset_min(q.tz_offset_min);
    if tz_min % 60 != 0 {
        return Ok(None);
    }
    if q.project
        .as_deref()
        .is_some_and(|p| !p.trim().is_empty())
    {
        return Ok(None);
    }
    if matches!(
        q.group_by,
        UsageGroupBy::Project
            | UsageGroupBy::DayProject
            | UsageGroupBy::HourProject
            | UsageGroupBy::Session
    ) {
        return Ok(None);
    }
    let plan = plan_hourly_window(q.from_ms, q.to_ms);
    if !plan.use_rollup {
        return Ok(None);
    }

    let tz_off_ms = i64::from(tz_min) * 60_000;
    let machine_names = load_machine_name_map(conn)?;
    let mut groups: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>> = HashMap::new();
    let mut timings: HashMap<String, HourlyTimingSums> = HashMap::new();

    // 1) 中间整点区间查物化小时表
    let mut where_parts: Vec<&'static str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if plan.has_from {
        where_parts.push("hour_utc_ms >= ?");
        args.push(rusqlite::types::Value::Integer(plan.full_start_hour_ms));
    }
    if plan.has_to {
        where_parts.push("hour_utc_ms < ?");
        args.push(rusqlite::types::Value::Integer(plan.full_end_hour_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    let sql = format!(
        "SELECT hour_utc_ms, machine_id, agent, model, prompt_tier, has_rep,
                reported_cost_usd, cache_write_1h_tokens,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_read_tokens, event_count,
                genuine_ttft_sum_ms, genuine_ttft_count,
                buffered_ttft_sum_ms, buffered_ttft_count,
                stream_out_tokens, stream_ms_sum, stream_count,
                whole_out_tokens, whole_ms_sum, whole_count, total_duration_ms
         FROM usage_hourly_rollups{where_clause}"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, i64>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, f64>(6)?,
            row.get::<_, i64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            row.get::<_, i64>(11)?,
            row.get::<_, i64>(12)?,
            row.get::<_, i64>(13)?,
            HourlyTimingSums {
                genuine_ttft_sum_ms: row.get(14)?,
                genuine_ttft_count: row.get(15)?,
                buffered_ttft_sum_ms: row.get(16)?,
                buffered_ttft_count: row.get(17)?,
                stream_out_tokens: row.get(18)?,
                stream_ms_sum: row.get(19)?,
                stream_count: row.get(20)?,
                whole_out_tokens: row.get(21)?,
                whole_ms_sum: row.get(22)?,
                whole_count: row.get(23)?,
                total_duration_ms: row.get(24)?,
            },
        ))
    })?;
    for item in rows {
        let (hour_ms, mid, ag, model, tier, has_rep, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, n, ts) =
            item?;
        let mname = machine_names
            .get(&mid)
            .map(String::as_str)
            .unwrap_or(&mid);
        let gkey = breakdown_group_key(q.group_by, hour_ms, tz_off_ms, &mid, mname, &ag, &model, "");
        let entry = groups.entry(gkey.clone()).or_default();
        add_row_to_cost_map(
            entry,
            &model,
            tier.clamp(0, 2) as u8,
            has_rep == 1,
            rep,
            cw1h,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            n,
        );
        timings.entry(gkey).or_default().add(ts);
    }
    drop(stmt);

    // 2) 首尾边缘小时查明细
    let mut scan_edge =
        |ew_init: Vec<&'static str>, ea_init: Vec<rusqlite::types::Value>| -> Result<(), StoreError> {
            let mut ew = ew_init;
            let mut ea = ea_init;
            append_common_usage_filters(&mut ew, &mut ea, q);
            let esql = format!(
                "SELECT occurred_at_ms, machine_id, agent, model, prompt_tier,
                        COALESCE(reported_cost_usd, 0), cache_write_1h_tokens,
                        input_tokens, output_tokens, reasoning_tokens,
                        cache_write_tokens, cache_read_tokens,
                        duration_ms, ttft_ms, streaming_ms
                 FROM usage_events
                 WHERE {}",
                ew.join(" AND ")
            );
            let mut estmt = conn.prepare(&esql)?;
            let erows = estmt.query_map(rusqlite::params_from_iter(ea.iter()), |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, i64>(4)?,
                    row.get::<_, f64>(5)?,
                    row.get::<_, i64>(6)?,
                    row.get::<_, i64>(7)?,
                    row.get::<_, i64>(8)?,
                    row.get::<_, i64>(9)?,
                    row.get::<_, i64>(10)?,
                    row.get::<_, i64>(11)?,
                    row.get::<_, i64>(12)?,
                    row.get::<_, i64>(13)?,
                    row.get::<_, i64>(14)?,
                ))
            })?;
            for item in erows {
                let (at_ms, mid, ag, model, tier, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, dur, ttft, strm) =
                    item?;
                let mname = machine_names
                    .get(&mid)
                    .map(String::as_str)
                    .unwrap_or(&mid);
                let gkey = breakdown_group_key(
                    q.group_by,
                    at_ms,
                    tz_off_ms,
                    &mid,
                    mname,
                    &ag,
                    &model,
                    "",
                );
                let entry = groups.entry(gkey.clone()).or_default();
                add_row_to_cost_map(
                    entry,
                    &model,
                    tier.clamp(0, 2) as u8,
                    rep > 0.0,
                    rep,
                    cw1h,
                    in_t,
                    out_t,
                    reas_t,
                    cw_t,
                    cr_t,
                    1,
                );
                timings
                    .entry(gkey)
                    .or_default()
                    .add_call(out_t, reas_t, dur, ttft, strm);
            }
            Ok(())
        };

    if plan.has_start_edge {
        scan_edge(
            vec!["occurred_at_ms >= ?", "occurred_at_ms < ?"],
            vec![
                rusqlite::types::Value::Integer(plan.start_edge_from_ms),
                rusqlite::types::Value::Integer(plan.start_edge_lt_ms),
            ],
        )?;
    }
    if plan.has_end_edge {
        scan_edge(
            vec!["occurred_at_ms >= ?", "occurred_at_ms <= ?"],
            vec![
                rusqlite::types::Value::Integer(plan.end_edge_gte_ms),
                rusqlite::types::Value::Integer(plan.end_edge_to_ms),
            ],
        )?;
    }

    let mut resp = finalize_breakdown_from_cost_map(
        lookup,
        q.from_ms,
        q.to_ms,
        q.group_by,
        &groups,
        None,
    );
    for g in &mut resp.groups {
        if let Some(ts) = timings.get(&g.key) {
            ts.apply_averages_to(&mut g.metrics);
        }
    }
    Ok(Some(resp))
}

fn breakdown_raw(
    conn: &Connection,
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    q: &UsageQuery,
) -> Result<UsageBreakdownResponse, StoreError> {
    let tz_off_ms = i64::from(clamp_tz_offset_min(q.tz_offset_min)) * 60_000;
    let machine_names = load_machine_name_map(conn)?;
    let need_proj_meta = matches!(
        q.group_by,
        UsageGroupBy::Project | UsageGroupBy::DayProject | UsageGroupBy::HourProject
    ) || q
        .project
        .as_deref()
        .is_some_and(|p| !p.trim().is_empty());
    let (proj_meta, live_meta) = if need_proj_meta {
        load_session_meta_maps(conn)?
    } else {
        (HashMap::new(), HashMap::new())
    };
    let target_proj = q
        .project
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let mut where_parts: Vec<&'static str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if q.from_ms > 0 {
        where_parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(q.from_ms));
    }
    if q.to_ms > 0 {
        where_parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(q.to_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    let sql = format!(
        "SELECT occurred_at_ms, machine_id, agent, session_id, cwd, model, prompt_tier,
                COALESCE(reported_cost_usd, 0), cache_write_1h_tokens,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_read_tokens,
                duration_ms, ttft_ms, streaming_ms
         FROM usage_events{where_clause}"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, String>(5)?,
            row.get::<_, i64>(6)?,
            row.get::<_, f64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            row.get::<_, i64>(11)?,
            row.get::<_, i64>(12)?,
            row.get::<_, i64>(13)?,
            row.get::<_, i64>(14)?,
            row.get::<_, i64>(15)?,
            row.get::<_, i64>(16)?,
        ))
    })?;

    let mut groups: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>> = HashMap::new();
    let mut timings: HashMap<String, TimingAggregator> = HashMap::new();

    for item in rows {
        let (at_ms, mid, ag, sid, ev_cwd, model, tier, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, dur, ttft, strm) =
            item?;
        let (mname, cwd) = if need_proj_meta {
            resolve_machine_and_cwd(&mid, &ag, &sid, &ev_cwd, &machine_names, &proj_meta, &live_meta)
        } else {
            let name = machine_names
                .get(&mid)
                .cloned()
                .unwrap_or_else(|| mid.clone());
            (name, ev_cwd)
        };
        if let Some(tp) = target_proj {
            let pkey = project_group_key(&mid, &mname, &cwd);
            if pkey != tp && cwd != tp {
                continue;
            }
        }
        let gkey = breakdown_group_key(
            q.group_by,
            at_ms,
            tz_off_ms,
            &mid,
            &mname,
            &ag,
            &model,
            &cwd,
        );
        let entry = groups.entry(gkey.clone()).or_default();
        add_row_to_cost_map(
            entry,
            &model,
            tier.clamp(0, 2) as u8,
            rep > 0.0,
            rep,
            cw1h,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cr_t,
            1,
        );
        timings
            .entry(gkey)
            .or_default()
            .add(out_t, reas_t, dur, ttft, strm);
    }

    let mut resp = finalize_breakdown_from_cost_map(
        lookup,
        q.from_ms,
        q.to_ms,
        q.group_by,
        &groups,
        None,
    );
    for g in &mut resp.groups {
        if let Some(ta) = timings.get(&g.key) {
            ta.apply_to(&mut g.metrics);
        }
    }
    Ok(resp)
}

fn parse_bucket_start_ms(bucket: &str, tz_off_ms: i64) -> TimestampMs {
    if let Ok(dt) = NaiveDateTime::parse_from_str(bucket, "%Y-%m-%dT%H") {
        return dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms);
    }
    if let Ok(dt) = NaiveDateTime::parse_from_str(bucket, "%Y-%m-%d %H:%M") {
        return dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms);
    }
    if let Ok(d) = NaiveDate::parse_from_str(bucket, "%Y-%m-%d") {
        if let Some(dt) = d.and_hms_opt(0, 0, 0) {
            return dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms);
        }
    }
    0
}

fn resolve_period_bounds(
    period: UsagePeriod,
    from_opt: Option<TimestampMs>,
    to_opt: Option<TimestampMs>,
    tz_off_ms: i64,
) -> (TimestampMs, TimestampMs) {
    let now_ms = now_timestamp_ms();
    if let (Some(f), Some(t)) = (from_opt.filter(|&v| v > 0), to_opt.filter(|&v| v > 0)) {
        return (f, t);
    }
    let to_ms = to_opt.filter(|&v| v > 0).unwrap_or(now_ms);
    if let Some(f) = from_opt.filter(|&v| v > 0) {
        return (f, to_ms);
    }
    let local_now = Utc
        .timestamp_millis_opt(to_ms.saturating_add(tz_off_ms))
        .single()
        .unwrap_or(chrono::DateTime::UNIX_EPOCH);
    let today_start_utc = local_now
        .date_naive()
        .and_hms_opt(0, 0, 0)
        .map_or(0, |dt| dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms));

    match period {
        UsagePeriod::Today => (today_start_utc, to_ms),
        UsagePeriod::Days7 | UsagePeriod::Custom => (today_start_utc.saturating_sub(6 * DAY_MS), to_ms),
        UsagePeriod::Days30 => (today_start_utc.saturating_sub(29 * DAY_MS), to_ms),
        UsagePeriod::Weeks24 => (
            today_start_utc.saturating_sub(((HEATMAP_WEEKS * 7) as i64 - 1) * DAY_MS),
            to_ms,
        ),
        UsagePeriod::All => (0, to_ms),
    }
}

fn groups_to_trend_points(
    groups: Vec<UsageBreakdownGroup>,
    tz_off_ms: i64,
) -> Vec<UsageTrendPoint> {
    groups
        .into_iter()
        .map(|g| {
            let (bucket, dim) = match g.key.split_once('|') {
                Some((b, d)) => (b.to_owned(), Some(d.to_owned())),
                None => (g.key, None),
            };
            let bucket_start_ms = parse_bucket_start_ms(&bucket, tz_off_ms);
            UsageTrendPoint {
                bucket,
                bucket_start_ms,
                dimension_key: dim,
                metrics: g.metrics,
            }
        })
        .collect()
}

fn encode_usage_event_cursor(occurred_at_ms: TimestampMs, dedupe_key: &str) -> String {
    URL_SAFE_NO_PAD.encode(format!("{occurred_at_ms}\n{dedupe_key}").as_bytes())
}

fn decode_usage_event_cursor(raw: &str) -> Result<(TimestampMs, String), StoreError> {
    let trimmed = raw.trim();
    let decoded = URL_SAFE_NO_PAD
        .decode(trimmed)
        .map_err(|_| StoreError::InvalidInput(String::from("invalid usage events cursor")))?;
    let text = String::from_utf8(decoded)
        .map_err(|_| StoreError::InvalidInput(String::from("invalid usage events cursor")))?;
    let (ts_str, dk) = text
        .split_once('\n')
        .ok_or_else(|| StoreError::InvalidInput(String::from("invalid usage events cursor")))?;
    let ts_ms = ts_str
        .trim()
        .parse::<i64>()
        .map_err(|_| StoreError::InvalidInput(String::from("invalid usage events cursor")))?;
    let key = dk.trim();
    if ts_ms <= 0 || key.is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "invalid usage events cursor",
        )));
    }
    Ok((ts_ms, key.to_owned()))
}

fn escape_like_pattern(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if matches!(ch, '\\' | '%' | '_') {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

impl SessionStore for SqliteStore {
    fn list_sessions(&self, machine_id: &str) -> Result<Vec<Session>, StoreError> {
        list_sessions_impl(self, machine_id)
    }

    fn list_history(&self, query: &HistoryQuery) -> Result<HistoryListResponse, StoreError> {
        list_history_impl(self, query)
    }

    fn list_history_entries(&self, limit: usize) -> Result<Vec<HistoryEntry>, StoreError> {
        let resp = list_history_impl(
            self,
            &HistoryQuery {
                limit: Some(limit),
                ..HistoryQuery::default()
            },
        )?;
        Ok(resp.items)
    }

    fn list_session_history(
        &self,
        query: &SessionHistoryQuery,
    ) -> Result<SessionHistoryResponse, StoreError> {
        let limit = query.limit.filter(|&l| l > 0).unwrap_or(30).min(100);
        let offset = query.offset.unwrap_or_else(|| {
            query
                .cursor
                .as_deref()
                .and_then(|c| c.trim().parse::<usize>().ok())
                .unwrap_or(0)
        });
        let kind: i64 = i64::from(query.rollup_subagents);

        let mut where_parts: Vec<&str> = vec!["r.rollup_kind = ?"];
        let mut args: Vec<rusqlite::types::Value> = vec![rusqlite::types::Value::Integer(kind)];

        if let Some(mid) = query
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            where_parts.push("r.machine_id = ?");
            args.push(rusqlite::types::Value::Text(mid.to_owned()));
        }
        if let Some(ag) = query
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            where_parts.push("r.agent = ?");
            args.push(rusqlite::types::Value::Text(ag.to_ascii_lowercase()));
        }
        if let Some(from_ms) = query.from_ms.filter(|&v| v > 0) {
            where_parts.push("r.last_at_ms >= ?");
            args.push(rusqlite::types::Value::Integer(from_ms));
        }
        if let Some(to_ms) = query.to_ms.filter(|&v| v > 0) {
            where_parts.push("r.first_at_ms <= ?");
            args.push(rusqlite::types::Value::Integer(to_ms));
        }
        if let Some(kw) = query
            .query
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if self.fts_enabled() && kw.chars().count() >= 3 {
                // FTS5 trigram 要求至少 3 个字符；双引号包裹短语并转义内部引号防止语法注入。
                let phrase = format!("\"{}\"", kw.replace('"', "\"\""));
                where_parts.push(
                    "r.rowid IN (SELECT rowid FROM session_rollups_fts WHERE search_text MATCH ?)",
                );
                args.push(rusqlite::types::Value::Text(phrase));
            } else {
                let pat = format!("%{}%", escape_like_pattern(&kw.to_ascii_lowercase()));
                where_parts.push("LOWER(r.search_text) LIKE ? ESCAPE '\\'");
                args.push(rusqlite::types::Value::Text(pat));
            }
        }

        let clause = format!(" WHERE {}", where_parts.join(" AND "));
        let conn = self.borrow_reader()?;
        let total: i64 = conn.query_row(
            &format!("SELECT COUNT(*) FROM session_rollups r{clause}"),
            rusqlite::params_from_iter(args.iter()),
            |row| row.get(0),
        )?;

        let order_by = match query.sort {
            SessionHistorySort::LastAt => "r.last_at_ms DESC, r.session_id ASC",
            SessionHistorySort::RealUsage => "r.real_usage DESC, r.last_at_ms DESC",
            SessionHistorySort::Cost => {
                "COALESCE(r.estimated_cost_usd, -1) DESC, r.real_usage DESC"
            }
            SessionHistorySort::Duration => "r.duration_sec DESC, r.last_at_ms DESC",
            SessionHistorySort::Tps => {
                "(r.avg_tps IS NULL) ASC, r.avg_tps DESC, r.last_at_ms DESC"
            }
        };

        let mut page_args = args;
        page_args.push(rusqlite::types::Value::Integer(limit as i64));
        page_args.push(rusqlite::types::Value::Integer(offset as i64));

        let sql = format!(
            "SELECT r.machine_id, COALESCE(NULLIF(m.machine_name, ''), NULLIF(r.machine_name, ''), r.machine_id),
                    r.agent, r.session_id, r.parent_session_id, r.display_name, r.cwd, r.models_json,
                    r.first_at_ms, r.last_at_ms, r.duration_sec, r.turn_count, r.subagent_count,
                    r.input_tokens, r.output_tokens, r.reasoning_tokens,
                    r.cache_write_tokens, r.cache_write_1h_tokens, r.cache_read_tokens,
                    r.real_usage, r.cache_hit_rate, r.estimated_cost_usd, r.cache_saved_usd,
                    r.priced, r.event_count, r.avg_ttft_ms, r.p50_ttft_ms, r.p90_ttft_ms,
                    r.ttft_count, r.avg_tps, r.peak_tps, r.tps_mode, r.tps_count, r.total_duration_ms
             FROM session_rollups r
             LEFT JOIN machines m ON m.machine_id = r.machine_id{clause}
             ORDER BY {order_by}
             LIMIT ? OFFSET ?"
        );

        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(page_args.iter()), |row| {
            let parent_sid: String = row.get(4)?;
            let cwd: String = row.get(6)?;
            let models_json: String = row.get(7)?;
            let models: Vec<String> = serde_json::from_str(&models_json).unwrap_or_default();
            let priced: i64 = row.get(23)?;
            let tps_mode_str: Option<String> = row.get(31)?;
            let tps_mode = match tps_mode_str.as_deref() {
                Some("stream") => Some(TpsMode::Stream),
                Some("whole") => Some(TpsMode::Whole),
                _ => None,
            };
            let saved: Option<f64> = row.get(22)?;
            Ok(SessionHistoryItem {
                machine_id: row.get(0)?,
                machine_name: row.get(1)?,
                agent: row.get(2)?,
                session_id: row.get(3)?,
                parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
                title: row.get(5)?,
                cwd: (!cwd.is_empty()).then_some(cwd),
                models,
                first_at_ms: row.get(8)?,
                last_at_ms: row.get(9)?,
                duration_sec: row.get(10)?,
                turn_count: row.get(11)?,
                subagent_count: row.get(12)?,
                metrics: UsageMetrics {
                    input_tokens: row.get(13)?,
                    output_tokens: row.get(14)?,
                    reasoning_tokens: row.get(15)?,
                    cache_write_tokens: row.get(16)?,
                    cache_write_1h_tokens: row.get(17)?,
                    cache_read_tokens: row.get(18)?,
                    real_usage: row.get(19)?,
                    cache_hit_rate: row.get(20)?,
                    estimated_cost_usd: row.get(21)?,
                    cache_saved_usd: saved.filter(|&v| v > 0.0),
                    event_count: row.get(24)?,
                    priced: priced == 1,
                    avg_ttft_ms: row.get(25)?,
                    p50_ttft_ms: row.get(26)?,
                    p90_ttft_ms: row.get(27)?,
                    ttft_count: row.get(28)?,
                    avg_tps: row.get(29)?,
                    peak_tps: row.get(30)?,
                    tps_mode,
                    tps_count: row.get(32)?,
                    total_duration_ms: row.get(33)?,
                },
            })
        })?;
        let mut items = Vec::with_capacity(limit);
        for item in rows {
            items.push(item?);
        }
        let total_usize = total.max(0) as usize;
        let has_more = offset.saturating_add(items.len()) < total_usize;
        let next_cursor = has_more.then(|| offset.saturating_add(items.len()).to_string());

        Ok(SessionHistoryResponse {
            items,
            total: total_usize,
            limit,
            offset,
            has_more,
            next_cursor,
        })
    }

    fn rebuild_session_rollups(&self) -> Result<(), StoreError> {
        let prices_snapshot = self.price_cache_snapshot();
        let mut price_map = crate::pricing::PriceCache::new();
        price_map.load_all(prices_snapshot);
        let fts_enabled = self.fts_enabled();

        // 在读连接上单次顺序扫描原始事件与元数据，避免在写锁内对大表做数千次带 OR 的查询。
        let (raw_map, root_map, machine_names, proj_meta, sess_meta) = {
            let reader = self.borrow_reader()?;
            let machine_names = load_machine_name_map(&reader)?;

            let mut proj_meta: HashMap<RollupTargetKey, (String, String, String)> = HashMap::new();
            {
                let mut stmt = reader.prepare(
                    "SELECT machine_id, agent, session_id, machine_name, title, cwd
                     FROM session_projects",
                )?;
                let rows = stmt.query_map([], |row| {
                    Ok((
                        RollupTargetKey {
                            machine_id: row.get(0)?,
                            agent: row.get(1)?,
                            session_id: row.get(2)?,
                        },
                        (row.get(3)?, row.get(4)?, row.get(5)?),
                    ))
                })?;
                for item in rows {
                    let (k, v) = item?;
                    proj_meta.insert(k, v);
                }
            }

            let mut sess_meta: HashMap<RollupTargetKey, (String, String, String)> = HashMap::new();
            {
                let mut stmt = reader.prepare(
                    "SELECT machine_id, agent, session_id, display_name, message, cwd
                     FROM sessions",
                )?;
                let rows = stmt.query_map([], |row| {
                    Ok((
                        RollupTargetKey {
                            machine_id: row.get(0)?,
                            agent: row.get(1)?,
                            session_id: row.get(2)?,
                        },
                        (row.get(3)?, row.get(4)?, row.get(5)?),
                    ))
                })?;
                for item in rows {
                    let (k, v) = item?;
                    sess_meta.insert(k, v);
                }
            }

            let mut raw_map: HashMap<RollupTargetKey, FullRollupAcc> = HashMap::new();
            let mut root_map: HashMap<RollupTargetKey, FullRollupAcc> = HashMap::new();
            {
                let mut stmt = reader.prepare(
                    "SELECT machine_id, agent, session_id, parent_session_id, model, cwd,
                            occurred_at_ms, input_tokens, output_tokens, reasoning_tokens,
                            cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                            reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms,
                            is_turn_start
                     FROM usage_events
                     WHERE session_id != ''",
                )?;
                let rows = stmt.query_map([], |row| {
                    let rep: Option<f64> = row.get(13)?;
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, String>(4)?,
                        row.get::<_, String>(5)?,
                        row.get::<_, i64>(6)?,
                        row.get::<_, i64>(7)?,
                        row.get::<_, i64>(8)?,
                        row.get::<_, i64>(9)?,
                        row.get::<_, i64>(10)?,
                        row.get::<_, i64>(11)?,
                        row.get::<_, i64>(12)?,
                        rep.unwrap_or(0.0),
                        row.get::<_, i64>(14)?,
                        row.get::<_, i64>(15)?,
                        row.get::<_, i64>(16)?,
                        row.get::<_, i64>(17)?,
                        row.get::<_, i64>(18)?,
                    ))
                })?;

                for item in rows {
                    let (
                        mid,
                        ag,
                        sid,
                        psid,
                        model,
                        cwd,
                        at_ms,
                        in_t,
                        out_t,
                        reas_t,
                        cw_t,
                        cw1h_t,
                        cr_t,
                        rep,
                        tier,
                        dur,
                        ttft,
                        strm,
                        is_turn,
                    ) = item?;
                    if mid.is_empty() || ag.is_empty() || sid.is_empty() {
                        continue;
                    }
                    let is_subagent = !psid.is_empty() && psid != sid;

                    let raw_key = RollupTargetKey {
                        machine_id: mid.clone(),
                        agent: ag.clone(),
                        session_id: sid.clone(),
                    };
                    raw_map.entry(raw_key).or_default().add_event(
                        0,
                        &sid,
                        &psid,
                        &model,
                        &cwd,
                        at_ms,
                        in_t,
                        out_t,
                        reas_t,
                        cw_t,
                        cw1h_t,
                        cr_t,
                        rep,
                        tier,
                        dur,
                        ttft,
                        strm,
                        is_turn,
                    );

                    let root_sid = if is_subagent { psid.clone() } else { sid.clone() };
                    let root_key = RollupTargetKey {
                        machine_id: mid,
                        agent: ag,
                        session_id: root_sid,
                    };
                    root_map.entry(root_key).or_default().add_event(
                        1,
                        &sid,
                        &psid,
                        &model,
                        &cwd,
                        at_ms,
                        in_t,
                        out_t,
                        reas_t,
                        cw_t,
                        cw1h_t,
                        cr_t,
                        rep,
                        tier,
                        dur,
                        ttft,
                        strm,
                        is_turn,
                    );
                }
            }

            (raw_map, root_map, machine_names, proj_meta, sess_meta)
        };

        let lookup = |m: &str| price_map.lookup(m);
        let mut prepared = Vec::with_capacity(raw_map.len() + root_map.len());
        for (k, acc) in raw_map {
            if let Some(row) =
                acc.finalize(0, k, &lookup, &machine_names, &proj_meta, &sess_meta)?
            {
                prepared.push(row);
            }
        }
        for (k, acc) in root_map {
            if let Some(row) =
                acc.finalize(1, k, &lookup, &machine_names, &proj_meta, &sess_meta)?
            {
                prepared.push(row);
            }
        }

        // 写事务仅做整表替换与 FTS 重建，将写锁占用缩短至毫秒级。
        self.with_immediate_tx(|tx| {
            tx.execute("DELETE FROM session_rollups", [])?;
            if fts_enabled {
                tx.execute(
                    "INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('delete-all')",
                    [],
                )?;
            }
            {
                let mut stmt = tx.prepare_cached(
                    "INSERT INTO session_rollups(
                       rollup_kind, machine_id, machine_name, agent, session_id, parent_session_id,
                       display_name, cwd, primary_model, models_csv, models_json, subagent_count,
                       first_at_ms, last_at_ms, span_ms, duration_sec, turn_count,
                       input_tokens, output_tokens, reasoning_tokens,
                       cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                       real_usage, cache_hit_rate, estimated_cost_usd, cache_saved_usd, priced, event_count,
                       avg_ttft_ms, p50_ttft_ms, p90_ttft_ms, ttft_count,
                       avg_tps, peak_tps, tps_mode, tps_count, total_duration_ms, search_text
                     ) VALUES(
                       ?1, ?2, ?3, ?4, ?5, ?6,
                       ?7, ?8, ?9, ?10, ?11, ?12,
                       ?13, ?14, ?15, ?16, ?17,
                       ?18, ?19, ?20,
                       ?21, ?22, ?23,
                       ?24, ?25, ?26, ?27, ?28, ?29,
                       ?30, ?31, ?32, ?33,
                       ?34, ?35, ?36, ?37, ?38, ?39
                     )",
                )?;
                for r in &prepared {
                    stmt.execute(params![
                        r.kind,
                        r.key.machine_id,
                        r.machine_name,
                        r.key.agent,
                        r.key.session_id,
                        r.parent_sid,
                        r.display_name,
                        r.cwd,
                        r.primary_model,
                        r.models_csv,
                        r.models_json,
                        r.subagent_count,
                        r.first_at_ms,
                        r.last_at_ms,
                        r.span_ms,
                        r.duration_sec,
                        r.turn_count,
                        r.metrics.input_tokens,
                        r.metrics.output_tokens,
                        r.metrics.reasoning_tokens,
                        r.metrics.cache_write_tokens,
                        r.metrics.cache_write_1h_tokens,
                        r.metrics.cache_read_tokens,
                        r.metrics.real_usage,
                        r.metrics.cache_hit_rate,
                        r.metrics.estimated_cost_usd,
                        r.metrics.cache_saved_usd,
                        i64::from(r.metrics.priced),
                        r.metrics.event_count,
                        r.metrics.avg_ttft_ms,
                        r.metrics.p50_ttft_ms,
                        r.metrics.p90_ttft_ms,
                        r.metrics.ttft_count,
                        r.metrics.avg_tps,
                        r.metrics.peak_tps,
                        r.tps_mode_str,
                        r.metrics.tps_count,
                        r.metrics.total_duration_ms,
                        r.search_text,
                    ])?;
                }
            }
            if fts_enabled {
                tx.execute(
                    "INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('rebuild')",
                    [],
                )?;
            }
            Ok(())
        })
    }
}

impl UsageStore for SqliteStore {
    fn apply_usage_report(
        &self,
        req: &UsageReportRequest,
    ) -> Result<UsageReportResponse, StoreError> {
        let mid = req.machine_id.trim();
        if mid.is_empty() {
            return Ok(UsageReportResponse {
                ok: true,
                accepted: 0,
                duplicates: 0,
            });
        }
        let now_ms = if req.reported_at_ms > 0 {
            req.reported_at_ms
        } else {
            now_timestamp_ms()
        };
        let req_mname = req.machine_name.trim();
        let fallback_name = if req_mname.is_empty() { mid } else { req_mname };

        let prices_snapshot = self.price_cache_snapshot();
        let mut price_map = crate::pricing::PriceCache::new();
        price_map.load_all(prices_snapshot);
        let fts_enabled = self.fts_enabled();

        let (accepted, duplicates) = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO machines(
                   machine_id, machine_name, name_locked, platform, arch, version, binary_sha256, online, last_seen_at_ms
                 ) VALUES(?1, ?2, 0, ?3, '', '', '', 1, ?4)
                 ON CONFLICT(machine_id) DO UPDATE SET
                   machine_name = CASE
                     WHEN machines.name_locked = 1 THEN machines.machine_name
                     WHEN excluded.machine_name != '' THEN excluded.machine_name
                     ELSE machines.machine_name
                   END,
                   platform = CASE WHEN excluded.platform != '' THEN excluded.platform ELSE machines.platform END,
                   online = 1,
                   last_seen_at_ms = excluded.last_seen_at_ms",
                params![mid, fallback_name, req.platform.trim(), now_ms],
            )?;

            let effective_name: String = tx
                .query_row(
                    "SELECT machine_name FROM machines WHERE machine_id = ?1",
                    params![mid],
                    |row| row.get(0),
                )
                .unwrap_or_else(|_| fallback_name.to_owned());

            let mut accepted = 0_usize;
            let mut duplicates = 0_usize;
            let mut seen_proj: HashSet<(String, String)> = HashSet::new();
            let mut touched_hours: HashSet<i64> = HashSet::new();
            let mut touched_raw: HashSet<RollupTargetKey> = HashSet::new();
            let mut touched_root: HashSet<RollupTargetKey> = HashSet::new();

            for raw in &req.events {
                let Some(e) = sanitize_usage_event(mid, raw) else {
                    continue;
                };
                let sid = e.session_id.as_deref().unwrap_or("");
                let psid = e.parent_session_id.as_deref().unwrap_or("");
                let cwd = e.cwd.as_deref().unwrap_or("");
                let title = e.session_title.as_deref().unwrap_or("");

                if !sid.is_empty()
                    && (!cwd.is_empty() || !title.is_empty() || !psid.is_empty())
                    && seen_proj.insert((e.agent.clone(), sid.to_owned()))
                    && upsert_session_project_tx(
                        tx,
                        mid,
                        &e.agent,
                        sid,
                        &effective_name,
                        cwd,
                        title,
                        psid,
                        now_ms,
                    )?
                {
                    touched_raw.insert(RollupTargetKey {
                        machine_id: mid.to_owned(),
                        agent: e.agent.clone(),
                        session_id: sid.to_owned(),
                    });
                    let root = if !psid.is_empty() { psid } else { sid };
                    touched_root.insert(RollupTargetKey {
                        machine_id: mid.to_owned(),
                        agent: e.agent.clone(),
                        session_id: root.to_owned(),
                    });
                }

                let tier = i64::from(prompt_context_tier(
                    e.input_tokens,
                    e.cache_read_tokens,
                    e.cache_write_tokens,
                ));
                let model = e.model.as_deref().unwrap_or("unknown");
                let resp_model = e.response_model.as_deref().unwrap_or("");
                let thinking_level = e.thinking_level.as_deref().unwrap_or("");
                let acc_key = e.account_key.as_deref().unwrap_or("");
                let n = tx.execute(
                    "INSERT OR IGNORE INTO usage_events(
                       dedupe_key, machine_id, agent, account_key, model, response_model, thinking_level,
                       session_id, parent_session_id, cwd, occurred_at_ms,
                       input_tokens, output_tokens, reasoning_tokens,
                       cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                       reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start
                     ) VALUES(
                       ?1, ?2, ?3, ?4, ?5, ?6, ?7,
                       ?8, ?9, ?10, ?11,
                       ?12, ?13, ?14,
                       ?15, ?16, ?17,
                       ?18, ?19, ?20, ?21, ?22, ?23
                     )",
                    params![
                        e.dedupe_key,
                        mid,
                        e.agent,
                        acc_key,
                        model,
                        resp_model,
                        thinking_level,
                        sid,
                        psid,
                        cwd,
                        e.occurred_at_ms,
                        e.input_tokens,
                        e.output_tokens,
                        e.reasoning_tokens,
                        e.cache_write_tokens,
                        e.cache_write_1h_tokens,
                        e.cache_read_tokens,
                        e.reported_cost_usd,
                        tier,
                        e.duration_ms,
                        e.ttft_ms,
                        e.streaming_ms,
                        i64::from(e.is_turn_start),
                    ],
                )?;

                let mut changed_row = n > 0;
                if !changed_row {
                    // 重复 dedupe_key 绝不修改五维词元数，仅在元数据或计时补全时做自洽升级回填。
                    struct ExistingUsageEventRow {
                        old_model: String,
                        old_resp: String,
                        old_thinking: String,
                        old_parent: String,
                        old_acc: String,
                        old_cwd: String,
                        old_rep: Option<f64>,
                        old_dur: i64,
                        old_ttft: i64,
                        old_stream: i64,
                        old_occ_ms: i64,
                    }
                    let existing: Option<ExistingUsageEventRow> = tx
                        .query_row(
                            "SELECT model, response_model, thinking_level, parent_session_id, account_key, cwd,
                                    reported_cost_usd, duration_ms, ttft_ms, streaming_ms, occurred_at_ms
                             FROM usage_events WHERE dedupe_key = ?1",
                            params![e.dedupe_key],
                            |row| {
                                Ok(ExistingUsageEventRow {
                                    old_model: row.get(0)?,
                                    old_resp: row.get(1)?,
                                    old_thinking: row.get(2)?,
                                    old_parent: row.get(3)?,
                                    old_acc: row.get(4)?,
                                    old_cwd: row.get(5)?,
                                    old_rep: row.get(6)?,
                                    old_dur: row.get(7)?,
                                    old_ttft: row.get(8)?,
                                    old_stream: row.get(9)?,
                                    old_occ_ms: row.get(10)?,
                                })
                            },
                        )
                        .optional()?;

                    if let Some(ExistingUsageEventRow {
                        old_model,
                        old_resp,
                        old_thinking,
                        old_parent,
                        old_acc,
                        old_cwd,
                        old_rep,
                        old_dur,
                        old_ttft,
                        old_stream,
                        old_occ_ms,
                    }) = existing
                    {
                        let next_model = if is_unknown_usage_model(&old_model)
                            && !is_unknown_usage_model(model)
                        {
                            model
                        } else {
                            &old_model
                        };
                        let next_resp = if !resp_model.is_empty() && old_resp != resp_model {
                            resp_model
                        } else {
                            &old_resp
                        };
                        let next_thinking = if old_thinking.is_empty() && !thinking_level.is_empty()
                        {
                            thinking_level
                        } else {
                            &old_thinking
                        };
                        let next_parent = if old_parent.is_empty() && !psid.is_empty() {
                            psid
                        } else {
                            &old_parent
                        };
                        let next_acc = if old_acc.is_empty() && !acc_key.is_empty() {
                            acc_key
                        } else {
                            &old_acc
                        };
                        let next_cwd = if old_cwd.is_empty() && !cwd.is_empty() {
                            cwd
                        } else {
                            &old_cwd
                        };
                        let old_rep_val = old_rep.unwrap_or(0.0);
                        let inc_rep_val = e.reported_cost_usd.unwrap_or(0.0);
                        let next_rep = if old_rep_val <= 0.0 && inc_rep_val > 0.0 {
                            Some(inc_rep_val)
                        } else {
                            old_rep
                        };
                        let (next_dur, next_ttft, next_stream, timing_changed) =
                            merge_timing_triple(
                                old_dur,
                                old_ttft,
                                old_stream,
                                e.duration_ms,
                                e.ttft_ms,
                                e.streaming_ms,
                            );
                        let meta_changed = next_model != old_model
                            || next_resp != old_resp
                            || next_thinking != old_thinking
                            || next_parent != old_parent
                            || next_acc != old_acc
                            || next_cwd != old_cwd
                            || (next_rep.unwrap_or(0.0) - old_rep_val).abs() > 1e-12;

                        if meta_changed || timing_changed {
                            let updated = tx.execute(
                                "UPDATE usage_events
                                 SET model = ?1, response_model = ?2, thinking_level = ?3, parent_session_id = ?4,
                                     account_key = ?5, cwd = ?6, reported_cost_usd = ?7,
                                     duration_ms = ?8, ttft_ms = ?9, streaming_ms = ?10
                                 WHERE dedupe_key = ?11",
                                params![
                                    next_model,
                                    next_resp,
                                    next_thinking,
                                    next_parent,
                                    next_acc,
                                    next_cwd,
                                    next_rep,
                                    next_dur,
                                    next_ttft,
                                    next_stream,
                                    e.dedupe_key,
                                ],
                            )?;
                            if updated > 0 {
                                changed_row = true;
                                touched_hours.insert(floor_hour_ms(old_occ_ms));
                                // 重复事件将原根会话回填为子代理时，需重算旧根键以清理过期的 rollup_kind=1 汇总行。
                                if old_parent.is_empty() && !next_parent.is_empty() && !sid.is_empty() {
                                    touched_root.insert(RollupTargetKey {
                                        machine_id: mid.to_owned(),
                                        agent: e.agent.clone(),
                                        session_id: sid.to_owned(),
                                    });
                                }
                            }
                        }
                    }
                }

                if changed_row {
                    accepted += 1;
                    touched_hours.insert(floor_hour_ms(e.occurred_at_ms));
                    if !sid.is_empty() {
                        touched_raw.insert(RollupTargetKey {
                            machine_id: mid.to_owned(),
                            agent: e.agent.clone(),
                            session_id: sid.to_owned(),
                        });
                        let root = if !psid.is_empty() { psid } else { sid };
                        touched_root.insert(RollupTargetKey {
                            machine_id: mid.to_owned(),
                            agent: e.agent.clone(),
                            session_id: root.to_owned(),
                        });
                    }
                } else {
                    duplicates += 1;
                }
            }

            // OTel 计时补丁 15s 窗口打分回填
            for raw_patch in &req.timing_patches {
                let Some(patch) = sanitize_timing_patch(raw_patch) else {
                    continue;
                };
                let win_lo = patch
                    .occurred_at_ms
                    .saturating_sub(TIMING_PATCH_MATCH_WINDOW_MS);
                let win_hi = patch
                    .occurred_at_ms
                    .saturating_add(TIMING_PATCH_MATCH_WINDOW_MS);

                let mut stmt = tx.prepare(
                    "SELECT dedupe_key, model, response_model, session_id, parent_session_id,
                            occurred_at_ms, output_tokens, reasoning_tokens,
                            duration_ms, ttft_ms, streaming_ms
                     FROM usage_events
                     WHERE machine_id = ?1 AND agent = ?2
                       AND occurred_at_ms >= ?3 AND occurred_at_ms <= ?4",
                )?;
                let candidates = stmt.query_map(params![mid, patch.agent, win_lo, win_hi], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, String>(4)?,
                        row.get::<_, i64>(5)?,
                        row.get::<_, i64>(6)?,
                        row.get::<_, i64>(7)?,
                        row.get::<_, i64>(8)?,
                        row.get::<_, i64>(9)?,
                        row.get::<_, i64>(10)?,
                    ))
                })?;

                struct BestTimingCandidate {
                    score: i32,
                    diff_ms: i64,
                    dk: String,
                    resp: String,
                    sid: String,
                    psid: String,
                    occ: i64,
                    dur: i64,
                    ttft: i64,
                    strm: i64,
                }
                let mut best: Option<BestTimingCandidate> = None;
                for item in candidates {
                    let (dk, model, resp_m, sid, psid, occ_ms, out_t, reas_t, dur, ttft, strm) =
                        item?;
                    if let Some((sc, diff_ms)) = score_timing_patch_candidate(
                        &patch, &model, &resp_m, &sid, occ_ms, out_t, reas_t, dur, ttft, strm,
                    ) {
                        let better = match best.as_ref() {
                            None => true,
                            Some(b) => sc > b.score || (sc == b.score && diff_ms < b.diff_ms),
                        };
                        if better {
                            best = Some(BestTimingCandidate {
                                score: sc,
                                diff_ms,
                                dk,
                                resp: resp_m,
                                sid,
                                psid,
                                occ: occ_ms,
                                dur,
                                ttft,
                                strm,
                            });
                        }
                    }
                }
                drop(stmt);

                if let Some(BestTimingCandidate {
                    dk,
                    resp: best_resp,
                    sid: best_sid,
                    psid: best_psid,
                    occ: best_occ,
                    dur: bdur,
                    ttft: bttft,
                    strm: bstrm,
                    ..
                }) = best
                {
                    let (ndur, nttft, nstrm, mut changed) = merge_timing_triple(
                        bdur,
                        bttft,
                        bstrm,
                        patch.duration_ms,
                        patch.ttft_ms,
                        patch.streaming_ms,
                    );
                    let mut nresp = best_resp.clone();
                    if nresp.is_empty() {
                        if let Some(pr) = patch.response_model.as_deref() {
                            if !pr.is_empty() {
                                nresp = pr.to_owned();
                                changed = true;
                            }
                        }
                    }
                    if changed {
                        let u = tx.execute(
                            "UPDATE usage_events
                             SET duration_ms = ?1, ttft_ms = ?2, streaming_ms = ?3, response_model = ?4
                             WHERE dedupe_key = ?5",
                            params![ndur, nttft, nstrm, nresp, dk],
                        )?;
                        if u > 0 {
                            touched_hours.insert(floor_hour_ms(best_occ));
                            if !best_sid.is_empty() {
                                touched_raw.insert(RollupTargetKey {
                                    machine_id: mid.to_owned(),
                                    agent: patch.agent.clone(),
                                    session_id: best_sid.clone(),
                                });
                                let root = if !best_psid.is_empty() {
                                    best_psid
                                } else {
                                    best_sid
                                };
                                touched_root.insert(RollupTargetKey {
                                    machine_id: mid.to_owned(),
                                    agent: patch.agent.clone(),
                                    session_id: root,
                                });
                            }
                        }
                    }
                }
            }

            for snap in &req.context_snapshots {
                let _ = upsert_context_snapshot_tx(tx, mid, snap, now_ms)?;
            }

            refresh_hourly_rollups_tx(tx, &touched_hours)?;
            recompute_session_rollups_tx(
                tx,
                fts_enabled,
                &|m| price_map.lookup(m),
                &touched_raw,
                &touched_root,
            )?;

            Ok((accepted, duplicates))
        })?;

        Ok(UsageReportResponse {
            ok: true,
            accepted,
            duplicates,
        })
    }

    fn usage_summary(&self, query: &UsageQuery) -> Result<UsageSummaryResponse, StoreError> {
        let conn = self.borrow_reader()?;
        let lookup = |m: &str| self.lookup_price_cached(m);
        let compute_window = |q: &UsageQuery| -> Result<UsageMetrics, StoreError> {
            let (buckets, timing_sums, has_exact_avgs) =
                aggregate_cost_buckets_fast_with_timing(&conn, q)?;
            let mut metrics = match finalize_metrics_from_cost_map(&lookup, &buckets) {
                Some(m) => m,
                None => empty_metrics(),
            };
            if metrics.event_count > 0 {
                if has_exact_avgs {
                    timing_sums.apply_averages_to(&mut metrics);
                }
                enrich_summary_timing(
                    &conn,
                    q,
                    &mut metrics,
                    timing_sums.total_timed_samples(),
                    has_exact_avgs,
                )?;
            }
            Ok(metrics)
        };

        let metrics = compute_window(query)?;
        let previous_metrics = if query.from_ms > 0 && query.to_ms > query.from_ms {
            let span = query.to_ms.saturating_sub(query.from_ms);
            let prev_to = query.from_ms.saturating_sub(1);
            let prev_from = prev_to.saturating_sub(span);
            let prev_q = UsageQuery {
                from_ms: prev_from,
                to_ms: prev_to,
                ..query.clone()
            };
            let prev = compute_window(&prev_q)?;
            (prev.event_count > 0).then_some(prev)
        } else {
            None
        };

        Ok(UsageSummaryResponse {
            from_ms: query.from_ms,
            to_ms: query.to_ms,
            metrics,
            previous_metrics,
        })
    }

    fn usage_trends(&self, query: &UsageTrendsQuery) -> Result<UsageTrendsResponse, StoreError> {
        let tz_min = clamp_tz_offset_min(query.tz_offset_min);
        let tz_off_ms = i64::from(tz_min) * 60_000;
        let (from_ms, to_ms) =
            resolve_period_bounds(query.period, query.from_ms, query.to_ms, tz_off_ms);

        let cur_q = UsageQuery {
            from_ms,
            to_ms,
            machine_id: query.machine_id.clone(),
            agent: query.agent.clone(),
            model: query.model.clone(),
            project: query.project.clone(),
            group_by: query.group_by,
            tz_offset_min: tz_min,
        };
        let cur_bd = self.usage_breakdown(&cur_q)?;
        let series = groups_to_trend_points(cur_bd.groups, tz_off_ms);

        let previous_series = if query.include_previous && from_ms > 0 && to_ms > from_ms {
            let span = to_ms - from_ms;
            let prev_to = from_ms.saturating_sub(1);
            let prev_from = prev_to.saturating_sub(span);
            let prev_q = UsageQuery {
                from_ms: prev_from,
                to_ms: prev_to,
                ..cur_q
            };
            let prev_bd = self.usage_breakdown(&prev_q)?;
            groups_to_trend_points(prev_bd.groups, tz_off_ms)
        } else {
            Vec::new()
        };

        Ok(UsageTrendsResponse {
            period: query.period,
            from_ms,
            to_ms,
            group_by: query.group_by,
            series,
            previous_series,
        })
    }

    fn usage_heatmap(&self, query: &UsageHeatmapQuery) -> Result<UsageHeatmapResponse, StoreError> {
        let weeks = query.weeks.unwrap_or(HEATMAP_WEEKS).clamp(1, 52);
        let total_days = weeks * 7;
        let tz_min = clamp_tz_offset_min(query.tz_offset_min);
        let tz_off_ms = i64::from(tz_min) * 60_000;
        let end_ms = query
            .end_ms
            .filter(|&v| v > 0)
            .unwrap_or_else(now_timestamp_ms);

        let end_local_dt = Utc
            .timestamp_millis_opt(end_ms.saturating_add(tz_off_ms))
            .single()
            .unwrap_or(chrono::DateTime::UNIX_EPOCH);
        let end_date = end_local_dt.date_naive();
        let start_date = end_date - Duration::days((total_days as i64) - 1);

        let from_ms = start_date
            .and_hms_opt(0, 0, 0)
            .map_or(0, |dt| dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms));
        let to_ms = (end_date + Duration::days(1))
            .and_hms_opt(0, 0, 0)
            .map_or(end_ms, |dt| {
                dt.and_utc()
                    .timestamp_millis()
                    .saturating_sub(tz_off_ms)
                    .saturating_sub(1)
            });

        let bd = self.usage_breakdown(&UsageQuery {
            from_ms,
            to_ms,
            machine_id: query.machine_id.clone(),
            agent: query.agent.clone(),
            model: query.model.clone(),
            project: None,
            group_by: UsageGroupBy::Day,
            tz_offset_min: tz_min,
        })?;
        let mut by_day: HashMap<String, UsageMetrics> = HashMap::with_capacity(bd.groups.len());
        for g in bd.groups {
            by_day.insert(g.key, g.metrics);
        }

        let mut max_daily_usage = 0_i64;
        let mut active_days = 0_usize;
        let mut raw_cells = Vec::with_capacity(total_days);

        for i in 0..total_days {
            let d = start_date + Duration::days(i as i64);
            let date_str = d.format("%Y-%m-%d").to_string();
            let day_start_ms = d
                .and_hms_opt(0, 0, 0)
                .map_or(0, |dt| dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms));
            let weekday = d.weekday().num_days_from_monday() as u8;
            let week_index = (i / 7) as u8;
            let (real_usage, cost, events) = match by_day.get(&date_str) {
                Some(m) => (m.real_usage, m.estimated_cost_usd, m.event_count),
                None => (0, Some(0.0), 0),
            };
            if real_usage > 0 {
                active_days += 1;
                if real_usage > max_daily_usage {
                    max_daily_usage = real_usage;
                }
            }
            raw_cells.push(UsageHeatmapCell {
                date: date_str,
                day_start_ms,
                weekday,
                week_index,
                real_usage,
                estimated_cost_usd: cost,
                event_count: events,
                intensity_level: 0,
            });
        }

        if max_daily_usage > 0 {
            for cell in &mut raw_cells {
                if cell.real_usage > 0 {
                    let ratio = cell.real_usage as f64 / max_daily_usage as f64;
                    cell.intensity_level = if ratio <= 0.25 {
                        1
                    } else if ratio <= 0.50 {
                        2
                    } else if ratio <= 0.75 {
                        3
                    } else {
                        4
                    };
                }
            }
        }

        Ok(UsageHeatmapResponse {
            from_ms,
            to_ms,
            weeks,
            active_days,
            max_daily_usage,
            cells: raw_cells,
        })
    }

    fn usage_rhythm(&self, query: &UsageRhythmQuery) -> Result<UsageRhythmResponse, StoreError> {
        let now_ms = now_timestamp_ms();
        let to_ms = if query.to_ms > 0 { query.to_ms } else { now_ms };
        let from_ms = if query.from_ms > 0 {
            query.from_ms
        } else {
            to_ms.saturating_sub(14 * DAY_MS)
        };
        let tz_min = clamp_tz_offset_min(query.tz_offset_min);
        let tz_off_ms = i64::from(tz_min) * 60_000;

        let uq = UsageQuery {
            from_ms,
            to_ms,
            machine_id: query.machine_id.clone(),
            agent: query.agent.clone(),
            model: query.model.clone(),
            project: None,
            group_by: UsageGroupBy::Hour,
            tz_offset_min: tz_min,
        };
        let conn = self.borrow_reader()?;
        let lookup = |m: &str| self.lookup_price_cached(m);

        let mut grid: HashMap<(u8, u8), HashMap<UsageCostKey, UsageCostBucket>> = HashMap::new();
        let plan = plan_hourly_window(from_ms, to_ms);
        let use_fast = tz_min % 60 == 0 && plan.use_rollup;

        if use_fast {
            let mut where_parts: Vec<&'static str> = Vec::new();
            let mut args: Vec<rusqlite::types::Value> = Vec::new();
            if plan.has_from {
                where_parts.push("hour_utc_ms >= ?");
                args.push(rusqlite::types::Value::Integer(plan.full_start_hour_ms));
            }
            if plan.has_to {
                where_parts.push("hour_utc_ms < ?");
                args.push(rusqlite::types::Value::Integer(plan.full_end_hour_ms));
            }
            append_common_usage_filters(&mut where_parts, &mut args, &uq);
            let where_clause = if where_parts.is_empty() {
                String::new()
            } else {
                format!(" WHERE {}", where_parts.join(" AND "))
            };
            let sql = format!(
                "SELECT hour_utc_ms, model, prompt_tier, has_rep, reported_cost_usd,
                        cache_write_1h_tokens, input_tokens, output_tokens, reasoning_tokens,
                        cache_write_tokens, cache_read_tokens, event_count
                 FROM usage_hourly_rollups{where_clause}"
            );
            let mut stmt = conn.prepare(&sql)?;
            let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, i64>(3)?,
                    row.get::<_, f64>(4)?,
                    row.get::<_, i64>(5)?,
                    row.get::<_, i64>(6)?,
                    row.get::<_, i64>(7)?,
                    row.get::<_, i64>(8)?,
                    row.get::<_, i64>(9)?,
                    row.get::<_, i64>(10)?,
                    row.get::<_, i64>(11)?,
                ))
            })?;
            for item in rows {
                let (h_ms, model, tier, has_rep, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, n) =
                    item?;
                let local = Utc
                    .timestamp_millis_opt(h_ms.saturating_add(tz_off_ms))
                    .single()
                    .unwrap_or(chrono::DateTime::UNIX_EPOCH);
                let key = (
                    local.weekday().num_days_from_monday() as u8,
                    local.hour() as u8,
                );
                add_row_to_cost_map(
                    grid.entry(key).or_default(),
                    &model,
                    tier.clamp(0, 2) as u8,
                    has_rep == 1,
                    rep,
                    cw1h,
                    in_t,
                    out_t,
                    reas_t,
                    cw_t,
                    cr_t,
                    n,
                );
            }
            drop(stmt);

            let mut scan_edge = |ew_init: Vec<&'static str>,
                                 ea_init: Vec<rusqlite::types::Value>|
             -> Result<(), StoreError> {
                let mut ew = ew_init;
                let mut ea = ea_init;
                append_common_usage_filters(&mut ew, &mut ea, &uq);
                let esql = format!(
                    "SELECT occurred_at_ms, model, prompt_tier, COALESCE(reported_cost_usd, 0),
                            cache_write_1h_tokens, input_tokens, output_tokens, reasoning_tokens,
                            cache_write_tokens, cache_read_tokens
                     FROM usage_events WHERE {}",
                    ew.join(" AND ")
                );
                let mut estmt = conn.prepare(&esql)?;
                let erows = estmt.query_map(rusqlite::params_from_iter(ea.iter()), |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, f64>(3)?,
                        row.get::<_, i64>(4)?,
                        row.get::<_, i64>(5)?,
                        row.get::<_, i64>(6)?,
                        row.get::<_, i64>(7)?,
                        row.get::<_, i64>(8)?,
                        row.get::<_, i64>(9)?,
                    ))
                })?;
                for item in erows {
                    let (at_ms, model, tier, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t) = item?;
                    let local = Utc
                        .timestamp_millis_opt(at_ms.saturating_add(tz_off_ms))
                        .single()
                        .unwrap_or(chrono::DateTime::UNIX_EPOCH);
                    let key = (
                        local.weekday().num_days_from_monday() as u8,
                        local.hour() as u8,
                    );
                    add_row_to_cost_map(
                        grid.entry(key).or_default(),
                        &model,
                        tier.clamp(0, 2) as u8,
                        rep > 0.0,
                        rep,
                        cw1h,
                        in_t,
                        out_t,
                        reas_t,
                        cw_t,
                        cr_t,
                        1,
                    );
                }
                Ok(())
            };
            if plan.has_start_edge {
                scan_edge(
                    vec!["occurred_at_ms >= ?", "occurred_at_ms < ?"],
                    vec![
                        rusqlite::types::Value::Integer(plan.start_edge_from_ms),
                        rusqlite::types::Value::Integer(plan.start_edge_lt_ms),
                    ],
                )?;
            }
            if plan.has_end_edge {
                scan_edge(
                    vec!["occurred_at_ms >= ?", "occurred_at_ms <= ?"],
                    vec![
                        rusqlite::types::Value::Integer(plan.end_edge_gte_ms),
                        rusqlite::types::Value::Integer(plan.end_edge_to_ms),
                    ],
                )?;
            }
        } else {
            let mut where_parts: Vec<&'static str> =
                vec!["occurred_at_ms >= ?", "occurred_at_ms <= ?"];
            let mut args: Vec<rusqlite::types::Value> = vec![
                rusqlite::types::Value::Integer(from_ms),
                rusqlite::types::Value::Integer(to_ms),
            ];
            append_common_usage_filters(&mut where_parts, &mut args, &uq);
            let sql = format!(
                "SELECT occurred_at_ms, model, prompt_tier, COALESCE(reported_cost_usd, 0),
                        cache_write_1h_tokens, input_tokens, output_tokens, reasoning_tokens,
                        cache_write_tokens, cache_read_tokens
                 FROM usage_events WHERE {}",
                where_parts.join(" AND ")
            );
            let mut stmt = conn.prepare(&sql)?;
            let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, f64>(3)?,
                    row.get::<_, i64>(4)?,
                    row.get::<_, i64>(5)?,
                    row.get::<_, i64>(6)?,
                    row.get::<_, i64>(7)?,
                    row.get::<_, i64>(8)?,
                    row.get::<_, i64>(9)?,
                ))
            })?;
            for item in rows {
                let (at_ms, model, tier, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t) = item?;
                let local = Utc
                    .timestamp_millis_opt(at_ms.saturating_add(tz_off_ms))
                    .single()
                    .unwrap_or(chrono::DateTime::UNIX_EPOCH);
                let key = (
                    local.weekday().num_days_from_monday() as u8,
                    local.hour() as u8,
                );
                add_row_to_cost_map(
                    grid.entry(key).or_default(),
                    &model,
                    tier.clamp(0, 2) as u8,
                    rep > 0.0,
                    rep,
                    cw1h,
                    in_t,
                    out_t,
                    reas_t,
                    cw_t,
                    cr_t,
                    1,
                );
            }
        }

        let mut cells = Vec::with_capacity(RHYTHM_WEEKDAYS * RHYTHM_HOURS);
        let mut peak_usage = 0_i64;
        let mut peak_weekday = None;
        let mut peak_hour = None;

        for wd in 0..(RHYTHM_WEEKDAYS as u8) {
            for h in 0..(RHYTHM_HOURS as u8) {
                let (real_usage, cost, events) = match grid
                    .get(&(wd, h))
                    .and_then(|b| finalize_metrics_from_cost_map(&lookup, b))
                {
                    Some(m) => (m.real_usage, m.estimated_cost_usd, m.event_count),
                    None => (0, Some(0.0), 0),
                };
                if real_usage > peak_usage {
                    peak_usage = real_usage;
                    peak_weekday = Some(wd);
                    peak_hour = Some(h);
                }
                cells.push(UsageRhythmCell {
                    weekday: wd,
                    hour: h,
                    real_usage,
                    estimated_cost_usd: cost,
                    event_count: events,
                });
            }
        }

        Ok(UsageRhythmResponse {
            from_ms,
            to_ms,
            peak_weekday,
            peak_hour,
            cells,
        })
    }

    fn usage_rankings(
        &self,
        query: &UsageRankingsQuery,
    ) -> Result<UsageRankingsResponse, StoreError> {
        let group_by = match query.dimension {
            UsageRankingDim::Model => UsageGroupBy::Model,
            UsageRankingDim::Agent => UsageGroupBy::Agent,
            UsageRankingDim::Project => UsageGroupBy::Project,
            UsageRankingDim::Machine => UsageGroupBy::Machine,
            UsageRankingDim::Session => UsageGroupBy::Session,
        };
        let limit = query.limit.filter(|&l| l > 0).unwrap_or(20).min(100);
        let bd = self.usage_breakdown(&UsageQuery {
            from_ms: query.from_ms,
            to_ms: query.to_ms,
            machine_id: query.machine_id.clone(),
            agent: query.agent.clone(),
            model: query.model.clone(),
            project: query.project.clone(),
            group_by,
            tz_offset_min: 0,
        })?;
        let total_usage: i64 = bd
            .groups
            .iter()
            .fold(0_i64, |acc, g| acc.saturating_add(g.metrics.real_usage));

        let mut items = Vec::with_capacity(bd.groups.len().min(limit));
        for (idx, g) in bd.groups.into_iter().take(limit).enumerate() {
            let share_pct = if total_usage > 0 {
                round1(g.metrics.real_usage as f64 * 100.0 / total_usage as f64)
            } else {
                0.0
            };
            let label = match query.dimension {
                UsageRankingDim::Project => {
                    let (_, path) = g.key.split_once(PROJECT_KEY_SEP).unwrap_or(("", &g.key));
                    let base = cwd_base_name(path);
                    Some(if base.is_empty() {
                        path.to_owned()
                    } else {
                        base.to_owned()
                    })
                }
                UsageRankingDim::Session => g
                    .session_meta
                    .as_ref()
                    .and_then(|m| m.title.clone())
                    .or_else(|| Some(g.key.clone())),
                UsageRankingDim::Model => self
                    .lookup_price_cached(&g.key)
                    .and_then(|p| p.display_name)
                    .or_else(|| Some(g.key.clone())),
                UsageRankingDim::Agent | UsageRankingDim::Machine => Some(g.key.clone()),
            };
            items.push(UsageRankingItem {
                rank: idx + 1,
                key: g.key,
                label,
                share_pct,
                session_meta: g.session_meta,
                metrics: g.metrics,
            });
        }
        Ok(UsageRankingsResponse {
            from_ms: query.from_ms,
            to_ms: query.to_ms,
            dimension: query.dimension,
            items,
        })
    }

    fn usage_breakdown(&self, query: &UsageQuery) -> Result<UsageBreakdownResponse, StoreError> {
        let conn = self.borrow_reader()?;
        let lookup = |m: &str| self.lookup_price_cached(m);
        if query.group_by == UsageGroupBy::Session {
            return breakdown_by_session(&conn, &lookup, query);
        }
        if let Some(fast) = breakdown_fast_hourly(&conn, &lookup, query)? {
            return Ok(fast);
        }
        breakdown_raw(&conn, &lookup, query)
    }

    fn usage_insight(&self, query: &UsageInsightQuery) -> Result<UsageInsightResponse, StoreError> {
        usage_insight_impl(self, query)
    }

    fn session_usage(&self, query: &SessionUsageQuery) -> Result<SessionUsageResponse, StoreError> {
        let mid = query.machine_id.trim();
        let sid = query.session_id.trim();
        let ag_filter = query
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_lowercase);
        let tz_off_ms = i64::from(clamp_tz_offset_min(query.tz_offset_min)) * 60_000;

        let conn = self.borrow_reader()?;
        let lookup = |m: &str| self.lookup_price_cached(m);

        let mut events = Vec::new();
        let sql = if ag_filter.is_some() {
            "SELECT dedupe_key, machine_id, agent, account_key, model, response_model, thinking_level,
                    session_id, parent_session_id, cwd, occurred_at_ms,
                    input_tokens, output_tokens, reasoning_tokens,
                    cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                    reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
             FROM usage_events
             WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3
             UNION ALL
             SELECT dedupe_key, machine_id, agent, account_key, model, response_model, thinking_level,
                    session_id, parent_session_id, cwd, occurred_at_ms,
                    input_tokens, output_tokens, reasoning_tokens,
                    cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                    reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
             FROM usage_events
             WHERE machine_id = ?1 AND agent = ?2 AND parent_session_id = ?3 AND session_id != ?3
             ORDER BY occurred_at_ms ASC, dedupe_key ASC"
        } else {
            "SELECT dedupe_key, machine_id, agent, account_key, model, response_model, thinking_level,
                    session_id, parent_session_id, cwd, occurred_at_ms,
                    input_tokens, output_tokens, reasoning_tokens,
                    cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                    reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
             FROM usage_events
             WHERE machine_id = ?1 AND session_id = ?2
             UNION ALL
             SELECT dedupe_key, machine_id, agent, account_key, model, response_model, thinking_level,
                    session_id, parent_session_id, cwd, occurred_at_ms,
                    input_tokens, output_tokens, reasoning_tokens,
                    cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                    reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
             FROM usage_events
             WHERE machine_id = ?1 AND parent_session_id = ?2 AND session_id != ?2
             ORDER BY occurred_at_ms ASC, dedupe_key ASC"
        };

        let mapper = |row: &rusqlite::Row<'_>| -> rusqlite::Result<UsageEvent> {
            let acc: String = row.get(3)?;
            let model: String = row.get(4)?;
            let resp_m: String = row.get(5)?;
            let thinking_level: String = row.get(6)?;
            let s_id: String = row.get(7)?;
            let p_sid: String = row.get(8)?;
            let cwd: String = row.get(9)?;
            let rep: Option<f64> = row.get(17)?;
            let is_turn: i64 = row.get(21)?;
            Ok(UsageEvent {
                dedupe_key: row.get(0)?,
                machine_id: Some(row.get(1)?),
                agent: row.get(2)?,
                account_key: (!acc.is_empty()).then_some(acc),
                model: Some(model),
                response_model: (!resp_m.is_empty()).then_some(resp_m),
                thinking_level: (!thinking_level.is_empty()).then_some(thinking_level),
                session_id: (!s_id.is_empty()).then_some(s_id),
                parent_session_id: (!p_sid.is_empty()).then_some(p_sid),
                session_title: None,
                cwd: (!cwd.is_empty()).then_some(cwd),
                occurred_at_ms: row.get(10)?,
                input_tokens: row.get(11)?,
                output_tokens: row.get(12)?,
                reasoning_tokens: row.get(13)?,
                cache_write_tokens: row.get(14)?,
                cache_write_1h_tokens: row.get(15)?,
                cache_read_tokens: row.get(16)?,
                reported_cost_usd: rep.filter(|&v| v > 0.0),
                duration_ms: row.get(18)?,
                ttft_ms: row.get(19)?,
                streaming_ms: row.get(20)?,
                is_turn_start: is_turn != 0,
            })
        };

        let mut stmt = conn.prepare(sql)?;
        if let Some(ref ag) = ag_filter {
            for item in stmt.query_map(params![mid, ag, sid], mapper)? {
                events.push(item?);
            }
        } else {
            for item in stmt.query_map(params![mid, sid], mapper)? {
                events.push(item?);
            }
        }
        drop(stmt);

        let mut resp = SessionUsageResponse {
            machine_id: mid.to_owned(),
            agent: ag_filter.clone(),
            session_id: sid.to_owned(),
            bucket_minutes: 5,
            meta: None,
            summary: empty_metrics(),
            models: Vec::new(),
            subagents: Vec::new(),
            series: Vec::new(),
            context_trace: Vec::new(),
            context_breakdown: None,
            cache_anomaly_count: 0,
        };

        if !events.is_empty() {
            events.sort_by_key(|e| e.occurred_at_ms);
            let first_ms = events.first().map_or(0, |e| e.occurred_at_ms);
            let last_ms = events.last().map_or(0, |e| e.occurred_at_ms);
            let span_ms = last_ms.saturating_sub(first_ms);

            let bucket_minutes: u32 = if span_ms > 48 * HOUR_MS {
                1440
            } else if span_ms > 12 * HOUR_MS {
                60
            } else if span_ms > 2 * HOUR_MS {
                15
            } else {
                5
            };
            resp.bucket_minutes = bucket_minutes;
            let bucket_ms = i64::from(bucket_minutes) * 60_000;

            let mut by_cost: HashMap<UsageCostKey, UsageCostBucket> = HashMap::new();
            let mut summary_timing = TimingAggregator::default();
            let mut model_groups: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>> =
                HashMap::new();
            let mut model_timing: HashMap<String, TimingAggregator> = HashMap::new();

            struct BucketAcc {
                at_ms: i64,
                label: String,
                by_cost: HashMap<UsageCostKey, UsageCostBucket>,
                timing: TimingAggregator,
            }
            let mut buckets: HashMap<i64, BucketAcc> = HashMap::new();

            #[derive(Default)]
            struct SubAcc {
                sid: String,
                agent: String,
                first_at_ms: i64,
                last_at_ms: i64,
                dur_ms: i64,
                turns: i64,
                events: i64,
                models: HashSet<String>,
                by_cost: HashMap<UsageCostKey, UsageCostBucket>,
                timing: TimingAggregator,
            }
            let mut subs: HashMap<String, SubAcc> = HashMap::new();
            let mut total_dur_ms = 0_i64;
            let mut total_turns = 0_i64;
            let mut root_parent_sid = String::new();
            let mut resolved_agent = ag_filter.clone().unwrap_or_default();

            for e in &events {
                if resolved_agent.is_empty() && !e.agent.is_empty() {
                    resolved_agent = e.agent.clone();
                }
                let ev_sid = e.session_id.as_deref().unwrap_or("");
                let ev_psid = e.parent_session_id.as_deref().unwrap_or("");
                if ev_sid == sid && root_parent_sid.is_empty() && !ev_psid.is_empty() && ev_psid != sid {
                    root_parent_sid = ev_psid.to_owned();
                }
                let sp = resolve_call_speed(
                    e.output_tokens,
                    e.reasoning_tokens,
                    e.duration_ms,
                    e.ttft_ms,
                    e.streaming_ms,
                );
                total_dur_ms = total_dur_ms.saturating_add(sp.duration_ms);
                if e.is_turn_start {
                    total_turns = total_turns.saturating_add(1);
                }
                add_event_to_cost_map(&mut by_cost, e);
                summary_timing.add_event(e);

                let model = e.model.as_deref().unwrap_or("unknown");
                add_event_to_cost_map(model_groups.entry(model.to_owned()).or_default(), e);
                model_timing
                    .entry(model.to_owned())
                    .or_default()
                    .add_event(e);

                if !ev_sid.is_empty() && ev_sid != sid {
                    let sa = subs.entry(ev_sid.to_owned()).or_insert_with(|| SubAcc {
                        sid: ev_sid.to_owned(),
                        agent: e.agent.clone(),
                        first_at_ms: i64::MAX,
                        last_at_ms: i64::MIN,
                        ..SubAcc::default()
                    });
                    if e.occurred_at_ms < sa.first_at_ms {
                        sa.first_at_ms = e.occurred_at_ms;
                    }
                    if e.occurred_at_ms > sa.last_at_ms {
                        sa.last_at_ms = e.occurred_at_ms;
                    }
                    sa.dur_ms = sa.dur_ms.saturating_add(sp.duration_ms);
                    if e.is_turn_start {
                        sa.turns = sa.turns.saturating_add(1);
                    }
                    sa.events = sa.events.saturating_add(1);
                    if !is_unknown_usage_model(model) {
                        sa.models.insert(model.to_owned());
                    }
                    add_event_to_cost_map(&mut sa.by_cost, e);
                    sa.timing.add_event(e);
                }

                let local_ms = e.occurred_at_ms.saturating_add(tz_off_ms);
                let slot_local_ms = local_ms.div_euclid(bucket_ms).saturating_mul(bucket_ms);
                let slot_utc_ms = slot_local_ms.saturating_sub(tz_off_ms);
                let b = buckets.entry(slot_utc_ms).or_insert_with(|| {
                    let dt = Utc
                        .timestamp_millis_opt(slot_local_ms)
                        .single()
                        .unwrap_or(chrono::DateTime::UNIX_EPOCH);
                    let label = if bucket_minutes >= 1440 {
                        dt.format("%m-%d").to_string()
                    } else if bucket_minutes >= 60 {
                        dt.format("%m-%d %H:00").to_string()
                    } else {
                        dt.format("%H:%M").to_string()
                    };
                    BucketAcc {
                        at_ms: slot_utc_ms,
                        label,
                        by_cost: HashMap::new(),
                        timing: TimingAggregator::default(),
                    }
                });
                add_event_to_cost_map(&mut b.by_cost, e);
                b.timing.add_event(e);
            }

            let mut sum_metrics =
                finalize_metrics_from_cost_map(&lookup, &by_cost).unwrap_or_else(empty_metrics);
            summary_timing.apply_to(&mut sum_metrics);
            resp.summary = sum_metrics;
            if resp.agent.is_none() && !resolved_agent.is_empty() {
                resp.agent = Some(resolved_agent.clone());
            }

            let mut bd = finalize_breakdown_from_cost_map(
                &lookup,
                0,
                0,
                UsageGroupBy::Model,
                &model_groups,
                None,
            );
            for g in &mut bd.groups {
                if let Some(ta) = model_timing.get(&g.key) {
                    ta.apply_to(&mut g.metrics);
                }
            }
            let model_names: Vec<String> = bd
                .groups
                .iter()
                .map(|g| g.key.clone())
                .filter(|m| !is_unknown_usage_model(m))
                .collect();
            resp.models = bd.groups;

            let mut sub_list = Vec::with_capacity(subs.len());
            for sa in subs.into_values() {
                let mut sm =
                    finalize_metrics_from_cost_map(&lookup, &sa.by_cost).unwrap_or_default();
                sa.timing.apply_to(&mut sm);
                let dur_sec = if sa.dur_ms > 0 {
                    (sa.dur_ms + 500) / 1_000
                } else if sa.last_at_ms > sa.first_at_ms {
                    (sa.last_at_ms - sa.first_at_ms) / 1_000
                } else {
                    0
                };
                let turns = if sa.turns > 0 { sa.turns } else { sa.events };
                let mut ms: Vec<String> = sa.models.into_iter().collect();
                ms.sort();
                let (_, sub_title, sub_cwd) =
                    lookup_session_meta_conn(&conn, mid, &sa.agent, &sa.sid)?;
                let final_title = fallback_session_title(&sub_title, &sub_cwd, &sa.sid);
                sub_list.push(SessionSubagentUsage {
                    session_id: sa.sid,
                    title: (!final_title.is_empty()).then_some(final_title),
                    models: ms,
                    first_at_ms: sa.first_at_ms,
                    last_at_ms: sa.last_at_ms,
                    duration_sec: dur_sec,
                    turn_count: turns,
                    metrics: sm,
                });
            }
            sub_list.sort_by(|a, b| {
                b.metrics
                    .real_usage
                    .cmp(&a.metrics.real_usage)
                    .then_with(|| a.session_id.cmp(&b.session_id))
            });
            let subagent_count = sub_list.len() as i64;
            resp.subagents = sub_list;

            let (mname, meta_title, meta_cwd) =
                lookup_session_meta_conn(&conn, mid, &resolved_agent, sid)?;
            let dur_sec = if total_dur_ms > 0 {
                (total_dur_ms + 500) / 1_000
            } else {
                span_ms / 1_000
            };
            let turn_count = if total_turns > 0 {
                total_turns
            } else {
                events.len() as i64
            };
            resp.meta = Some(UsageSessionMeta {
                machine_id: mid.to_owned(),
                machine_name: Some(mname),
                agent: resolved_agent.clone(),
                session_id: sid.to_owned(),
                parent_session_id: (!root_parent_sid.is_empty()).then_some(root_parent_sid),
                title: Some(fallback_session_title(&meta_title, &meta_cwd, sid)),
                cwd: (!meta_cwd.is_empty()).then_some(meta_cwd),
                models: model_names,
                first_at_ms: first_ms,
                last_at_ms: last_ms,
                duration_sec: dur_sec,
                turn_count,
                subagent_count,
            });

            let mut bucket_keys: Vec<i64> = buckets.keys().copied().collect();
            bucket_keys.sort_unstable();
            let mut series = Vec::with_capacity(bucket_keys.len());
            for bk in bucket_keys {
                if let Some(b) = buckets.remove(&bk) {
                    let mut bm = finalize_metrics_from_cost_map(&lookup, &b.by_cost)
                        .unwrap_or_else(empty_metrics);
                    b.timing.apply_to(&mut bm);
                    series.push(SessionUsagePoint {
                        bucket: b.label,
                        at_ms: b.at_ms,
                        metrics: bm,
                    });
                }
            }
            resp.series = series;

            // 上下文轨迹仅取主会话自身事件（若主会话无自有事件再回落全部事件），避免子代理锯齿跳变。
            let own_events: Vec<UsageEvent> = events
                .iter()
                .filter(|e| {
                    e.session_id.as_deref() == Some(sid)
                        && e.parent_session_id
                            .as_deref()
                            .map_or(true, |p| p.trim().is_empty())
                })
                .cloned()
                .collect();
            let trace_src = if own_events.is_empty() {
                &events
            } else {
                &own_events
            };
            let (trace, anomalies) = build_session_context_trace(trace_src);
            resp.context_trace = trace;
            resp.cache_anomaly_count = anomalies;
        }

        // 读取并补齐单会话上下文窗口明细
        let snap_json: Option<String> = if let Some(ref ag) = resp.agent {
            conn.query_row(
                "SELECT payload_json FROM session_context_snapshots
                 WHERE machine_id = ?1 AND agent = ?2 AND session_id = ?3",
                params![mid, ag, sid],
                |row| row.get(0),
            )
            .optional()?
        } else {
            conn.query_row(
                "SELECT payload_json FROM session_context_snapshots
                 WHERE machine_id = ?1 AND session_id = ?2
                 ORDER BY updated_at_ms DESC LIMIT 1",
                params![mid, sid],
                |row| row.get(0),
            )
            .optional()?
        };
        if let Some(raw) = snap_json {
            if let Ok(mut snap) = serde_json::from_str::<SessionContextBreakdown>(&raw) {
                if snap.model.is_none() {
                    if let Some(last_pt) = resp.context_trace.last() {
                        if !is_unknown_usage_model(&last_pt.model) {
                            snap.model = Some(last_pt.model.clone());
                        }
                    } else if let Some(first_m) = resp.models.first() {
                        if !is_unknown_usage_model(&first_m.key) {
                            snap.model = Some(first_m.key.clone());
                        }
                    }
                }
                if snap.context_limit <= 0 {
                    if let Some(m) = snap.model.as_deref() {
                        if let Some(price) = lookup(m) {
                            if let Some(cw) = price.context_window.filter(|&w| w > 0) {
                                snap.context_limit = cw;
                            }
                        }
                    }
                }
                resp.context_breakdown = Some(snap);
            }
        }

        Ok(resp)
    }

    fn list_usage_events(
        &self,
        query: &UsageEventsQuery,
    ) -> Result<UsageEventsResponse, StoreError> {
        let limit = query
            .limit
            .filter(|&l| l > 0)
            .unwrap_or(DEFAULT_USAGE_EVENTS_LIMIT)
            .min(MAX_USAGE_EVENTS_LIMIT);
        let cursor = match query
            .cursor
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(decode_usage_event_cursor(raw)?),
            None => None,
        };

        let mut base_where: Vec<&str> = Vec::new();
        let mut base_args: Vec<rusqlite::types::Value> = Vec::new();
        if let Some(from_ms) = query.from_ms.filter(|&v| v > 0) {
            base_where.push("e.occurred_at_ms >= ?");
            base_args.push(rusqlite::types::Value::Integer(from_ms));
        }
        if let Some(to_ms) = query.to_ms.filter(|&v| v > 0) {
            base_where.push("e.occurred_at_ms <= ?");
            base_args.push(rusqlite::types::Value::Integer(to_ms));
        }
        let mid_f = query
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if let Some(mid) = mid_f {
            base_where.push("e.machine_id = ?");
            base_args.push(rusqlite::types::Value::Text(mid.to_owned()));
        }
        let ag_f = query
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_lowercase);
        if let Some(ref ag) = ag_f {
            base_where.push("e.agent = ?");
            base_args.push(rusqlite::types::Value::Text(ag.clone()));
        }
        let model_f = query
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if let Some(model) = model_f {
            base_where.push("e.model = ?");
            base_args.push(rusqlite::types::Value::Text(model.to_owned()));
        }
        let sid_f = query
            .session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if let Some(sid) = sid_f {
            base_where.push("(e.session_id = ? OR e.parent_session_id = ?)");
            base_args.push(rusqlite::types::Value::Text(sid.to_owned()));
            base_args.push(rusqlite::types::Value::Text(sid.to_owned()));
        }

        let kw = query
            .query
            .as_deref()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        let has_search = kw.is_some();
        if let Some(ref k) = kw {
            let like = format!("%{}%", escape_like_pattern(k));
            base_where.push(
                "(LOWER(e.model) LIKE ? ESCAPE '\\'
                  OR LOWER(e.response_model) LIKE ? ESCAPE '\\'
                  OR LOWER(e.agent) LIKE ? ESCAPE '\\'
                  OR LOWER(e.session_id) LIKE ? ESCAPE '\\'
                  OR LOWER(e.account_key) LIKE ? ESCAPE '\\'
                  OR LOWER(e.cwd) LIKE ? ESCAPE '\\'
                  OR LOWER(e.dedupe_key) LIKE ? ESCAPE '\\'
                  OR LOWER(COALESCE(m.machine_name, '')) LIKE ? ESCAPE '\\'
                  OR LOWER(COALESCE(sp.title, '')) LIKE ? ESCAPE '\\'
                  OR LOWER(COALESCE(sp.cwd, '')) LIKE ? ESCAPE '\\')",
            );
            for _ in 0..10 {
                base_args.push(rusqlite::types::Value::Text(like.clone()));
            }
        }

        let join_clause = "
            LEFT JOIN machines m ON m.machine_id = e.machine_id
            LEFT JOIN session_projects sp ON sp.machine_id = e.machine_id AND sp.agent = e.agent AND sp.session_id = e.session_id
            LEFT JOIN sessions ss ON ss.machine_id = e.machine_id AND ss.agent = e.agent AND ss.session_id = e.session_id";

        let conn = self.borrow_reader()?;
        let lookup = |m: &str| self.lookup_price_cached(m);

        let mut total_opt = None;
        let mut summary_opt = None;
        if cursor.is_none() {
            let (buckets, rollup_timing, has_exact) = if !has_search && sid_f.is_none() {
                aggregate_cost_buckets_fast_with_timing(
                    &conn,
                    &UsageQuery {
                        from_ms: query.from_ms.unwrap_or(0),
                        to_ms: query.to_ms.unwrap_or(0),
                        machine_id: mid_f.map(str::to_owned),
                        agent: ag_f.clone(),
                        model: model_f.map(str::to_owned),
                        project: None,
                        group_by: UsageGroupBy::Day,
                        tz_offset_min: 0,
                    },
                )?
            } else {
                let w_clause = if base_where.is_empty() {
                    String::new()
                } else {
                    format!(" WHERE {}", base_where.join(" AND "))
                };
                let from_sql = if has_search {
                    format!("FROM usage_events e{join_clause}")
                } else {
                    String::from("FROM usage_events e")
                };
                let sum_sql = format!(
                    "SELECT e.model, e.prompt_tier,
                            CASE WHEN COALESCE(e.reported_cost_usd, 0) > 0 THEN 1 ELSE 0 END AS has_rep,
                            COALESCE(SUM(COALESCE(e.reported_cost_usd, 0)), 0),
                            COALESCE(SUM(e.cache_write_1h_tokens), 0),
                            COALESCE(SUM(e.input_tokens), 0),
                            COALESCE(SUM(e.output_tokens), 0),
                            COALESCE(SUM(e.reasoning_tokens), 0),
                            COALESCE(SUM(e.cache_write_tokens), 0),
                            COALESCE(SUM(e.cache_read_tokens), 0),
                            COALESCE(COUNT(*), 0)
                     {from_sql}{w_clause}
                     GROUP BY e.model, e.prompt_tier, has_rep"
                );
                let mut stmt = conn.prepare(&sum_sql)?;
                let rows = stmt.query_map(rusqlite::params_from_iter(base_args.iter()), |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, f64>(3)?,
                        row.get::<_, i64>(4)?,
                        row.get::<_, i64>(5)?,
                        row.get::<_, i64>(6)?,
                        row.get::<_, i64>(7)?,
                        row.get::<_, i64>(8)?,
                        row.get::<_, i64>(9)?,
                        row.get::<_, i64>(10)?,
                    ))
                })?;
                let mut b = HashMap::new();
                for item in rows {
                    let (model, tier, has_rep, rep, cw1h, in_t, out_t, reas_t, cw_t, cr_t, n) =
                        item?;
                    add_row_to_cost_map(
                        &mut b,
                        &model,
                        tier.clamp(0, 2) as u8,
                        has_rep == 1,
                        rep,
                        cw1h,
                        in_t,
                        out_t,
                        reas_t,
                        cw_t,
                        cr_t,
                        n,
                    );
                }
                (b, HourlyTimingSums::default(), false)
            };

            let mut metrics =
                finalize_metrics_from_cost_map(&lookup, &buckets).unwrap_or_else(empty_metrics);
            if metrics.event_count > 0 && has_exact {
                rollup_timing.apply_averages_to(&mut metrics);
            }
            if metrics.event_count > 0 {
                let mut t_where =
                    vec!["(e.ttft_ms > 0 OR e.duration_ms > 0 OR e.streaming_ms > 0)"];
                t_where.extend(base_where.iter().copied());
                let from_sql = if has_search {
                    format!("FROM usage_events e{join_clause}")
                } else {
                    String::from("FROM usage_events e")
                };
                let bounded_only =
                    has_exact && rollup_timing.total_timed_samples() > MAX_EXACT_TIMING_SCAN_ROWS;
                let mut t_sql = format!(
                    "SELECT e.output_tokens, e.reasoning_tokens, e.duration_ms, e.ttft_ms, e.streaming_ms
                     {from_sql} WHERE {}",
                    t_where.join(" AND ")
                );
                if bounded_only {
                    t_sql.push_str(&format!(
                        " ORDER BY e.occurred_at_ms DESC LIMIT {BOUNDED_TIMING_SAMPLE_LIMIT}"
                    ));
                } else if !has_exact && metrics.event_count > MAX_EXACT_TIMING_SCAN_ROWS {
                    t_sql.push_str(&format!(
                        " ORDER BY e.occurred_at_ms DESC LIMIT {MAX_EXACT_TIMING_SCAN_ROWS}"
                    ));
                }
                let mut tstmt = conn.prepare(&t_sql)?;
                let trows = tstmt.query_map(rusqlite::params_from_iter(base_args.iter()), |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, i64>(3)?,
                        row.get::<_, i64>(4)?,
                    ))
                })?;
                let mut agg = TimingAggregator::default();
                for item in trows {
                    let (out_t, reas_t, dur, ttft, strm) = item?;
                    agg.add(out_t, reas_t, dur, ttft, strm);
                }
                if bounded_only {
                    agg.apply_quantiles_and_peak_only(&mut metrics);
                } else {
                    agg.apply_to(&mut metrics);
                }
            }
            total_opt = Some(metrics.event_count.max(0) as usize);
            summary_opt = Some(metrics);
        }

        let mut page_where = base_where;
        let mut page_args = base_args;
        if let Some((cur_ms, cur_dk)) = cursor {
            page_where
                .push("(e.occurred_at_ms < ? OR (e.occurred_at_ms = ? AND e.dedupe_key < ?))");
            page_args.push(rusqlite::types::Value::Integer(cur_ms));
            page_args.push(rusqlite::types::Value::Integer(cur_ms));
            page_args.push(rusqlite::types::Value::Text(cur_dk));
        }
        let page_where_clause = if page_where.is_empty() {
            String::new()
        } else {
            format!(" WHERE {}", page_where.join(" AND "))
        };
        page_args.push(rusqlite::types::Value::Integer((limit + 1) as i64));

        let list_sql = if has_search {
            format!(
                "SELECT e.dedupe_key, e.machine_id,
                        COALESCE(NULLIF(m.machine_name, ''), NULLIF(sp.machine_name, ''), e.machine_id),
                        e.agent, e.model, e.response_model, e.thinking_level, e.session_id, e.parent_session_id,
                        COALESCE(NULLIF(sp.title, ''), NULLIF(ss.display_name, ''), ''),
                        COALESCE(NULLIF(e.cwd, ''), NULLIF(sp.cwd, ''), NULLIF(ss.cwd, ''), ''),
                        e.occurred_at_ms, e.input_tokens, e.output_tokens, e.reasoning_tokens,
                        e.cache_write_tokens, e.cache_write_1h_tokens, e.cache_read_tokens,
                        e.reported_cost_usd, e.prompt_tier, e.duration_ms, e.ttft_ms, e.streaming_ms, e.is_turn_start
                 FROM usage_events e{join_clause}{page_where_clause}
                 ORDER BY e.occurred_at_ms DESC, e.dedupe_key DESC
                 LIMIT ?"
            )
        } else {
            format!(
                "SELECT e.dedupe_key, e.machine_id,
                        COALESCE(NULLIF(m.machine_name, ''), NULLIF(sp.machine_name, ''), e.machine_id),
                        e.agent, e.model, e.response_model, e.thinking_level, e.session_id, e.parent_session_id,
                        COALESCE(NULLIF(sp.title, ''), NULLIF(ss.display_name, ''), ''),
                        COALESCE(NULLIF(e.cwd, ''), NULLIF(sp.cwd, ''), NULLIF(ss.cwd, ''), ''),
                        e.occurred_at_ms, e.input_tokens, e.output_tokens, e.reasoning_tokens,
                        e.cache_write_tokens, e.cache_write_1h_tokens, e.cache_read_tokens,
                        e.reported_cost_usd, e.prompt_tier, e.duration_ms, e.ttft_ms, e.streaming_ms, e.is_turn_start
                 FROM (
                   SELECT dedupe_key, machine_id, agent, model, response_model, thinking_level, session_id, parent_session_id,
                          cwd, occurred_at_ms, input_tokens, output_tokens, reasoning_tokens,
                          cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                          reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start
                   FROM usage_events e{page_where_clause}
                   ORDER BY e.occurred_at_ms DESC, e.dedupe_key DESC
                   LIMIT ?
                 ) e{join_clause}
                 ORDER BY e.occurred_at_ms DESC, e.dedupe_key DESC"
            )
        };

        let mut stmt = conn.prepare(&list_sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(page_args.iter()), |row| {
            let dedupe_key: String = row.get(0)?;
            let machine_id: String = row.get(1)?;
            let machine_name: String = row.get(2)?;
            let agent: String = row.get(3)?;
            let model: String = row.get(4)?;
            let resp_model: String = row.get(5)?;
            let thinking_level: String = row.get(6)?;
            let session_id: String = row.get(7)?;
            let parent_sid: String = row.get(8)?;
            let raw_title: String = row.get(9)?;
            let cwd: String = row.get(10)?;
            let occurred_at_ms: i64 = row.get(11)?;
            let in_t: i64 = row.get(12)?;
            let out_t: i64 = row.get(13)?;
            let reas_t: i64 = row.get(14)?;
            let cw_t: i64 = row.get(15)?;
            let cw1h_t: i64 = row.get(16)?;
            let cr_t: i64 = row.get(17)?;
            let rep_opt: Option<f64> = row.get(18)?;
            let tier_i64: i64 = row.get(19)?;
            let dur_ms: i64 = row.get(20)?;
            let ttft_ms: i64 = row.get(21)?;
            let stream_ms: i64 = row.get(22)?;
            let is_turn: i64 = row.get(23)?;

            let mut m = UsageMetrics {
                input_tokens: in_t,
                output_tokens: out_t,
                reasoning_tokens: reas_t,
                cache_write_tokens: cw_t,
                cache_write_1h_tokens: cw1h_t,
                cache_read_tokens: cr_t,
                event_count: 1,
                ..UsageMetrics::default()
            };
            m.fill_derived();
            let prompt_tier = if tier_i64 > 0 {
                tier_i64.clamp(0, 2) as u8
            } else {
                prompt_context_tier(in_t, cr_t, cw_t)
            };
            let rep_val = rep_opt.unwrap_or(0.0);
            let has_rep = rep_val > 0.0;
            let est_cost = estimate_bucket_cost_usd(
                &lookup,
                &model,
                prompt_tier,
                cw1h_t,
                has_rep,
                rep_val,
                &m,
            );
            let (cost_source, priced) = match est_cost {
                Some(_) if has_rep => (Some(CostSource::Reported), true),
                Some(_) => (Some(CostSource::Estimated), true),
                None => (Some(CostSource::Unpriced), false),
            };
            let cache_saved_usd = estimate_bucket_cache_saved_usd(&lookup, &model, prompt_tier, cr_t)
                .filter(|&v| v > 0.0);
            let sp = resolve_call_speed(out_t, reas_t, dur_ms, ttft_ms, stream_ms);
            let title_fallback = if !raw_title.trim().is_empty() {
                Some(raw_title.trim().to_owned())
            } else {
                let base = cwd_base_name(&cwd);
                (!base.is_empty()).then(|| base.to_owned())
            };

            Ok(UsageEventItem {
                dedupe_key,
                machine_id,
                machine_name,
                agent,
                model,
                response_model: (!resp_model.is_empty()).then_some(resp_model),
                thinking_level: (!thinking_level.is_empty()).then_some(thinking_level),
                session_id: (!session_id.is_empty()).then_some(session_id),
                parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
                session_title: title_fallback,
                cwd: (!cwd.is_empty()).then_some(cwd),
                occurred_at_ms,
                input_tokens: in_t,
                output_tokens: out_t,
                reasoning_tokens: reas_t,
                cache_write_tokens: cw_t,
                cache_write_1h_tokens: cw1h_t,
                cache_read_tokens: cr_t,
                real_usage: m.real_usage,
                context_tokens: in_t.saturating_add(cr_t).saturating_add(cw_t),
                effective_output: sp.effective_output,
                cache_hit_rate: m.cache_hit_rate,
                estimated_cost_usd: est_cost,
                cache_saved_usd,
                cost_source,
                priced,
                prompt_tier,
                duration_ms: sp.duration_ms,
                ttft_ms: sp.ttft_ms,
                streaming_ms: sp.streaming_ms,
                tps: sp.tps,
                tps_mode: sp.tps_mode,
                buffered_tail: sp.buffered_tail,
                is_turn_start: is_turn != 0,
            })
        })?;

        let mut items = Vec::with_capacity(limit + 1);
        for item in rows {
            items.push(item?);
        }
        let has_more = items.len() > limit;
        if has_more {
            items.truncate(limit);
        }
        let next_cursor = if has_more {
            items
                .last()
                .map(|last| encode_usage_event_cursor(last.occurred_at_ms, &last.dedupe_key))
        } else {
            None
        };

        Ok(UsageEventsResponse {
            items,
            limit,
            has_more,
            next_cursor,
            total: total_opt,
            summary: summary_opt,
        })
    }

    fn lookup_model_price(&self, model_id: &str) -> Result<Option<ModelPriceInfo>, StoreError> {
        Ok(self.lookup_price_cached(model_id))
    }

    fn upsert_model_price(&self, price: &ModelPriceInfo, source: &str) -> Result<(), StoreError> {
        let id = normalize_model_id(&price.model_id);
        if id.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "model_id is required",
            )));
        }
        validate_model_price_floats(price)?;
        let now_ms = now_timestamp_ms();
        let existing = self.exact_price_cached(&id);
        let Some(mut merged) = prepare_merged_price(existing.clone(), price.clone(), source) else {
            return Ok(());
        };
        merged.updated_at_ms = Some(now_ms);
        let changed_rates = rates_changed(existing.as_ref(), &merged);

        let rows = self.with_immediate_tx(|tx| {
            write_price_row(tx, &merged, now_ms)?;
            load_all_prices(tx)
        })?;
        self.replace_price_cache(rows);

        if changed_rates {
            self.rebuild_session_rollups()?;
        }
        Ok(())
    }

    fn upsert_model_prices_batch(
        &self,
        prices: &[ModelPriceInfo],
        source: &str,
    ) -> Result<usize, StoreError> {
        let (upserted, any_rate_change) = self.upsert_model_prices_batch_no_rebuild(prices, source)?;
        if any_rate_change && upserted > 0 {
            self.rebuild_session_rollups()?;
        }
        Ok(upserted)
    }

    fn upsert_model_prices_batch_no_rebuild(
        &self,
        prices: &[ModelPriceInfo],
        source: &str,
    ) -> Result<(usize, bool), StoreError> {
        if prices.is_empty() {
            return Ok((0, false));
        }
        let now_ms = now_timestamp_ms();
        let mut any_rate_change = false;
        let mut upserted = 0_usize;

        let rows = self.with_immediate_tx(|tx| {
            let cur_rows = load_all_prices(tx)?;
            let mut cur_map: HashMap<String, ModelPriceInfo> =
                HashMap::with_capacity(cur_rows.len());
            for row in cur_rows {
                cur_map.insert(row.model_id.clone(), row);
            }
            for p in prices {
                if validate_model_price_floats(p).is_err() {
                    continue;
                }
                let id = normalize_model_id(&p.model_id);
                if id.is_empty() {
                    continue;
                }
                let existing = cur_map.get(&id).cloned();
                let Some(mut merged) = prepare_merged_price(existing.clone(), p.clone(), source)
                else {
                    continue;
                };
                merged.updated_at_ms = Some(now_ms);
                if rates_changed(existing.as_ref(), &merged) {
                    any_rate_change = true;
                }
                write_price_row(tx, &merged, now_ms)?;
                cur_map.insert(id, merged);
                upserted += 1;
            }
            load_all_prices(tx)
        })?;
        self.replace_price_cache(rows);

        Ok((upserted, any_rate_change && upserted > 0))
    }

    fn list_model_prices(&self) -> Result<Vec<ModelPriceInfo>, StoreError> {
        Ok(self.price_cache_snapshot())
    }
}
