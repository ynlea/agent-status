//! GitHub Copilot CLI 多源用量扫描器（`session-state`、`session-store.db`、`otel`）与上下文提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{sanitize_thinking_level, ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    estimate_any_tokens, estimate_text_tokens, is_injected_rules_text, reconcile_context_breakdown,
    ContextBucketAccumulator, MAX_CONTEXT_SCAN_BYTES,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_i64, first_non_empty, first_str,
    normalize_uncached_input, open_readonly_sqlite, parse_time_field_ms, parse_timestamp_str_ms,
    positive_finite_f64, read_jsonl_incremental, sanitize_response_model, sqlite_column_exists,
    sqlite_table_exists, unix_smart_time_ms, value_as_f64, value_as_i64,
};
use crate::ProviderError;

const COPILOT_NANO_AIU_PER_USD: f64 = 1e11;
const COPILOT_OVERLAP_JITTER_MS: u64 = 20;

/// 记录 `session-state` 已采集轮次的 `(session_id -> 毫秒时间戳列表)`，过滤 `session-store.db` ±20ms 重叠记录。
#[derive(Debug, Default)]
pub struct CopilotTurnIndex {
    by_session: HashMap<String, Vec<i64>>,
    dirty: bool,
}

impl CopilotTurnIndex {
    pub fn new() -> Self {
        Self {
            by_session: HashMap::with_capacity(16),
            dirty: false,
        }
    }

    pub fn add(&mut self, sid: &str, ts_ms: i64) {
        let trimmed = sid.trim();
        if trimmed.is_empty() || ts_ms <= 0 {
            return;
        }
        self.by_session
            .entry(trimmed.to_owned())
            .or_default()
            .push(ts_ms);
        self.dirty = true;
    }

    pub fn finalize(&mut self) {
        if !self.dirty {
            return;
        }
        for list in self.by_session.values_mut() {
            list.sort_unstable();
        }
        self.dirty = false;
    }

    /// 判断 `session-store.db` 行是否与 `session-state` 在 ±20ms 内重叠（定型后走二分查找）。
    pub fn overlaps(&self, sid: &str, ts_ms: i64) -> bool {
        let trimmed = sid.trim();
        if trimmed.is_empty() || ts_ms <= 0 {
            return false;
        }
        let Some(list) = self.by_session.get(trimmed) else {
            return false;
        };
        if list.is_empty() {
            return false;
        }
        if self.dirty {
            return list
                .iter()
                .any(|&t| t.abs_diff(ts_ms) <= COPILOT_OVERLAP_JITTER_MS);
        }
        let lower = ts_ms.saturating_sub(COPILOT_OVERLAP_JITTER_MS as i64);
        let pos = list.partition_point(|&t| t < lower);
        list.get(pos)
            .is_some_and(|&t| t.abs_diff(ts_ms) <= COPILOT_OVERLAP_JITTER_MS)
    }
}

/// 收集 Copilot CLI 的 `session-state/**/events.jsonl`、`session-store.db` 与 `otel/**/*.jsonl`。
/// 第四返回值 `has_primary` 指示是否存在主数据源，以便将 OTel 降级为仅计时补丁防止双计。
pub fn collect_copilot_usage_files(
    roots: &[PathBuf],
) -> (Vec<PathBuf>, Vec<PathBuf>, Vec<PathBuf>, bool) {
    let mut state_files = Vec::new();
    let mut store_dbs = Vec::new();
    let mut otel_files = Vec::new();

    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        let Ok(meta) = fs::metadata(root) else {
            continue;
        };
        if meta.is_file() {
            if root
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("db"))
            {
                store_dbs.push(root.clone());
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }

        let db_path = root.join("session-store.db");
        if fs::metadata(&db_path).is_ok_and(|m| m.is_file()) {
            store_dbs.push(db_path);
        }

        let state_dir = root.join("session-state");
        if fs::metadata(&state_dir).is_ok_and(|m| m.is_dir()) {
            state_files.extend(collect_files_recursive(&state_dir, |p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.eq_ignore_ascii_case("events.jsonl"))
            }));
        }

        let otel_dir = root.join("otel");
        if fs::metadata(&otel_dir).is_ok_and(|m| m.is_dir()) {
            otel_files.extend(collect_files_recursive(&otel_dir, |p| {
                p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("jsonl"))
            }));
        }
    }

    state_files.sort();
    state_files.dedup();
    store_dbs.sort();
    store_dbs.dedup();
    otel_files.sort();
    otel_files.dedup();
    let has_primary = !state_files.is_empty() || !store_dbs.is_empty();
    (state_files, store_dbs, otel_files, has_primary)
}

#[derive(Debug, Clone, Default)]
struct ShutdownSnap {
    ts_ms: i64,
    model: String,
    input: i64,
    output: i64,
    cache_read: i64,
    cache_write: i64,
    reasoning: i64,
}

