//! OpenClaw（SQLite + 历史 JSONL + 半原生 `systemPromptReport`）与 Hermes Agent 用量及上下文解析器。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{Connection, OptionalExtension};
use serde_json::{Map, Value};

use crate::agents::pi_family::{
    apply_pi_family_context_record, parse_pi_family_line_with_turn, PiContextState, PiLineState,
};
use crate::context_estimate::{
    estimate_any_tokens, estimate_text_tokens, is_injected_rules_text, is_mcp_tool_name,
    is_subagent_notification_text, reconcile_context_breakdown, ContextBucketAccumulator,
    CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, decompress_zstd_bytes, first_i64, first_str,
    normalize_disjoint_output, open_readonly_sqlite, parse_time_field_ms, positive_finite_f64,
    sqlite_column_exists, sqlite_table_exists, CumulativeBaseline,
};
use crate::ProviderError;

const MAX_OPENCLAW_ZSTD_BLOCK_BYTES: usize = 16 * 1024 * 1024;
const MAX_OPENCLAW_TAIL_ROWS: i64 = 5_000;
const MAX_OPENCLAW_SESSION_ROWS: i64 = 2_000;
const MAX_OPENCLAW_RECENT_SESSIONS: i64 = 100;
const MAX_OPENCLAW_REPORT_ROWS: i64 = 500;
const MAX_OPENCLAW_TOTAL_DECODED_BYTES: usize = 32 * 1024 * 1024;

/// 收集 OpenClaw 的 SQLite 数据库（`openclaw-agent.sqlite`）与历史 `sessions/*.jsonl`。
pub fn collect_openclaw_usage_files(roots: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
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
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }

        let all = collect_files_recursive(root, |p| {
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                return false;
            };
            let low = name.to_ascii_lowercase();
            if low == "openclaw-agent.sqlite" {
                return true;
            }
            low.ends_with(".jsonl")
                && p.parent()
                    .and_then(|d| d.file_name())
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.eq_ignore_ascii_case("sessions"))
        });

        for p in all {
            let is_db = p
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.eq_ignore_ascii_case("openclaw-agent.sqlite"));
            if is_db {
                dbs.push(p);
            } else {
                jsonls.push(p);
            }
        }
    }

    dbs.sort();
    dbs.dedup();
    jsonls.sort();
    jsonls.dedup();
    (dbs, jsonls)
}

/// 收集 Hermes Agent 根目录及 `profiles/*/` 下的 `state.db`。
pub fn collect_hermes_usage_dbs(roots: &[PathBuf]) -> Vec<PathBuf> {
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
        let main_db = root.join("state.db");
        if fs::metadata(&main_db).is_ok_and(|m| m.is_file()) {
            out.push(main_db);
        }
        let prof_dir = root.join("profiles");
        if let Ok(entries) = fs::read_dir(&prof_dir) {
            for entry in entries.flatten() {
                let p = entry.path();
                if fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
                    let cand = p.join("state.db");
                    if fs::metadata(&cand).is_ok_and(|m| m.is_file()) {
                        out.push(cand);
                    }
                }
            }
        }
    }

    out.sort();
    out.dedup();
    out
}

/// 按 `rowid > watermark` 只读扫描 `openclaw-agent.sqlite` 的 `transcript_events`（支持 `event_zstd` 解压）。
pub fn parse_openclaw_sqlite(
    db_path: &Path,
    watermark: i64,
) -> Result<(Vec<UsageEvent>, i64), ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "transcript_events") {
        return Ok((Vec::new(), watermark));
    }
    let has_zstd = sqlite_column_exists(&conn, "transcript_events", "event_zstd");
    let sql = if has_zstd {
        "SELECT rowid, COALESCE(session_id,''), COALESCE(event_json,''), event_zstd \
         FROM transcript_events WHERE rowid > ?1 ORDER BY rowid ASC"
    } else {
        "SELECT rowid, COALESCE(session_id,''), COALESCE(event_json,''), NULL \
         FROM transcript_events WHERE rowid > ?1 ORDER BY rowid ASC"
    };

    let mut stmt = conn.prepare(sql)?;
    let rows = stmt.query_map([watermark], |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, Option<Vec<u8>>>(3)?,
        ))
    })?;

    let path_base = db_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("openclaw-agent.sqlite")
        .to_owned();

    let mut max_wm = watermark;
    let mut state_by_sess: HashMap<String, PiLineState> = HashMap::with_capacity(16);
    let mut seen: HashSet<String> = HashSet::with_capacity(32);
    let mut events = Vec::new();

    for row_res in rows {
        let (row_id, sid_raw, event_json, event_zstd) = row_res?;
        if row_id > max_wm {
            max_wm = row_id;
        }
        let mut raw_line = event_json.trim().to_owned();
        if raw_line.is_empty() {
            if let Some(blob) = event_zstd.as_deref().filter(|b| !b.is_empty()) {
                if let Ok(decoded) = decompress_zstd_bytes(blob, MAX_OPENCLAW_ZSTD_BLOCK_BYTES) {
                    if let Ok(s) = String::from_utf8(decoded) {
                        raw_line = s.trim().to_owned();
                    }
                }
            }
        }
        if raw_line.is_empty() {
            continue;
        }

        let sess_key = sid_raw.trim().to_owned();
        let mut state = state_by_sess.remove(&sess_key).unwrap_or_else(|| PiLineState {
            session_id: sess_key.clone(),
            ..PiLineState::default()
        });
        if let Some(ev) =
            parse_pi_family_line_with_turn(&raw_line, "openclaw", &path_base, &mut state)
        {
            if seen.insert(ev.dedupe_key.clone()) {
                events.push(ev);
            }
        }
        let store_key = if !state.session_id.is_empty() {
            state.session_id.clone()
        } else {
            sess_key
        };
        if !store_key.is_empty() {
            state_by_sess.insert(store_key, state);
        }
    }

    Ok((events, max_wm))
}

