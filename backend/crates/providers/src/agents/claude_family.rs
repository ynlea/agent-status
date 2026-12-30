//! `claude` / `codebuddy` / `workbuddy` / `zcode-jsonl` 家族增量用量扫描与上下文窗口提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{sanitize_thinking_level, ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    classify_anthropic_blocks, estimate_any_tokens, reconcile_context_breakdown,
    ContextBucketAccumulator, MAX_CONTEXT_SCAN_BYTES,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_f64, first_i64, first_str,
    open_readonly_sqlite, parse_time_field_ms, positive_finite_f64, read_jsonl_incremental,
    sanitize_response_model, sqlite_column_exists, sqlite_table_exists,
};
use crate::ProviderError;

/// 递归收集 Claude 家族项目目录下的全部 `.jsonl` 会话文件。
pub fn collect_claude_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        out.extend(collect_files_recursive(root, |p| {
            p.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("jsonl"))
        }));
    }
    out.sort();
    out.dedup();
    out
}

/// 增量解析单个 `claude` / `codebuddy` / `workbuddy` / `zcode-jsonl` 文件（同 `message.id` 流式分片去重、1h 缓存拆分与子代理路径重写）。
pub fn parse_claude_family_usage_file(
    path: &Path,
    agent: &str,
    from_offset: u64,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64), ProviderError> {
    let path_base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("session.jsonl")
        .to_owned();
    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown")
        .to_owned();
    let subagent_parent_from_path = extract_subagent_parent_from_path(path);

    let mut events = Vec::new();
    let mut seen_keys = HashSet::with_capacity(64);
    let mut expect_turn_start = false;
    let mut session_title = String::new();
    let mut last_effort = String::new();
    let capture_title = from_offset == 0;

    let (new_offset, file_size) =
        read_jsonl_incremental(path, from_offset, line_buf, |_off, line| {
            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(line) else {
                return;
            };
            let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
            let msg = rec.get("message").and_then(Value::as_object);
            let msg_role = msg
                .and_then(|m| m.get("role"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();

            if typ == "api-request" {
                if let Some(eff) = rec
                    .get("params")
                    .and_then(Value::as_object)
                    .and_then(|p| p.get("output_config"))
                    .and_then(Value::as_object)
                    .and_then(|oc| first_str(oc, &["effort"]))
                    .and_then(|s| sanitize_thinking_level(&s))
                {
                    last_effort = eff;
                }
                return;
            }

            if typ == "user" || msg_role == "user" {
                expect_turn_start = true;
                if capture_title
                    && session_title.is_empty()
                    && !rec.contains_key("toolUseResult")
                    && rec.get("isMeta").and_then(Value::as_bool) != Some(true)
                {
                    if let Some(content) = msg.and_then(|m| m.get("content")) {
                        let txt = extract_claude_user_text(content);
                        if !txt.is_empty() {
                            session_title = clean_session_title_candidate(&txt, 48);
                        }
                    }
                }
                return;
            }

            let usage = msg
                .and_then(|m| m.get("usage"))
                .and_then(Value::as_object)
                .or_else(|| rec.get("usage").and_then(Value::as_object));
            let Some(usage_obj) = usage else {
                return;
            };
            if typ != "assistant" && msg_role != "assistant" && msg.is_none() {
                return;
            }

            let (in_tok, out_tok, cw, cw1h, ch) = extract_claude_tokens(usage_obj);
            if in_tok == 0 && out_tok == 0 && cw == 0 && ch == 0 {
                return;
            }

            let msg_model = msg.and_then(|m| first_str(m, &["model"]));
            let rec_model = first_str(&rec, &["model"]);
            let model = msg_model
                .clone()
                .or(rec_model)
                .unwrap_or_else(|| String::from("unknown"));

            let explicit_resp = msg
                .and_then(|m| first_str(m, &["response_model", "responseModel"]))
                .or_else(|| {
                    first_str(
                        &rec,
                        &["response_model", "responseModel", "resolvedModel"],
                    )
                });
            let response_model = explicit_resp
                .as_deref()
                .and_then(sanitize_response_model)
                .or_else(|| {
                    if agent == "claude" {
                        msg_model.as_deref().and_then(sanitize_response_model)
                    } else {
                        None
                    }
                });

            let mut sid = first_str(&rec, &["sessionId", "session_id"])
                .unwrap_or_else(|| file_stem.clone());
            let mut parent_sid =
                first_str(&rec, &["parentSessionId", "parent_session_id"]).unwrap_or_default();

            // Claude 子代理日志行内通常写入父级 sessionId，必须根据 `.../subagents/agent-*.jsonl` 路径拆分父子标识。
            if let Some(ref parent_from_path) = subagent_parent_from_path {
                if parent_sid.is_empty() {
                    parent_sid = parent_from_path.clone();
                }
                if sid.is_empty() || sid == parent_sid {
                    sid = file_stem.clone();
                }
            }
            if parent_sid == sid {
                parent_sid.clear();
            }

            let raw_ts = first_str(&rec, &["timestamp"]).unwrap_or_default();
            let occurred_at_ms = parse_time_field_ms(&rec, "timestamp")
                .unwrap_or_else(now_timestamp_ms);
            let mid = msg
                .and_then(|m| first_str(m, &["id"]))
                .or_else(|| first_str(&rec, &["uuid"]))
                .unwrap_or_else(|| format!("{path_base}:{raw_ts}:{in_tok}:{out_tok}"));
            let dedupe_key = format!("{agent}:{mid}");
            if !seen_keys.insert(dedupe_key.clone()) {
                return;
            }

            let cwd = first_str(&rec, &["cwd"]);
            let reported_cost_usd = first_f64(&rec, &["costUSD", "cost_usd"])
                .or_else(|| msg.and_then(|m| first_f64(m, &["costUSD", "cost_usd"])))
                .and_then(positive_finite_f64);
            let duration_ms = first_i64(&rec, &["durationMs", "duration_ms"])
                .unwrap_or(0)
                .max(0);
            let thinking_level = first_str(&rec, &["effort", "reasoning_effort", "thinking_level"])
                .or_else(|| {
                    msg.and_then(|m| m.get("output_config"))
                        .and_then(Value::as_object)
                        .and_then(|oc| first_str(oc, &["effort"]))
                })
                .or_else(|| {
                    rec.get("params")
                        .and_then(Value::as_object)
                        .and_then(|p| p.get("output_config"))
                        .and_then(Value::as_object)
                        .and_then(|oc| first_str(oc, &["effort"]))
                })
                .and_then(|s| sanitize_thinking_level(&s))
                .or_else(|| sanitize_thinking_level(&last_effort));

            let is_turn_start = std::mem::take(&mut expect_turn_start);

            events.push(UsageEvent {
                dedupe_key,
                machine_id: None,
                agent: agent.to_owned(),
                account_key: None,
                model: Some(model),
                response_model,
                thinking_level,
                session_id: Some(sid),
                parent_session_id: (!parent_sid.is_empty()).then_some(parent_sid),
                session_title: (!session_title.is_empty()).then(|| session_title.clone()),
                cwd,
                occurred_at_ms,
                input_tokens: in_tok,
                output_tokens: out_tok,
                reasoning_tokens: 0,
                cache_write_tokens: cw,
                cache_write_1h_tokens: cw1h,
                cache_read_tokens: ch,
                reported_cost_usd,
                duration_ms,
                ttft_ms: 0,
                streaming_ms: 0,
                is_turn_start,
            });
        })?;

    Ok((events, new_offset, file_size))
}

fn extract_claude_tokens(usage: &Map<String, Value>) -> (i64, i64, i64, i64, i64) {
    let in_tok = first_i64(usage, &["input_tokens"]).unwrap_or(0).max(0);
    let out_tok = first_i64(usage, &["output_tokens"]).unwrap_or(0).max(0);
    let ch = first_i64(usage, &["cache_read_input_tokens"])
        .unwrap_or(0)
        .max(0);
    let mut cw = first_i64(usage, &["cache_creation_input_tokens"])
        .unwrap_or(0)
        .max(0);
    let mut cw1h = 0_i64;
    if let Some(cc) = usage.get("cache_creation").and_then(Value::as_object) {
        let cw5m = first_i64(cc, &["ephemeral_5m_input_tokens"])
            .unwrap_or(0)
            .max(0);
        cw1h = first_i64(cc, &["ephemeral_1h_input_tokens"])
            .unwrap_or(0)
            .max(0);
        if cw == 0 {
            cw = cw5m.saturating_add(cw1h);
        } else if cw1h > cw {
            cw = cw1h;
        }
    }
    (in_tok, out_tok, cw, cw1h, ch)
}

fn extract_subagent_parent_from_path(path: &Path) -> Option<String> {
    let parent = path.parent()?;
    let parent_name = parent.file_name()?.to_str()?;
    if !parent_name.eq_ignore_ascii_case("subagents") {
        return None;
    }
    let grand = parent.parent()?.file_name()?.to_str()?.trim();
    if grand.is_empty() || grand.eq_ignore_ascii_case("projects") {
        return None;
    }
    Some(grand.to_owned())
}

fn extract_claude_user_text(content: &Value) -> String {
    match content {
        Value::String(s) => s.trim().to_owned(),
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if let Some(s) = item.as_str() {
                    let t = s.trim();
                    if !t.is_empty() {
                        parts.push(t.to_owned());
                    }
                } else if let Some(obj) = item.as_object() {
                    let typ = obj.get("type").and_then(Value::as_str).unwrap_or("");
                    if matches!(typ, "" | "text" | "output_text" | "input_text") {
                        if let Some(txt) = obj.get("text").and_then(Value::as_str) {
                            let t = txt.trim();
                            if !t.is_empty() {
                                parts.push(t.to_owned());
                            }
                        }
                    }
                }
            }
            parts.join("\n")
        }
        _ => String::new(),
    }
}