/// 解析 `~/.copilot/session-state/<sid>/events.jsonl`（优先 `session.usage_record`，缺失时回退 `session.shutdown` 差值）。
pub fn parse_copilot_session_state_file(
    path: &Path,
    line_buf: &mut String,
    turn_index: Option<&mut CopilotTurnIndex>,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let fallback_at_ms = file
        .metadata()
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());

    let mut sid = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty() && *s != ".")
        .unwrap_or("unknown")
        .to_owned();
    let mut cwd = String::new();
    let mut current_model = String::new();
    let mut current_thinking_level = String::new();
    let mut expect_turn_start = true;

    let mut usage_events = Vec::new();
    let mut shutdowns = Vec::new();
    let mut reader = BufReader::new(file);
    let mut line_idx: usize = 0;

    loop {
        line_buf.clear();
        let n = reader
            .read_line(line_buf)
            .map_err(|source| ProviderError::Io {
                path: path.to_path_buf(),
                source,
            })?;
        if n == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) {
            let ev_type = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
            let data = rec.get("data").and_then(Value::as_object);
            match ev_type {
                "session.start" => {
                    if let Some(d) = data {
                        if let Some(s) = first_str(d, &["sessionId"]) {
                            sid = s;
                        }
                        if let Some(ctx) = d.get("context").and_then(Value::as_object) {
                            if let Some(c) = first_str(ctx, &["cwd", "gitRoot"]) {
                                cwd = c;
                            }
                        }
                    }
                }
                "user.message" => {
                    expect_turn_start = true;
                }
                "session.model_change" => {
                    if let Some(d) = data {
                        if let Some(m) = first_str(d, &["newModel"]) {
                            if m != "auto" {
                                current_model = m;
                            }
                        }
                        if d.contains_key("reasoningEffort") || d.contains_key("reasoning_effort") {
                            current_thinking_level =
                                first_str(d, &["reasoningEffort", "reasoning_effort"])
                                    .and_then(|s| sanitize_thinking_level(&s))
                                    .unwrap_or_default();
                        }
                    }
                }
                "session.usage_record" => {
                    if let Some(mut ev) = parse_copilot_usage_record(
                        &rec,
                        data,
                        &sid,
                        &current_model,
                        &current_thinking_level,
                        &cwd,
                        fallback_at_ms,
                        line_idx,
                    ) {
                        if expect_turn_start {
                            ev.is_turn_start = true;
                            expect_turn_start = false;
                        }
                        usage_events.push(ev);
                    }
                }
                "session.shutdown" => {
                    if let Some(metrics) = data
                        .and_then(|d| d.get("modelMetrics"))
                        .and_then(Value::as_object)
                    {
                        let ts_ms =
                            parse_time_field_ms(&rec, "timestamp").unwrap_or(fallback_at_ms);
                        for (model_name, raw_m) in metrics {
                            let Some(mm) = raw_m.as_object() else {
                                continue;
                            };
                            let u = mm
                                .get("usage")
                                .and_then(Value::as_object)
                                .unwrap_or(mm);
                            let resolved_model =
                                first_non_empty(&[model_name, &current_model, "unknown"])
                                    .unwrap_or("unknown")
                                    .to_owned();
                            shutdowns.push(ShutdownSnap {
                                ts_ms,
                                model: resolved_model,
                                input: first_i64(u, &["inputTokens", "input_tokens"]).unwrap_or(0),
                                output: first_i64(u, &["outputTokens", "output_tokens"])
                                    .unwrap_or(0),
                                cache_read: first_i64(u, &["cacheReadTokens", "cache_read_tokens"])
                                    .unwrap_or(0),
                                cache_write: first_i64(
                                    u,
                                    &["cacheWriteTokens", "cache_write_tokens"],
                                )
                                .unwrap_or(0),
                                reasoning: first_i64(u, &["reasoningTokens", "reasoning_tokens"])
                                    .unwrap_or(0),
                            });
                        }
                    }
                }
                _ => {}
            }
        }
        line_idx = line_idx.saturating_add(1);
    }

    let final_events = if !usage_events.is_empty() {
        if !cwd.is_empty() {
            for ev in &mut usage_events {
                if ev.cwd.is_none() {
                    ev.cwd = Some(cwd.clone());
                }
            }
        }
        usage_events
    } else {
        // 无逐次 usage_record 时回退到 shutdown 快照按模型求增量差值。
        let mut prev_by_model: HashMap<String, ShutdownSnap> = HashMap::with_capacity(4);
        let mut fallback_events = Vec::new();
        for (i, snap) in shutdowns.into_iter().enumerate() {
            let prev = prev_by_model.get(&snap.model).cloned().unwrap_or_default();
            let d_in = snap.input.saturating_sub(prev.input).max(0);
            let d_out = snap.output.saturating_sub(prev.output).max(0);
            let d_cr = snap.cache_read.saturating_sub(prev.cache_read).max(0);
            let d_cw = snap.cache_write.saturating_sub(prev.cache_write).max(0);
            let d_re = snap.reasoning.saturating_sub(prev.reasoning).max(0);
            let billed_in = normalize_uncached_input(d_in, d_cr, d_cw, true);
            let model_key = snap.model.clone();
            let ts_ms = snap.ts_ms;
            prev_by_model.insert(model_key.clone(), snap);
            if billed_in == 0 && d_out == 0 && d_cr == 0 && d_cw == 0 && d_re == 0 {
                continue;
            }
            fallback_events.push(UsageEvent {
                dedupe_key: format!("copilot:shutdown:{sid}:{model_key}:{ts_ms}:{i}"),
                machine_id: None,
                agent: String::from("copilot"),
                account_key: None,
                model: Some(model_key),
                response_model: None,
                thinking_level: sanitize_thinking_level(&current_thinking_level),
                session_id: (!sid.is_empty()).then(|| sid.clone()),
                parent_session_id: None,
                session_title: None,
                cwd: (!cwd.is_empty()).then(|| cwd.clone()),
                occurred_at_ms: ts_ms,
                input_tokens: billed_in,
                output_tokens: d_out,
                reasoning_tokens: d_re,
                cache_write_tokens: d_cw,
                cache_write_1h_tokens: 0,
                cache_read_tokens: d_cr,
                reported_cost_usd: None,
                duration_ms: 0,
                ttft_ms: 0,
                streaming_ms: 0,
                is_turn_start: false,
            });
        }
        fallback_events
    };

    if let Some(idx) = turn_index {
        for ev in &final_events {
            if let Some(ev_sid) = ev.session_id.as_deref() {
                idx.add(ev_sid, ev.occurred_at_ms);
            }
        }
    }

    Ok(final_events)
}