#[derive(Debug, Clone, Default)]
struct OpenClawPromptOverhead {
    system_prompt: i64,
    user_rules: i64,
    skills: i64,
    system_tools: i64,
    mcp_tools: i64,
    model: String,
    context_limit: i64,
    updated_at_ms: i64,
}

fn parse_openclaw_system_prompt_report(raw: &Map<String, Value>) -> Option<OpenClawPromptOverhead> {
    let sp = raw.get("systemPrompt").and_then(Value::as_object);
    let skills = raw.get("skills").and_then(Value::as_object);
    let tools = raw.get("tools").and_then(Value::as_object);
    if sp.is_none() && skills.is_none() && tools.is_none() {
        return None;
    }

    let model = first_str(raw, &["model"]).unwrap_or_default();
    let updated_at_ms = parse_time_field_ms(raw, "generatedAt").unwrap_or(0);

    let sp_chars = sp
        .and_then(|m| first_i64(m, &["chars"]))
        .unwrap_or(0)
        .max(0);
    let proj_chars = sp
        .and_then(|m| first_i64(m, &["projectContextChars"]))
        .unwrap_or(0)
        .max(0);
    let skill_chars = skills
        .and_then(|m| first_i64(m, &["promptChars"]))
        .unwrap_or(0)
        .max(0);
    let tool_list_chars = tools
        .and_then(|m| first_i64(m, &["listChars"]))
        .unwrap_or(0)
        .max(0);
    let tool_schema_chars = tools
        .and_then(|m| first_i64(m, &["schemaChars"]))
        .unwrap_or(0)
        .max(0);

    // OpenClaw 的 systemPrompt.chars 包含 projectContextChars、skills.promptChars 与 tools.listChars，拆为互斥桶避免双计。
    let pure_sp_chars = sp_chars
        .saturating_sub(proj_chars)
        .saturating_sub(skill_chars)
        .saturating_sub(tool_list_chars)
        .max(0);

    let system_prompt = pure_sp_chars.saturating_add(3) / 4;
    let user_rules = proj_chars.saturating_add(3) / 4;
    let skills_tok = skill_chars.saturating_add(3) / 4;

    let mut builtin_tool_chars = 0_i64;
    let mut mcp_tool_chars = 0_i64;
    if let Some(entries) = tools
        .and_then(|t| t.get("entries"))
        .and_then(Value::as_array)
    {
        for item in entries {
            let Some(m) = item.as_object() else {
                continue;
            };
            let chars = first_i64(m, &["schemaChars"])
                .unwrap_or(0)
                .max(0)
                .saturating_add(first_i64(m, &["summaryChars"]).unwrap_or(0).max(0));
            let name = first_str(m, &["name"]).unwrap_or_default();
            if is_mcp_tool_name(&name) {
                mcp_tool_chars = mcp_tool_chars.saturating_add(chars);
            } else {
                builtin_tool_chars = builtin_tool_chars.saturating_add(chars);
            }
        }
    }

    let (system_tools, mcp_tools) = if builtin_tool_chars.saturating_add(mcp_tool_chars) > 0 {
        (
            builtin_tool_chars
                .saturating_add(tool_list_chars)
                .saturating_add(3)
                / 4,
            mcp_tool_chars.saturating_add(3) / 4,
        )
    } else if tool_schema_chars.saturating_add(tool_list_chars) > 0 {
        (
            tool_schema_chars
                .saturating_add(tool_list_chars)
                .saturating_add(3)
                / 4,
            0,
        )
    } else {
        (0, 0)
    };

    let total = system_prompt
        .saturating_add(user_rules)
        .saturating_add(skills_tok)
        .saturating_add(system_tools)
        .saturating_add(mcp_tools);
    if total <= 0 {
        return None;
    }

    Some(OpenClawPromptOverhead {
        system_prompt,
        user_rules,
        skills: skills_tok,
        system_tools,
        mcp_tools,
        model,
        context_limit: 0,
        updated_at_ms,
    })
}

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

fn sqlite_table_columns(conn: &Connection, table: &str) -> Vec<String> {
    let sql = format!("PRAGMA table_info({table})");
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(1)) else {
        return Vec::new();
    };
    rows.flatten().collect()
}

fn first_matching_col<'a>(cols: &'a [String], candidates: &[&str]) -> Option<&'a str> {
    for want in candidates {
        for c in cols {
            if c.eq_ignore_ascii_case(want) {
                return Some(c.as_str());
            }
        }
    }
    None
}

fn record_openclaw_report(
    reports: &mut HashMap<String, OpenClawPromptOverhead>,
    sid: &str,
    obj: &Map<String, Value>,
) {
    let rep_map = obj
        .get("systemPromptReport")
        .and_then(Value::as_object)
        .or_else(|| {
            if obj.get("systemPrompt").and_then(Value::as_object).is_some()
                || obj.get("tools").and_then(Value::as_object).is_some()
            {
                Some(obj)
            } else {
                None
            }
        });
    let Some(rep) = rep_map else {
        return;
    };
    let Some(mut parsed) = parse_openclaw_system_prompt_report(rep) else {
        return;
    };
    let resolved_sid = first_str(rep, &["sessionId"])
        .or_else(|| first_str(obj, &["sessionId"]))
        .or_else(|| (!sid.trim().is_empty()).then(|| sid.trim().to_owned()));
    let Some(resolved_sid) = resolved_sid else {
        return;
    };
    if let Some(cw) =
        first_i64(obj, &["contextTokens", "contextWindow", "context_window"]).filter(|&v| v > 0)
    {
        parsed.context_limit = cw;
    }
    let should_replace = match reports.get(&resolved_sid) {
        None => true,
        Some(prev) => parsed.updated_at_ms > prev.updated_at_ms,
    };
    if should_replace {
        reports.insert(resolved_sid, parsed);
    }
}

