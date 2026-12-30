//! 第二梯队 7 个代理渠道用量扫描器与上下文提取器：Amp、Factory Droid、Block Goose、Zed、Kiro CLI、Grok 与 ZCode。

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{sanitize_thinking_level, ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{Connection, OptionalExtension};
use serde_json::{Map, Value};

use crate::context_estimate::{
    classify_anthropic_blocks, estimate_any_tokens, estimate_text_tokens,
    reconcile_context_breakdown, ContextBucketAccumulator, CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, decompress_zstd_bytes, file_mtime_ms, first_f64, first_i64,
    first_non_empty, first_str, normalize_disjoint_output, normalize_uncached_input,
    open_readonly_sqlite, parse_time_field_ms, parse_timestamp_str_ms, positive_finite_f64,
    read_jsonl_incremental, sqlite_column_exists, sqlite_table_exists, CumulativeBaseline,
    DEFAULT_ZSTD_MAX_BYTES,
};
use crate::ProviderError;

const KIRO_CREDIT_TO_USD: f64 = 0.04;
const MAX_STEP_DURATION_MS: i64 = 3_600_000;

fn sqlite_table_exists_err(conn: &Connection, table: &str) -> Result<bool, ProviderError> {
    let found: Option<i64> = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1 LIMIT 1",
            [table],
            |row| row.get(0),
        )
        .optional()?;
    Ok(found.is_some())
}

// ==================== Amp (Sourcegraph) ====================

/// 收集 Amp 线程 JSON（前缀区分大小写 `T-`，后缀 `.json`）。
pub fn collect_amp_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        out.extend(collect_files_recursive(root, |p| {
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                return false;
            };
            name.starts_with("T-") && name.to_ascii_lowercase().ends_with(".json")
        }));
    }
    out.sort();
    out.dedup();
    out
}

#[derive(Debug, Clone)]
struct AmpRec {
    model: String,
    at_ms: i64,
    has_explicit: bool,
    msg_id: i64,
    to_msg_id: i64,
    input: i64,
    output: i64,
    cache_read: i64,
    cache_write: i64,
    credits: f64,
}

/// 解析 Amp 线程 JSON，对 `usageLedger.events` 与 `messages[].usage` 对齐去重（`credits` 按 1:1 美元计）。
pub fn parse_amp_thread_file(path: &Path) -> Result<Vec<UsageEvent>, ProviderError> {
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let Ok(Value::Object(thread)) = serde_json::from_str::<Value>(&raw) else {
        return Ok(Vec::new());
    };
    let file_mod_ms = fs::metadata(path)
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());

    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown");
    let thread_id = first_str(&thread, &["id"]).unwrap_or_else(|| file_stem.to_owned());
    let title = first_str(&thread, &["title"])
        .map(|t| clean_session_title_candidate(&t, 48))
        .unwrap_or_default();
    let base_at_ms = parse_time_field_ms(&thread, "created").unwrap_or(file_mod_ms);

    let mut ledger_recs = Vec::new();
    if let Some(evs) = thread
        .get("usageLedger")
        .and_then(Value::as_object)
        .and_then(|ul| ul.get("events"))
        .and_then(Value::as_array)
    {
        for item in evs {
            let Some(m) = item.as_object() else {
                continue;
            };
            let Some(model) = first_str(m, &["model"]) else {
                continue;
            };
            let tok = m.get("tokens").and_then(Value::as_object);
            let input = tok
                .and_then(|t| first_i64(t, &["input"]))
                .unwrap_or(0)
                .max(0);
            let output = tok
                .and_then(|t| first_i64(t, &["output"]))
                .unwrap_or(0)
                .max(0);
            let cr = tok
                .and_then(|t| first_i64(t, &["cacheReadInputTokens"]))
                .unwrap_or(0)
                .max(0);
            let cw = tok
                .and_then(|t| first_i64(t, &["cacheCreationInputTokens"]))
                .unwrap_or(0)
                .max(0);
            let credits = first_f64(m, &["credits"]).unwrap_or(0.0);
            if input == 0 && output == 0 && cr == 0 && cw == 0 && credits <= 0.0 {
                continue;
            }
            let explicit_ts = parse_time_field_ms(m, "timestamp");
            ledger_recs.push(AmpRec {
                model,
                at_ms: explicit_ts.unwrap_or(base_at_ms),
                has_explicit: explicit_ts.is_some(),
                msg_id: 0,
                to_msg_id: first_i64(m, &["toMessageId"]).unwrap_or(0),
                input,
                output,
                cache_read: cr,
                cache_write: cw,
                credits,
            });
        }
    }

    let mut msg_recs = Vec::new();
    if let Some(msgs) = thread.get("messages").and_then(Value::as_array) {
        for item in msgs {
            let Some(m) = item.as_object() else {
                continue;
            };
            if m.get("role").and_then(Value::as_str).map(str::trim) != Some("assistant") {
                continue;
            }
            let Some(u) = m.get("usage").and_then(Value::as_object) else {
                continue;
            };
            let Some(model) = first_str(u, &["model"]) else {
                continue;
            };
            let input = first_i64(u, &["inputTokens"]).unwrap_or(0).max(0);
            let output = first_i64(u, &["outputTokens"]).unwrap_or(0).max(0);
            let cr = first_i64(u, &["cacheReadInputTokens"])
                .unwrap_or(0)
                .max(0);
            let cw = first_i64(u, &["cacheCreationInputTokens"])
                .unwrap_or(0)
                .max(0);
            let credits = first_f64(u, &["credits"]).unwrap_or(0.0);
            if input == 0 && output == 0 && cr == 0 && cw == 0 && credits <= 0.0 {
                continue;
            }
            let mid = first_i64(m, &["messageId"]).unwrap_or(0).max(0);
            let explicit_ts = parse_time_field_ms(u, "timestamp");
            let at_ms =
                explicit_ts.unwrap_or_else(|| base_at_ms.saturating_add(mid.saturating_mul(1_000)));
            msg_recs.push(AmpRec {
                model,
                at_ms,
                has_explicit: explicit_ts.is_some(),
                msg_id: mid,
                to_msg_id: 0,
                input,
                output,
                cache_read: cr,
                cache_write: cw,
                credits,
            });
        }
    }

    let mut merged = if ledger_recs.is_empty() {
        msg_recs
    } else {
        let mut consumed = vec![false; ledger_recs.len()];
        let mut combined = ledger_recs;
        let mut extra = Vec::new();
        for mr in msg_recs {
            let mut match_idx: Option<usize> = None;
            if mr.msg_id > 0 {
                for (i, rec) in combined.iter().enumerate() {
                    if !consumed.get(i).copied().unwrap_or(true) && rec.to_msg_id == mr.msg_id {
                        match_idx = Some(i);
                        break;
                    }
                }
            }
            if match_idx.is_none() {
                for (i, rec) in combined.iter().enumerate() {
                    if !consumed.get(i).copied().unwrap_or(true)
                        && rec.model == mr.model
                        && rec.input == mr.input
                        && rec.output == mr.output
                        && rec.cache_read == mr.cache_read
                        && rec.cache_write == mr.cache_write
                    {
                        match_idx = Some(i);
                        break;
                    }
                }
            }
            if let Some(idx) = match_idx {
                if let Some(c) = consumed.get_mut(idx) {
                    *c = true;
                }
                if let Some(target) = combined.get_mut(idx) {
                    if !target.has_explicit {
                        target.at_ms = mr.at_ms;
                        target.has_explicit = mr.has_explicit;
                    }
                    if target.credits <= 0.0 && mr.credits > 0.0 {
                        target.credits = mr.credits;
                    }
                    if target.msg_id == 0 {
                        target.msg_id = mr.msg_id;
                    }
                }
            } else {
                extra.push(mr);
            }
        }
        combined.extend(extra);
        combined
    };

    merged.sort_by_key(|r| r.at_ms);

    let mut events = Vec::with_capacity(merged.len());
    for (idx, r) in merged.into_iter().enumerate() {
        let id_part = if r.msg_id > 0 {
            format!("m{}", r.msg_id)
        } else if r.to_msg_id > 0 {
            format!("tm{}", r.to_msg_id)
        } else {
            idx.to_string()
        };
        events.push(UsageEvent {
            dedupe_key: format!("amp:{thread_id}:{id_part}:{}", r.at_ms),
            machine_id: None,
            agent: String::from("amp"),
            account_key: None,
            model: Some(r.model),
            response_model: None,
            thinking_level: None,
            session_id: Some(thread_id.clone()),
            parent_session_id: None,
            session_title: (!title.is_empty()).then(|| title.clone()),
            cwd: None,
            occurred_at_ms: r.at_ms,
            input_tokens: r.input,
            output_tokens: r.output,
            reasoning_tokens: 0,
            cache_write_tokens: r.cache_write,
            cache_write_1h_tokens: 0,
            cache_read_tokens: r.cache_read,
            reported_cost_usd: positive_finite_f64(r.credits),
            duration_ms: 0,
            ttft_ms: 0,
            streaming_ms: 0,
            is_turn_start: false,
        });
    }

    Ok(events)
}

// ==================== Factory Droid ====================

/// 收集 Factory Droid 的 `*.settings.json` 会话用量文件。
pub fn collect_droid_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        out.extend(collect_files_recursive(root, |p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.to_ascii_lowercase().ends_with(".settings.json"))
        }));
    }
    out.sort();
    out.dedup();
    out
}

fn normalize_droid_model(raw: &str) -> String {
    let trimmed = raw.trim();
    let without_custom = trimmed.strip_prefix("custom:").unwrap_or(trimmed);
    let mut cleaned = String::with_capacity(without_custom.len());
    let mut in_bracket = false;
    for ch in without_custom.chars() {
        if ch == '[' {
            in_bracket = true;
            continue;
        }
        if ch == ']' {
            in_bracket = false;
            continue;
        }
        if !in_bracket {
            cleaned.push(ch);
        }
    }
    let mut s = cleaned
        .trim()
        .to_ascii_lowercase()
        .trim_end_matches('-')
        .replace('.', "-");
    while s.contains("--") {
        s = s.replace("--", "-");
    }
    s
}