fn parse_copilot_usage_record(
    rec: &Map<String, Value>,
    data: Option<&Map<String, Value>>,
    sid: &str,
    current_model: &str,
    current_thinking_level: &str,
    cwd: &str,
    fallback_at_ms: i64,
    line_idx: usize,
) -> Option<UsageEvent> {
    let u = data
        .and_then(|d| d.get("usage").and_then(Value::as_object))
        .or(data)?;

    let raw_in = first_i64(u, &["input_tokens", "inputTokens"]).unwrap_or(0);
    let out = first_i64(u, &["output_tokens", "outputTokens"])
        .unwrap_or(0)
        .max(0);
    let cr = first_i64(u, &["cache_read_tokens", "cacheReadTokens"])
        .unwrap_or(0)
        .max(0);
    let cw = first_i64(u, &["cache_write_tokens", "cacheWriteTokens"])
        .unwrap_or(0)
        .max(0);
    let re = first_i64(u, &["reasoning_tokens", "reasoningTokens"])
        .unwrap_or(0)
        .max(0);
    let in_tok = normalize_uncached_input(raw_in, cr, cw, true);
    if in_tok == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 {
        return None;
    }

    let req_model = first_str(u, &["model"])
        .or_else(|| data.and_then(|d| first_str(d, &["model"])))
        .or_else(|| (!current_model.is_empty()).then(|| current_model.to_owned()))
        .unwrap_or_default();
    let raw_resp_model = first_str(u, &["response_model", "copilot_usage_model"]);
    let resp_model = raw_resp_model
        .as_deref()
        .and_then(sanitize_response_model);
    let model = pick_copilot_display_model(&req_model, raw_resp_model.as_deref().unwrap_or(""));

    let occurred_at_ms = parse_time_field_ms(rec, "timestamp")
        .or_else(|| parse_time_field_ms(u, "created_at"))
        .unwrap_or(fallback_at_ms);

    let id = first_str(rec, &["id"])
        .or_else(|| first_str(u, &["id"]))
        .unwrap_or_else(|| format!("{line_idx}:{occurred_at_ms}"));

    // Copilot 的 usage.cost 是配额倍率而非美元，仅从 copilotUsage.totalNanoAiu 换算真实美元费用。
    let reported_cost_usd = u
        .get("copilotUsage")
        .and_then(Value::as_object)
        .and_then(|cu| first_i64(cu, &["totalNanoAiu", "total_nano_aiu"]))
        .filter(|&nano| nano > 0)
        .and_then(|nano| positive_finite_f64(nano as f64 / COPILOT_NANO_AIU_PER_USD));

    let dur_ms = first_i64(u, &["duration", "duration_ms", "durationMs"])
        .unwrap_or(0)
        .max(0);
    let thinking_level = first_str(u, &["reasoningEffort", "reasoning_effort"])
        .or_else(|| data.and_then(|d| first_str(d, &["reasoningEffort", "reasoning_effort"])))
        .or_else(|| first_str(rec, &["reasoningEffort", "reasoning_effort"]))
        .and_then(|s| sanitize_thinking_level(&s))
        .or_else(|| sanitize_thinking_level(current_thinking_level));

    Some(UsageEvent {
        dedupe_key: format!("copilot:state:{sid}:{id}"),
        machine_id: None,
        agent: String::from("copilot"),
        account_key: None,
        model: Some(model),
        response_model: resp_model,
        thinking_level,
        session_id: (!sid.is_empty()).then(|| sid.to_owned()),
        parent_session_id: None,
        session_title: None,
        cwd: (!cwd.is_empty()).then(|| cwd.to_owned()),
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out,
        reasoning_tokens: re,
        cache_write_tokens: cw,
        cache_write_1h_tokens: 0,
        cache_read_tokens: cr,
        reported_cost_usd,
        duration_ms: dur_ms,
        ttft_ms: 0,
        streaming_ms: 0,
        is_turn_start: false,
    })
}

/// 只读扫描 `~/.copilot/session-store.db`，按 `e.id > watermark` 续读并跳过与 `session-state` ±20ms 重叠记录。
pub fn parse_copilot_session_store_db(
    db_path: &Path,
    watermark: i64,
    turn_index: &CopilotTurnIndex,
) -> Result<(Vec<UsageEvent>, i64), ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "assistant_usage_events") {
        return Ok((Vec::new(), watermark));
    }

    let nano_expr = if sqlite_column_exists(&conn, "assistant_usage_events", "total_nano_aiu") {
        "COALESCE(e.total_nano_aiu, 0)"
    } else {
        "0"
    };
    let dur_expr = if sqlite_column_exists(&conn, "assistant_usage_events", "duration_ms") {
        "COALESCE(e.duration_ms, 0)"
    } else {
        "0"
    };

    let has_sessions = sqlite_table_exists(&conn, "sessions");
    let (cwd_expr, sess_created_expr, title_expr, join_clause) = if has_sessions {
        let cwd_col = if sqlite_column_exists(&conn, "sessions", "cwd") {
            "COALESCE(s.cwd, '')"
        } else {
            "''"
        };
        let created_col = if sqlite_column_exists(&conn, "sessions", "created_at") {
            "COALESCE(s.created_at, '')"
        } else {
            "''"
        };
        let title_col = if sqlite_column_exists(&conn, "sessions", "summary") {
            "COALESCE(s.summary, '')"
        } else if sqlite_column_exists(&conn, "sessions", "title") {
            "COALESCE(s.title, '')"
        } else {
            "''"
        };
        (
            cwd_col,
            created_col,
            title_col,
            " LEFT JOIN sessions s ON s.id = e.session_id",
        )
    } else {
        ("''", "''", "''", "")
    };

    let effort_expr = if sqlite_column_exists(&conn, "assistant_usage_events", "reasoning_effort") {
        "COALESCE(e.reasoning_effort, '')"
    } else {
        "''"
    };
    let sql = format!(
        "SELECT e.id, COALESCE(e.session_id,''), COALESCE(e.model,''), COALESCE(e.copilot_usage_model,''), \
         COALESCE(e.input_tokens,0), COALESCE(e.output_tokens,0), COALESCE(e.cache_read_tokens,0), \
         COALESCE(e.cache_write_tokens,0), COALESCE(e.reasoning_tokens,0), {nano_expr}, {dur_expr}, \
         COALESCE(e.created_at,''), {cwd_expr}, {sess_created_expr}, {title_expr}, {effort_expr} \
         FROM assistant_usage_events e{join_clause} \
         WHERE e.id > ?1 ORDER BY e.id ASC"
    );

    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([watermark], |row| {
        Ok((
            row.get::<_, i64>(0)?,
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
            row.get::<_, String>(11)?,
            row.get::<_, String>(12)?,
            row.get::<_, String>(13)?,
            row.get::<_, String>(14)?,
            row.get::<_, String>(15)?,
        ))
    })?;

    let mut events = Vec::new();
    let mut max_wm = watermark;

    for row_res in rows {
        let (
            id,
            raw_sid,
            model,
            copilot_model,
            raw_in,
            raw_out,
            raw_cr,
            raw_cw,
            raw_re,
            nano_aiu,
            dur_ms,
            created_at,
            cwd,
            sess_created_at,
            title,
            reasoning_effort,
        ) = row_res?;
        if id > max_wm {
            max_wm = id;
        }
        let sid = raw_sid.trim();
        if sid.is_empty() {
            continue;
        }
        let cr = raw_cr.max(0);
        let cw = raw_cw.max(0);
        let out = raw_out.max(0);
        let re = raw_re.max(0);
        let in_tok = normalize_uncached_input(raw_in, cr, cw, true);
        if in_tok == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 && nano_aiu <= 0 {
            continue;
        }

        let occurred_at_ms = parse_timestamp_str_ms(&created_at)
            .or_else(|| parse_timestamp_str_ms(&sess_created_at))
            .unwrap_or_else(now_timestamp_ms);
        if turn_index.overlaps(sid, occurred_at_ms) {
            continue;
        }

        let reported_cost_usd = (nano_aiu > 0)
            .then(|| nano_aiu as f64 / COPILOT_NANO_AIU_PER_USD)
            .and_then(positive_finite_f64);
        let resp_raw = copilot_model.trim();
        let response_model = sanitize_response_model(resp_raw);
        let display_model = pick_copilot_display_model(&model, resp_raw);
        let clean_title = clean_session_title_candidate(&title, 48);
        let clean_cwd = cwd.trim();

        events.push(UsageEvent {
            dedupe_key: format!("copilot:store:{sid}:{id}"),
            machine_id: None,
            agent: String::from("copilot"),
            account_key: None,
            model: Some(display_model),
            response_model,
            thinking_level: sanitize_thinking_level(&reasoning_effort),
            session_id: Some(sid.to_owned()),
            parent_session_id: None,
            session_title: (!clean_title.is_empty()).then_some(clean_title),
            cwd: (!clean_cwd.is_empty()).then(|| clean_cwd.to_owned()),
            occurred_at_ms,
            input_tokens: in_tok,
            output_tokens: out,
            reasoning_tokens: re,
            cache_write_tokens: cw,
            cache_write_1h_tokens: 0,
            cache_read_tokens: cr,
            reported_cost_usd,
            duration_ms: dur_ms.max(0),
            ttft_ms: 0,
            streaming_ms: 0,
            is_turn_start: false,
        });
    }

    Ok((events, max_wm))
}