fn load_openclaw_prompt_reports(
    conn: &Connection,
    db_path: &Path,
) -> Result<HashMap<String, OpenClawPromptOverhead>, ProviderError> {
    let mut reports: HashMap<String, OpenClawPromptOverhead> = HashMap::with_capacity(16);

    // 1. schema 24+ 独立快照表 session_entry_snapshots
    if sqlite_table_exists_err(conn, "session_entry_snapshots")? {
        let cols = sqlite_table_columns(conn, "session_entry_snapshots");
        if let Some(json_col) = first_matching_col(
            &cols,
            &[
                "snapshot_json",
                "payload_json",
                "data",
                "value_json",
                "entry_json",
            ],
        ) {
            let sid_col = first_matching_col(&cols, &["session_id", "session_key", "node_id", "id"]);
            let sel_sid = sid_col
                .map(|c| format!("COALESCE({c}, '')"))
                .unwrap_or_else(|| String::from("''"));
            let sql = format!(
                "SELECT {sel_sid}, COALESCE({json_col}, '') FROM session_entry_snapshots \
                 ORDER BY rowid DESC LIMIT ?1"
            );
            let mut stmt = conn.prepare(&sql)?;
            let rows = stmt.query_map([MAX_OPENCLAW_REPORT_ROWS], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?;
            for row_res in rows {
                let (sid, raw) = row_res?;
                if raw.contains("systemPrompt") {
                    if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(&raw) {
                        record_openclaw_report(&mut reports, &sid, &obj);
                    }
                }
            }
        }
    }

    // 2. session_nodes 与 sessions 表
    for tbl in ["session_nodes", "sessions"] {
        if !sqlite_table_exists_err(conn, tbl)? {
            continue;
        }
        let cols = sqlite_table_columns(conn, tbl);
        let Some(json_col) = first_matching_col(&cols, &["entry_json", "data", "metadata_json"])
        else {
            continue;
        };
        let sid_col = first_matching_col(&cols, &["session_id", "id", "session_key"]);
        let sel_sid = sid_col
            .map(|c| format!("COALESCE({c}, '')"))
            .unwrap_or_else(|| String::from("''"));
        let sql = format!(
            "SELECT {sel_sid}, COALESCE({json_col}, '') FROM {tbl} ORDER BY rowid DESC LIMIT ?1"
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map([MAX_OPENCLAW_REPORT_ROWS], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        for row_res in rows {
            let (sid, raw) = row_res?;
            if raw.contains("systemPromptReport") {
                if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(&raw) {
                    record_openclaw_report(&mut reports, &sid, &obj);
                }
            }
        }
    }

    // 3. 兼容旧版 ../../sessions/sessions.json
    if let Some(legacy_json) = db_path
        .parent()
        .and_then(Path::parent)
        .map(|p| p.join("sessions").join("sessions.json"))
    {
        if let Ok(meta) = fs::metadata(&legacy_json) {
            if meta.is_file() && meta.len() > 0 && meta.len() <= 8 * 1024 * 1024 {
                if let Ok(raw) = fs::read_to_string(&legacy_json) {
                    if let Ok(Value::Object(root)) = serde_json::from_str::<Value>(&raw) {
                        for (k, v) in &root {
                            if let Some(m) = v.as_object() {
                                record_openclaw_report(&mut reports, k, m);
                            }
                        }
                    }
                }
            }
        }
    }

    Ok(reports)
}

/// 从 `openclaw-agent.sqlite` 提取近期活跃会话的半原生（`Hybrid`）上下文窗口构成快照。
pub fn parse_openclaw_context_breakdowns(
    db_path: &Path,
    now_ms: i64,
) -> Result<Vec<SessionContextBreakdown>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists_err(&conn, "transcript_events")? {
        return Ok(Vec::new());
    }
    let reports = load_openclaw_prompt_reports(&conn, db_path)?;
    let has_zstd = sqlite_column_exists(&conn, "transcript_events", "event_zstd");

    let mut sid_stmt = conn.prepare(
        "SELECT DISTINCT session_id FROM (
            SELECT COALESCE(session_id, '') AS session_id
            FROM transcript_events
            ORDER BY rowid DESC
            LIMIT ?1
        ) WHERE session_id != '' LIMIT ?2",
    )?;
    let recent_sids: Vec<String> = sid_stmt
        .query_map([MAX_OPENCLAW_TAIL_ROWS, MAX_OPENCLAW_RECENT_SESSIONS], |row| {
            row.get::<_, String>(0)
        })?
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .collect();

    let zstd_select = if has_zstd {
        format!(
            "CASE WHEN LENGTH(event_zstd) <= {MAX_OPENCLAW_ZSTD_BLOCK_BYTES} THEN event_zstd ELSE NULL END AS event_zstd"
        )
    } else {
        String::from("NULL AS event_zstd")
    };
    let json_select = format!(
        "CASE WHEN LENGTH(event_json) <= {MAX_OPENCLAW_ZSTD_BLOCK_BYTES} THEN COALESCE(event_json,'') ELSE '' END AS event_json"
    );

    let mut by_sess: HashMap<String, PiContextState> = HashMap::with_capacity(recent_sids.len());
    let mut decoded_bytes: usize = 0;

    if !recent_sids.is_empty() {
        let q = format!(
            "SELECT session_id, event_json, event_zstd FROM (
                SELECT rowid, COALESCE(session_id,'') AS session_id, {json_select}, {zstd_select}
                FROM transcript_events
                WHERE session_id = ?1
                ORDER BY rowid DESC
                LIMIT ?2
            ) ORDER BY rowid ASC"
        );
        let mut stmt = conn.prepare(&q)?;
        for sid in &recent_sids {
            if decoded_bytes >= MAX_OPENCLAW_TOTAL_DECODED_BYTES {
                break;
            }
            let rows = stmt.query_map(rusqlite::params![sid, MAX_OPENCLAW_SESSION_ROWS], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Option<Vec<u8>>>(2)?,
                ))
            })?;
            for row_res in rows {
                let (s, ej, ez) = row_res?;
                consume_openclaw_context_row(&mut by_sess, &mut decoded_bytes, s, ej, ez);
            }
        }
    } else {
        let q = format!(
            "SELECT session_id, event_json, event_zstd FROM (
                SELECT rowid, COALESCE(session_id,'') AS session_id, {json_select}, {zstd_select}
                FROM transcript_events
                ORDER BY rowid DESC
                LIMIT ?1
            ) ORDER BY rowid ASC"
        );
        let mut stmt = conn.prepare(&q)?;
        let rows = stmt.query_map([MAX_OPENCLAW_TAIL_ROWS], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<Vec<u8>>>(2)?,
            ))
        })?;
        for row_res in rows {
            let (s, ej, ez) = row_res?;
            consume_openclaw_context_row(&mut by_sess, &mut decoded_bytes, s, ej, ez);
        }
    }

    let cutoff_ms = if now_ms > 0 {
        now_ms.saturating_sub(CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS)
    } else {
        0
    };

    let mut out = Vec::new();
    for (sid, mut st) in by_sess {
        if cutoff_ms > 0 && st.updated_at_ms > 0 && st.updated_at_ms < cutoff_ms {
            continue;
        }
        let mut source = ContextBreakdownSource::Estimated;
        let mut ctx_limit = 0_i64;
        if let Some(rep) = reports.get(&sid) {
            st.acc.system_prompt = rep.system_prompt;
            st.acc.user_rules = rep.user_rules;
            st.acc.skills = rep.skills;
            st.acc.system_tools = rep.system_tools;
            st.acc.mcp_tools = st.acc.mcp_tools.saturating_add(rep.mcp_tools);
            if st.model.is_empty() && !rep.model.is_empty() {
                st.model = rep.model.clone();
            }
            if rep.context_limit > 0 {
                ctx_limit = rep.context_limit;
            }
            source = ContextBreakdownSource::Hybrid;
        }

        let mut snap = SessionContextBreakdown {
            agent: String::from("openclaw"),
            session_id: sid,
            model: (!st.model.is_empty()).then_some(st.model),
            context_used: 0,
            context_limit: ctx_limit,
            request_budget: 0,
            source,
            updated_at_ms: if st.updated_at_ms > 0 {
                st.updated_at_ms
            } else {
                now_ms
            },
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
        st.acc.copy_into(&mut snap);
        if reconcile_context_breakdown(&mut snap, st.anchor_tokens, true) {
            out.push(snap);
        }
    }

    out.sort_by(|a, b| a.session_id.cmp(&b.session_id));
    Ok(out)
}

