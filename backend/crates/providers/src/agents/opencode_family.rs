//! OpenCode / Kilo CLI / ZCode 共用的 SQLite（`session` + `message` + `part`）与旧版 JSON 用量及上下文解析器。

use std::fs;
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{sanitize_thinking_level, ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    estimate_any_tokens, estimate_map_tokens, estimate_text_tokens, reconcile_context_breakdown,
    ContextBucketAccumulator, CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, first_f64, first_i64, first_non_empty, first_str,
    open_readonly_sqlite, parse_time_field_ms, positive_finite_f64, sanitize_response_model,
    sqlite_column_exists, sqlite_table_exists, unix_smart_time_ms,
};
use crate::ProviderError;

/// 收集 OpenCode 根目录下的 SQLite 库（`opencode*.db`）与旧版 JSON 文件（`storage/message/**/*.json`）。
pub fn collect_opencode_usage_files(roots: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let mut dbs = Vec::new();
    let mut jsons = Vec::new();

    for root in roots {
        if fs::metadata(root).is_ok_and(|m| m.is_file()) {
            let ext = root
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if ext == "db" || ext == "sqlite" {
                dbs.push(root.clone());
            } else if ext == "json" {
                jsons.push(root.clone());
            }
            continue;
        }
        if let Ok(entries) = fs::read_dir(root) {
            for entry in entries.flatten() {
                let p = entry.path();
                let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
                if name.starts_with("opencode")
                    && name.ends_with(".db")
                    && fs::metadata(&p).is_ok_and(|m| m.is_file())
                {
                    dbs.push(p);
                }
            }
        }
        let msg_dir = root.join("storage").join("message");
        if msg_dir.is_dir() {
            jsons.extend(collect_files_recursive(&msg_dir, |p| {
                p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("json"))
            }));
        }
    }

    dbs.sort();
    dbs.dedup();
    jsons.sort();
    jsons.dedup();
    (dbs, jsons)
}

/// 沿 `parent_id` 链表向上最多解析 8 跳（含环检测），确保孙代理归集至最顶层根会话。
pub fn resolve_root_parent(session_id: &str, parent_map: &HashMap<String, String>) -> String {
    let mut cur = match parent_map.get(session_id) {
        Some(p) if !p.is_empty() && p != session_id => p.as_str(),
        _ => return String::new(),
    };
    let mut seen = HashSet::with_capacity(8);
    seen.insert(session_id);
    for _ in 0..8 {
        if !seen.insert(cur) {
            break;
        }
        match parent_map.get(cur) {
            Some(next) if !next.is_empty() && next != cur => cur = next.as_str(),
            _ => break,
        }
    }
    if cur == session_id {
        String::new()
    } else {
        cur.to_owned()
    }
}