/// 按字节偏移增量解析 Copilot OpenTelemetry JSONL 导出（仅在无主数据源时作用量源）。
pub fn parse_copilot_otel_file(
    path: &Path,
    from_offset: u64,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64), ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let fallback_at_ms = file_mtime_ms(&meta);
    let base_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("otel.jsonl")
        .to_owned();
    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown")
        .to_owned();

    let mut events = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(32);

    let (new_offset, file_size) =
        read_jsonl_incremental(path, from_offset, line_buf, |line_start, trimmed| {
            if !trimmed.contains("gen_ai.usage") {
                return;
            }
            if let Some(ev) = parse_copilot_otel_line(
                trimmed,
                &base_name,
                &file_stem,
                line_start,
                fallback_at_ms,
            ) {
                if seen.insert(ev.dedupe_key.clone()) {
                    events.push(ev);
                }
            }
        })?;

    Ok((events, new_offset, file_size))
}

fn parse_copilot_otel_line(
    line: &str,
    base_name: &str,
    file_stem: &str,
    line_start: u64,
    fallback_at_ms: i64,
) -> Option<UsageEvent> {
    let parsed: Value = serde_json::from_str(line).ok()?;
    let rec = parsed.as_object()?;
    let attrs = rec
        .get("attributes")
        .and_then(Value::as_object)
        .unwrap_or(rec);

    let raw_in = first_i64(attrs, &["gen_ai.usage.input_tokens", "input_tokens"]).unwrap_or(0);
    let out = first_i64(attrs, &["gen_ai.usage.output_tokens", "output_tokens"])
        .unwrap_or(0)
        .max(0);
    let cr = first_i64(
        attrs,
        &["gen_ai.usage.cache_read.input_tokens", "cache_read_tokens"],
    )
    .unwrap_or(0)
    .max(0);
    let cw = first_i64(
        attrs,
        &[
            "gen_ai.usage.cache_creation.input_tokens",
            "cache_write_tokens",
        ],
    )
    .unwrap_or(0)
    .max(0);
    let re = first_i64(attrs, &["gen_ai.usage.reasoning_tokens", "reasoning_tokens"])
        .unwrap_or(0)
        .max(0);
    let in_tok = normalize_uncached_input(raw_in, cr, cw, true);
    if in_tok == 0 && out == 0 && cr == 0 && cw == 0 && re == 0 {
        return None;
    }

    let req_model = first_str(attrs, &["gen_ai.request.model", "model"]).unwrap_or_default();
    let resp_raw = first_str(attrs, &["gen_ai.response.model", "response_model"]);
    let response_model = resp_raw.as_deref().and_then(sanitize_response_model);
    let model = pick_copilot_display_model(&req_model, resp_raw.as_deref().unwrap_or(""));

    let (dur_ms, ttft_ms, stream_ms, otel_at_ms) = extract_otel_timing_from_map(rec, attrs);
    let occurred_at_ms = otel_at_ms
        .or_else(|| parse_time_field_ms(rec, "timestamp"))
        .unwrap_or(fallback_at_ms);

    let sid = first_str(attrs, &["session.id", "gen_ai.conversation.id"])
        .unwrap_or_else(|| file_stem.to_owned());
    let span_id = first_str(rec, &["spanId", "span_id"])
        .unwrap_or_else(|| format!("off:{line_start}"));

    Some(UsageEvent {
        dedupe_key: format!("copilot:otel:{base_name}:{span_id}"),
        machine_id: None,
        agent: String::from("copilot"),
        account_key: None,
        model: Some(model),
        response_model,
        thinking_level: first_str(attrs, &["gen_ai.request.reasoning_effort", "reasoning_effort", "reasoningEffort"])
            .and_then(|s| sanitize_thinking_level(&s)),
        session_id: (!sid.is_empty()).then_some(sid),
        parent_session_id: None,
        session_title: None,
        cwd: None,
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out,
        reasoning_tokens: re,
        cache_write_tokens: cw,
        cache_write_1h_tokens: 0,
        cache_read_tokens: cr,
        reported_cost_usd: None,
        duration_ms: dur_ms,
        ttft_ms,
        streaming_ms: stream_ms,
        is_turn_start: false,
    })
}