fn consume_openclaw_context_row(
    by_sess: &mut HashMap<String, PiContextState>,
    decoded_bytes: &mut usize,
    sid_col: String,
    event_json: String,
    event_zstd: Option<Vec<u8>>,
) {
    if *decoded_bytes >= MAX_OPENCLAW_TOTAL_DECODED_BYTES {
        return;
    }
    let mut raw_line = event_json.trim().to_owned();
    if raw_line.is_empty() {
        if let Some(blob) = event_zstd.as_deref().filter(|b| !b.is_empty()) {
            if let Ok(dec) = decompress_zstd_bytes(blob, MAX_OPENCLAW_ZSTD_BLOCK_BYTES) {
                if let Ok(s) = String::from_utf8(dec) {
                    raw_line = s.trim().to_owned();
                }
            }
        }
    }
    if raw_line.is_empty() {
        return;
    }
    *decoded_bytes = decoded_bytes.saturating_add(raw_line.len());
    let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(&raw_line) else {
        return;
    };
    let sid = if !sid_col.trim().is_empty() {
        sid_col.trim().to_owned()
    } else if let Some(s) = first_str(&rec, &["sessionId", "session_id"]) {
        s
    } else {
        return;
    };
    let st = by_sess.entry(sid.clone()).or_insert_with(|| PiContextState {
        session_id: sid,
        tool_names: HashMap::with_capacity(16),
        ..PiContextState::default()
    });
    apply_pi_family_context_record(&rec, "openclaw", st);
}

#[derive(Debug, Clone)]
struct HermesUsageRow {
    session_id: String,
    model: String,
    billing_provider: String,
    started_at: f64,
    input: i64,
    output: i64,
    reasoning: i64,
    cache_read: i64,
    cache_write: i64,
    cost_usd: f64,
    title: String,
}

fn hermes_time_from_unix_float_ms(ts: f64) -> Option<i64> {
    if !ts.is_finite() || ts <= 0.0 {
        return None;
    }
    if ts > 1_000_000_000_000.0 {
        Some(ts as i64)
    } else {
        Some((ts * 1000.0).round() as i64)
    }
}

fn query_hermes_per_model(conn: &Connection) -> Result<Vec<HermesUsageRow>, ProviderError> {
    let reason_expr = if sqlite_column_exists(conn, "session_model_usage", "reasoning_tokens") {
        "COALESCE(SUM(smu.reasoning_tokens), 0)"
    } else {
        "0"
    };
    let (prov_expr, prov_group) =
        if sqlite_column_exists(conn, "session_model_usage", "billing_provider") {
            (
                "COALESCE(smu.billing_provider, '')",
                ", COALESCE(smu.billing_provider, '')",
            )
        } else {
            ("''", "")
        };
    let has_actual = sqlite_column_exists(conn, "session_model_usage", "actual_cost_usd");
    let has_est = sqlite_column_exists(conn, "session_model_usage", "estimated_cost_usd");
    let cost_expr = match (has_actual, has_est) {
        (true, true) => {
            "COALESCE(SUM(COALESCE(NULLIF(smu.actual_cost_usd, 0), smu.estimated_cost_usd, 0)), 0.0)"
        }
        (true, false) => "COALESCE(SUM(smu.actual_cost_usd), 0.0)",
        (false, true) => "COALESCE(SUM(smu.estimated_cost_usd), 0.0)",
        (false, false) => "0.0",
    };
    let (title_expr, title_group) = if sqlite_column_exists(conn, "sessions", "title") {
        ("COALESCE(s.title, '')", ", COALESCE(s.title, '')")
    } else {
        ("''", "")
    };

    let sql = format!(
        "SELECT smu.session_id, smu.model, {prov_expr}, COALESCE(s.started_at, 0.0), \
         COALESCE(SUM(smu.input_tokens), 0), COALESCE(SUM(smu.output_tokens), 0), {reason_expr}, \
         COALESCE(SUM(smu.cache_read_tokens), 0), COALESCE(SUM(smu.cache_write_tokens), 0), \
         {cost_expr}, {title_expr} \
         FROM session_model_usage smu \
         JOIN sessions s ON s.id = smu.session_id \
         WHERE smu.model IS NOT NULL AND TRIM(smu.model) != '' \
         GROUP BY smu.session_id, smu.model, s.started_at{prov_group}{title_group}"
    );
    scan_hermes_rows(conn, &sql)
}