/// 解析单条 OpenCode / Kilo / ZCode 消息 JSON（供 SQLite `message.data` 与旧版 `storage/message/*.json` 共用）。
#[expect(clippy::too_many_arguments, reason = "对齐 SQLite 与旧版 JSON 共用解析字段签名")]
pub fn parse_opencode_message_json(
    agent: &str,
    raw_json: &str,
    row_id: &str,
    row_session_id: &str,
    row_created: i64,
    session_dir: &str,
    parent_session_id: &str,
    session_title: &str,
    is_turn_start: bool,
) -> Option<UsageEvent> {
    let parsed: Value = serde_json::from_str(raw_json).ok()?;
    let rec = parsed.as_object()?;
    let role = rec.get("role").and_then(Value::as_str).unwrap_or("").trim();
    if !role.is_empty() && role != "assistant" {
        return None;
    }

    let tokens = rec.get("tokens").and_then(Value::as_object)?;
    let in_tok = first_i64(tokens, &["input"]).unwrap_or(0).max(0);
    let out_tok = first_i64(tokens, &["output"]).unwrap_or(0).max(0);
    let re_tok = first_i64(tokens, &["reasoning"]).unwrap_or(0).max(0);
    let (ch, cw) = match tokens.get("cache").and_then(Value::as_object) {
        Some(cache) => (
            first_i64(cache, &["read"]).unwrap_or(0).max(0),
            first_i64(cache, &["write"]).unwrap_or(0).max(0),
        ),
        None => (0, 0),
    };
    if in_tok == 0 && out_tok == 0 && re_tok == 0 && ch == 0 && cw == 0 {
        return None;
    }

    let model = first_str(rec, &["modelID"])
        .or_else(|| {
            rec.get("model")
                .and_then(Value::as_object)
                .and_then(|m| first_str(m, &["id"]))
        })
        .unwrap_or_else(|| String::from("unknown"));

    let response_model = first_str(rec, &["responseModelID", "response_model", "responseModel"])
        .as_deref()
        .and_then(sanitize_response_model);
    let thinking_level = first_str(rec, &["variant", "thinkingLevel", "reasoning_effort"])
        .or_else(|| {
            rec.get("model")
                .and_then(Value::as_object)
                .and_then(|m| first_str(m, &["variant", "thinkingLevel", "reasoning_effort"]))
        })
        .and_then(|s| sanitize_thinking_level(&s));

    let sid = first_str(rec, &["sessionID", "session_id"])
        .or_else(|| (!row_session_id.trim().is_empty()).then(|| row_session_id.trim().to_owned()))
        .unwrap_or_else(|| String::from("unknown"));

    let time_obj = rec.get("time").and_then(Value::as_object);
    let created_ms = time_obj
        .and_then(|t| parse_time_field_ms(t, "created"))
        .or_else(|| unix_smart_time_ms(row_created))
        .unwrap_or_else(now_timestamp_ms);
    let completed_ms = time_obj.and_then(|t| parse_time_field_ms(t, "completed"));
    let duration_ms = match completed_ms {
        Some(end) if end > created_ms => {
            let diff = end.saturating_sub(created_ms);
            if diff <= 3_600_000 { diff } else { 0 }
        }
        _ => 0,
    };

    let msg_id = first_str(rec, &["id"])
        .or_else(|| (!row_id.trim().is_empty()).then(|| row_id.trim().to_owned()))
        .unwrap_or_else(|| format!("{sid}:{created_ms}:{in_tok}+{out_tok}"));

    let path_obj = rec.get("path").and_then(Value::as_object);
    let path_cwd = path_obj
        .and_then(|p| first_str(p, &["cwd"]))
        .unwrap_or_default();
    let path_root = path_obj
        .and_then(|p| first_str(p, &["root"]))
        .unwrap_or_default();
    let mut cwd = first_non_empty(&[&path_cwd, session_dir, &path_root])
        .unwrap_or("")
        .to_owned();
    if cwd == "/" && !session_dir.trim().is_empty() {
        cwd = session_dir.trim().to_owned();
    }

    let reported_cost_usd = first_f64(rec, &["cost"]).and_then(positive_finite_f64);
    let clean_parent = if !parent_session_id.is_empty() && parent_session_id != sid {
        Some(parent_session_id.to_owned())
    } else {
        None
    };
    let clean_title = clean_session_title_candidate(session_title, 48);

    Some(UsageEvent {
        dedupe_key: format!("{agent}:{msg_id}"),
        machine_id: None,
        agent: agent.to_owned(),
        account_key: None,
        model: Some(model),
        response_model,
        thinking_level,
        session_id: Some(sid),
        parent_session_id: clean_parent,
        session_title: (!clean_title.is_empty()).then_some(clean_title),
        cwd: (!cwd.is_empty()).then_some(cwd),
        occurred_at_ms: created_ms,
        input_tokens: in_tok,
        output_tokens: out_tok,
        reasoning_tokens: re_tok,
        cache_write_tokens: cw,
        cache_write_1h_tokens: 0,
        cache_read_tokens: ch,
        reported_cost_usd,
        duration_ms,
        ttft_ms: 0,
        streaming_ms: 0,
        is_turn_start,
    })
}