/// 解析 Droid `*.settings.json` 累计 `tokenUsage`，相对 `totals` 基线产出增量事件。
pub fn parse_droid_settings_file(
    path: &Path,
    totals: &mut BTreeMap<String, CumulativeBaseline>,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let Ok(Value::Object(doc)) = serde_json::from_str::<Value>(&raw) else {
        return Ok(Vec::new());
    };
    let Some(tu) = doc.get("tokenUsage").and_then(Value::as_object) else {
        return Ok(Vec::new());
    };
    let in_tok = first_i64(tu, &["inputTokens"]).unwrap_or(0).max(0);
    let out_tok = first_i64(tu, &["outputTokens"]).unwrap_or(0).max(0);
    let cw = first_i64(tu, &["cacheCreationTokens"]).unwrap_or(0).max(0);
    let cr = first_i64(tu, &["cacheReadTokens"]).unwrap_or(0).max(0);
    let re = first_i64(tu, &["thinkingTokens"]).unwrap_or(0).max(0);
    if in_tok == 0 && out_tok == 0 && cw == 0 && cr == 0 && re == 0 {
        return Ok(Vec::new());
    }

    let mut raw_model = first_str(&doc, &["model"]).unwrap_or_default();
    if raw_model.is_empty() || raw_model.eq_ignore_ascii_case("auto") {
        if let Some(m) = doc
            .get("effectiveFactoryRouterModel")
            .and_then(Value::as_object)
            .and_then(|rm| first_str(rm, &["modelId"]))
        {
            raw_model = m;
        }
    }
    let norm = normalize_droid_model(&raw_model);
    let model = if norm.is_empty() {
        String::from("unknown")
    } else {
        norm
    };

    let base_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("unknown");
    let sid = base_name
        .strip_suffix(".settings.json")
        .filter(|s| !s.is_empty())
        .unwrap_or("unknown");

    let base_key = format!("droid|{}", path.display());
    let mut prev = totals.get(&base_key).copied().unwrap_or_default();
    if in_tok < prev.input
        || out_tok < prev.output
        || re < prev.reasoning
        || cr < prev.cache_read
        || cw < prev.cache_write
    {
        prev = CumulativeBaseline::default();
    }
    let d_in = in_tok.saturating_sub(prev.input);
    let d_out = out_tok.saturating_sub(prev.output);
    let d_re = re.saturating_sub(prev.reasoning);
    let d_cr = cr.saturating_sub(prev.cache_read);
    let d_cw = cw.saturating_sub(prev.cache_write);
    if d_in == 0 && d_out == 0 && d_re == 0 && d_cr == 0 && d_cw == 0 {
        return Ok(Vec::new());
    }

    let mut at_ms = fs::metadata(path)
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());
    if let Some(lock_ms) = parse_time_field_ms(&doc, "providerLockTimestamp") {
        if lock_ms > at_ms {
            at_ms = lock_ms;
        }
    }

    totals.insert(
        base_key,
        CumulativeBaseline {
            input: in_tok,
            output: out_tok,
            reasoning: re,
            cache_read: cr,
            cache_write: cw,
            cost_usd: 0.0,
        },
    );

    Ok(vec![UsageEvent {
        dedupe_key: format!("droid:{sid}:{in_tok}+{out_tok}+{re}+{cr}+{cw}"),
        machine_id: None,
        agent: String::from("droid"),
        account_key: None,
        model: Some(model),
        response_model: None,
        thinking_level: None,
        session_id: Some(sid.to_owned()),
        parent_session_id: None,
        session_title: None,
        cwd: None,
        occurred_at_ms: at_ms,
        input_tokens: d_in,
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
    }])
}

// ==================== Block Goose ====================

fn push_if_file(out: &mut Vec<PathBuf>, p: PathBuf) {
    if fs::metadata(&p).is_ok_and(|m| m.is_file()) {
        out.push(p);
    }
}

/// 收集 Goose 的 `sessions.db` 数据库路径。
pub fn collect_goose_usage_dbs(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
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
                out.push(root.clone());
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }
        push_if_file(&mut out, root.join("sessions.db"));
        push_if_file(&mut out, root.join("sessions").join("sessions.db"));
        push_if_file(&mut out, root.join("data").join("sessions").join("sessions.db"));
    }
    out.sort();
    out.dedup();
    out
}

fn parse_goose_model_config(raw: &str) -> String {
    serde_json::from_str::<Value>(raw)
        .ok()
        .and_then(|v| v.as_object().and_then(|m| first_str(m, &["model_name"])))
        .unwrap_or_default()
}

/// 只读解析 Goose `sessions.db`（`usage_ledger` 逐条流水 + `sessions` 未覆盖残差增量）。
pub fn parse_goose_sqlite(
    db_path: &Path,
    watermark: i64,
    totals: &mut BTreeMap<String, CumulativeBaseline>,
) -> Result<(Vec<UsageEvent>, i64), ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "sessions") {
        return Ok((Vec::new(), watermark));
    }

    let mut events = Vec::new();
    let mut new_wm = watermark;
    let has_ledger = sqlite_table_exists(&conn, "usage_ledger");
    let mut ledger_all: HashMap<String, (i64, i64, i64)> = HashMap::with_capacity(16);
    let mut ledger_dated: HashMap<String, (i64, i64, i64)> = HashMap::with_capacity(16);

    if has_ledger {
        let cost_src_expr = if sqlite_column_exists(&conn, "usage_ledger", "cost_source") {
            "COALESCE(l.cost_source, '')"
        } else {
            "''"
        };
        let q = format!(
            "SELECT l.id, l.session_id, COALESCE(l.created_timestamp, 0), COALESCE(l.model, ''), \
             COALESCE(l.input_tokens, 0), COALESCE(l.output_tokens, 0), COALESCE(l.total_tokens, 0), \
             COALESCE(s.model_config_json, ''), {cost_src_expr} \
             FROM usage_ledger l \
             JOIN sessions s ON s.id = l.session_id \
             ORDER BY l.id ASC"
        );
        if let Ok(mut stmt) = conn.prepare(&q) {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, i64>(4)?,
                    row.get::<_, i64>(5)?,
                    row.get::<_, i64>(6)?,
                    row.get::<_, String>(7)?,
                    row.get::<_, String>(8)?,
                ))
            }) {
                for row_res in rows.flatten() {
                    let (lid, sid, ts_sec, lmodel, raw_in, raw_out, raw_tot, mcfg, csrc) = row_res;
                    let in_tok = raw_in.max(0);
                    let out_tok = raw_out.max(0);
                    let tot = raw_tot.max(0);

                    let all_entry = ledger_all.entry(sid.clone()).or_insert((0, 0, 0));
                    all_entry.0 = all_entry.0.saturating_add(in_tok);
                    all_entry.1 = all_entry.1.saturating_add(out_tok);
                    all_entry.2 = all_entry.2.saturating_add(tot);

                    let dated = ts_sec > 0 && csrc != "carried_forward";
                    if !dated {
                        continue;
                    }
                    let cfg_model = parse_goose_model_config(&mcfg);
                    let Some(model) = first_non_empty(&[&lmodel, &cfg_model]) else {
                        continue;
                    };

                    let dated_entry = ledger_dated.entry(sid.clone()).or_insert((0, 0, 0));
                    dated_entry.0 = dated_entry.0.saturating_add(in_tok);
                    dated_entry.1 = dated_entry.1.saturating_add(out_tok);
                    dated_entry.2 = dated_entry.2.saturating_add(tot);

                    if lid <= watermark {
                        continue;
                    }
                    if lid > new_wm {
                        new_wm = lid;
                    }
                    let re = tot.saturating_sub(in_tok.saturating_add(out_tok)).max(0);
                    if in_tok == 0 && out_tok == 0 && re == 0 {
                        continue;
                    }
                    let occurred_at_ms = if ts_sec > 1_000_000_000_000 {
                        ts_sec
                    } else {
                        ts_sec.saturating_mul(1_000)
                    };
                    events.push(UsageEvent {
                        dedupe_key: format!("goose:ledger:{sid}:{lid}"),
                        machine_id: None,
                        agent: String::from("goose"),
                        account_key: None,
                        model: Some(model.to_owned()),
                        response_model: None,
                        thinking_level: None,
                        session_id: Some(sid),
                        parent_session_id: None,
                        session_title: None,
                        cwd: None,
                        occurred_at_ms,
                        input_tokens: in_tok,
                        output_tokens: out_tok,
                        reasoning_tokens: re,
                        cache_write_tokens: 0,
                        cache_write_1h_tokens: 0,
                        cache_read_tokens: 0,
                        reported_cost_usd: None,
                        duration_ms: 0,
                        ttft_ms: 0,
                        streaming_ms: 0,
                        is_turn_start: false,
                    });
                }
            }
        }
    }

    if sqlite_column_exists(&conn, "sessions", "model_config_json") {
        let acc_in_expr = if sqlite_column_exists(&conn, "sessions", "accumulated_input_tokens") {
            "COALESCE(accumulated_input_tokens, input_tokens, 0)"
        } else {
            "COALESCE(input_tokens, 0)"
        };
        let acc_out_expr = if sqlite_column_exists(&conn, "sessions", "accumulated_output_tokens") {
            "COALESCE(accumulated_output_tokens, output_tokens, 0)"
        } else {
            "COALESCE(output_tokens, 0)"
        };
        let acc_tot_expr = if sqlite_column_exists(&conn, "sessions", "accumulated_total_tokens") {
            "COALESCE(accumulated_total_tokens, total_tokens, 0)"
        } else {
            "COALESCE(total_tokens, 0)"
        };
        let cwd_expr = if sqlite_column_exists(&conn, "sessions", "working_dir") {
            "COALESCE(working_dir, '')"
        } else {
            "''"
        };
        let desc_expr = if sqlite_column_exists(&conn, "sessions", "description") {
            "COALESCE(description, '')"
        } else {
            "''"
        };

        let sq = format!(
            "SELECT id, COALESCE(model_config_json, ''), COALESCE(created_at, ''), \
             {acc_in_expr}, {acc_out_expr}, {acc_tot_expr}, {cwd_expr}, {desc_expr} \
             FROM sessions WHERE model_config_json IS NOT NULL AND TRIM(model_config_json) != ''"
        );
        let db_str = db_path.display().to_string();
        if let Ok(mut stmt) = conn.prepare(&sq) {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, i64>(3)?,
                    row.get::<_, i64>(4)?,
                    row.get::<_, i64>(5)?,
                    row.get::<_, String>(6)?,
                    row.get::<_, String>(7)?,
                ))
            }) {
                for row_res in rows.flatten() {
                    let (sid, mcfg, created_at, raw_in, raw_out, raw_tot, cwd, desc) = row_res;
                    let model = parse_goose_model_config(&mcfg);
                    if model.is_empty() {
                        continue;
                    }
                    let mut in_tok = raw_in.max(0);
                    let mut out_tok = raw_out.max(0);
                    let mut tot = raw_tot.max(0);

                    if has_ledger {
                        let all = ledger_all.get(&sid).copied().unwrap_or((0, 0, 0));
                        let dated = ledger_dated.get(&sid).copied().unwrap_or((0, 0, 0));
                        in_tok = in_tok.max(all.0).saturating_sub(dated.0).max(0);
                        out_tok = out_tok.max(all.1).saturating_sub(dated.1).max(0);
                        tot = tot.max(all.2).saturating_sub(dated.2).max(0);
                    }
                    let re = tot.saturating_sub(in_tok.saturating_add(out_tok)).max(0);
                    if in_tok == 0 && out_tok == 0 && re == 0 {
                        continue;
                    }

                    let base_key = format!("goose|{db_str}|{sid}");
                    let mut prev = totals.get(&base_key).copied().unwrap_or_default();
                    if in_tok < prev.input || out_tok < prev.output || re < prev.reasoning {
                        prev = CumulativeBaseline::default();
                    }
                    let d_in = in_tok.saturating_sub(prev.input);
                    let d_out = out_tok.saturating_sub(prev.output);
                    let d_re = re.saturating_sub(prev.reasoning);
                    if d_in == 0 && d_out == 0 && d_re == 0 {
                        continue;
                    }

                    let occurred_at_ms =
                        parse_timestamp_str_ms(&created_at).unwrap_or_else(now_timestamp_ms);
                    let clean_title = clean_session_title_candidate(&desc, 48);
                    let clean_cwd = cwd.trim();

                    events.push(UsageEvent {
                        dedupe_key: format!("goose:sess:{sid}:{in_tok}+{out_tok}+{re}"),
                        machine_id: None,
                        agent: String::from("goose"),
                        account_key: None,
                        model: Some(model),
                        response_model: None,
                        thinking_level: None,
                        session_id: Some(sid),
                        parent_session_id: None,
                        session_title: (!clean_title.is_empty()).then_some(clean_title),
                        cwd: (!clean_cwd.is_empty()).then(|| clean_cwd.to_owned()),
                        occurred_at_ms,
                        input_tokens: d_in,
                        output_tokens: d_out,
                        reasoning_tokens: d_re,
                        cache_write_tokens: 0,
                        cache_write_1h_tokens: 0,
                        cache_read_tokens: 0,
                        reported_cost_usd: None,
                        duration_ms: 0,
                        ttft_ms: 0,
                        streaming_ms: 0,
                        is_turn_start: false,
                    });
                    totals.insert(
                        base_key,
                        CumulativeBaseline {
                            input: in_tok,
                            output: out_tok,
                            reasoning: re,
                            cache_read: 0,
                            cache_write: 0,
                            cost_usd: 0.0,
                        },
                    );
                }
            }
        }
    }

    Ok((events, new_wm))
}