fn query_hermes_session_totals(conn: &Connection) -> Result<Vec<HermesUsageRow>, ProviderError> {
    if !sqlite_column_exists(conn, "sessions", "input_tokens")
        || !sqlite_column_exists(conn, "sessions", "model")
    {
        return Ok(Vec::new());
    }
    let reason_expr = if sqlite_column_exists(conn, "sessions", "reasoning_tokens") {
        "COALESCE(reasoning_tokens, 0)"
    } else {
        "0"
    };
    let cr_expr = if sqlite_column_exists(conn, "sessions", "cache_read_tokens") {
        "COALESCE(cache_read_tokens, 0)"
    } else {
        "0"
    };
    let cw_expr = if sqlite_column_exists(conn, "sessions", "cache_write_tokens") {
        "COALESCE(cache_write_tokens, 0)"
    } else {
        "0"
    };
    let prov_expr = if sqlite_column_exists(conn, "sessions", "billing_provider") {
        "COALESCE(billing_provider, '')"
    } else {
        "''"
    };
    let has_actual = sqlite_column_exists(conn, "sessions", "actual_cost_usd");
    let has_est = sqlite_column_exists(conn, "sessions", "estimated_cost_usd");
    let cost_expr = match (has_actual, has_est) {
        (true, true) => "COALESCE(NULLIF(actual_cost_usd, 0), estimated_cost_usd, 0.0)",
        (true, false) => "COALESCE(actual_cost_usd, 0.0)",
        (false, true) => "COALESCE(estimated_cost_usd, 0.0)",
        (false, false) => "0.0",
    };
    let title_expr = if sqlite_column_exists(conn, "sessions", "title") {
        "COALESCE(title, '')"
    } else {
        "''"
    };

    let sql = format!(
        "SELECT id, model, {prov_expr}, COALESCE(started_at, 0.0), \
         COALESCE(input_tokens, 0), COALESCE(output_tokens, 0), {reason_expr}, \
         {cr_expr}, {cw_expr}, {cost_expr}, {title_expr} \
         FROM sessions \
         WHERE model IS NOT NULL AND TRIM(model) != ''"
    );
    scan_hermes_rows(conn, &sql)
}

fn scan_hermes_rows(conn: &Connection, sql: &str) -> Result<Vec<HermesUsageRow>, ProviderError> {
    let mut stmt = conn.prepare(sql)?;
    let rows = stmt.query_map([], |row| {
        Ok(HermesUsageRow {
            session_id: row.get::<_, String>(0)?,
            model: row.get::<_, String>(1)?,
            billing_provider: row.get::<_, String>(2)?,
            started_at: row.get::<_, f64>(3)?,
            input: row.get::<_, i64>(4)?,
            output: row.get::<_, i64>(5)?,
            reasoning: row.get::<_, i64>(6)?,
            cache_read: row.get::<_, i64>(7)?,
            cache_write: row.get::<_, i64>(8)?,
            cost_usd: row.get::<_, f64>(9)?,
            title: row.get::<_, String>(10)?,
        })
    })?;

    let mut out = Vec::new();
    for row_res in rows {
        let mut r = row_res?;
        r.session_id = r.session_id.trim().to_owned();
        r.model = r.model.trim().to_owned();
        if r.session_id.is_empty() || r.model.is_empty() {
            continue;
        }
        out.push(r);
    }
    Ok(out)
}

/// 只读扫描 Hermes `state.db`（优先 `session_model_usage`，回退 `sessions`），相对 `totals` 基线产出差值增量。
pub fn parse_hermes_sqlite(
    db_path: &Path,
    totals: &mut BTreeMap<String, CumulativeBaseline>,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "sessions") {
        return Ok(Vec::new());
    }

    let mut rows = Vec::new();
    let mut covered: HashSet<String> = HashSet::with_capacity(32);

    if sqlite_table_exists(&conn, "session_model_usage") {
        if let Ok(per_model) = query_hermes_per_model(&conn) {
            for r in per_model {
                covered.insert(r.session_id.clone());
                rows.push(r);
            }
        }
    }
    if let Ok(sess_totals) = query_hermes_session_totals(&conn) {
        for r in sess_totals {
            if !covered.contains(&r.session_id) {
                rows.push(r);
            }
        }
    }

    let db_str = db_path.display().to_string();
    let mut events = Vec::new();
    for r in rows {
        let in_tok = r.input.max(0);
        // 先拆分 Hermes 推理子集再与上次基线求差，防止推理词元变动污染输出差值。
        let (out_tok, re_tok) = normalize_disjoint_output(r.output, r.reasoning, true);
        let cr = r.cache_read.max(0);
        let cw = r.cache_write.max(0);
        if in_tok == 0 && out_tok == 0 && re_tok == 0 && cr == 0 && cw == 0 {
            continue;
        }

        let prov_key = {
            let t = r.billing_provider.trim();
            if t.is_empty() { "default" } else { t }
        };
        let base_key = format!("{db_str}|{}|{}|{prov_key}", r.session_id, r.model);
        let mut prev = totals.get(&base_key).copied().unwrap_or_default();
        if in_tok < prev.input
            || out_tok < prev.output
            || re_tok < prev.reasoning
            || cr < prev.cache_read
            || cw < prev.cache_write
        {
            prev = CumulativeBaseline::default();
        }

        let d_in = in_tok.saturating_sub(prev.input);
        let d_out = out_tok.saturating_sub(prev.output);
        let d_re = re_tok.saturating_sub(prev.reasoning);
        let d_cr = cr.saturating_sub(prev.cache_read);
        let d_cw = cw.saturating_sub(prev.cache_write);
        let cost = if r.cost_usd.is_finite() && r.cost_usd > 0.0 {
            r.cost_usd
        } else {
            0.0
        };
        let d_cost = (cost - prev.cost_usd).max(0.0);
        if d_in == 0 && d_out == 0 && d_re == 0 && d_cr == 0 && d_cw == 0 {
            continue;
        }

        let occurred_at_ms =
            hermes_time_from_unix_float_ms(r.started_at).unwrap_or_else(now_timestamp_ms);
        let dedupe_key = format!(
            "hermes:{}:{}:{prov_key}:{in_tok}+{out_tok}+{re_tok}+{cr}+{cw}",
            r.session_id, r.model
        );
        let clean_title = clean_session_title_candidate(&r.title, 48);

        events.push(UsageEvent {
            dedupe_key,
            machine_id: None,
            agent: String::from("hermes"),
            account_key: None,
            model: Some(r.model),
            response_model: None,
            thinking_level: None,
            session_id: Some(r.session_id),
            parent_session_id: None,
            session_title: (!clean_title.is_empty()).then_some(clean_title),
            cwd: None,
            occurred_at_ms,
            input_tokens: d_in,
            output_tokens: d_out,
            reasoning_tokens: d_re,
            cache_write_tokens: d_cw,
            cache_write_1h_tokens: 0,
            cache_read_tokens: d_cr,
            reported_cost_usd: positive_finite_f64(d_cost),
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
                reasoning: re_tok,
                cache_read: cr,
                cache_write: cw,
                cost_usd: cost,
            },
        );
    }

    Ok(events)
}