/// 从单个 Claude 家族 JSONL 文件提取 11 桶上下文窗口明细（支持压缩重置、`workbuddy.db` 上限查询与同 ID 最后分片锚点）。
pub fn parse_claude_family_context_breakdown(
    path: &Path,
    agent: &str,
    line_buf: &mut String,
) -> Result<Option<SessionContextBreakdown>, ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    if meta.len() == 0 || meta.len() > MAX_CONTEXT_SCAN_BYTES {
        return Ok(None);
    }

    let file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let mut reader = BufReader::new(file);
    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown")
        .to_owned();
    let subagent_parent = extract_subagent_parent_from_path(path);

    let mut sid = file_stem.clone();
    let mut latest_model = String::new();
    let mut latest_ts = file_mtime_ms(&meta);
    let mut anchor = 0_i64;
    let mut last_usage_msg_id = String::new();
    let mut acc = ContextBucketAccumulator::default();
    let mut tool_names: HashMap<String, String> = HashMap::with_capacity(32);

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
            latest_ts = latest_ts.max(ts);
        }
        if let Some(s) = first_str(&rec, &["sessionId", "session_id"]) {
            if subagent_parent.as_deref() != Some(s.as_str()) {
                sid = s;
            }
        }

        let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let subtype = rec
            .get("subtype")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let msg = rec.get("message").and_then(Value::as_object);
        let role = msg
            .and_then(|m| m.get("role"))
            .and_then(Value::as_str)
            .unwrap_or(typ)
            .trim();

        let is_compact = (typ == "system" && subtype == "compact_boundary")
            || typ == "summary"
            || rec.get("isCompactSummary").and_then(Value::as_bool) == Some(true)
            || rec.get("isSummary").and_then(Value::as_bool) == Some(true)
            || rec.get("isCompacted").and_then(Value::as_bool) == Some(true);

        if is_compact {
            let sum_toks = rec
                .get("summary")
                .or_else(|| msg.and_then(|m| m.get("content")))
                .map(estimate_any_tokens)
                .unwrap_or(0);
            acc.reset_for_compaction(sum_toks);
            continue;
        }

        if typ == "attachment" {
            let att_type = first_str(&rec, &["attachmentType", "kind", "subtype"])
                .unwrap_or_default()
                .to_ascii_lowercase();
            let toks = rec
                .get("attachment")
                .or_else(|| rec.get("content"))
                .map(estimate_any_tokens)
                .unwrap_or(0);
            if att_type.contains("skill") {
                acc.skills = acc.skills.saturating_add(toks);
            } else if att_type.contains("mcp") {
                acc.mcp_tools = acc.mcp_tools.saturating_add(toks);
            } else if att_type.contains("rule") || att_type.contains("instruction") {
                acc.user_rules = acc.user_rules.saturating_add(toks);
            } else if att_type.contains("agent") {
                acc.subagent_notices = acc.subagent_notices.saturating_add(toks);
            } else {
                acc.system_overhead = acc.system_overhead.saturating_add(toks);
            }
            continue;
        }

        if rec.contains_key("teammateMessage") {
            if let Some(tm) = rec.get("teammateMessage") {
                acc.subagent_notices = acc
                    .subagent_notices
                    .saturating_add(estimate_any_tokens(tm));
            }
            continue;
        }

        if rec.get("isMeta").and_then(Value::as_bool) == Some(true) {
            if let Some(c) = msg.and_then(|m| m.get("content")) {
                acc.system_overhead = acc.system_overhead.saturating_add(estimate_any_tokens(c));
            }
            continue;
        }

        if let Some(m) = msg.and_then(|m| first_str(m, &["model"])) {
            latest_model = m;
        }
        if let Some(usage) = msg
            .and_then(|m| m.get("usage"))
            .and_then(Value::as_object)
            .or_else(|| rec.get("usage").and_then(Value::as_object))
        {
            let (in_tok, _out, cw, _cw1h, ch) = extract_claude_tokens(usage);
            let sum = in_tok.saturating_add(ch).saturating_add(cw);
            let cur_mid = msg.and_then(|m| first_str(m, &["id"])).unwrap_or_default();
            // 同一流式 message.id 的后续分片仅在真实用量增长时更新 anchor，防止尾部不完整分片回退锚点。
            if sum > 0 && (cur_mid.is_empty() || cur_mid != last_usage_msg_id || sum > anchor) {
                anchor = sum;
                if !cur_mid.is_empty() {
                    last_usage_msg_id = cur_mid;
                }
            }
        }

        if let Some(content) = msg
            .and_then(|m| m.get("content"))
            .or_else(|| rec.get("content"))
        {
            classify_anthropic_blocks(role, content, &mut tool_names, &mut acc);
        }
    }

    let context_limit = if agent == "workbuddy" {
        lookup_workbuddy_context_window(path, &sid).unwrap_or(0)
    } else {
        0
    };

    let mut snap = SessionContextBreakdown {
        agent: agent.to_owned(),
        session_id: sid,
        model: (!latest_model.is_empty()).then_some(latest_model),
        context_used: 0,
        context_limit,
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
    Ok(reconcile_context_breakdown(&mut snap, anchor, true).then_some(snap))
}