/// 从 Goose `sessions.db` 提取近期活跃会话的上下文窗口构成快照。
pub fn parse_goose_context_breakdowns(
    db_path: &Path,
    now_ms: i64,
) -> Result<Vec<SessionContextBreakdown>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists_err(&conn, "sessions")?
        || !sqlite_table_exists_err(&conn, "messages")?
    {
        return Ok(Vec::new());
    }

    let has_ledger = sqlite_table_exists_err(&conn, "usage_ledger")?;
    let model_expr = if sqlite_column_exists(&conn, "sessions", "model_config_json") {
        "COALESCE(model_config_json, '')"
    } else {
        "''"
    };
    let upd_expr = if sqlite_column_exists(&conn, "sessions", "updated_at") {
        "COALESCE(updated_at, created_at, '')"
    } else {
        "COALESCE(created_at, '')"
    };
    let sys_expr = if sqlite_column_exists(&conn, "sessions", "system_prompt_override") {
        "COALESCE(system_prompt_override, '')"
    } else {
        "''"
    };

    let sess_sql = format!("SELECT id, {model_expr}, {upd_expr}, {sys_expr} FROM sessions");
    let mut sess_stmt = conn.prepare(&sess_sql)?;

    let cutoff_ms = if now_ms > 0 {
        now_ms.saturating_sub(CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS)
    } else {
        0
    };

    let sessions: Vec<(String, String, String, i64)> = sess_stmt
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .filter_map(|(sid, mcfg, upd_raw, sys_ov)| {
            let s = sid.trim().to_owned();
            if s.is_empty() {
                return None;
            }
            let at_ms = parse_timestamp_str_ms(&upd_raw).unwrap_or(0);
            if cutoff_ms > 0 && at_ms > 0 && at_ms < cutoff_ms {
                return None;
            }
            Some((s, parse_goose_model_config(&mcfg), sys_ov, at_ms))
        })
        .collect();

    let ledger_stmt_sql = if has_ledger {
        let cr_expr = if sqlite_column_exists(&conn, "usage_ledger", "cache_read_tokens") {
            "COALESCE(cache_read_tokens, 0)"
        } else {
            "0"
        };
        let cw_expr = if sqlite_column_exists(&conn, "usage_ledger", "cache_write_tokens") {
            "COALESCE(cache_write_tokens, 0)"
        } else {
            "0"
        };
        Some(format!(
            "SELECT COALESCE(model,''), COALESCE(input_tokens,0), {cr_expr}, {cw_expr} \
             FROM usage_ledger WHERE session_id = ?1 ORDER BY id DESC LIMIT 1"
        ))
    } else {
        None
    };

    let mut msg_stmt = conn.prepare(
        "SELECT COALESCE(role,''), COALESCE(content_json,'') FROM messages WHERE session_id = ?1 ORDER BY id ASC",
    )?;

    let mut out = Vec::new();
    for (sid, mut model, sys_override, at_ms) in sessions {
        let mut acc = ContextBucketAccumulator::default();
        if !sys_override.is_empty() {
            acc.system_prompt = estimate_text_tokens(&sys_override);
        }
        let mut anchor = 0_i64;

        if let Some(ref lsql) = ledger_stmt_sql {
            if let Ok(Some((lmodel, lin, lcr, lcw))) = conn
                .query_row(lsql, [&sid], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, i64>(3)?,
                    ))
                })
                .optional()
            {
                if !lmodel.trim().is_empty() {
                    model = lmodel.trim().to_owned();
                }
                let sum = lin
                    .max(0)
                    .saturating_add(lcr.max(0))
                    .saturating_add(lcw.max(0));
                if sum > 0 {
                    anchor = sum;
                }
            }
        }

        let mut tool_names: HashMap<String, String> = HashMap::with_capacity(16);
        let rows = msg_stmt.query_map([&sid], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        for row_res in rows {
            let (role, content_raw) = row_res?;
            let role_low = role.trim().to_ascii_lowercase();
            let content_val: Value = serde_json::from_str(&content_raw)
                .unwrap_or(Value::String(content_raw));
            if let Some(arr) = content_val.as_array() {
                for item in arr {
                    let Some(m) = item.as_object() else {
                        continue;
                    };
                    let bt = m
                        .get("type")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .trim()
                        .to_ascii_lowercase();
                    match bt.as_str() {
                        "toolrequest" => {
                            let id = first_str(m, &["id"]).unwrap_or_default();
                            let tc = m
                                .get("toolCall")
                                .and_then(Value::as_object)
                                .and_then(|c| c.get("value"))
                                .and_then(Value::as_object);
                            let name = tc
                                .and_then(|v| first_str(v, &["name"]))
                                .unwrap_or_default();
                            if !id.is_empty() && !name.is_empty() {
                                tool_names.insert(id, name.clone());
                            }
                            let args_tok = tc
                                .and_then(|v| v.get("arguments"))
                                .map_or(0, estimate_any_tokens);
                            acc.add_tool_tokens(
                                &name,
                                estimate_text_tokens(&name).saturating_add(args_tok),
                            );
                        }
                        "toolresponse" => {
                            let id = first_str(m, &["id"]).unwrap_or_default();
                            let name = tool_names.get(&id).map(String::as_str).unwrap_or("");
                            let tok = m.get("toolResult").map_or(0, estimate_any_tokens);
                            acc.add_tool_tokens(name, tok);
                        }
                        "thinking" => {
                            if let Some(t) = m.get("thinking").and_then(Value::as_str) {
                                acc.assistant_replies = acc
                                    .assistant_replies
                                    .saturating_add(estimate_text_tokens(t));
                            }
                        }
                        _ => {
                            classify_anthropic_blocks(
                                &role_low,
                                item,
                                &mut tool_names,
                                &mut acc,
                            );
                        }
                    }
                }
            } else {
                classify_anthropic_blocks(&role_low, &content_val, &mut tool_names, &mut acc);
            }
        }

        let mut snap = SessionContextBreakdown {
            agent: String::from("goose"),
            session_id: sid,
            model: (!model.is_empty()).then_some(model),
            context_used: 0,
            context_limit: 0,
            request_budget: 0,
            source: ContextBreakdownSource::Estimated,
            updated_at_ms: if at_ms > 0 { at_ms } else { now_ms },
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
        if reconcile_context_breakdown(&mut snap, anchor, true) {
            out.push(snap);
        }
    }

    Ok(out)
}

// ==================== Zed Agent ====================

/// 收集 Zed `threads.db` 数据库路径。
pub fn collect_zed_usage_dbs(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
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
                out.push(root.clone());
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }
        push_if_file(&mut out, root.join("threads.db"));
        push_if_file(&mut out, root.join("threads").join("threads.db"));
    }
    out.sort();
    out.dedup();
    out
}