/// 增量解析 OpenCode / Kilo / ZCode 兼容的 SQLite 数据库（水位为 `message.time_updated >= ?`）。
pub fn parse_opencode_schema_sqlite(
    db_path: &Path,
    agent: &str,
    watermark: i64,
) -> Result<(Vec<UsageEvent>, i64), ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "message") {
        return Ok((Vec::new(), watermark));
    }

    let has_session = sqlite_table_exists(&conn, "session");
    let mut parent_map = HashMap::with_capacity(64);
    if has_session && sqlite_column_exists(&conn, "session", "parent_id") {
        if let Ok(mut stmt) = conn.prepare(
            "SELECT id, COALESCE(parent_id, '') FROM session WHERE parent_id IS NOT NULL AND parent_id != ''",
        ) {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            }) {
                for (id, parent) in rows.flatten() {
                    if !id.is_empty() && !parent.is_empty() {
                        parent_map.insert(id, parent);
                    }
                }
            }
        }
    }

    let sql = if has_session {
        let dir_col = if sqlite_column_exists(&conn, "session", "directory") {
            "COALESCE(s.directory, '')"
        } else {
            "''"
        };
        let parent_col = if sqlite_column_exists(&conn, "session", "parent_id") {
            "COALESCE(s.parent_id, '')"
        } else {
            "''"
        };
        let title_col = if sqlite_column_exists(&conn, "session", "title") {
            "COALESCE(s.title, '')"
        } else {
            "''"
        };
        format!(
            "SELECT m.id, m.session_id, COALESCE(m.time_created, 0), COALESCE(m.time_updated, 0), COALESCE(m.data, ''), {dir_col}, {parent_col}, {title_col} \
             FROM message m LEFT JOIN session s ON s.id = m.session_id \
             WHERE COALESCE(m.time_updated, 0) >= ?1 ORDER BY COALESCE(m.time_updated, 0) ASC"
        )
    } else {
        String::from(
            "SELECT id, session_id, COALESCE(time_created, 0), COALESCE(time_updated, 0), COALESCE(data, ''), '', '', '' \
             FROM message WHERE COALESCE(time_updated, 0) >= ?1 ORDER BY COALESCE(time_updated, 0) ASC",
        )
    };

    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([watermark], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, i64>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, String>(5)?,
            row.get::<_, String>(6)?,
            row.get::<_, String>(7)?,
        ))
    })?;

    let mut events = Vec::new();
    let mut max_wm = watermark;
    let mut last_user_msg_by_session: HashMap<String, String> = HashMap::with_capacity(32);

    for row_res in rows {
        let (msg_id, sid, created, updated, data, dir, direct_parent, title) = row_res?;
        if updated > max_wm {
            max_wm = updated;
        }
        let parent_user_id = serde_json::from_str::<Value>(&data)
            .ok()
            .and_then(|v| v.as_object().and_then(|o| first_str(o, &["parentID", "parent_id"])))
            .unwrap_or_default();
        let is_turn_start = if !parent_user_id.is_empty() {
            let prev = last_user_msg_by_session.get(&sid);
            if prev.map(String::as_str) != Some(parent_user_id.as_str()) {
                last_user_msg_by_session.insert(sid.clone(), parent_user_id);
                true
            } else {
                false
            }
        } else {
            false
        };

        let resolved_parent = if !parent_map.is_empty() {
            let root = resolve_root_parent(&sid, &parent_map);
            if !root.is_empty() { root } else { direct_parent }
        } else {
            direct_parent
        };

        if let Some(ev) = parse_opencode_message_json(
            agent,
            &data,
            &msg_id,
            &sid,
            created,
            &dir,
            &resolved_parent,
            &title,
            is_turn_start,
        ) {
            events.push(ev);
        }
    }

    Ok((events, max_wm))
}

/// 解析旧版 OpenCode `storage/message/<sid>/<mid>.json` 文件。
pub fn parse_opencode_legacy_json_file(
    path: &Path,
    agent: &str,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let row_id = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let row_sid = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("");
    let mut out = Vec::new();
    if let Some(ev) = parse_opencode_message_json(agent, &raw, row_id, row_sid, 0, "", "", "", false)
    {
        out.push(ev);
    }
    Ok(out)
}