fn lookup_workbuddy_context_window(jsonl_path: &Path, sid: &str) -> Option<i64> {
    let mut cur = jsonl_path.parent()?;
    for _ in 0..4 {
        let candidate = cur.join("workbuddy.db");
        if candidate.is_file() {
            let conn = open_readonly_sqlite(&candidate).ok()?;
            if sqlite_table_exists(&conn, "sessions")
                && sqlite_column_exists(&conn, "sessions", "context_window")
            {
                let limit: i64 = conn
                    .query_row(
                        "SELECT COALESCE(context_window, 0) FROM sessions WHERE id = ?1 LIMIT 1",
                        [sid],
                        |row| row.get(0),
                    )
                    .ok()?;
                if limit > 0 {
                    return Some(limit);
                }
            }
            return None;
        }
        cur = cur.parent()?;
    }
    None
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{parse_claude_family_context_breakdown, parse_claude_family_usage_file};

    #[test]
    fn claude_dedupes_streaming_chunks_handles_1h_cache_and_subagent_path(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let sub_dir = dir
            .path()
            .join("projects")
            .join("proj-a")
            .join("parent-123")
            .join("subagents");
        fs::create_dir_all(&sub_dir)?;
        let path = sub_dir.join("agent-sub1.jsonl");
        let lines = concat!(
            "{\"type\":\"user\",\"sessionId\":\"parent-123\",\"timestamp\":\"2026-12-14T10:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"检查构建状态\"}}\n",
            "{\"type\":\"assistant\",\"sessionId\":\"parent-123\",\"timestamp\":\"2026-12-14T10:00:01Z\",\"message\":{\"id\":\"msg_same\",\"role\":\"assistant\",\"model\":\"claude-opus-4-6\",\"content\":\"chunk1\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n",
            "{\"type\":\"assistant\",\"sessionId\":\"parent-123\",\"timestamp\":\"2026-12-14T10:00:02Z\",\"effort\":\"xhigh\",\"message\":{\"id\":\"msg_same\",\"role\":\"assistant\",\"model\":\"claude-opus-4-6\",\"content\":\"chunk2\",\"usage\":{\"input_tokens\":600,\"output_tokens\":100,\"cache_read_input_tokens\":4400,\"cache_creation\":{\"ephemeral_5m_input_tokens\":700,\"ephemeral_1h_input_tokens\":300}}}}\n",
            "{\"type\":\"assistant\",\"sessionId\":\"parent-123\",\"timestamp\":\"2026-12-14T10:00:03Z\",\"message\":{\"id\":\"msg_same\",\"role\":\"assistant\",\"model\":\"claude-opus-4-6\",\"content\":\"dup\",\"usage\":{\"input_tokens\":600,\"output_tokens\":100}}}\n"
        );
        fs::write(&path, lines)?;

        let mut buf = String::new();
        let (events, _, _) = parse_claude_family_usage_file(&path, "claude", 0, &mut buf)?;
        assert_eq!(events.len(), 1);
        let ev = events.first().ok_or("missing claude event")?;
        assert_eq!(ev.dedupe_key, "claude:msg_same");
        assert_eq!(ev.session_id.as_deref(), Some("agent-sub1"));
        assert_eq!(ev.parent_session_id.as_deref(), Some("parent-123"));
        assert_eq!(ev.input_tokens, 600);
        assert_eq!(ev.cache_read_tokens, 4400);
        assert_eq!(ev.cache_write_tokens, 1000);
        assert_eq!(ev.cache_write_1h_tokens, 300);
        assert_eq!(ev.response_model.as_deref(), Some("claude-opus-4-6"));
        assert_eq!(ev.thinking_level.as_deref(), Some("xhigh"));

        let ctx = parse_claude_family_context_breakdown(&path, "claude", &mut buf)?
            .ok_or("missing context")?;
        assert_eq!(ctx.context_used, 6000);
        Ok(())
    }
}