/// 只读解析 Zed `threads.db`（支持 `zstd` 与 `json` 载荷，跳过外部 ACP 导入线程，遵守 `folder_paths_order` 与 `openai-subscribed` 累计规则）。
pub fn parse_zed_sqlite(
    db_path: &Path,
    totals: &mut BTreeMap<String, CumulativeBaseline>,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "threads") {
        return Ok(Vec::new());
    }

    let created_expr = if sqlite_column_exists(&conn, "threads", "created_at") {
        "COALESCE(created_at, '')"
    } else {
        "''"
    };
    let folders_expr = if sqlite_column_exists(&conn, "threads", "folder_paths") {
        "COALESCE(folder_paths, '')"
    } else {
        "''"
    };
    let order_expr = if sqlite_column_exists(&conn, "threads", "folder_paths_order") {
        "COALESCE(folder_paths_order, '')"
    } else {
        "''"
    };
    let parent_expr = if sqlite_column_exists(&conn, "threads", "parent_id") {
        "COALESCE(parent_id, '')"
    } else {
        "''"
    };

    let sql = format!(
        "SELECT id, COALESCE(updated_at, ''), {created_expr}, {folders_expr}, {order_expr}, {parent_expr}, \
         COALESCE(data_type, ''), data FROM threads"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, String>(5)?,
            row.get::<_, String>(6)?,
            row.get::<_, Option<Vec<u8>>>(7)?,
        ))
    })?;

    let db_str = db_path.display().to_string();
    let mut events = Vec::new();

    for row_res in rows {
        let (id, updated_at, created_at, folders, order, parent_id, data_type, blob_opt) = row_res?;
        let Some(blob) = blob_opt.filter(|b| !b.is_empty()) else {
            continue;
        };
        let payload = match data_type.trim().to_ascii_lowercase().as_str() {
            "json" => blob,
            "zstd" => match decompress_zstd_bytes(&blob, DEFAULT_ZSTD_MAX_BYTES) {
                Ok(dec) => dec,
                Err(_) => continue,
            },
            _ => continue,
        };
        if payload.is_empty() || payload.len() > DEFAULT_ZSTD_MAX_BYTES {
            continue;
        }
        let Ok(Value::Object(thread)) = serde_json::from_slice::<Value>(&payload) else {
            continue;
        };
        // 跳过外部 ACP 导入线程，避免与 Claude Code / Codex 原生日志重复计费。
        if thread
            .get("imported")
            .and_then(Value::as_bool)
            .unwrap_or(false)
        {
            continue;
        }
        let model_obj = thread.get("model").and_then(Value::as_object);
        let Some(model) = model_obj.and_then(|m| first_str(m, &["model"])) else {
            continue;
        };
        let provider = model_obj
            .and_then(|m| first_str(m, &["provider"]))
            .unwrap_or_default()
            .to_ascii_lowercase();
        let prefer_cum = provider == "openai-subscribed";
        let (in_tok, out_tok, cw, cr) = extract_zed_thread_tokens(&thread, prefer_cum);
        if in_tok == 0 && out_tok == 0 && cw == 0 && cr == 0 {
            continue;
        }

        let base_key = format!("zed|{db_str}|{id}");
        let mut prev = totals.get(&base_key).copied().unwrap_or_default();
        if in_tok < prev.input
            || out_tok < prev.output
            || cw < prev.cache_write
            || cr < prev.cache_read
        {
            prev = CumulativeBaseline::default();
        }
        let d_in = in_tok.saturating_sub(prev.input);
        let d_out = out_tok.saturating_sub(prev.output);
        let d_cw = cw.saturating_sub(prev.cache_write);
        let d_cr = cr.saturating_sub(prev.cache_read);
        if d_in == 0 && d_out == 0 && d_cw == 0 && d_cr == 0 {
            continue;
        }

        let occurred_at_ms = parse_timestamp_str_ms(&created_at)
            .or_else(|| parse_timestamp_str_ms(&updated_at))
            .or_else(|| parse_time_field_ms(&thread, "updated_at"))
            .unwrap_or_else(now_timestamp_ms);
        let parent_clean = parent_id.trim();
        let parent_session_id =
            (!parent_clean.is_empty() && parent_clean != id).then(|| parent_clean.to_owned());
        let title = first_str(&thread, &["title"])
            .map(|t| clean_session_title_candidate(&t, 48))
            .unwrap_or_default();
        let cwd = zed_primary_folder(&folders, &order);
        let thinking_level = first_str(&thread, &["thinking_effort", "thinkingEffort"])
            .and_then(|s| sanitize_thinking_level(&s));

        events.push(UsageEvent {
            dedupe_key: format!("zed:{id}:{in_tok}+{out_tok}+{cw}+{cr}"),
            machine_id: None,
            agent: String::from("zed"),
            account_key: None,
            model: Some(model),
            response_model: None,
            thinking_level,
            session_id: Some(id),
            parent_session_id,
            session_title: (!title.is_empty()).then_some(title),
            cwd: (!cwd.is_empty()).then_some(cwd),
            occurred_at_ms,
            input_tokens: d_in,
            output_tokens: d_out,
            reasoning_tokens: 0,
            cache_write_tokens: d_cw,
            cache_write_1h_tokens: 0,
            cache_read_tokens: d_cr,
            reported_cost_usd: None,
            duration_ms: 0,
            ttft_ms: 0,
            streaming_ms: 0,
            is_turn_start: false,
        });
        totals.insert(
            base_key,
            CumulativeBaseline {
                input: in_tok,
                output: out_tok,
                reasoning: 0,
                cache_read: cr,
                cache_write: cw,
                cost_usd: 0.0,
            },
        );
    }

    Ok(events)
}

fn read_zed_usage_obj(m: &Map<String, Value>) -> (i64, i64, i64, i64) {
    (
        first_i64(m, &["input_tokens"]).unwrap_or(0).max(0),
        first_i64(m, &["output_tokens"]).unwrap_or(0).max(0),
        first_i64(m, &["cache_creation_input_tokens"])
            .unwrap_or(0)
            .max(0),
        first_i64(m, &["cache_read_input_tokens"])
            .unwrap_or(0)
            .max(0),
    )
}

fn extract_zed_thread_tokens(thread: &Map<String, Value>, prefer_cum: bool) -> (i64, i64, i64, i64) {
    let (c_in, c_out, c_cw, c_cr) = thread
        .get("cumulative_token_usage")
        .and_then(Value::as_object)
        .map_or((0, 0, 0, 0), read_zed_usage_obj);
    let has_cum = c_in
        .saturating_add(c_out)
        .saturating_add(c_cw)
        .saturating_add(c_cr)
        > 0;
    if prefer_cum && has_cum {
        return (c_in, c_out, c_cw, c_cr);
    }

    let mut r_in = 0_i64;
    let mut r_out = 0_i64;
    let mut r_cw = 0_i64;
    let mut r_cr = 0_i64;
    match thread.get("request_token_usage") {
        Some(Value::Object(map)) => {
            for v in map.values() {
                if let Some(m) = v.as_object() {
                    let (a, b, c, d) = read_zed_usage_obj(m);
                    r_in = r_in.saturating_add(a);
                    r_out = r_out.saturating_add(b);
                    r_cw = r_cw.saturating_add(c);
                    r_cr = r_cr.saturating_add(d);
                }
            }
        }
        Some(Value::Array(arr)) => {
            for v in arr {
                if let Some(m) = v.as_object() {
                    let (a, b, c, d) = read_zed_usage_obj(m);
                    r_in = r_in.saturating_add(a);
                    r_out = r_out.saturating_add(b);
                    r_cw = r_cw.saturating_add(c);
                    r_cr = r_cr.saturating_add(d);
                }
            }
        }
        _ => {}
    }

    if r_in
        .saturating_add(r_out)
        .saturating_add(r_cw)
        .saturating_add(r_cr)
        > 0
    {
        return (r_in, r_out, r_cw, r_cr);
    }
    if has_cum {
        return (c_in, c_out, c_cw, c_cr);
    }
    (0, 0, 0, 0)
}

fn zed_primary_folder(folders: &str, order: &str) -> String {
    let paths: Vec<&str> = folders
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if paths.is_empty() {
        return String::new();
    }
    let mut best_idx = 0usize;
    let mut best_ord = i64::MAX;
    if !order.trim().is_empty() {
        for (idx, tok) in order.split(',').enumerate() {
            if idx >= paths.len() {
                break;
            }
            if let Ok(n) = tok.trim().parse::<i64>() {
                if n < best_ord {
                    best_ord = n;
                    best_idx = idx;
                }
            }
        }
    }
    paths.get(best_idx).copied().unwrap_or("").to_owned()
}

// ==================== AWS Kiro CLI ====================

/// 收集 Kiro CLI 会话 JSON（`sessions/cli/*.json`）与 SQLite（`data.sqlite3`）。
pub fn collect_kiro_usage_files(roots: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let mut cli_files = Vec::new();
    let mut dbs = Vec::new();

    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        let Ok(meta) = fs::metadata(root) else {
            continue;
        };
        if meta.is_file() {
            let low = root
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if low.ends_with(".sqlite3") || low.ends_with(".db") {
                dbs.push(root.clone());
            } else if low.ends_with(".json") {
                cli_files.push(root.clone());
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }

        let db_path = root.join("data.sqlite3");
        if fs::metadata(&db_path).is_ok_and(|m| m.is_file()) {
            dbs.push(db_path);
        }

        let cli_subdir = root.join("sessions").join("cli");
        let walk_root = if fs::metadata(&cli_subdir).is_ok_and(|m| m.is_dir()) {
            cli_subdir
        } else {
            root.clone()
        };
        let found = collect_files_recursive(&walk_root, |p| {
            let low = p
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            low.ends_with(".json") || low == "data.sqlite3"
        });
        for p in found {
            let is_db = p
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.eq_ignore_ascii_case("data.sqlite3"));
            if is_db {
                dbs.push(p);
            } else {
                cli_files.push(p);
            }
        }
    }

    cli_files.sort();
    cli_files.dedup();
    dbs.sort();
    dbs.dedup();
    (cli_files, dbs)
}