fn extract_plain_text(val: &Value) -> String {
    match val {
        Value::String(s) => s.clone(),
        Value::Object(map) => first_str(map, &["text", "content"]).unwrap_or_default(),
        Value::Array(arr) => {
            let mut out = String::new();
            for item in arr {
                if let Some(m) = item.as_object() {
                    if let Some(t) = m.get("text").and_then(Value::as_str) {
                        out.push_str(t);
                        if out.len() > 300 {
                            break;
                        }
                    }
                }
            }
            out
        }
        _ => String::new(),
    }
}

/// 从 Hermes `state.db` 有效消息行纯文本估算上下文构成（`anchor=0`，折叠 `\x00json:` 多模态图片载荷）。
pub fn parse_hermes_context_breakdowns(
    db_path: &Path,
    now_ms: i64,
) -> Result<Vec<SessionContextBreakdown>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists_err(&conn, "sessions")?
        || !sqlite_table_exists_err(&conn, "messages")?
    {
        return Ok(Vec::new());
    }

    let ts_col = if sqlite_column_exists(&conn, "sessions", "last_activity_at") {
        "COALESCE(last_activity_at, started_at, 0.0)"
    } else {
        "COALESCE(started_at, 0.0)"
    };
    let sess_sql = format!("SELECT id, COALESCE(model, ''), {ts_col} FROM sessions");
    let mut sess_stmt = conn.prepare(&sess_sql)?;

    let cutoff_ms = if now_ms > 0 {
        now_ms.saturating_sub(CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS)
    } else {
        0
    };

    let sessions: Vec<(String, String, i64)> = sess_stmt
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, f64>(2)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .filter_map(|(sid, model, ts)| {
            let s = sid.trim().to_owned();
            if s.is_empty() {
                return None;
            }
            let at_ms = hermes_time_from_unix_float_ms(ts).unwrap_or(0);
            if cutoff_ms > 0 && at_ms > 0 && at_ms < cutoff_ms {
                return None;
            }
            Some((s, model.trim().to_owned(), at_ms))
        })
        .collect();

    let comp_expr = if sqlite_column_exists(&conn, "messages", "_compressed_summary") {
        "COALESCE(_compressed_summary, 0)"
    } else {
        "0"
    };
    let dk_expr = if sqlite_column_exists(&conn, "messages", "display_kind") {
        "COALESCE(display_kind, '')"
    } else {
        "''"
    };
    let re_expr = if sqlite_column_exists(&conn, "messages", "reasoning") {
        "COALESCE(reasoning, '')"
    } else {
        "''"
    };
    let tc_expr = if sqlite_column_exists(&conn, "messages", "tool_calls") {
        "COALESCE(tool_calls, '')"
    } else {
        "''"
    };
    let tn_expr = if sqlite_column_exists(&conn, "messages", "tool_name") {
        "COALESCE(tool_name, '')"
    } else {
        "''"
    };
    let where_active = if sqlite_column_exists(&conn, "messages", "active") {
        " AND active = 1"
    } else {
        ""
    };

    let msg_sql = format!(
        "SELECT COALESCE(role,''), COALESCE(content,''), {comp_expr}, {dk_expr}, {re_expr}, {tc_expr}, {tn_expr} \
         FROM messages WHERE session_id = ?1{where_active} ORDER BY id ASC"
    );
    let mut msg_stmt = conn.prepare(&msg_sql)?;

    let mut out = Vec::new();
    for (sid, model, at_ms) in sessions {
        let mut acc = ContextBucketAccumulator::default();
        let rows = msg_stmt.query_map([&sid], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, String>(6)?,
            ))
        })?;

        for row_res in rows {
            let (role, content, compressed, dk, reasoning, tool_calls, tool_name) = row_res?;
            // Hermes 多模态内容以 `\x00json:` 开头：按 JSON 解析以折叠 base64 图片为 1000 词元。
            let (tok, classify_text) = if let Some(raw_json) = content.strip_prefix("\x00json:") {
                if let Ok(parsed) = serde_json::from_str::<Value>(raw_json) {
                    (estimate_any_tokens(&parsed), extract_plain_text(&parsed))
                } else {
                    (estimate_text_tokens(raw_json), raw_json.to_owned())
                }
            } else {
                (estimate_text_tokens(&content), content)
            };

            if !reasoning.is_empty() {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(estimate_text_tokens(&reasoning));
            }
            if !tool_calls.is_empty() {
                acc.tool_results = acc
                    .tool_results
                    .saturating_add(estimate_text_tokens(&tool_calls));
            }
            if compressed != 0 {
                acc.compaction_summary = acc.compaction_summary.saturating_add(tok);
                continue;
            }
            let low_dk = dk.trim().to_ascii_lowercase();
            if matches!(
                low_dk.as_str(),
                "async_delegation_complete" | "process_complete" | "internal_notification"
            ) {
                acc.subagent_notices = acc.subagent_notices.saturating_add(tok);
                continue;
            }
            match role.trim().to_ascii_lowercase().as_str() {
                "system" => acc.system_prompt = acc.system_prompt.saturating_add(tok),
                "tool" => acc.add_tool_tokens(&tool_name, tok),
                "assistant" => acc.assistant_replies = acc.assistant_replies.saturating_add(tok),
                "user" => {
                    if is_subagent_notification_text(&classify_text) {
                        acc.subagent_notices = acc.subagent_notices.saturating_add(tok);
                    } else if is_injected_rules_text(&classify_text) {
                        acc.user_rules = acc.user_rules.saturating_add(tok);
                    } else {
                        acc.user_messages = acc.user_messages.saturating_add(tok);
                    }
                }
                _ => {}
            }
        }

        // Hermes 无逐次实报输入锚点，anchor 传 0 保留诚实纯文本估算。
        let mut snap = SessionContextBreakdown {
            agent: String::from("hermes"),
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
        if reconcile_context_breakdown(&mut snap, 0, false) {
            out.push(snap);
        }
    }

    Ok(out)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::fs;

    use core_types::usage::ContextBreakdownSource;

    use crate::agents::pi_family::parse_pi_family_usage_file;
    use crate::usage_common::ZSTD_MAGIC;

    use super::{
        collect_hermes_usage_dbs, collect_openclaw_usage_files, parse_hermes_context_breakdowns,
        parse_hermes_sqlite, parse_openclaw_context_breakdowns, parse_openclaw_sqlite,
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
    fn openclaw_zstd_sqlite_cross_store_dedupe_and_hybrid_context()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let agent_dir = dir.path().join("main").join("agent");
        let sess_dir = dir.path().join("main").join("sessions");
        fs::create_dir_all(&agent_dir)?;
        fs::create_dir_all(&sess_dir)?;

        let now_rfc = chrono::Utc::now().to_rfc3339();
        let sess_header = format!(
            "{{\"type\":\"session\",\"id\":\"claw-s1\",\"cwd\":\"/work/claw\",\"timestamp\":\"{now_rfc}\"}}"
        );
        let comp_line = format!(
            "{{\"type\":\"compaction\",\"timestamp\":\"{now_rfc}\",\"summary\":\"summary of older conversation\"}}"
        );
        let msg_line = format!(
            "{{\"type\":\"message\",\"id\":\"ev-1\",\"timestamp\":\"{now_rfc}\",\"message\":{{\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"timestamp\":1795352405000,\"content\":[{{\"type\":\"text\",\"text\":\"working on it\"}}],\"usage\":{{\"input\":500,\"output\":60,\"cacheRead\":2500,\"cacheWrite\":0}}}}}}"
        );

        let db_path = agent_dir.join("openclaw-agent.sqlite");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE session_entry_snapshots (session_id TEXT, snapshot_json TEXT);
             CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, event_zstd BLOB);",
        )?;
        let report_json = r#"{
            "source":"run",
            "sessionId":"claw-s1",
            "model":"claude-sonnet-4-6",
            "systemPrompt":{"chars":4000,"projectContextChars":1200},
            "skills":{"promptChars":800},
            "tools":{"listChars":400,"schemaChars":3200,"entries":[
                {"name":"read","schemaChars":2000,"summaryChars":0},
                {"name":"mcp__github__search","schemaChars":1200,"summaryChars":0}
            ]}
        }"#;
        conn.execute(
            "INSERT INTO session_entry_snapshots VALUES ('claw-s1', ?1)",
            [report_json],
        )?;
        conn.execute(
            "INSERT INTO transcript_events VALUES ('claw-s1', 1, ?1, NULL)",
            [&sess_header],
        )?;
        conn.execute(
            "INSERT INTO transcript_events VALUES ('claw-s1', 2, ?1, NULL)",
            [&comp_line],
        )?;
        conn.execute(
            "INSERT INTO transcript_events VALUES ('claw-s1', 3, '', ?1)",
            [wrap_zstd_raw_frame(msg_line.as_bytes())],
        )?;
        drop(conn);

        let jl_path = sess_dir.join("claw-s1.jsonl");
        fs::write(&jl_path, format!("{sess_header}\n{msg_line}\n"))?;

        let (dbs, jsonls) = collect_openclaw_usage_files(&[dir.path().to_path_buf()]);
        assert_eq!(dbs, vec![db_path.clone()]);
        assert_eq!(jsonls, vec![jl_path.clone()]);

        let (db_evs, wm) = parse_openclaw_sqlite(&db_path, 0)?;
        assert_eq!(wm, 3);
        assert_eq!(db_evs.len(), 1);
        let db_ev = db_evs.first().ok_or("missing openclaw db ev")?;
        assert_eq!(db_ev.cwd.as_deref(), Some("/work/claw"));
        assert_eq!(db_ev.input_tokens, 500);
        assert_eq!(db_ev.cache_read_tokens, 2500);
        assert_eq!(db_ev.response_model.as_deref(), Some("claude-sonnet-4-6"));

        let mut buf = String::new();
        let (jl_evs, _, _, _, _, _) =
            parse_pi_family_usage_file(&jl_path, "openclaw", 0, "", "", "", &mut buf)?;
        assert_eq!(jl_evs.len(), 1);
        assert_eq!(
            jl_evs.first().map(|e| e.dedupe_key.as_str()),
            Some(db_ev.dedupe_key.as_str())
        );

        let snaps = parse_openclaw_context_breakdowns(
            &db_path,
            chrono::Utc::now().timestamp_millis(),
        )?;
        assert_eq!(snaps.len(), 1);
        let cb = snaps.first().ok_or("missing openclaw context")?;
        assert_eq!(cb.source, ContextBreakdownSource::Hybrid);
        assert_eq!(cb.context_used, 3000);
        assert_eq!(cb.total_bucket_tokens(), 3000);
        assert!(cb.system_prompt > 0 && cb.user_rules > 0 && cb.skills > 0);
        assert!(cb.system_tools > 0 && cb.mcp_tools > 0 && cb.compaction_summary > 0);

        // 损坏数据库必须返回 Err 向上透传，绝不静默返回空列表
        let bad_db = dir.path().join("corrupt.sqlite");
        fs::write(&bad_db, b"not-a-sqlite-file")?;
        assert!(parse_openclaw_context_breakdowns(&bad_db, chrono::Utc::now().timestamp_millis()).is_err());
        Ok(())
    }

    #[test]
    fn hermes_cumulative_delta_disjoint_reasoning_and_multimodal_folding()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("state.db");
        let prof_db = dir.path().join("profiles").join("work").join("state.db");
        if let Some(p) = prof_db.parent() {
            fs::create_dir_all(p)?;
        }
        fs::write(&prof_db, b"")?;

        let now_sec = chrono::Utc::now().timestamp() as f64;
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, billing_provider TEXT, started_at REAL, title TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, actual_cost_usd REAL);
             CREATE TABLE session_model_usage (session_id TEXT, model TEXT, billing_provider TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, actual_cost_usd REAL);
             CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT, active INTEGER, _compressed_summary INTEGER, display_kind TEXT);",
        )?;
        conn.execute(
            "INSERT INTO sessions VALUES ('h1', 'claude-opus-4-6', 'anthropic', ?1, 'Hermes Job', 0, 0, 0, 0, 0, 0.0)",
            [now_sec],
        )?;
        conn.execute(
            "INSERT INTO session_model_usage VALUES ('h1', 'claude-opus-4-6', 'anthropic', 1000, 200, 500, 50, 80, 0.05)",
            [],
        )?;
        conn.execute(
            "INSERT INTO sessions VALUES ('h_legacy', 'gpt-5.2', 'openai', ?1, 'Legacy Job', 400, 100, 0, 0, 20, 0.01)",
            [now_sec],
        )?;

        let huge_base64 = "A".repeat(400 * 1024);
        let mm_content = format!(
            "\x00json:[{{\"type\":\"text\",\"text\":\"describe this screenshot\"}},{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:image/png;base64,{huge_base64}\"}}}}]"
        );
        conn.execute(
            "INSERT INTO messages(session_id, role, content, active, _compressed_summary, display_kind) VALUES ('h1','system','Hermes sys',1,0,'')",
            [],
        )?;
        conn.execute(
            "INSERT INTO messages(session_id, role, content, active, _compressed_summary, display_kind) VALUES ('h1','user','inactive msg',0,0,'')",
            [],
        )?;
        conn.execute(
            "INSERT INTO messages(session_id, role, content, active, _compressed_summary, display_kind) VALUES ('h1','user',?1,1,0,'')",
            [&mm_content],
        )?;
        conn.execute(
            "INSERT INTO messages(session_id, role, content, active, _compressed_summary, display_kind) VALUES ('h1','assistant','compacted digest',1,1,'')",
            [],
        )?;
        conn.execute(
            "INSERT INTO messages(session_id, role, content, active, _compressed_summary, display_kind) VALUES ('h1','user','delegation done',1,0,'async_delegation_complete')",
            [],
        )?;

        let dbs = collect_hermes_usage_dbs(&[dir.path().to_path_buf()]);
        assert_eq!(dbs.len(), 2);

        let mut totals = BTreeMap::new();
        let evs1 = parse_hermes_sqlite(&db_path, &mut totals)?;
        assert_eq!(evs1.len(), 2);

        // 二次无增长扫描应产出 0 条
        let evs_idle = parse_hermes_sqlite(&db_path, &mut totals)?;
        assert!(evs_idle.is_empty());

        // 累计增长：out=200->300, re=80->100 => 互斥拆桶 120/80 -> 200/100 => delta out=80, re=20
        conn.execute(
            "UPDATE session_model_usage SET input_tokens=1500, output_tokens=300, reasoning_tokens=100, actual_cost_usd=0.08 WHERE session_id='h1'",
            [],
        )?;
        drop(conn);

        let evs2 = parse_hermes_sqlite(&db_path, &mut totals)?;
        assert_eq!(evs2.len(), 1);
        let d_ev = evs2.first().ok_or("missing hermes delta ev")?;
        assert_eq!(d_ev.input_tokens, 500);
        assert_eq!(d_ev.output_tokens, 80);
        assert_eq!(d_ev.reasoning_tokens, 20);
        let d_cost = d_ev.reported_cost_usd.ok_or("missing hermes delta cost")?;
        assert!((d_cost - 0.03).abs() < 1e-6);

        // 多模态 \x00json: 图片折叠验证：400KB base64 折叠至 ~1000 词元而非 >100,000
        let snaps = parse_hermes_context_breakdowns(
            &db_path,
            chrono::Utc::now().timestamp_millis(),
        )?;
        assert_eq!(snaps.len(), 1);
        let cb = snaps.first().ok_or("missing hermes context")?;
        assert!(
            cb.user_messages >= 900 && cb.user_messages <= 2000,
            "user_messages={}",
            cb.user_messages
        );
        assert!(cb.system_prompt > 0);
        assert!(cb.compaction_summary > 0);
        assert!(cb.subagent_notices > 0);
        assert_eq!(cb.context_used, cb.total_bucket_tokens());
        Ok(())
    }
}