fn pick_copilot_display_model(req_model: &str, resp_model: &str) -> String {
    let req = req_model.trim();
    let resp = resp_model.trim();
    // 请求为 auto 路由占位时优先采用实际计费模型，保障下游价表匹配。
    if !req.is_empty()
        && !req.eq_ignore_ascii_case("auto")
        && !req.eq_ignore_ascii_case("copilot-auto")
    {
        return req.to_owned();
    }
    first_non_empty(&[resp, req, "unknown"])
        .unwrap_or("unknown")
        .to_owned()
}

fn extract_otel_timing_from_map(
    rec: &Map<String, Value>,
    attrs: &Map<String, Value>,
) -> (i64, i64, i64, Option<i64>) {
    let mut ttft_ms = first_i64(
        attrs,
        &[
            "ttft_ms",
            "ttftMs",
            "time_to_first_token_ms",
            "first_token_ms",
            "duration_to_first_token_ms",
            "copilot_chat.time_to_first_token",
            "qwen.ttft_ms",
        ],
    )
    .unwrap_or(0)
    .max(0);
    if ttft_ms == 0 {
        ttft_ms = first_i64(rec, &["ttft_ms", "ttftMs", "time_to_first_token_ms"])
            .unwrap_or(0)
            .max(0);
    }
    if ttft_ms == 0 {
        for key in [
            "gen_ai.server.time_to_first_token",
            "gen_ai.response.time_to_first_chunk",
            "github.copilot.time_to_first_chunk",
            "time_to_first_chunk",
        ] {
            if let Some(sec) = attrs.get(key).and_then(value_as_f64) {
                if sec > 0.0 {
                    ttft_ms = (sec * 1000.0).round() as i64;
                    break;
                }
            }
        }
    }

    let mut dur_ms = first_i64(
        attrs,
        &[
            "duration_ms",
            "durationMs",
            "latency_ms",
            "api_latency_ms",
            "total_duration_ms",
        ],
    )
    .unwrap_or(0)
    .max(0);
    if dur_ms == 0 {
        dur_ms = first_i64(rec, &["duration_ms", "durationMs", "latency_ms"])
            .unwrap_or(0)
            .max(0);
    }
    if dur_ms == 0 {
        dur_ms = rec
            .get("duration")
            .and_then(parse_otel_hr_duration_ms)
            .or_else(|| attrs.get("duration").and_then(parse_otel_hr_duration_ms))
            .unwrap_or(0);
    }

    let start_ms = first_otel_time_ms(rec, &["startTime", "startTimeUnixNano", "start_time"]);
    let end_ms = first_otel_time_ms(rec, &["endTime", "endTimeUnixNano", "end_time"]);
    if dur_ms == 0 {
        if let (Some(s), Some(e)) = (start_ms, end_ms) {
            if e > s {
                dur_ms = e.saturating_sub(s);
            }
        }
    }
    if dur_ms == 0 {
        for key in [
            "gen_ai.client.operation.duration",
            "http.client.duration",
            "duration_sec",
        ] {
            if let Some(sec) = attrs.get(key).and_then(value_as_f64) {
                if sec > 0.0 {
                    dur_ms = (sec * 1000.0).round() as i64;
                    break;
                }
            }
        }
    }

    let mut stream_ms = first_i64(
        attrs,
        &["streaming_ms", "streamingMs", "decode_ms", "generation_ms"],
    )
    .unwrap_or(0)
    .max(0);
    if stream_ms == 0 && ttft_ms > 0 && dur_ms > ttft_ms {
        stream_ms = dur_ms.saturating_sub(ttft_ms);
    }
    if dur_ms == 0 && ttft_ms > 0 && stream_ms > 0 {
        dur_ms = ttft_ms.saturating_add(stream_ms);
    }

    let at_ms = end_ms
        .or_else(|| {
            first_otel_time_ms(rec, &["timestamp", "timeUnixNano", "observedTimeUnixNano"])
        })
        .or(start_ms);

    (dur_ms, ttft_ms, stream_ms, at_ms)
}

fn parse_otel_hr_duration_ms(val: &Value) -> Option<i64> {
    match val {
        Value::Array(arr) if arr.len() == 2 => {
            let sec = arr.first().and_then(value_as_i64).unwrap_or(0);
            let nsec = arr.get(1).and_then(value_as_i64).unwrap_or(0);
            let ms = sec.saturating_mul(1_000).saturating_add(nsec / 1_000_000);
            (ms > 0).then_some(ms)
        }
        Value::Number(_) => value_as_f64(val)
            .filter(|&f| f > 0.0)
            .map(|f| f.round() as i64),
        _ => None,
    }
}

fn first_otel_time_ms(map: &Map<String, Value>, keys: &[&str]) -> Option<i64> {
    for key in keys {
        if let Some(val) = map.get(*key) {
            if let Some(ms) = parse_otel_time_value_ms(val) {
                return Some(ms);
            }
        }
    }
    None
}

fn parse_otel_time_value_ms(val: &Value) -> Option<i64> {
    match val {
        Value::Array(arr) if arr.len() == 2 => {
            let sec = arr.first().and_then(value_as_i64).unwrap_or(0);
            let nsec = arr.get(1).and_then(value_as_i64).unwrap_or(0);
            if sec > 1_000_000_000 {
                Some(sec.saturating_mul(1_000).saturating_add(nsec / 1_000_000))
            } else {
                None
            }
        }
        Value::String(s) => {
            let t = s.trim();
            if t.is_empty() {
                return None;
            }
            if let Ok(n) = t.parse::<i64>() {
                return unix_smart_time_ms(n);
            }
            parse_timestamp_str_ms(t)
        }
        Value::Number(_) => value_as_i64(val).and_then(unix_smart_time_ms),
        _ => None,
    }
}