/// 解析 `~/.kiro/sessions/cli/*.json` 逐轮元数据与 credit 计费（`0.04` USD/credit）。
pub fn parse_kiro_cli_session_json(path: &Path) -> Result<Vec<UsageEvent>, ProviderError> {
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let Ok(Value::Object(hdr)) = serde_json::from_str::<Value>(&raw) else {
        return Ok(Vec::new());
    };
    let Some(state) = hdr.get("session_state").and_then(Value::as_object) else {
        return Ok(Vec::new());
    };
    let Some(turns) = state
        .get("conversation_metadata")
        .and_then(Value::as_object)
        .and_then(|c| c.get("user_turn_metadatas"))
        .and_then(Value::as_array)
    else {
        return Ok(Vec::new());
    };
    if turns.is_empty() {
        return Ok(Vec::new());
    }

    let fallback_at_ms = fs::metadata(path)
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());
    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown");
    let sid = first_str(&hdr, &["session_id"]).unwrap_or_else(|| file_stem.to_owned());
    let cwd = first_str(&hdr, &["cwd"]).unwrap_or_default();

    let mut model = String::from("auto");
    let mut ctx_window = 200_000_i64;
    if let Some(mi) = state
        .get("rts_model_state")
        .and_then(Value::as_object)
        .and_then(|rts| rts.get("model_info"))
        .and_then(Value::as_object)
    {
        if let Some(m) = first_str(mi, &["model_id"]) {
            model = m;
        }
        if let Some(cw) = first_i64(mi, &["context_window_tokens"]).filter(|&v| v > 0) {
            ctx_window = cw;
        }
    }

    let mut events = Vec::new();
    for (idx, raw_turn) in turns.iter().enumerate() {
        let Some(turn) = raw_turn.as_object() else {
            continue;
        };
        let mut in_tok = first_i64(turn, &["input_token_count"]).unwrap_or(0).max(0);
        let mut out_tok = first_i64(turn, &["output_token_count"]).unwrap_or(0).max(0);
        let mut cr = first_i64(turn, &["cache_read_input_token_count"])
            .unwrap_or(0)
            .max(0);
        let cw = first_i64(turn, &["cache_write_input_token_count"])
            .unwrap_or(0)
            .max(0);

        if in_tok == 0 {
            let prompt_len = first_i64(turn, &["user_prompt_length"]).unwrap_or(0).max(0);
            if prompt_len > 0 {
                in_tok = prompt_len.saturating_add(3) / 4;
            }
        }
        if out_tok == 0 {
            let resp_len = first_i64(turn, &["assistant_response_length"])
                .unwrap_or(0)
                .max(0);
            if resp_len > 0 {
                out_tok = resp_len.saturating_add(3) / 4;
            }
        }
        if cr == 0 {
            if let Some(pct) =
                first_f64(turn, &["context_usage_percentage"]).filter(|&p| p > 0.0)
            {
                let tot_ctx = ((ctx_window as f64) * pct / 100.0) as i64;
                if tot_ctx > in_tok {
                    cr = tot_ctx.saturating_sub(in_tok);
                }
            }
        }

        let mut credits = 0.0_f64;
        if let Some(mu) = turn.get("metering_usage").and_then(Value::as_array) {
            for item in mu {
                if let Some(mm) = item.as_object() {
                    if mm.get("unit").and_then(Value::as_str).map(str::trim) == Some("credit") {
                        if let Some(v) = first_f64(mm, &["value"]).filter(|&v| v > 0.0) {
                            credits += v;
                        }
                    }
                }
            }
        }
        if in_tok == 0 && out_tok == 0 && cr == 0 && cw == 0 && credits <= 0.0 {
            continue;
        }

        let start_at = parse_time_field_ms(turn, "prompt_timestamp")
            .or_else(|| parse_time_field_ms(turn, "prompt_timestamp_ms"))
            .or_else(|| parse_time_field_ms(turn, "start_timestamp"));
        let at_ms = parse_time_field_ms(turn, "end_timestamp")
            .or_else(|| parse_time_field_ms(turn, "end_timestamp_ms"))
            .unwrap_or(fallback_at_ms);

        let dur_ms = match start_at {
            Some(s) if at_ms > s => {
                let d = at_ms.saturating_sub(s);
                if d <= MAX_STEP_DURATION_MS { d } else { 0 }
            }
            _ => 0,
        };

        events.push(UsageEvent {
            dedupe_key: format!("kiro:cli:{sid}:{idx}"),
            machine_id: None,
            agent: String::from("kiro"),
            account_key: None,
            model: Some(model.clone()),
            response_model: None,
            thinking_level: None,
            session_id: Some(sid.clone()),
            parent_session_id: None,
            session_title: None,
            cwd: (!cwd.is_empty()).then(|| cwd.clone()),
            occurred_at_ms: at_ms,
            input_tokens: in_tok,
            output_tokens: out_tok,
            reasoning_tokens: 0,
            cache_write_tokens: cw,
            cache_write_1h_tokens: 0,
            cache_read_tokens: cr,
            reported_cost_usd: positive_finite_f64(credits * KIRO_CREDIT_TO_USD),
            duration_ms: dur_ms,
            ttft_ms: 0,
            streaming_ms: 0,
            is_turn_start: true,
        });
    }

    Ok(events)
}

/// 只读解析 Kiro CLI `data.sqlite3`（`conversations_v2` 表，`0.04` USD/credit 与 `{secs, nanos}` 首字耗时）。
pub fn parse_kiro_sqlite(db_path: &Path) -> Result<Vec<UsageEvent>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "conversations_v2") {
        return Ok(Vec::new());
    }

    let mut stmt = conn.prepare("SELECT key, conversation_id, value FROM conversations_v2")?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
        ))
    })?;

    let mut events = Vec::new();
    for row_res in rows {
        let (key, conv_id, val_raw) = row_res?;
        let Ok(Value::Object(doc)) = serde_json::from_str::<Value>(&val_raw) else {
            continue;
        };
        let Some(history) = doc.get("history").and_then(Value::as_array) else {
            continue;
        };
        if history.is_empty() {
            continue;
        }
        let sid = first_non_empty(&[&conv_id, &key, "unknown"])
            .unwrap_or("unknown")
            .to_owned();
        let key_trim = key.trim();
        let is_abs_cwd = key_trim.starts_with('/')
            || key_trim.as_bytes().get(1).is_some_and(|&b| b == b':');
        let cwd = if is_abs_cwd {
            Some(key_trim.to_owned())
        } else {
            None
        };

        for (idx, item) in history.iter().enumerate() {
            let Some(rm) = item
                .as_object()
                .and_then(|e| e.get("request_metadata"))
                .and_then(Value::as_object)
            else {
                continue;
            };
            let in_tok = first_i64(rm, &["input_token_count", "inputTokens"])
                .unwrap_or(0)
                .max(0);
            let out_tok = first_i64(rm, &["output_token_count", "outputTokens"])
                .unwrap_or(0)
                .max(0);
            let cr = first_i64(rm, &["cache_read_input_token_count", "cacheReadTokens"])
                .unwrap_or(0)
                .max(0);
            let cw = first_i64(rm, &["cache_write_input_token_count", "cacheWriteTokens"])
                .unwrap_or(0)
                .max(0);
            let credits = rm
                .get("usage_info")
                .and_then(Value::as_object)
                .and_then(|ui| first_f64(ui, &["credits"]))
                .unwrap_or(0.0);
            if in_tok == 0 && out_tok == 0 && cr == 0 && cw == 0 && credits <= 0.0 {
                continue;
            }

            let model =
                first_str(rm, &["model_id", "model"]).unwrap_or_else(|| String::from("auto"));
            let start_at = parse_time_field_ms(rm, "request_start_timestamp_ms");
            let end_at = parse_time_field_ms(rm, "stream_end_timestamp_ms");
            let occurred_at_ms = start_at.or(end_at).unwrap_or_else(now_timestamp_ms);

            let dur_ms = match (start_at, end_at) {
                (Some(s), Some(e)) if e > s => {
                    let d = e.saturating_sub(s);
                    if d <= MAX_STEP_DURATION_MS { d } else { 0 }
                }
                _ => 0,
            };

            // Kiro `time_to_first_chunk` 兼容 Rust Duration 对象 `{secs, nanos}` 与毫秒数值两种形态。
            let ttft_ms = if let Some(ttfc) = rm
                .get("time_to_first_chunk")
                .and_then(Value::as_object)
            {
                let secs = first_i64(ttfc, &["secs"]).unwrap_or(0).max(0);
                let nanos = first_i64(ttfc, &["nanos"]).unwrap_or(0).max(0);
                let v = secs.saturating_mul(1_000).saturating_add(nanos / 1_000_000);
                if v > 0 && v <= MAX_STEP_DURATION_MS {
                    v
                } else {
                    0
                }
            } else {
                let v = first_i64(
                    rm,
                    &["time_to_first_chunk", "time_to_first_chunk_ms", "ttft_ms"],
                )
                .unwrap_or(0)
                .max(0);
                if v > 0 && v <= MAX_STEP_DURATION_MS {
                    v
                } else {
                    0
                }
            };
            let stream_ms = if dur_ms > ttft_ms && ttft_ms > 0 {
                dur_ms.saturating_sub(ttft_ms)
            } else {
                0
            };

            events.push(UsageEvent {
                dedupe_key: format!("kiro:db:{sid}:{idx}"),
                machine_id: None,
                agent: String::from("kiro"),
                account_key: None,
                model: Some(model),
                response_model: None,
                thinking_level: None,
                session_id: Some(sid.clone()),
                parent_session_id: None,
                session_title: None,
                cwd: cwd.clone(),
                occurred_at_ms,
                input_tokens: in_tok,
                output_tokens: out_tok,
                reasoning_tokens: 0,
                cache_write_tokens: cw,
                cache_write_1h_tokens: 0,
                cache_read_tokens: cr,
                reported_cost_usd: positive_finite_f64(credits * KIRO_CREDIT_TO_USD),
                duration_ms: dur_ms,
                ttft_ms,
                streaming_ms: stream_ms,
                is_turn_start: true,
            });
        }
    }

    Ok(events)
}

// ==================== xAI Grok Build / Grok CLI ====================

/// 收集 Grok Build 的 `sessions/**/updates.jsonl` 与 `logs/unified.jsonl`。
pub fn collect_grok_usage_files(roots: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let mut updates_files = Vec::new();
    let mut unified_files = Vec::new();

    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        let Ok(meta) = fs::metadata(root) else {
            continue;
        };
        if meta.is_file() {
            match root.file_name().and_then(|n| n.to_str()) {
                Some("updates.jsonl") => updates_files.push(root.clone()),
                Some("unified.jsonl") => unified_files.push(root.clone()),
                _ => {}
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }

        let uni_path = root.join("logs").join("unified.jsonl");
        if fs::metadata(&uni_path).is_ok_and(|m| m.is_file()) {
            unified_files.push(uni_path);
        }

        let sess_sub = root.join("sessions");
        let walk_root = if fs::metadata(&sess_sub).is_ok_and(|m| m.is_dir()) {
            sess_sub
        } else {
            root.clone()
        };
        updates_files.extend(collect_files_recursive(&walk_root, |p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n == "updates.jsonl")
        }));
    }

    updates_files.sort();
    updates_files.dedup();
    unified_files.sort();
    unified_files.dedup();
    (updates_files, unified_files)
}