/// 提取 OpenCode / Kilo / ZCode SQLite 最近 7 天活跃会话的上下文窗口明细（兼容秒级与毫秒级 `time_updated`）。
pub fn parse_opencode_schema_context_breakdowns(
    db_path: &Path,
    agent: &str,
    now_ms: i64,
) -> Result<Vec<SessionContextBreakdown>, ProviderError> {
    let conn = open_readonly_sqlite(db_path)?;
    if !sqlite_table_exists(&conn, "session") || !sqlite_table_exists(&conn, "message") {
        return Ok(Vec::new());
    }

    let cutoff_ms = now_ms.saturating_sub(CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS);
    let cutoff_sec = cutoff_ms / 1_000;

    // OpenCode / ZCode 不同版本在 time_updated 中混用秒与毫秒，此处双阈值查询避免漏掉秒级活跃会话。
    let mut sess_stmt = conn.prepare(
        "SELECT id, COALESCE(time_updated, 0) FROM session \
         WHERE COALESCE(time_updated, 0) >= ?1 \
            OR (COALESCE(time_updated, 0) > 0 AND COALESCE(time_updated, 0) < 1000000000000 AND COALESCE(time_updated, 0) >= ?2) \
         ORDER BY COALESCE(time_updated, 0) DESC LIMIT 100",
    )?;
    let sessions: Vec<(String, i64)> = sess_stmt
        .query_map([cutoff_ms, cutoff_sec], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;

    let has_part = sqlite_table_exists(&conn, "part");
    let msg_order = if sqlite_column_exists(&conn, "message", "sequence") {
        "ORDER BY sequence ASC, id ASC"
    } else {
        "ORDER BY COALESCE(time_created, 0) ASC, id ASC"
    };
    let part_order = if has_part && sqlite_column_exists(&conn, "part", "sequence") {
        "ORDER BY sequence ASC, id ASC"
    } else {
        "ORDER BY COALESCE(time_created, 0) ASC, id ASC"
    };

    let msg_sql = format!(
        "SELECT id, COALESCE(data, ''), COALESCE(time_updated, 0) FROM message WHERE session_id = ?1 {msg_order}"
    );
    let part_sql = format!(
        "SELECT COALESCE(data, '') FROM part WHERE message_id = ?1 {part_order}"
    );

    let mut msg_stmt = conn.prepare(&msg_sql)?;
    let mut part_stmt = if has_part {
        Some(conn.prepare(&part_sql)?)
    } else {
        None
    };

    let mut out = Vec::new();
    for (sid, sess_updated) in sessions {
        let mut acc = ContextBucketAccumulator::default();
        let mut anchor = 0_i64;
        let mut latest_model = String::new();
        let mut latest_ts = unix_smart_time_ms(sess_updated).unwrap_or(now_ms);

        let msg_rows = msg_stmt.query_map([&sid], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
            ))
        })?;

        for msg_res in msg_rows {
            let (mid, mdata, m_upd) = msg_res?;
            if let Some(ts) = unix_smart_time_ms(m_upd) {
                latest_ts = latest_ts.max(ts);
            }
            let Ok(Value::Object(mobj)) = serde_json::from_str::<Value>(&mdata) else {
                continue;
            };
            drop(mdata);
            let role = mobj.get("role").and_then(Value::as_str).unwrap_or("").trim();
            if let Some(m) = first_str(&mobj, &["modelID"]) {
                latest_model = m;
            }
            if let Some(tokens) = mobj.get("tokens").and_then(Value::as_object) {
                let inp = first_i64(tokens, &["input"]).unwrap_or(0).max(0);
                let (cr, cw) = match tokens.get("cache").and_then(Value::as_object) {
                    Some(c) => (
                        first_i64(c, &["read"]).unwrap_or(0).max(0),
                        first_i64(c, &["write"]).unwrap_or(0).max(0),
                    ),
                    None => (0, 0),
                };
                let sum = inp.saturating_add(cr).saturating_add(cw);
                if sum > 0 {
                    anchor = sum;
                }
            }

            let sem_kind = mobj
                .get("semantics")
                .and_then(Value::as_object)
                .and_then(|s| first_str(s, &["kind"]))
                .unwrap_or_default();
            let sem_origin = mobj
                .get("semantics")
                .and_then(Value::as_object)
                .and_then(|s| first_str(s, &["origin"]))
                .unwrap_or_default();

            let mut part_texts = 0_i64;
            if let Some(ref mut ps) = part_stmt {
                let part_rows = ps.query_map([&mid], |row| row.get::<_, String>(0))?;
                for part_res in part_rows {
                    let pdata = part_res?;
                    let Ok(Value::Object(pobj)) = serde_json::from_str::<Value>(&pdata) else {
                        continue;
                    };
                    drop(pdata);
                    apply_opencode_part(&pobj, role, &sem_kind, &sem_origin, &mut acc, &mut part_texts);
                }
            }

            if sem_kind == "compact_summary" && part_texts > 0 {
                acc.reset_for_compaction(part_texts);
            } else if part_texts == 0 {
                if let Some(content) = mobj.get("content") {
                    let toks = estimate_any_tokens(content);
                    if role == "user" {
                        acc.user_messages = acc.user_messages.saturating_add(toks);
                    } else {
                        acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
                    }
                }
            }
        }

        let mut snap = SessionContextBreakdown {
            agent: agent.to_owned(),
            session_id: sid,
            model: (!latest_model.is_empty()).then_some(latest_model),
            context_used: 0,
            context_limit: 0,
            request_budget: 0,
            source: ContextBreakdownSource::Estimated,
            updated_at_ms: latest_ts,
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

fn apply_opencode_part(
    pobj: &Map<String, Value>,
    role: &str,
    sem_kind: &str,
    sem_origin: &str,
    acc: &mut ContextBucketAccumulator,
    part_texts: &mut i64,
) {
    let ptype = pobj
        .get("type")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let synthetic = pobj
        .get("synthetic")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    match ptype.as_str() {
        "compaction" => {
            let toks = pobj
                .get("text")
                .or_else(|| pobj.get("summary"))
                .map(estimate_any_tokens)
                .unwrap_or(0);
            acc.reset_for_compaction(toks);
        }
        "subtask" => {
            let toks = estimate_map_tokens(pobj);
            acc.subagent_notices = acc.subagent_notices.saturating_add(toks);
        }
        "reasoning" => {
            let toks = pobj
                .get("text")
                .or_else(|| pobj.get("reasoning"))
                .map(estimate_any_tokens)
                .unwrap_or(0);
            acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
        }
        "tool" => {
            let tname = first_str(pobj, &["tool", "name"]).unwrap_or_default();
            let mut toks = estimate_text_tokens(&tname);
            if let Some(st) = pobj.get("state") {
                toks = toks.saturating_add(estimate_any_tokens(st));
            }
            acc.add_tool_tokens(&tname, toks);
        }
        "file" => {
            let est = pobj
                .get("text")
                .or_else(|| pobj.get("content"))
                .map(estimate_any_tokens)
                .unwrap_or(0);
            let toks = if est > 0 { est } else { 200 };
            acc.user_messages = acc.user_messages.saturating_add(toks);
        }
        _ => {
            let txt = pobj.get("text").and_then(Value::as_str).unwrap_or("");
            let toks = estimate_text_tokens(txt);
            *part_texts = part_texts.saturating_add(toks);
            if sem_kind == "compact_summary" {
                return;
            }
            if sem_kind == "background_notification" {
                acc.subagent_notices = acc.subagent_notices.saturating_add(toks);
            } else if synthetic || matches!(sem_origin, "system" | "agent_runtime") {
                acc.system_overhead = acc.system_overhead.saturating_add(toks);
            } else if role == "user" {
                acc.add_user_text_tokens(txt);
            } else {
                acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{parse_opencode_schema_context_breakdowns, parse_opencode_schema_sqlite};

    #[test]
    fn opencode_sqlite_resolves_multihop_parents_and_seconds_timestamps(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("opencode.db");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, time_updated INTEGER);
             CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
             CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, time_created INTEGER, data TEXT);",
        )?;
        let now_sec = chrono::Utc::now().timestamp();
        conn.execute(
            "INSERT INTO session VALUES ('root', '', '/proj', '主任务', ?1)",
            [now_sec],
        )?;
        conn.execute(
            "INSERT INTO session VALUES ('child', 'root', '/proj', '子任务', ?1)",
            [now_sec],
        )?;
        conn.execute(
            "INSERT INTO session VALUES ('grand', 'child', '/proj', '孙任务', ?1)",
            [now_sec],
        )?;
        let msg_json = r#"{"id":"msg-1","role":"assistant","parentID":"user-1","modelID":"claude-sonnet-4-6","variant":"high","tokens":{"input":400,"output":120,"reasoning":50,"cache":{"read":1600,"write":200}},"cost":0.02}"#;
        conn.execute(
            "INSERT INTO message VALUES ('msg-1', 'grand', ?1, ?1, ?2)",
            rusqlite::params![now_sec, msg_json],
        )?;
        conn.execute(
            "INSERT INTO part VALUES ('p1', 'msg-1', ?1, '{\"type\":\"text\",\"text\":\"hello world\"}')",
            [now_sec],
        )?;

        let (events, wm) = parse_opencode_schema_sqlite(&db_path, "opencode", 0)?;
        assert_eq!(wm, now_sec);
        assert_eq!(events.len(), 1);
        let ev = events.first().ok_or("missing event")?;
        assert_eq!(ev.dedupe_key, "opencode:msg-1");
        assert_eq!(ev.parent_session_id.as_deref(), Some("root"));
        assert!(ev.is_turn_start);
        assert_eq!(ev.input_tokens, 400);
        assert_eq!(ev.cache_read_tokens, 1600);
        assert_eq!(ev.thinking_level.as_deref(), Some("high"));

        // 秒级 time_updated 必须能被上下文提取器识别，不被毫秒级截断过滤。
        let snaps = parse_opencode_schema_context_breakdowns(
            &db_path,
            "opencode",
            chrono::Utc::now().timestamp_millis(),
        )?;
        assert_eq!(snaps.len(), 1);
        assert_eq!(snaps.first().map(|s| s.context_used), Some(2200));
        Ok(())
    }
}