/// 从 Copilot `~/.copilot/session-state/<sid>/events.jsonl` 提取上下文窗口构成快照。
pub fn parse_copilot_context_breakdown(
    path: &Path,
    line_buf: &mut String,
) -> Result<Option<SessionContextBreakdown>, ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    if meta.is_dir() || meta.len() == 0 || meta.len() > MAX_CONTEXT_SCAN_BYTES {
        return Ok(None);
    }
    let file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let mut reader = BufReader::new(file);

    let mut sid = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("unknown")
        .to_owned();
    let mut acc = ContextBucketAccumulator::default();
    let mut tool_map: HashMap<String, (String, String)> = HashMap::with_capacity(16);
    let mut anchor = 0_i64;
    let mut model = String::new();
    let mut last_at_ms = 0_i64;

    loop {
        line_buf.clear();
        let n = reader
            .read_line(line_buf)
            .map_err(|source| ProviderError::Io {
                path: path.to_path_buf(),
                source,
            })?;
        if n == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if let Some(ts) = parse_time_field_ms(&rec, "timestamp") {
            last_at_ms = last_at_ms.max(ts);
        }
        let ev_type = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let Some(data) = rec.get("data").and_then(Value::as_object) else {
            continue;
        };

        match ev_type {
            "session.start" => {
                if let Some(s) = first_str(data, &["sessionId"]) {
                    sid = s;
                }
            }
            "session.model_change" => {
                if let Some(m) = first_str(data, &["newModel"]) {
                    if m != "auto" {
                        model = m;
                    }
                }
            }
            "system.message" => {
                let txt = data.get("content").and_then(Value::as_str).unwrap_or("");
                let toks = estimate_text_tokens(txt);
                let is_dev = data
                    .get("role")
                    .and_then(Value::as_str)
                    .is_some_and(|r| r.eq_ignore_ascii_case("developer"));
                if is_dev && is_injected_rules_text(txt) {
                    acc.user_rules = acc.user_rules.saturating_add(toks);
                } else {
                    acc.system_prompt = acc.system_prompt.saturating_add(toks);
                }
            }
            "user.message" => {
                let toks = data
                    .get("content")
                    .map_or(0, estimate_any_tokens)
                    .saturating_add(
                        data.get("transformedContent")
                            .map_or(0, estimate_any_tokens),
                    )
                    .saturating_add(data.get("attachments").map_or(0, estimate_any_tokens));
                acc.user_messages = acc.user_messages.saturating_add(toks);
            }
            "assistant.message" => {
                let toks = data
                    .get("content")
                    .map_or(0, estimate_any_tokens)
                    .saturating_add(data.get("reasoningText").map_or(0, estimate_any_tokens));
                acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
            }
            "tool.execution_start" => {
                let cid = first_str(data, &["toolCallId"]).unwrap_or_default();
                let tname = first_str(data, &["toolName"]).unwrap_or_default();
                let mcp_srv =
                    first_str(data, &["mcpServerName", "mcpConfigServerName"]).unwrap_or_default();
                if !cid.is_empty() {
                    tool_map.insert(cid, (tname.clone(), mcp_srv.clone()));
                }
                let toks = estimate_text_tokens(&tname)
                    .saturating_add(data.get("arguments").map_or(0, estimate_any_tokens));
                if !mcp_srv.is_empty() {
                    acc.mcp_tools = acc.mcp_tools.saturating_add(toks);
                } else {
                    acc.add_tool_tokens(&tname, toks);
                }
            }
            "tool.execution_complete" => {
                let cid = first_str(data, &["toolCallId"]).unwrap_or_default();
                let mut toks = 0_i64;
                if let Some(res) = data.get("result").and_then(Value::as_object) {
                    toks = toks
                        .saturating_add(res.get("content").map_or(0, estimate_any_tokens))
                        .saturating_add(res.get("contents").map_or(0, estimate_any_tokens));
                }
                if let Some(err_obj) = data.get("error").and_then(Value::as_object) {
                    if let Some(msg) = err_obj.get("message").and_then(Value::as_str) {
                        toks = toks.saturating_add(estimate_text_tokens(msg));
                    }
                }
                if let Some((tname, mcp_srv)) = tool_map.get(&cid) {
                    if !mcp_srv.is_empty() {
                        acc.mcp_tools = acc.mcp_tools.saturating_add(toks);
                    } else {
                        acc.add_tool_tokens(tname, toks);
                    }
                } else {
                    acc.add_tool_tokens("", toks);
                }
            }
            "skill.invoked" => {
                let toks = data
                    .get("content")
                    .map_or(0, estimate_any_tokens)
                    .saturating_add(
                        data.get("skillName")
                            .and_then(Value::as_str)
                            .map_or(0, estimate_text_tokens),
                    )
                    .saturating_add(
                        data.get("name")
                            .and_then(Value::as_str)
                            .map_or(0, estimate_text_tokens),
                    );
                acc.skills = acc.skills.saturating_add(toks);
            }
            "subagent.started" | "subagent.completed" => {
                let toks = data
                    .get("summary")
                    .map_or(0, estimate_any_tokens)
                    .saturating_add(data.get("result").map_or(0, estimate_any_tokens))
                    .saturating_add(
                        data.get("agentDescription")
                            .and_then(Value::as_str)
                            .map_or(0, estimate_text_tokens),
                    );
                acc.subagent_notices = acc.subagent_notices.saturating_add(toks);
            }
            "session.compaction_complete" => {
                let sum_txt = data
                    .get("summaryContent")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                acc.reset_for_compaction(estimate_text_tokens(sum_txt));
                if let Some(post) = first_i64(data, &["postCompactionTokens"]) {
                    if post > 0 {
                        anchor = post;
                    }
                }
            }
            "session.usage_record" => {
                let u = data
                    .get("usage")
                    .and_then(Value::as_object)
                    .unwrap_or(data);
                if let Some(m) = first_str(u, &["copilot_usage_model", "model"])
                    .or_else(|| first_str(data, &["model"]))
                {
                    model = m;
                }
                // Copilot usage_record.input_tokens 已包含缓存读与缓存写。
                if let Some(raw_in) = first_i64(u, &["input_tokens", "inputTokens"]) {
                    if raw_in > 0 {
                        anchor = raw_in;
                    }
                }
            }
            _ => {}
        }
    }

    let updated_at_ms = if last_at_ms > 0 {
        last_at_ms
    } else {
        file_mtime_ms(&meta)
    };
    let mut snap = SessionContextBreakdown {
        agent: String::from("copilot"),
        session_id: sid,
        model: (!model.is_empty()).then_some(model),
        context_used: 0,
        context_limit: 0,
        request_budget: 0,
        source: ContextBreakdownSource::Estimated,
        updated_at_ms,
        tool_results: 0,
        assistant_replies: 0,
        subagent_notices: 0,
        system_tools: 0,
        user_rules: 0,
        system_prompt: 0,
        compaction_summary: 0,
        skills: 0,
        mcp_tools: 0,
        user_messages: 0,
        system_overhead: 0,
    };
    acc.copy_into(&mut snap);
    Ok(reconcile_context_breakdown(&mut snap, anchor, true).then_some(snap))
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{
        collect_copilot_usage_files, parse_copilot_context_breakdown, parse_copilot_otel_file,
        parse_copilot_session_state_file, parse_copilot_session_store_db, CopilotTurnIndex,
    };

    #[test]
    fn copilot_state_cross_dedup_nano_aiu_and_ignore_quota_multiplier()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let state_dir = dir.path().join("session-state").join("cp-s1");
        let otel_dir = dir.path().join("otel");
        fs::create_dir_all(&state_dir)?;
        fs::create_dir_all(&otel_dir)?;

        let state_path = state_dir.join("events.jsonl");
        let state_body = concat!(
            "{\"type\":\"session.start\",\"timestamp\":\"2026-11-22T10:00:00Z\",\"data\":{\"sessionId\":\"cp-s1\",\"context\":{\"cwd\":\"/work/cp\"}}}\n",
            "{\"type\":\"user.message\",\"timestamp\":\"2026-11-22T10:00:01Z\",\"data\":{\"content\":\"inspect repo\"}}\n",
            "{\"type\":\"session.usage_record\",\"id\":\"ur1\",\"timestamp\":\"2026-11-22T10:00:05.000Z\",\"data\":{\"usage\":{\"model\":\"auto\",\"copilot_usage_model\":\"gpt-5.2\",\"input_tokens\":1000,\"output_tokens\":50,\"cache_read_tokens\":700,\"cache_write_tokens\":0,\"cost\":14.0,\"duration\":1500,\"copilotUsage\":{\"totalNanoAiu\":181977250}}}}\n",
            "{\"type\":\"session.usage_record\",\"id\":\"ur2\",\"timestamp\":\"2026-11-22T10:00:09.000Z\",\"data\":{\"usage\":{\"model\":\"gpt-5.2\",\"inputTokens\":500,\"outputTokens\":50,\"cost\":14.0}}}\n"
        );
        fs::write(&state_path, state_body)?;

        let db_path = dir.path().join("session-store.db");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, created_at TEXT, summary TEXT);
             CREATE TABLE assistant_usage_events (
               id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, model TEXT, copilot_usage_model TEXT,
               input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER,
               reasoning_tokens INTEGER, total_nano_aiu INTEGER, duration_ms INTEGER, created_at TEXT
             );
             INSERT INTO sessions VALUES ('cp-s1', '/work/cp', '2026-11-22T10:00:00Z', 'Copilot Task');
             INSERT INTO assistant_usage_events(session_id, model, copilot_usage_model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, total_nano_aiu, duration_ms, created_at)
             VALUES ('cp-s1', 'gpt-5.2', 'gpt-5.2', 1000, 50, 700, 0, 0, 181977250, 1500, '2026-11-22T10:00:05.015Z');
             INSERT INTO assistant_usage_events(session_id, model, copilot_usage_model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, total_nano_aiu, duration_ms, created_at)
             VALUES ('cp-s1', 'gpt-5.2', '', 400, 30, 100, 0, 5, 0, 800, '2026-11-22T10:01:00.000Z');",
        )?;
        drop(conn);

        let otel_path = otel_dir.join("trace.jsonl");
        fs::write(
            &otel_path,
            "{\"spanId\":\"sp-1\",\"startTime\":[1795341600,0],\"endTime\":[1795341602,0],\"attributes\":{\"session.id\":\"cp-s1\",\"gen_ai.request.model\":\"gpt-5.2\",\"gen_ai.usage.input_tokens\":500,\"gen_ai.usage.output_tokens\":40,\"gen_ai.usage.cache_read.input_tokens\":200,\"gen_ai.server.time_to_first_token\":0.5}}\n",
        )?;

        let (states, dbs, otels, has_primary) =
            collect_copilot_usage_files(&[dir.path().to_path_buf()]);
        assert!(has_primary);
        assert_eq!(states.len(), 1);
        assert_eq!(dbs.len(), 1);
        assert_eq!(otels.len(), 1);

        let mut buf = String::new();
        let mut turn_idx = CopilotTurnIndex::new();
        let state_evs =
            parse_copilot_session_state_file(&state_path, &mut buf, Some(&mut turn_idx))?;
        // 校验 ±20ms 边界（定型前后一致：20ms 命中，21ms 放行）
        let t0 = state_evs.first().map(|e| e.occurred_at_ms).unwrap_or(0);
        assert!(turn_idx.overlaps("cp-s1", t0 + 20));
        assert!(!turn_idx.overlaps("cp-s1", t0 + 21));
        turn_idx.finalize();
        assert!(turn_idx.overlaps("cp-s1", t0 - 20));
        assert!(!turn_idx.overlaps("cp-s1", t0 - 21));
        assert_eq!(state_evs.len(), 2);

        let ev0 = state_evs.first().ok_or("missing state ev0")?;
        // auto 请求回落到实际计费模型 gpt-5.2
        assert_eq!(ev0.model.as_deref(), Some("gpt-5.2"));
        assert_eq!(ev0.input_tokens, 300);
        assert_eq!(ev0.cache_read_tokens, 700);
        assert_eq!(ev0.duration_ms, 1500);
        assert!(ev0.is_turn_start);
        let cost0 = ev0.reported_cost_usd.ok_or("missing nano aiu cost")?;
        assert!((cost0 - 0.001_819_772_5).abs() < 1e-8);

        // ur2 仅携带配额倍率 cost=14.0，必须忽略不得视为美元成本
        let ev1 = state_evs.get(1).ok_or("missing state ev1")?;
        assert_eq!(ev1.reported_cost_usd, None);

        // 第 1 条 DB 行在 +15ms（±20ms 内）被去重跳过，仅保留第 2 条
        let (db_evs, wm) = parse_copilot_session_store_db(&db_path, 0, &turn_idx)?;
        assert_eq!(wm, 2);
        assert_eq!(db_evs.len(), 1);
        let db_ev = db_evs.first().ok_or("missing db event")?;
        assert_eq!(db_ev.dedupe_key, "copilot:store:cp-s1:2");
        assert_eq!(db_ev.input_tokens, 300);
        assert_eq!(db_ev.reasoning_tokens, 5);
        assert_eq!(db_ev.session_title.as_deref(), Some("Copilot Task"));

        // 单独验证 OTel 解析（无主源场景使用）
        let (otel_evs, _, _) = parse_copilot_otel_file(&otel_path, 0, &mut buf)?;
        assert_eq!(otel_evs.len(), 1);
        let otel_ev = otel_evs.first().ok_or("missing otel event")?;
        assert_eq!(otel_ev.dedupe_key, "copilot:otel:trace.jsonl:sp-1");
        assert_eq!(otel_ev.input_tokens, 300);
        assert_eq!(otel_ev.duration_ms, 2000);
        assert_eq!(otel_ev.ttft_ms, 500);
        assert_eq!(otel_ev.streaming_ms, 1500);
        Ok(())
    }

    #[test]
    fn copilot_shutdown_fallback_and_context_breakdown() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let state_dir = dir.path().join("cp-ctx");
        fs::create_dir_all(&state_dir)?;

        let shutdown_path = state_dir.join("shutdown.jsonl");
        let shutdown_body = concat!(
            "{\"type\":\"session.start\",\"timestamp\":\"2026-11-22T10:00:00Z\",\"data\":{\"sessionId\":\"cp-sd\"}}\n",
            "{\"type\":\"session.shutdown\",\"timestamp\":\"2026-11-22T10:01:00Z\",\"data\":{\"modelMetrics\":{\"gpt-5.2\":{\"usage\":{\"inputTokens\":1000,\"outputTokens\":80,\"cacheReadTokens\":400}}}}}\n",
            "{\"type\":\"session.shutdown\",\"timestamp\":\"2026-11-22T10:02:00Z\",\"data\":{\"modelMetrics\":{\"gpt-5.2\":{\"usage\":{\"inputTokens\":1500,\"outputTokens\":120,\"cacheReadTokens\":600}}}}}\n"
        );
        fs::write(&shutdown_path, shutdown_body)?;
        let mut buf = String::new();
        let sd_evs = parse_copilot_session_state_file(&shutdown_path, &mut buf, None)?;
        assert_eq!(sd_evs.len(), 2);
        assert_eq!(sd_evs.first().map(|e| e.input_tokens), Some(600));
        assert_eq!(sd_evs.get(1).map(|e| e.input_tokens), Some(300));
        assert_eq!(sd_evs.get(1).map(|e| e.output_tokens), Some(40));

        let ctx_path = state_dir.join("events.jsonl");
        let ctx_body = concat!(
            "{\"type\":\"session.start\",\"timestamp\":\"2026-12-07T10:00:00Z\",\"data\":{\"sessionId\":\"cp-ctx\"}}\n",
            "{\"type\":\"session.model_change\",\"timestamp\":\"2026-12-07T10:00:00.500Z\",\"data\":{\"newModel\":\"claude-sonnet-4-6\",\"reasoningEffort\":\"medium\"}}\n",
            "{\"type\":\"system.message\",\"timestamp\":\"2026-12-07T10:00:01Z\",\"data\":{\"role\":\"system\",\"content\":\"Copilot system prompt\"}}\n",
            "{\"type\":\"skill.invoked\",\"timestamp\":\"2026-12-07T10:00:02Z\",\"data\":{\"skillName\":\"git-helper\",\"content\":\"skill text\"}}\n",
            "{\"type\":\"tool.execution_start\",\"timestamp\":\"2026-12-07T10:00:03Z\",\"data\":{\"toolCallId\":\"tc1\",\"toolName\":\"search\",\"mcpServerName\":\"github\",\"arguments\":{\"q\":\"x\"}}}\n",
            "{\"type\":\"tool.execution_complete\",\"timestamp\":\"2026-12-07T10:00:04Z\",\"data\":{\"toolCallId\":\"tc1\",\"result\":{\"content\":\"found 3 issues\"}}}\n",
            "{\"type\":\"session.usage_record\",\"timestamp\":\"2026-12-07T10:00:05Z\",\"data\":{\"usage\":{\"model\":\"claude-sonnet-4-6\",\"inputTokens\":6000,\"outputTokens\":200}}}\n"
        );
        fs::write(&ctx_path, ctx_body)?;
        let cp_evs = parse_copilot_session_state_file(&ctx_path, &mut buf, None)?;
        assert_eq!(
            cp_evs.first().and_then(|e| e.thinking_level.as_deref()),
            Some("medium")
        );
        let ctx = parse_copilot_context_breakdown(&ctx_path, &mut buf)?
            .ok_or("missing copilot context")?;
        assert_eq!(ctx.context_used, 6000);
        assert!(ctx.system_prompt > 0);
        assert!(ctx.skills > 0);
        assert!(ctx.mcp_tools > 0);
        assert_eq!(ctx.total_bucket_tokens(), 6000);
        Ok(())
    }
}