/// 解析 Grok Build 会话 `updates.jsonl`（优先 `turn_completed` 与 `costUsdTicks * 1e-10`，无则回退 `totalTokens` 差值）。
pub fn parse_grok_updates_file(
    path: &Path,
    line_buf: &mut String,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let fallback_at_ms = file
        .metadata()
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());

    let sess_dir = path.parent();
    let sid = sess_dir
        .and_then(|d| d.file_name())
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty() && *s != ".")
        .unwrap_or("unknown")
        .to_owned();
    let mut cwd = String::new();
    let mut current_model = String::from("grok-unknown");

    if let Some(summary_path) = sess_dir.map(|d| d.join("summary.json")) {
        if let Ok(sraw) = fs::read_to_string(summary_path) {
            if let Ok(Value::Object(sum)) = serde_json::from_str::<Value>(&sraw) {
                if let Some(m) = first_str(&sum, &["model", "modelId"]) {
                    current_model = m;
                }
                if let Some(c) = first_str(&sum, &["cwd", "workspace"]) {
                    cwd = c;
                }
            }
        }
    }

    let mut usage_events = Vec::new();
    let mut fallback_events = Vec::new();
    let mut last_total = 0_i64;
    let mut has_last_total = false;
    let mut turn_idx: usize = 0;
    let mut usage_idx: usize = 0;

    let mut reader = BufReader::new(file);
    loop {
        line_buf.clear();
        let n = match reader.read_line(line_buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => break,
        };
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

        let update = rec
            .get("params")
            .and_then(Value::as_object)
            .and_then(|p| p.get("update"))
            .and_then(Value::as_object);
        if let Some(m) = update
            .and_then(|u| first_str(u, &["model", "modelId"]))
            .or_else(|| first_str(&rec, &["model"]))
        {
            current_model = m;
        }

        let at_ms = parse_time_field_ms(&rec, "timestamp")
            .or_else(|| update.and_then(|u| parse_time_field_ms(u, "timestamp")))
            .unwrap_or(fallback_at_ms);

        if let Some(upd) = update {
            if upd
                .get("sessionUpdate")
                .and_then(Value::as_str)
                .map(str::trim)
                == Some("turn_completed")
            {
                if let Some(u) = upd.get("usage").and_then(Value::as_object) {
                    let raw_in = first_i64(u, &["inputTokens", "input_tokens", "promptTokens"])
                        .unwrap_or(0)
                        .max(0);
                    let raw_out =
                        first_i64(u, &["outputTokens", "output_tokens", "completionTokens"])
                            .unwrap_or(0)
                            .max(0);
                    let cr = first_i64(
                        u,
                        &[
                            "cachedReadTokens",
                            "cacheReadTokens",
                            "cache_read_input_tokens",
                        ],
                    )
                    .unwrap_or(0)
                    .max(0);
                    let cw = first_i64(
                        u,
                        &[
                            "cachedWriteTokens",
                            "cacheWriteTokens",
                            "cacheCreationTokens",
                            "cache_creation_input_tokens",
                        ],
                    )
                    .unwrap_or(0)
                    .max(0);
                    let raw_re =
                        first_i64(u, &["reasoningTokens", "thoughtTokens", "thinkingTokens"])
                            .unwrap_or(0)
                            .max(0);
                    // Grok inputTokens 含 cachedReadTokens（不含 cw）；outputTokens 含 reasoningTokens。
                    let in_tok = normalize_uncached_input(raw_in, cr, 0, true);
                    let (out_tok, re_tok) = normalize_disjoint_output(raw_out, raw_re, true);

                    let untrustworthy = u
                        .get("costIsPartial")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    let incomplete = u
                        .get("usageIsIncomplete")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    let reported_cost_usd = if !untrustworthy && !incomplete {
                        first_i64(u, &["costUsdTicks", "cost_usd_ticks", "costInUsdTicks"])
                            .filter(|&ticks| ticks > 0)
                            .and_then(|ticks| positive_finite_f64((ticks as f64) * 1e-10))
                    } else {
                        None
                    };

                    if in_tok > 0 || out_tok > 0 || cr > 0 || cw > 0 || re_tok > 0 {
                        let pid = first_str(upd, &["promptId", "prompt_id"])
                            .unwrap_or_else(|| format!("u{usage_idx}"));
                        usage_events.push(UsageEvent {
                            dedupe_key: format!("grok:{sid}:prompt:{pid}"),
                            machine_id: None,
                            agent: String::from("grok"),
                            account_key: None,
                            model: Some(current_model.clone()),
                            response_model: None,
                            thinking_level: None,
                            session_id: Some(sid.clone()),
                            parent_session_id: None,
                            session_title: None,
                            cwd: (!cwd.is_empty()).then(|| cwd.clone()),
                            occurred_at_ms: at_ms,
                            input_tokens: in_tok,
                            output_tokens: out_tok,
                            reasoning_tokens: re_tok,
                            cache_write_tokens: cw,
                            cache_write_1h_tokens: 0,
                            cache_read_tokens: cr,
                            reported_cost_usd,
                            duration_ms: 0,
                            ttft_ms: 0,
                            streaming_ms: 0,
                            is_turn_start: true,
                        });
                        usage_idx = usage_idx.saturating_add(1);
                    }
                }
            }
        }

        let tot = update
            .and_then(|u| first_i64(u, &["totalTokens", "total_tokens"]))
            .filter(|&v| v > 0)
            .or_else(|| first_i64(&rec, &["totalTokens", "total_tokens"]).filter(|&v| v > 0))
            .unwrap_or(0);
        if tot > 0 {
            if !has_last_total {
                fallback_events.push(UsageEvent {
                    dedupe_key: format!("grok:{sid}:tot:{turn_idx}"),
                    machine_id: None,
                    agent: String::from("grok"),
                    account_key: None,
                    model: Some(current_model.clone()),
                    response_model: None,
                    thinking_level: None,
                    session_id: Some(sid.clone()),
                    parent_session_id: None,
                    session_title: None,
                    cwd: (!cwd.is_empty()).then(|| cwd.clone()),
                    occurred_at_ms: at_ms,
                    input_tokens: tot,
                    output_tokens: 0,
                    reasoning_tokens: 0,
                    cache_write_tokens: 0,
                    cache_write_1h_tokens: 0,
                    cache_read_tokens: 0,
                    reported_cost_usd: None,
                    duration_ms: 0,
                    ttft_ms: 0,
                    streaming_ms: 0,
                    is_turn_start: true,
                });
                turn_idx = turn_idx.saturating_add(1);
                last_total = tot;
                has_last_total = true;
            } else if tot > last_total {
                let delta = tot.saturating_sub(last_total);
                fallback_events.push(UsageEvent {
                    dedupe_key: format!("grok:{sid}:tot:{turn_idx}"),
                    machine_id: None,
                    agent: String::from("grok"),
                    account_key: None,
                    model: Some(current_model.clone()),
                    response_model: None,
                    thinking_level: None,
                    session_id: Some(sid.clone()),
                    parent_session_id: None,
                    session_title: None,
                    cwd: (!cwd.is_empty()).then(|| cwd.clone()),
                    occurred_at_ms: at_ms,
                    input_tokens: delta,
                    output_tokens: 0,
                    reasoning_tokens: 0,
                    cache_write_tokens: 0,
                    cache_write_1h_tokens: 0,
                    cache_read_tokens: 0,
                    reported_cost_usd: None,
                    duration_ms: 0,
                    ttft_ms: 0,
                    streaming_ms: 0,
                    is_turn_start: true,
                });
                turn_idx = turn_idx.saturating_add(1);
                last_total = tot;
            }
        }
    }

    if !usage_events.is_empty() {
        Ok(usage_events)
    } else {
        Ok(fallback_events)
    }
}

/// 按字节偏移增量解析 `~/.grok/logs/unified.jsonl`（`shell.turn.inference_done`）。
pub fn parse_grok_unified_log_file(
    path: &Path,
    from_offset: u64,
    last_model: &str,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64, String), ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = meta.len();
    let fallback_at_ms = file_mtime_ms(&meta);

    let (start_offset, mut cur_model) = if from_offset > file_size {
        (0, String::from("grok-unknown"))
    } else if last_model.trim().is_empty() {
        (from_offset, String::from("grok-unknown"))
    } else {
        (from_offset, last_model.trim().to_owned())
    };

    let mut events = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(32);

    let (new_offset, read_size) =
        read_jsonl_incremental(path, start_offset, line_buf, |line_start, trimmed| {
            if !trimmed.contains("inference_done") && !trimmed.contains("model") {
                return;
            }
            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
                return;
            };
            let msg = rec.get("msg").and_then(Value::as_str).unwrap_or("").trim();
            let ctx = rec.get("ctx").and_then(Value::as_object);

            if matches!(
                msg,
                "model changed"
                    | "model catalog: notifying clients"
                    | "backend_search: model switch"
            ) {
                if let Some(m) =
                    ctx.and_then(|c| first_str(c, &["new_model", "model", "current_model_id"]))
                {
                    cur_model = m;
                }
                return;
            }

            if msg != "shell.turn.inference_done" {
                return;
            }
            let Some(c) = ctx else {
                return;
            };

            let sid = first_str(&rec, &["sid"]).unwrap_or_else(|| String::from("unknown"));
            let prompt_tok = first_i64(c, &["prompt_tokens"]).unwrap_or(0).max(0);
            let comp_tok = first_i64(c, &["completion_tokens"]).unwrap_or(0).max(0);
            let cr = first_i64(c, &["cached_prompt_tokens"]).unwrap_or(0).max(0);
            let raw_re = first_i64(c, &["reasoning_tokens"]).unwrap_or(0).max(0);
            let in_tok = normalize_uncached_input(prompt_tok, cr, 0, true);
            let (out_tok, re_tok) = normalize_disjoint_output(comp_tok, raw_re, true);
            if in_tok == 0 && out_tok == 0 && cr == 0 && re_tok == 0 {
                return;
            }

            let occurred_at_ms = parse_time_field_ms(&rec, "ts").unwrap_or(fallback_at_ms);
            let ev_id = first_str(&rec, &["event_id", "id"])
                .or_else(|| first_str(c, &["event_id"]))
                .unwrap_or_else(|| format!("off:{line_start}"));
            let dk = format!("grok-unified:{sid}:{ev_id}");
            if !seen.insert(dk.clone()) {
                return;
            }

            let dur_ms = first_i64(c, &["model_elapsed_ms"]).unwrap_or(0).max(0);
            let loop_idx = first_i64(c, &["loop_index"]).unwrap_or(0);
            let model = first_str(c, &["model"]).unwrap_or_else(|| cur_model.clone());

            events.push(UsageEvent {
                dedupe_key: dk,
                machine_id: None,
                agent: String::from("grok"),
                account_key: None,
                model: Some(model),
                response_model: None,
                thinking_level: None,
                session_id: Some(sid),
                parent_session_id: None,
                session_title: None,
                cwd: None,
                occurred_at_ms,
                input_tokens: in_tok,
                output_tokens: out_tok,
                reasoning_tokens: re_tok,
                cache_write_tokens: 0,
                cache_write_1h_tokens: 0,
                cache_read_tokens: cr,
                reported_cost_usd: None,
                duration_ms: dur_ms,
                ttft_ms: 0,
                streaming_ms: 0,
                is_turn_start: loop_idx <= 1,
            });
        })?;

    Ok((events, new_offset, read_size, cur_model))
}

// ==================== ZCode (Z.ai) ====================

/// 收集 ZCode SQLite（`cli/db/db.sqlite`）与项目 JSONL（`projects/**/*.jsonl`）。
pub fn collect_zcode_usage_files(roots: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let mut dbs = Vec::new();
    let mut jsonls = Vec::new();

    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        let Ok(meta) = fs::metadata(root) else {
            continue;
        };
        if meta.is_file() {
            let ext = root
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if ext == "sqlite" || ext == "db" {
                dbs.push(root.clone());
            } else if ext == "jsonl" {
                jsonls.push(root.clone());
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }

        let db_cand = root.join("cli").join("db").join("db.sqlite");
        if fs::metadata(&db_cand).is_ok_and(|m| m.is_file()) {
            dbs.push(db_cand);
        }
        let proj_dir = root.join("projects");
        if fs::metadata(&proj_dir).is_ok_and(|m| m.is_dir()) {
            jsonls.extend(collect_files_recursive(&proj_dir, |p| {
                p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("jsonl"))
            }));
        }
    }

    dbs.sort();
    dbs.dedup();
    jsonls.sort();
    jsonls.dedup();
    (dbs, jsonls)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::fs;

    use crate::usage_common::ZSTD_MAGIC;

    use super::{
        collect_amp_usage_files, collect_droid_usage_files, collect_goose_usage_dbs,
        collect_grok_usage_files, collect_kiro_usage_files, collect_zcode_usage_files,
        collect_zed_usage_dbs, parse_amp_thread_file, parse_droid_settings_file,
        parse_goose_context_breakdowns, parse_goose_sqlite, parse_grok_unified_log_file,
        parse_grok_updates_file, parse_kiro_cli_session_json, parse_kiro_sqlite, parse_zed_sqlite,
    };

    fn wrap_zstd_raw_frame(data: &[u8]) -> Vec<u8> {
        const MAX_BLOCK: usize = 128 * 1024;
        let mut out = Vec::with_capacity(data.len() + 16);
        out.extend_from_slice(&ZSTD_MAGIC);
        out.push(0xA0);
        let len_u32 = u32::try_from(data.len()).unwrap_or(0);
        out.extend_from_slice(&len_u32.to_le_bytes());

        if data.is_empty() {
            out.extend_from_slice(&[1, 0, 0]);
            return out;
        }
        let mut offset = 0usize;
        while offset < data.len() {
            let end = (offset + MAX_BLOCK).min(data.len());
            let chunk = data.get(offset..end).unwrap_or(&[]);
            let is_last = u32::from(end == data.len());
            let block_len = u32::try_from(chunk.len()).unwrap_or(0);
            let hdr = is_last | (block_len << 3);
            out.push((hdr & 0xFF) as u8);
            out.push(((hdr >> 8) & 0xFF) as u8);
            out.push(((hdr >> 16) & 0xFF) as u8);
            out.extend_from_slice(chunk);
            offset = end;
        }
        out
    }

    #[test]
    fn amp_ledger_reconciliation_and_droid_model_normalization()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;

        // 1. Amp
        let amp_path = dir.path().join("T-1.json");
        let amp_body = r#"{
            "id":"T-1","title":"Amp Thread","created":1764928800000,
            "usageLedger":{"events":[{"timestamp":"2026-12-05T10:01:00Z","model":"claude-sonnet-4-5","credits":0.20,"toMessageId":1,"tokens":{"input":100,"output":20}}]},
            "messages":[
                {"role":"assistant","messageId":1,"usage":{"model":"claude-sonnet-4-5","inputTokens":100,"outputTokens":20,"credits":0.20}},
                {"role":"assistant","messageId":2,"usage":{"model":"claude-sonnet-4-5","inputTokens":50,"outputTokens":10,"credits":0.10}}
            ]
        }"#;
        fs::write(&amp_path, amp_body)?;
        // 非 T- 前缀文件应被忽略
        fs::write(dir.path().join("t-lower.json"), "{}")?;
        assert_eq!(
            collect_amp_usage_files(&[dir.path().to_path_buf()]),
            vec![amp_path.clone()]
        );

        let amp_evs = parse_amp_thread_file(&amp_path)?;
        assert_eq!(amp_evs.len(), 2);
        let in_sum: i64 = amp_evs.iter().map(|e| e.input_tokens).sum();
        assert_eq!(in_sum, 150);
        assert_eq!(
            amp_evs.first().and_then(|e| e.session_title.as_deref()),
            Some("Amp Thread")
        );

        // 2. Droid
        let droid_path = dir.path().join("u1.settings.json");
        fs::write(
            &droid_path,
            r#"{"model":"custom:Claude-Opus-4.5-[Anthropic]-0","tokenUsage":{"inputTokens":500,"outputTokens":100,"cacheReadTokens":200,"thinkingTokens":30}}"#,
        )?;
        assert_eq!(
            collect_droid_usage_files(&[dir.path().to_path_buf()]),
            vec![droid_path.clone()]
        );

        let mut totals = BTreeMap::new();
        let d_evs1 = parse_droid_settings_file(&droid_path, &mut totals)?;
        assert_eq!(d_evs1.len(), 1);
        let d0 = d_evs1.first().ok_or("missing droid ev0")?;
        assert_eq!(d0.model.as_deref(), Some("claude-opus-4-5-0"));
        assert_eq!(d0.input_tokens, 500);
        assert_eq!(d0.reasoning_tokens, 30);

        fs::write(
            &droid_path,
            r#"{"model":"auto","effectiveFactoryRouterModel":{"modelId":"custom:Claude-Opus-4.5-[Anthropic]-0"},"tokenUsage":{"inputTokens":800,"outputTokens":150,"cacheReadTokens":200,"thinkingTokens":30}}"#,
        )?;
        let d_evs2 = parse_droid_settings_file(&droid_path, &mut totals)?;
        assert_eq!(d_evs2.len(), 1);
        let d1 = d_evs2.first().ok_or("missing droid ev1")?;
        assert_eq!(d1.input_tokens, 300);
        assert_eq!(d1.output_tokens, 50);
        Ok(())
    }

    #[test]
    fn goose_ledger_residual_and_context_breakdown() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("sessions.db");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY, model_config_json TEXT, created_at TEXT, updated_at TEXT, system_prompt_override TEXT, total_tokens INTEGER, input_tokens INTEGER, output_tokens INTEGER, accumulated_total_tokens INTEGER, accumulated_input_tokens INTEGER, accumulated_output_tokens INTEGER, working_dir TEXT, description TEXT);
             CREATE TABLE usage_ledger (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, created_timestamp INTEGER, model TEXT, input_tokens INTEGER, output_tokens INTEGER, total_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, cost_source TEXT);
             CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content_json TEXT);",
        )?;
        let now_rfc = chrono::Utc::now().to_rfc3339();
        let now_sec = chrono::Utc::now().timestamp();
        conn.execute(
            "INSERT INTO sessions VALUES ('gs-1', '{\"model_name\":\"claude-sonnet-4-5\"}', ?1, ?1, 'Goose system prompt', 300, 200, 100, 300, 200, 100, '/work/goose', 'Goose Job')",
            [&now_rfc],
        )?;
        // carried_forward 流水行（id=1）不得计入 ledger_dated，由 sessions 残差统一补齐
        conn.execute(
            "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, total_tokens, cache_read_tokens, cache_write_tokens, cost_source) VALUES ('gs-1', ?1, 'claude-sonnet-4-5', 80, 40, 120, 0, 0, 'carried_forward')",
            [now_sec - 10],
        )?;
        conn.execute(
            "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, total_tokens, cache_read_tokens, cache_write_tokens, cost_source) VALUES ('gs-1', ?1, 'claude-sonnet-4-5', 120, 60, 180, 400, 50, 'estimated')",
            [now_sec],
        )?;
        conn.execute(
            "INSERT INTO messages (session_id, role, content_json) VALUES ('gs-1', 'assistant', '[{\"type\":\"toolRequest\",\"id\":\"t1\",\"toolCall\":{\"value\":{\"name\":\"mcp__docs__find\",\"arguments\":{\"q\":\"rust\"}}}}]')",
            [],
        )?;
        conn.execute(
            "INSERT INTO messages (session_id, role, content_json) VALUES ('gs-1', 'user', '[{\"type\":\"toolResponse\",\"id\":\"t1\",\"toolResult\":\"matched docs\"}]')",
            [],
        )?;
        drop(conn);

        assert_eq!(
            collect_goose_usage_dbs(&[dir.path().to_path_buf()]),
            vec![db_path.clone()]
        );

        let mut totals = BTreeMap::new();
        let (evs, wm) = parse_goose_sqlite(&db_path, 0, &mut totals)?;
        assert_eq!(wm, 2);
        assert_eq!(evs.len(), 2);
        let sum_in: i64 = evs.iter().map(|e| e.input_tokens).sum();
        let sum_out: i64 = evs.iter().map(|e| e.output_tokens).sum();
        assert_eq!(sum_in, 200);
        assert_eq!(sum_out, 100);

        let snaps =
            parse_goose_context_breakdowns(&db_path, chrono::Utc::now().timestamp_millis())?;
        assert_eq!(snaps.len(), 1);
        let cb = snaps.first().ok_or("missing goose context")?;
        assert_eq!(cb.context_used, 570);
        assert!(cb.system_prompt > 0);
        assert!(cb.mcp_tools > 0);
        assert_eq!(cb.total_bucket_tokens(), 570);
        Ok(())
    }

    #[test]
    fn zed_zstd_imported_skip_folder_order_and_openai_subscribed()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("threads.db");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, summary TEXT, updated_at TEXT, created_at TEXT, folder_paths TEXT, folder_paths_order TEXT, parent_id TEXT, data_type TEXT, data BLOB);",
        )?;

        let native_blob = wrap_zstd_raw_frame(
            br#"{"title":"Zed Fix","imported":false,"model":{"provider":"zed.dev","model":"claude-sonnet-4-5"},"request_token_usage":{"u1":{"input_tokens":150,"output_tokens":40,"cache_read_input_tokens":20}}}"#,
        );
        let imported_blob = wrap_zstd_raw_frame(
            br#"{"title":"Imported","imported":true,"model":{"provider":"zed.dev","model":"claude-sonnet-4-5"},"request_token_usage":{"u1":{"input_tokens":999,"output_tokens":999}}}"#,
        );
        let sub_blob = wrap_zstd_raw_frame(
            br#"{"title":"OpenAI Sub","imported":false,"model":{"provider":"openai-subscribed","model":"gpt-5.2"},"cumulative_token_usage":{"input_tokens":700,"output_tokens":90},"request_token_usage":{"u1":{"input_tokens":10,"output_tokens":5}}}"#,
        );

        conn.execute(
            "INSERT INTO threads VALUES ('zt-1', 'Zed Fix', '2026-12-05T10:05:00Z', '2026-12-05T10:00:00Z', ?1, '1,0', '', 'zstd', ?2)",
            rusqlite::params!["/a\n/b", native_blob],
        )?;
        conn.execute(
            "INSERT INTO threads VALUES ('zt-2', 'Imported', '2026-12-05T10:05:00Z', '2026-12-05T10:00:00Z', '/a', '0', '', 'zstd', ?1)",
            [imported_blob],
        )?;
        conn.execute(
            "INSERT INTO threads VALUES ('zt-3', 'OpenAI Sub', '2026-12-05T10:05:00Z', '2026-12-05T10:00:00Z', '/c', '0', '', 'zstd', ?1)",
            [sub_blob],
        )?;
        drop(conn);

        assert_eq!(
            collect_zed_usage_dbs(&[dir.path().to_path_buf()]),
            vec![db_path.clone()]
        );

        let mut totals = BTreeMap::new();
        let evs = parse_zed_sqlite(&db_path, &mut totals)?;
        assert_eq!(evs.len(), 2);

        let z1 = evs
            .iter()
            .find(|e| e.session_id.as_deref() == Some("zt-1"))
            .ok_or("missing zt-1")?;
        assert_eq!(z1.cwd.as_deref(), Some("/b"));
        assert_eq!(z1.input_tokens, 150);
        assert_eq!(z1.cache_read_tokens, 20);

        // openai-subscribed 优先采用 cumulative_token_usage (700) 而非 request_token_usage (10)
        let z3 = evs
            .iter()
            .find(|e| e.session_id.as_deref() == Some("zt-3"))
            .ok_or("missing zt-3")?;
        assert_eq!(z3.input_tokens, 700);
        assert_eq!(z3.output_tokens, 90);
        Ok(())
    }

    #[test]
    fn kiro_credit_duration_ttft_grok_ticks_and_zcode_collect()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;

        // 1. Kiro CLI JSON
        let kiro_cli_dir = dir.path().join("kiro").join("sessions").join("cli");
        fs::create_dir_all(&kiro_cli_dir)?;
        let kiro_json = kiro_cli_dir.join("k1.json");
        fs::write(
            &kiro_json,
            r#"{
                "session_id":"kiro-s1","cwd":"/work/kiro",
                "session_state":{
                    "rts_model_state":{"model_info":{"model_id":"claude-sonnet-4-5","context_window_tokens":200000}},
                    "conversation_metadata":{"user_turn_metadatas":[
                        {"input_token_count":300,"output_token_count":80,"end_timestamp":"2026-12-05T10:00:00Z","metering_usage":[{"value":1.5,"unit":"credit"}]},
                        {"user_prompt_length":400,"assistant_response_length":80,"context_usage_percentage":1.0,"end_timestamp":"2026-12-05T10:01:00Z"}
                    ]}
                }
            }"#,
        )?;

        // 2. Kiro SQLite（覆盖 Rust Duration {secs, nanos} 与整数毫秒两种 time_to_first_chunk）
        let kiro_db = dir.path().join("kiro").join("data.sqlite3");
        let conn = rusqlite::Connection::open(&kiro_db)?;
        conn.execute_batch(
            "CREATE TABLE conversations_v2 (key TEXT, conversation_id TEXT, value TEXT);",
        )?;
        let conv_val = r#"{"history":[
            {"request_metadata":{"model_id":"claude-sonnet-4-5","input_token_count":200,"output_token_count":50,"usage_info":{"credits":2.0},"request_start_timestamp_ms":1764928800000,"stream_end_timestamp_ms":1764928803500,"time_to_first_chunk":{"secs":1,"nanos":250000000}}},
            {"request_metadata":{"model_id":"claude-sonnet-4-5","input_token_count":100,"output_token_count":30,"request_start_timestamp_ms":1764928810000,"stream_end_timestamp_ms":1764928812000,"time_to_first_chunk":400}}
        ]}"#;
        conn.execute(
            "INSERT INTO conversations_v2 VALUES ('/work/kiro-db', 'kc-1', ?1)",
            [conv_val],
        )?;
        drop(conn);

        let (k_jsons, k_dbs) = collect_kiro_usage_files(&[dir.path().join("kiro")]);
        assert_eq!(k_jsons, vec![kiro_json.clone()]);
        assert_eq!(k_dbs, vec![kiro_db.clone()]);

        let k_cli_evs = parse_kiro_cli_session_json(&kiro_json)?;
        assert_eq!(k_cli_evs.len(), 2);
        let k0 = k_cli_evs.first().ok_or("missing kiro cli ev")?;
        let cost_k0 = k0.reported_cost_usd.ok_or("missing kiro cost")?;
        assert!((cost_k0 - 0.06).abs() < 1e-6);
        // 第 2 轮无 token 计数时按字符数/4 及 context_usage_percentage 回退估算
        let k1 = k_cli_evs.get(1).ok_or("missing kiro cli fallback ev")?;
        assert_eq!(k1.input_tokens, 100);
        assert_eq!(k1.output_tokens, 20);
        assert_eq!(k1.cache_read_tokens, 1900);

        let k_db_evs = parse_kiro_sqlite(&kiro_db)?;
        assert_eq!(k_db_evs.len(), 2);
        let kd0 = k_db_evs.first().ok_or("missing kiro db ev0")?;
        assert_eq!(kd0.dedupe_key, "kiro:db:kc-1:0");
        assert_eq!(kd0.cwd.as_deref(), Some("/work/kiro-db"));
        assert_eq!(kd0.ttft_ms, 1250);
        assert_eq!(kd0.duration_ms, 3500);
        assert_eq!(kd0.streaming_ms, 2250);
        let cost_kd0 = kd0.reported_cost_usd.ok_or("missing kiro db cost")?;
        assert!((cost_kd0 - 0.08).abs() < 1e-6);

        let kd1 = k_db_evs.get(1).ok_or("missing kiro db ev1")?;
        assert_eq!(kd1.ttft_ms, 400);
        assert_eq!(kd1.streaming_ms, 1600);

        // 3. Grok updates + unified
        let grok_root = dir.path().join("grok");
        let grok_sess = grok_root.join("sessions").join("ws").join("g-s1");
        let grok_logs = grok_root.join("logs");
        fs::create_dir_all(&grok_sess)?;
        fs::create_dir_all(&grok_logs)?;
        let grok_up = grok_sess.join("updates.jsonl");
        fs::write(
            &grok_up,
            concat!(
                "{\"timestamp\":\"2026-12-05T10:00:00Z\",\"params\":{\"update\":{\"sessionUpdate\":\"turn_completed\",\"model\":\"grok-4\",\"promptId\":\"p1\",\"usage\":{\"inputTokens\":500,\"outputTokens\":100,\"cachedReadTokens\":200,\"reasoningTokens\":40,\"costUsdTicks\":250000000}}}}\n",
                "{\"timestamp\":\"2026-12-05T10:01:00Z\",\"params\":{\"update\":{\"sessionUpdate\":\"turn_completed\",\"model\":\"grok-4\",\"promptId\":\"p2\",\"usage\":{\"inputTokens\":100,\"outputTokens\":20,\"costUsdTicks\":999999999,\"costIsPartial\":true}}}}\n"
            ),
        )?;
        let grok_uni = grok_logs.join("unified.jsonl");
        fs::write(
            &grok_uni,
            concat!(
                "{\"msg\":\"model changed\",\"ctx\":{\"model\":\"grok-code-fast\"}}\n",
                "{\"msg\":\"shell.turn.inference_done\",\"sid\":\"g-s2\",\"ts\":1764928800000,\"event_id\":\"ev1\",\"ctx\":{\"prompt_tokens\":400,\"completion_tokens\":90,\"cached_prompt_tokens\":100,\"reasoning_tokens\":30,\"model_elapsed_ms\":1200,\"loop_index\":1}}\n"
            ),
        )?;

        let (g_ups, g_unis) = collect_grok_usage_files(&[grok_root]);
        assert_eq!(g_ups, vec![grok_up.clone()]);
        assert_eq!(g_unis, vec![grok_uni.clone()]);

        let mut buf = String::new();
        let g_evs = parse_grok_updates_file(&grok_up, &mut buf)?;
        assert_eq!(g_evs.len(), 2);
        let g0 = g_evs.first().ok_or("missing grok updates ev")?;
        assert_eq!(g0.dedupe_key, "grok:g-s1:prompt:p1");
        assert_eq!(g0.input_tokens, 300);
        assert_eq!(g0.output_tokens, 60);
        assert_eq!(g0.reasoning_tokens, 40);
        assert_eq!(g0.cache_read_tokens, 200);
        let g_cost = g0.reported_cost_usd.ok_or("missing grok cost")?;
        assert!((g_cost - 0.025).abs() < 1e-6);
        // costIsPartial=true 时忽略 costUsdTicks
        let g1 = g_evs.get(1).ok_or("missing grok partial ev")?;
        assert_eq!(g1.reported_cost_usd, None);

        // 无 turn_completed 时回退 totalTokens 累计差值
        let grok_fb = dir.path().join("grok").join("sessions").join("ws").join("g-fb");
        fs::create_dir_all(&grok_fb)?;
        let fb_up = grok_fb.join("updates.jsonl");
        fs::write(
            &fb_up,
            "{\"timestamp\":\"2026-12-05T10:00:00Z\",\"totalTokens\":200}\n{\"timestamp\":\"2026-12-05T10:01:00Z\",\"totalTokens\":550}\n",
        )?;
        let fb_evs = parse_grok_updates_file(&fb_up, &mut buf)?;
        assert_eq!(fb_evs.len(), 2);
        assert_eq!(fb_evs.first().map(|e| e.input_tokens), Some(200));
        assert_eq!(fb_evs.get(1).map(|e| e.input_tokens), Some(350));

        let (u_evs, _, _, lm) = parse_grok_unified_log_file(&grok_uni, 0, "", &mut buf)?;
        assert_eq!(lm, "grok-code-fast");
        assert_eq!(u_evs.len(), 1);
        let u0 = u_evs.first().ok_or("missing grok unified ev")?;
        assert_eq!(u0.dedupe_key, "grok-unified:g-s2:ev1");
        assert_eq!(u0.input_tokens, 300);
        assert_eq!(u0.output_tokens, 60);
        assert_eq!(u0.duration_ms, 1200);
        assert!(u0.is_turn_start);

        // 4. ZCode collect
        let zcode_root = dir.path().join("zcode");
        fs::create_dir_all(zcode_root.join("cli").join("db"))?;
        fs::create_dir_all(zcode_root.join("projects").join("p1"))?;
        let z_db = zcode_root.join("cli").join("db").join("db.sqlite");
        let z_jl = zcode_root.join("projects").join("p1").join("s1.jsonl");
        fs::write(&z_db, b"")?;
        fs::write(&z_jl, b"")?;
        let (z_dbs, z_jls) = collect_zcode_usage_files(&[zcode_root]);
        assert_eq!(z_dbs, vec![z_db]);
        assert_eq!(z_jls, vec![z_jl]);
        Ok(())
    }
}
