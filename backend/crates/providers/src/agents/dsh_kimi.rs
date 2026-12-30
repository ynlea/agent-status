//! DeepSeek Harness（DSH）与 Kimi（Kimi CLI / Kimi Code）用量扫描与上下文提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use core_types::usage::{ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    classify_anthropic_blocks, estimate_any_tokens, estimate_text_tokens, is_mcp_tool_name,
    reconcile_context_breakdown, ContextBucketAccumulator, MAX_CONTEXT_SCAN_BYTES,
};
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_i64, first_non_empty, first_str,
    normalize_disjoint_output, open_maybe_zstd, parse_time_field_ms, read_jsonl_incremental,
    DEFAULT_ZSTD_STREAM_MAX_BYTES,
};
use crate::ProviderError;

const KIMI_DEFAULT_MODEL: &str = "kimi-for-coding";
const MAX_STEP_DURATION_MS: i64 = 3_600_000;

/// 收集 DeepSeek Harness 会话日志（`session*.jsonl`、`session*.jsonl.zstd`、`session*.jsonl.zst`）。
pub fn collect_dsh_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        out.extend(collect_files_recursive(root, |p| {
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                return false;
            };
            let low = name.to_ascii_lowercase();
            low.starts_with("session")
                && (low.ends_with(".jsonl")
                    || low.ends_with(".jsonl.zstd")
                    || low.ends_with(".jsonl.zst"))
        }));
    }
    out.sort();
    out.dedup();
    out
}

/// 收集 Kimi CLI 与 Kimi Code 的 `wire.jsonl` 日志。
pub fn collect_kimi_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        out.extend(collect_files_recursive(root, |p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.eq_ignore_ascii_case("wire.jsonl"))
        }));
    }
    out.sort();
    out.dedup();
    out
}

/// 解析 DeepSeek Harness 日志（透明兼容多帧 Zstd 压缩与明文 JSONL）。
/// 按 `seedLength` 跳过分支继承的父会话前缀，按 `(turn, step)` 覆盖中间结算并保留重试后尝试。
pub fn parse_dsh_usage_file(
    path: &Path,
    line_buf: &mut String,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let mut reader = open_maybe_zstd(path, DEFAULT_ZSTD_STREAM_MAX_BYTES)?;

    let mut sid = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty() && *s != ".")
        .unwrap_or("unknown")
        .to_owned();
    let mut parent_sid: Option<String> = None;
    let mut session_title: Option<String> = None;
    let mut cwd = String::new();
    let mut seed_length: i64 = 0;
    let mut fallback_model = String::new();

    let mut last_slot: Option<(i64, i64, usize)> = None;
    let mut step_start_ms: HashMap<(i64, i64), i64> = HashMap::with_capacity(32);
    let mut turn_started: HashSet<i64> = HashSet::with_capacity(16);
    let mut pending_user_turn = false;
    let mut events: Vec<UsageEvent> = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(32);

    loop {
        line_buf.clear();
        let bytes_read = match reader.read_line(line_buf) {
            Ok(0) => break,
            Ok(n) => n,
            // 允许截断或损坏压缩流尾行前已解析出的有效事件落库。
            Err(_) => return Ok(events),
        };
        if bytes_read == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };

        let ev_type = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let data = rec.get("data").and_then(Value::as_object);

        match ev_type {
            "session" => {
                if let Some(s) = first_str(&rec, &["id"]) {
                    sid = s;
                }
                if let Some(p) = dsh_parent_session_id(&rec) {
                    if p != sid {
                        parent_sid = Some(p);
                    }
                }
                if let Some(c) = first_str(&rec, &["cwd"]) {
                    cwd = c;
                }
                if let Some(sl) = first_i64(&rec, &["seedLength"]) {
                    if sl > 0 {
                        seed_length = sl;
                    }
                }
            }
            "session/title" => {
                if let Some(t) = data.and_then(|d| first_str(d, &["title"])) {
                    session_title = Some(t);
                }
            }
            "request/header" => {
                if let Some(m) = data
                    .and_then(|d| d.get("header"))
                    .and_then(Value::as_object)
                    .and_then(|h| h.get("config"))
                    .and_then(Value::as_object)
                    .and_then(|cfg| first_str(cfg, &["model"]))
                {
                    fallback_model = m;
                }
            }
            "user/message" => {
                pending_user_turn = true;
            }
            "step/start" => {
                if let Some(d) = data {
                    if d.contains_key("turn") && d.contains_key("step") {
                        if let Some(ts) = first_i64(&rec, &["time"]).filter(|&t| t > 0) {
                            let turn = first_i64(d, &["turn"]).unwrap_or(0);
                            let step = first_i64(d, &["step"]).unwrap_or(0);
                            step_start_ms.insert((turn, step), ts);
                        }
                    }
                }
            }
            "llm/retry-started" => {
                if let Some(d) = data {
                    let rt = first_i64(d, &["turn"]).unwrap_or(0);
                    let rs = first_i64(d, &["step"]).unwrap_or(0);
                    if let Some(ts) = first_i64(&rec, &["time"]).filter(|&t| t > 0) {
                        step_start_ms.insert((rt, rs), ts);
                    }
                    // 重试开始后释放同槽位引用，防止后续 attempt 覆盖已计费的失败尝试。
                    if last_slot.is_some_and(|(lt, ls, _)| lt == rt && ls == rs) {
                        last_slot = None;
                    }
                }
            }
            "assistant/message" | "assistant/attempt" | "compaction/summary" => {
                // 分支继承的父会话前缀事件必须跳过，避免跨会话重复计费。
                if seed_length > 0
                    && rec.contains_key("seq")
                    && first_i64(&rec, &["seq"]).unwrap_or(0) < seed_length
                {
                    continue;
                }
                let Some(d) = data else {
                    continue;
                };
                let Some(usage) = dsh_usage_for_event(d, ev_type) else {
                    continue;
                };
                let in_tok = first_i64(usage, &["inputTokens"]).unwrap_or(0).max(0);
                let raw_out = first_i64(usage, &["outputTokens"]).unwrap_or(0).max(0);
                let raw_re = first_i64(usage, &["reasoningTokens"]).unwrap_or(0).max(0);
                let ch = first_i64(usage, &["cacheReadTokens"]).unwrap_or(0).max(0);
                let cw = first_i64(usage, &["cacheWriteTokens"]).unwrap_or(0).max(0);
                // DSH 中 reasoningTokens 是 outputTokens 的子集，拆为非重叠桶防止双计。
                let (out_tok, re_tok) = normalize_disjoint_output(raw_out, raw_re, true);
                if in_tok == 0 && out_tok == 0 && re_tok == 0 && ch == 0 && cw == 0 {
                    continue;
                }
                let Some(ts_ms) = first_i64(&rec, &["time"]).filter(|&t| t > 0) else {
                    continue;
                };

                let msg = d.get("message").and_then(Value::as_object);
                let source = msg.and_then(|m| m.get("source")).and_then(Value::as_object);
                let served = dsh_served_model(source);
                let model = first_non_empty(&[&served, &fallback_model, "unknown"])
                    .unwrap_or("unknown")
                    .to_owned();

                let is_summary = ev_type == "compaction/summary";
                let is_attempt = ev_type == "assistant/attempt";
                let kind_prefix = if is_summary {
                    "summary:"
                } else if is_attempt {
                    "attempt:"
                } else {
                    ""
                };
                let ident = dsh_event_identity(&rec, d, msg, &sid, is_summary, is_attempt, ts_ms);
                let dedupe_key = format!(
                    "dsh:{kind_prefix}{ident}:{ts_ms}:{model}:{in_tok}:{out_tok}:{ch}:{cw}:{re_tok}"
                );
                if !seen.insert(dedupe_key.clone()) {
                    continue;
                }

                let has_turn = d.contains_key("turn");
                let has_step = d.contains_key("step");
                let turn_val = first_i64(d, &["turn"]).unwrap_or(0);
                let step_val = first_i64(d, &["step"]).unwrap_or(0);

                let start_ms = if has_turn && has_step {
                    step_start_ms.get(&(turn_val, step_val)).copied().unwrap_or(0)
                } else {
                    0
                };
                let mut dur_ms = 0_i64;
                if start_ms > 0 && ts_ms > start_ms {
                    let diff = ts_ms.saturating_sub(start_ms);
                    if diff <= MAX_STEP_DURATION_MS {
                        dur_ms = diff;
                    }
                }

                let mut ttft_ms = 0_i64;
                let mut stream_ms = 0_i64;
                let first_chunk_ms = dsh_first_stream_time_ms(d);
                if first_chunk_ms > 0 {
                    if start_ms > 0 && first_chunk_ms >= start_ms {
                        let diff = first_chunk_ms.saturating_sub(start_ms);
                        if diff <= MAX_STEP_DURATION_MS {
                            ttft_ms = diff;
                        }
                    }
                    if ts_ms > first_chunk_ms {
                        let diff = ts_ms.saturating_sub(first_chunk_ms);
                        if diff <= MAX_STEP_DURATION_MS {
                            stream_ms = diff;
                        }
                    }
                }

                let mut is_turn_start = false;
                if !is_summary && !is_attempt {
                    if has_turn {
                        if turn_started.insert(turn_val) {
                            is_turn_start = true;
                        }
                    } else if pending_user_turn {
                        is_turn_start = true;
                        pending_user_turn = false;
                    }
                }

                let ev = UsageEvent {
                    dedupe_key,
                    machine_id: None,
                    agent: String::from("dsh"),
                    account_key: None,
                    model: Some(model),
                    response_model: None,
                    thinking_level: None,
                    session_id: (!sid.is_empty()).then(|| sid.clone()),
                    parent_session_id: parent_sid.clone(),
                    session_title: session_title.clone(),
                    cwd: (!cwd.is_empty()).then(|| cwd.clone()),
                    occurred_at_ms: ts_ms,
                    input_tokens: in_tok,
                    output_tokens: out_tok,
                    reasoning_tokens: re_tok,
                    cache_write_tokens: cw,
                    cache_write_1h_tokens: 0,
                    cache_read_tokens: ch,
                    reported_cost_usd: None,
                    duration_ms: dur_ms,
                    ttft_ms,
                    streaming_ms: stream_ms,
                    is_turn_start,
                };

                if is_summary {
                    events.push(ev);
                } else if has_turn && has_step {
                    if let Some((lt, ls, slot_idx)) = last_slot {
                        if lt == turn_val && ls == step_val {
                            if let Some(slot) = events.get_mut(slot_idx) {
                                // 同 (turn, step) 终态覆盖中间快照时保留轮次起点标记，避免轮次计数丢失。
                                let mut settled = ev;
                                if !is_attempt {
                                    settled.is_turn_start =
                                        settled.is_turn_start || slot.is_turn_start;
                                }
                                *slot = settled;
                                continue;
                            }
                        }
                    }
                    let idx = events.len();
                    events.push(ev);
                    last_slot = Some((turn_val, step_val, idx));
                } else {
                    events.push(ev);
                    last_slot = None;
                }
            }
            _ => {}
        }
    }

    if let Some(ref title) = session_title {
        for ev in &mut events {
            if ev.session_title.is_none() {
                ev.session_title = Some(title.clone());
            }
        }
    }

    Ok(events)
}

pub(crate) fn dsh_parent_session_id(rec: &Map<String, Value>) -> Option<String> {
    if let Some(s) = first_str(
        rec,
        &["parentSession", "parentSessionId", "parent_session_id"],
    ) {
        return Some(s);
    }
    rec.get("parentSession")
        .and_then(Value::as_object)
        .and_then(|obj| first_str(obj, &["id", "sessionId", "session_id"]))
}

fn dsh_first_stream_time_ms(data: &Map<String, Value>) -> i64 {
    let Some(raw_stream) = data.get("stream").and_then(Value::as_array) else {
        return 0;
    };
    let mut earliest = 0_i64;
    for item in raw_stream {
        let Some(m) = item.as_object() else {
            continue;
        };
        let ts = first_i64(m, &["time0", "time"]).unwrap_or(0);
        if ts <= 0 {
            continue;
        }
        if earliest == 0 || ts < earliest {
            earliest = ts;
        }
    }
    earliest
}

fn dsh_usage_for_event<'a>(
    data: &'a Map<String, Value>,
    ev_type: &str,
) -> Option<&'a Map<String, Value>> {
    match ev_type {
        "assistant/message" => data
            .get("usage")
            .and_then(Value::as_object)
            .or_else(|| dsh_last_stream_usage(data)),
        "assistant/attempt" => dsh_last_stream_usage(data),
        "compaction/summary" => data.get("usage").and_then(Value::as_object),
        _ => None,
    }
}

fn dsh_last_stream_usage(data: &Map<String, Value>) -> Option<&Map<String, Value>> {
    let stream = data.get("stream").and_then(Value::as_array)?;
    for item in stream.iter().rev() {
        let Some(rec) = item.as_object() else {
            continue;
        };
        if rec.get("type").and_then(Value::as_str).map(str::trim) != Some("chunk") {
            continue;
        }
        let Some(chunk) = rec.get("chunk").and_then(Value::as_object) else {
            continue;
        };
        if chunk.get("type").and_then(Value::as_str).map(str::trim) == Some("usage") {
            if let Some(u) = chunk.get("usage").and_then(Value::as_object) {
                return Some(u);
            }
        }
    }
    None
}

fn dsh_served_model(source: Option<&Map<String, Value>>) -> String {
    let Some(src) = source else {
        return String::new();
    };
    if let Some(m) = src
        .get("replayState")
        .and_then(Value::as_object)
        .and_then(|rs| rs.get("response"))
        .and_then(Value::as_object)
        .and_then(|resp| first_str(resp, &["responseModel", "model"]))
    {
        return m;
    }
    first_str(src, &["model"]).unwrap_or_default()
}

fn dsh_event_identity(
    rec: &Map<String, Value>,
    data: &Map<String, Value>,
    msg: Option<&Map<String, Value>>,
    sid: &str,
    is_summary: bool,
    is_attempt: bool,
    ts_ms: i64,
) -> String {
    if is_attempt {
        if let Some(id) = first_str(data, &["attemptId", "retryId"]) {
            return format!("attempt-id:{id}");
        }
        if rec.contains_key("seq") {
            let seq = first_i64(rec, &["seq"]).unwrap_or(0);
            return format!("attempt-session:{sid}:seq:{seq}");
        }
        return format!("attempt-session:{sid}:{ts_ms}");
    }
    if let Some(id) = msg.and_then(|m| first_str(m, &["id"])) {
        return format!("msg:{id}");
    }
    if is_summary {
        if let Some(id) = first_str(data, &["compactionId"]) {
            return format!("cmp:{id}");
        }
    }
    if rec.contains_key("seq") {
        let seq = first_i64(rec, &["seq"]).unwrap_or(0);
        return format!("seq:{seq}");
    }
    format!("sid:{sid}")
}

/// 从 DeepSeek Harness 会话日志（支持 Zstd 与明文）提取上下文窗口构成快照。
pub fn parse_dsh_context_breakdown(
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
    let max_bytes = DEFAULT_ZSTD_STREAM_MAX_BYTES;
    let mut reader = open_maybe_zstd(path, max_bytes)?;

    let mut sid = path
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("unknown")
        .to_owned();
    let mut acc = ContextBucketAccumulator::default();
    let mut tool_names: HashMap<String, String> = HashMap::with_capacity(16);
    let mut anchor = 0_i64;
    let mut ctx_limit = 0_i64;
    let mut last_header_mcp_tools = 0_i64;
    let mut model = String::new();
    let mut last_at_ms = 0_i64;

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
        if let Some(ts_ms) = first_i64(&rec, &["time"]).filter(|&t| t > 0) {
            last_at_ms = last_at_ms.max(ts_ms);
        }

        let ev_type = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let data = rec.get("data").and_then(Value::as_object);

        match ev_type {
            "session" => {
                if let Some(s) = first_str(&rec, &["id"]) {
                    sid = s;
                }
            }
            "request/context" => {
                if let Some(d) = data {
                    if let Some(cw) = first_i64(d, &["contextWindow"]).filter(|&v| v > 0) {
                        ctx_limit = cw;
                    }
                    if let Some(m) = first_str(d, &["model"]) {
                        model = m;
                    }
                }
            }
            "request/header" => {
                if let Some(hdr) = data
                    .and_then(|d| d.get("header"))
                    .and_then(Value::as_object)
                {
                    if let Some(m) = hdr
                        .get("config")
                        .and_then(Value::as_object)
                        .and_then(|cfg| first_str(cfg, &["model"]))
                    {
                        model = m;
                    }
                    if let Some(sys) = first_str(hdr, &["system"]) {
                        acc.system_prompt = estimate_text_tokens(&sys);
                    }
                    if let Some(tools_raw) = hdr.get("tools").and_then(Value::as_array) {
                        let mut sys_t = 0_i64;
                        let mut mcp_t = 0_i64;
                        for t in tools_raw {
                            if let Some(tm) = t.as_object() {
                                let tok = estimate_any_tokens(t);
                                let tname = first_str(tm, &["name"])
                                    .or_else(|| {
                                        tm.get("function")
                                            .and_then(Value::as_object)
                                            .and_then(|f| first_str(f, &["name"]))
                                    })
                                    .unwrap_or_default();
                                if is_mcp_tool_name(&tname) {
                                    mcp_t = mcp_t.saturating_add(tok);
                                } else {
                                    sys_t = sys_t.saturating_add(tok);
                                }
                            } else if let Some(s) = t.as_str() {
                                // 仅含名称列表时按每工具 120 词元保守估算，后续会被实报输入校准。
                                if is_mcp_tool_name(s) {
                                    mcp_t = mcp_t.saturating_add(120);
                                } else {
                                    sys_t = sys_t.saturating_add(120);
                                }
                            }
                        }
                        if sys_t > 0 {
                            acc.system_tools = sys_t;
                        }
                        // 仅替换上一轮 header 的 MCP 定义估算，保留已累计的 MCP 工具调用结果。
                        acc.mcp_tools = acc
                            .mcp_tools
                            .saturating_sub(last_header_mcp_tools)
                            .max(0)
                            .saturating_add(mcp_t);
                        last_header_mcp_tools = mcp_t;
                    }
                }
            }
            "system/message" => {
                if let Some(content) = data
                    .and_then(|d| d.get("message"))
                    .and_then(Value::as_object)
                    .and_then(|m| m.get("content"))
                {
                    let tok = estimate_any_tokens(content);
                    if tok > 0 {
                        acc.system_prompt = tok;
                    }
                }
            }
            "user/message" => {
                if let Some(content) = data.and_then(|d| d.get("content")) {
                    classify_anthropic_blocks("user", content, &mut tool_names, &mut acc);
                }
            }
            "assistant/message" => {
                if let Some(d) = data {
                    if let Some(msg) = d.get("message").and_then(Value::as_object) {
                        let served = dsh_served_model(msg.get("source").and_then(Value::as_object));
                        if !served.is_empty() {
                            model = served;
                        }
                        if let Some(content) = msg.get("content") {
                            classify_anthropic_blocks(
                                "assistant",
                                content,
                                &mut tool_names,
                                &mut acc,
                            );
                        }
                    }
                    if let Some(u) = dsh_usage_for_event(d, ev_type) {
                        let in_tok = first_i64(u, &["inputTokens"]).unwrap_or(0).max(0);
                        let cr = first_i64(u, &["cacheReadTokens"]).unwrap_or(0).max(0);
                        let cw = first_i64(u, &["cacheWriteTokens"]).unwrap_or(0).max(0);
                        let sum = in_tok.saturating_add(cr).saturating_add(cw);
                        if sum > 0 {
                            anchor = sum;
                        }
                    }
                }
            }
            "tool/call" => {
                if let Some(d) = data {
                    let cid = first_str(d, &["callId", "id"]).unwrap_or_default();
                    let name = first_str(d, &["name"]).unwrap_or_default();
                    if !cid.is_empty() && !name.is_empty() {
                        tool_names.insert(cid, name);
                    }
                }
            }
            "tool/result" => {
                if let Some(msg) = data
                    .and_then(|d| d.get("message"))
                    .and_then(Value::as_object)
                {
                    let cid = first_str(msg, &["toolCallId"]).unwrap_or_default();
                    let name = tool_names.get(&cid).map(String::as_str).unwrap_or("");
                    let tok = msg.get("content").map_or(0, estimate_any_tokens);
                    acc.add_tool_tokens(name, tok);
                }
            }
            "compaction/summary" => {
                if let Some(d) = data {
                    let tok = d
                        .get("summary")
                        .map_or(0, estimate_any_tokens)
                        .saturating_add(d.get("content").map_or(0, estimate_any_tokens));
                    acc.reset_for_compaction(tok);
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
        agent: String::from("dsh"),
        session_id: sid,
        model: (!model.is_empty()).then_some(model),
        context_used: 0,
        context_limit: ctx_limit,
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

fn is_kimi_code_wire_path(path: &Path) -> bool {
    path.parent()
        .and_then(Path::parent)
        .and_then(Path::file_name)
        .and_then(|n| n.to_str())
        .is_some_and(|n| n.eq_ignore_ascii_case("agents"))
}

fn kimi_session_id_from_path(path: &Path) -> String {
    if is_kimi_code_wire_path(path) {
        // .../sessions/<slug>/<sid>/agents/<agent>/wire.jsonl
        path.parent()
            .and_then(Path::parent)
            .and_then(Path::parent)
            .and_then(Path::file_name)
            .and_then(|n| n.to_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("unknown")
            .to_owned()
    } else {
        // .../sessions/<group>/<sid>/wire.jsonl
        path.parent()
            .and_then(Path::file_name)
            .and_then(|n| n.to_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("unknown")
            .to_owned()
    }
}

/// 归一化 Kimi 模型名（去掉 `kimi-code/` 前缀并过滤 `__placeholder__` 占位符）。
fn normalize_kimi_model(raw: &str) -> String {
    let trimmed = raw.trim();
    let stripped = trimmed
        .strip_prefix("kimi-code/")
        .unwrap_or(trimmed)
        .trim();
    if stripped.len() >= 4 && stripped.starts_with("__") && stripped.ends_with("__") {
        return String::new();
    }
    stripped.to_owned()
}

fn kimi_config_model_fallback(wire_path: &Path) -> String {
    // .../sessions/<group>/<sid>/wire.jsonl -> <root>/config.json
    let Some(root) = wire_path
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .and_then(Path::parent)
    else {
        return String::from(KIMI_DEFAULT_MODEL);
    };
    let Ok(raw) = fs::read_to_string(root.join("config.json")) else {
        return String::from(KIMI_DEFAULT_MODEL);
    };
    if let Ok(Value::Object(cfg)) = serde_json::from_str::<Value>(&raw) {
        if let Some(m) = first_str(&cfg, &["model"]) {
            let norm = normalize_kimi_model(&m);
            if !norm.is_empty() {
                return norm;
            }
        }
    }
    String::from(KIMI_DEFAULT_MODEL)
}

fn kimi_code_workspace_cwd(wire_path: &Path) -> String {
    if !is_kimi_code_wire_path(wire_path) {
        return String::new();
    }
    // .../sessions/<slug>/<sid>/agents/<agent>/wire.jsonl
    let Some(sess_dir) = wire_path
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
    else {
        return String::new();
    };
    let Some(slug_dir) = sess_dir.parent() else {
        return String::new();
    };
    let Some(sessions_dir) = slug_dir.parent() else {
        return String::new();
    };
    let Some(root) = sessions_dir.parent() else {
        return String::new();
    };
    let slug = slug_dir
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("");
    let sid = sess_dir
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("");

    if let Ok(raw) = fs::read_to_string(root.join("workspaces.json")) {
        if let Ok(Value::Object(doc)) = serde_json::from_str::<Value>(&raw) {
            if let Some(r) = doc
                .get("workspaces")
                .and_then(Value::as_object)
                .and_then(|ws| ws.get(slug))
                .and_then(Value::as_object)
                .and_then(|entry| first_str(entry, &["root"]))
            {
                return r;
            }
        }
    }

    if let Ok(file) = File::open(root.join("session_index.jsonl")) {
        let mut reader = BufReader::new(file);
        let mut buf = String::new();
        loop {
            buf.clear();
            let Ok(n) = reader.read_line(&mut buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            let trimmed = buf.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            let matched_id = first_str(&rec, &["sessionId"]).is_some_and(|s| s == sid);
            let matched_dir = first_str(&rec, &["sessionDir"]).is_some_and(|d| {
                Path::new(&d)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|base| base == sid)
            });
            if matched_id || matched_dir {
                if let Some(wd) = first_str(&rec, &["workDir"]) {
                    return wd;
                }
            }
        }
    }

    String::new()
}

/// 按字节偏移增量解析 Kimi CLI 与 Kimi Code 的 `wire.jsonl`。
pub fn parse_kimi_usage_file(
    path: &Path,
    from_offset: u64,
    last_model: &str,
    last_cwd: &str,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64, String, String), ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = meta.len();
    let fallback_at_ms = file_mtime_ms(&meta);

    let (start_offset, mut cur_model) = if from_offset > file_size {
        (0, String::new())
    } else {
        (from_offset, last_model.to_owned())
    };
    if cur_model.is_empty() && !is_kimi_code_wire_path(path) {
        cur_model = kimi_config_model_fallback(path);
    }

    let cur_cwd = if last_cwd.trim().is_empty() {
        kimi_code_workspace_cwd(path)
    } else {
        last_cwd.trim().to_owned()
    };

    let sid = kimi_session_id_from_path(path);
    let mut events = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(32);

    let (new_offset, read_size) =
        read_jsonl_incremental(path, start_offset, line_buf, |line_start, trimmed| {
            if let Some(ev) = parse_kimi_wire_line(
                trimmed,
                &sid,
                &mut cur_model,
                &cur_cwd,
                line_start,
                fallback_at_ms,
            ) {
                if seen.insert(ev.dedupe_key.clone()) {
                    events.push(ev);
                }
            }
        })?;

    Ok((events, new_offset, read_size, cur_model, cur_cwd))
}

fn parse_kimi_wire_line(
    line: &str,
    sid: &str,
    last_model: &mut String,
    cwd: &str,
    line_start: u64,
    fallback_at_ms: i64,
) -> Option<UsageEvent> {
    let parsed: Value = serde_json::from_str(line).ok()?;
    let rec = parsed.as_object()?;

    let mut tu: Option<&Map<String, Value>> = None;
    let mut model = String::new();
    let mut msg_id = String::new();

    // 格式一：legacy kimi-cli（外层 message.type == "StatusUpdate" / "usage.record"）。
    if let Some(msg) = rec.get("message").and_then(Value::as_object) {
        let mt = msg.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let payload = msg.get("payload").and_then(Value::as_object);
        match mt {
            "StatusUpdate" => {
                if let Some(p) = payload {
                    tu = p.get("token_usage").and_then(Value::as_object);
                    msg_id = first_str(p, &["message_id"]).unwrap_or_default();
                    if let Some(m) = first_str(p, &["model"]) {
                        model = normalize_kimi_model(&m);
                    }
                }
            }
            "usage.record" => {
                if let Some(p) = payload {
                    tu = p
                        .get("usage")
                        .and_then(Value::as_object)
                        .or_else(|| p.get("token_usage").and_then(Value::as_object))
                        .or(Some(p));
                    msg_id = first_str(p, &["message_id", "id"]).unwrap_or_default();
                    if let Some(m) = first_str(p, &["model"]) {
                        model = normalize_kimi_model(&m);
                    }
                }
            }
            _ => {}
        }
    }

    // 格式二：Kimi Code 顶层 type == "usage.record"。
    if tu.is_none()
        && rec.get("type").and_then(Value::as_str).map(str::trim) == Some("usage.record")
    {
        let data = rec.get("data").and_then(Value::as_object).unwrap_or(rec);
        tu = data
            .get("usage")
            .and_then(Value::as_object)
            .or_else(|| data.get("token_usage").and_then(Value::as_object))
            .or_else(|| data.get("tokenUsage").and_then(Value::as_object))
            .or(Some(data));
        msg_id = first_str(data, &["id", "messageId"])
            .or_else(|| first_str(rec, &["id"]))
            .unwrap_or_default();
        if let Some(m) = first_str(data, &["model"]).or_else(|| first_str(rec, &["model"])) {
            model = normalize_kimi_model(&m);
        }
    }

    let usage = tu?;
    let in_tok = first_i64(usage, &["input_other", "inputOther"])
        .unwrap_or(0)
        .max(0);
    let out_tok = first_i64(usage, &["output", "outputTokens"])
        .unwrap_or(0)
        .max(0);
    let cr = first_i64(usage, &["input_cache_read", "inputCacheRead"])
        .unwrap_or(0)
        .max(0);
    let cw = first_i64(usage, &["input_cache_creation", "inputCacheCreation"])
        .unwrap_or(0)
        .max(0);
    if in_tok == 0 && out_tok == 0 && cr == 0 && cw == 0 {
        return None;
    }

    let resolved_model = if !model.is_empty() {
        *last_model = model.clone();
        model
    } else {
        first_non_empty(&[last_model.as_str(), KIMI_DEFAULT_MODEL])
            .unwrap_or(KIMI_DEFAULT_MODEL)
            .to_owned()
    };

    let occurred_at_ms = parse_time_field_ms(rec, "timestamp")
        .or_else(|| parse_time_field_ms(rec, "time"))
        .unwrap_or(fallback_at_ms);

    let ident = if msg_id.is_empty() {
        format!("off:{line_start}")
    } else {
        msg_id
    };

    Some(UsageEvent {
        dedupe_key: format!("kimi:{sid}:{ident}:{occurred_at_ms}"),
        machine_id: None,
        agent: String::from("kimi"),
        account_key: None,
        model: Some(resolved_model),
        response_model: None,
        thinking_level: None,
        session_id: (!sid.is_empty()).then(|| sid.to_owned()),
        parent_session_id: None,
        session_title: None,
        cwd: (!cwd.trim().is_empty()).then(|| cwd.trim().to_owned()),
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out_tok,
        reasoning_tokens: 0,
        cache_write_tokens: cw,
        cache_write_1h_tokens: 0,
        cache_read_tokens: cr,
        reported_cost_usd: None,
        duration_ms: 0,
        ttft_ms: 0,
        streaming_ms: 0,
        is_turn_start: false,
    })
}

fn extract_plain_text(val: Option<&Value>) -> String {
    let Some(v) = val else {
        return String::new();
    };
    match v {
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

/// 解析 Kimi CLI（`context.jsonl` + `wire.jsonl`）与 Kimi Code（`wire.jsonl`）上下文窗口构成快照。
pub fn parse_kimi_context_breakdown(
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

    let sid = kimi_session_id_from_path(path);
    let mut acc = ContextBucketAccumulator::default();
    let mut tool_names: HashMap<String, String> = HashMap::with_capacity(16);
    let mut anchor = 0_i64;
    let mut model = String::new();
    let mut last_at_ms = 0_i64;
    let mut has_context_file = false;

    // 旧版 kimi-cli 同目录若存在 context.jsonl，先从中读取系统提示词与完整对话正文。
    if !is_kimi_code_wire_path(path) {
        if let Some(parent) = path.parent() {
            let ctx_path = parent.join("context.jsonl");
            if let Ok(cmeta) = fs::metadata(&ctx_path) {
                if cmeta.is_file() && cmeta.len() > 0 && cmeta.len() <= MAX_CONTEXT_SCAN_BYTES {
                    if let Ok(cf) = File::open(&ctx_path) {
                        has_context_file = true;
                        let mut cr = BufReader::new(cf);
                        loop {
                            line_buf.clear();
                            let Ok(n) = cr.read_line(line_buf) else {
                                break;
                            };
                            if n == 0 {
                                break;
                            }
                            let trimmed = line_buf.trim();
                            if trimmed.is_empty() {
                                continue;
                            }
                            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed)
                            else {
                                continue;
                            };
                            let role = rec
                                .get("role")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim();
                            match role {
                                "_system_prompt" => {
                                    if let Some(c) = rec.get("content") {
                                        acc.system_prompt = estimate_any_tokens(c);
                                    }
                                }
                                "_usage" => {
                                    if let Some(tc) =
                                        first_i64(&rec, &["token_count"]).filter(|&v| v > 0)
                                    {
                                        anchor = tc;
                                    }
                                }
                                "user" => {
                                    let txt = extract_plain_text(rec.get("content"));
                                    if txt.contains("Previous context has been compacted") {
                                        let tok = rec
                                            .get("content")
                                            .map_or(0, estimate_any_tokens);
                                        acc.reset_for_compaction(tok);
                                    } else if let Some(c) = rec.get("content") {
                                        classify_anthropic_blocks(
                                            "user",
                                            c,
                                            &mut tool_names,
                                            &mut acc,
                                        );
                                    }
                                }
                                "assistant" => {
                                    if let Some(c) = rec.get("content") {
                                        classify_anthropic_blocks(
                                            "assistant",
                                            c,
                                            &mut tool_names,
                                            &mut acc,
                                        );
                                    }
                                    if let Some(tcs) =
                                        rec.get("tool_calls").and_then(Value::as_array)
                                    {
                                        for item in tcs {
                                            if let Some(tc) = item.as_object() {
                                                let func =
                                                    tc.get("function").and_then(Value::as_object);
                                                let id = first_str(tc, &["id"]).unwrap_or_default();
                                                let name = func
                                                    .and_then(|f| first_str(f, &["name"]))
                                                    .or_else(|| first_str(tc, &["name"]))
                                                    .unwrap_or_default();
                                                if !id.is_empty() && !name.is_empty() {
                                                    tool_names.insert(id, name.clone());
                                                }
                                                let args_tok = func
                                                    .and_then(|f| f.get("arguments"))
                                                    .map_or(0, estimate_any_tokens);
                                                acc.add_tool_tokens(
                                                    &name,
                                                    estimate_text_tokens(&name)
                                                        .saturating_add(args_tok),
                                                );
                                            }
                                        }
                                    }
                                }
                                "tool" => {
                                    let cid = first_str(&rec, &["tool_call_id"]).unwrap_or_default();
                                    let name = first_str(&rec, &["name"])
                                        .or_else(|| tool_names.get(&cid).cloned())
                                        .unwrap_or_default();
                                    let tok = rec
                                        .get("content")
                                        .map_or(0, estimate_any_tokens);
                                    acc.add_tool_tokens(&name, tok);
                                }
                                _ => {}
                            }
                        }
                    }
                }
            }
        }
    }

    // 读取 wire.jsonl（提取实报用量锚点；Kimi Code 同时解析消息与工具循环事件）。
    let wf = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let mut wr = BufReader::new(wf);
    loop {
        line_buf.clear();
        let n = wr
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
        if let Some(ts) = parse_time_field_ms(&rec, "timestamp")
            .or_else(|| parse_time_field_ms(&rec, "time"))
        {
            last_at_ms = last_at_ms.max(ts);
        }

        if let Some(msg) = rec.get("message").and_then(Value::as_object) {
            let mt = msg.get("type").and_then(Value::as_str).unwrap_or("").trim();
            if mt == "StatusUpdate" || mt == "usage.record" {
                if let Some(payload) = msg.get("payload").and_then(Value::as_object) {
                    if let Some(m) = first_str(payload, &["model"]) {
                        let norm = normalize_kimi_model(&m);
                        if !norm.is_empty() {
                            model = norm;
                        }
                    }
                    if let Some(tu) = payload
                        .get("token_usage")
                        .or_else(|| payload.get("usage"))
                        .and_then(Value::as_object)
                    {
                        update_kimi_anchor(tu, &mut anchor);
                    }
                }
            }
        }

        if has_context_file {
            continue;
        }

        let ev_type = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        match ev_type {
            "profile.bind" => {
                acc.system_prompt = rec
                    .get("systemPrompt")
                    .map_or(0, estimate_any_tokens)
                    .saturating_add(rec.get("prompt").map_or(0, estimate_any_tokens))
                    .saturating_add(rec.get("content").map_or(0, estimate_any_tokens));
            }
            "context.apply_compaction" => {
                let sum = rec.get("summary").and_then(Value::as_str).unwrap_or("");
                acc.reset_for_compaction(estimate_text_tokens(sum));
            }
            "context.append_message" => {
                let okind = rec
                    .get("origin")
                    .and_then(Value::as_object)
                    .and_then(|o| first_str(o, &["kind"]))
                    .unwrap_or_default()
                    .to_ascii_lowercase();
                let msg_tok = rec
                    .get("message")
                    .and_then(Value::as_object)
                    .and_then(|m| m.get("content"))
                    .map_or(0, estimate_any_tokens);
                let rec_tok = rec.get("content").map_or(0, estimate_any_tokens);
                let tok = msg_tok.saturating_add(rec_tok);
                match okind.as_str() {
                    "task" => acc.subagent_notices = acc.subagent_notices.saturating_add(tok),
                    "injection" => acc.system_overhead = acc.system_overhead.saturating_add(tok),
                    _ => acc.user_messages = acc.user_messages.saturating_add(tok),
                }
            }
            "context.append_loop_event" => {
                let Some(ev) = rec.get("event").and_then(Value::as_object) else {
                    continue;
                };
                match ev.get("type").and_then(Value::as_str).unwrap_or("").trim() {
                    "content.part" => {
                        if let Some(part) = ev.get("part").and_then(Value::as_object) {
                            let tok = part
                                .get("text")
                                .map_or(0, estimate_any_tokens)
                                .saturating_add(part.get("think").map_or(0, estimate_any_tokens));
                            acc.assistant_replies = acc.assistant_replies.saturating_add(tok);
                        }
                    }
                    "tool.call" => {
                        let cid = first_str(ev, &["toolCallId"]).unwrap_or_default();
                        let name = first_str(ev, &["name"]).unwrap_or_default();
                        if !cid.is_empty() && !name.is_empty() {
                            tool_names.insert(cid, name.clone());
                        }
                        let tok = estimate_text_tokens(&name)
                            .saturating_add(ev.get("args").map_or(0, estimate_any_tokens));
                        acc.add_tool_tokens(&name, tok);
                    }
                    "tool.result" => {
                        let cid = first_str(ev, &["toolCallId"]).unwrap_or_default();
                        let name = tool_names.get(&cid).map(String::as_str).unwrap_or("");
                        let tok = ev
                            .get("result")
                            .and_then(Value::as_object)
                            .and_then(|r| r.get("output"))
                            .map_or(0, estimate_any_tokens);
                        acc.add_tool_tokens(name, tok);
                    }
                    "step.end" => {
                        if let Some(u) = ev.get("usage").and_then(Value::as_object) {
                            update_kimi_anchor(u, &mut anchor);
                        }
                    }
                    _ => {}
                }
            }
            "usage.record" => {
                let data = rec.get("data").and_then(Value::as_object).unwrap_or(&rec);
                if let Some(m) =
                    first_str(data, &["model"]).or_else(|| first_str(&rec, &["model"]))
                {
                    let norm = normalize_kimi_model(&m);
                    if !norm.is_empty() {
                        model = norm;
                    }
                }
                if let Some(tu) = data
                    .get("usage")
                    .or_else(|| data.get("token_usage"))
                    .or_else(|| data.get("tokenUsage"))
                    .and_then(Value::as_object)
                {
                    update_kimi_anchor(tu, &mut anchor);
                }
            }
            _ => {}
        }
    }

    if model.is_empty() && !is_kimi_code_wire_path(path) {
        model = kimi_config_model_fallback(path);
    }
    let updated_at_ms = if last_at_ms > 0 {
        last_at_ms
    } else {
        file_mtime_ms(&meta)
    };
    let mut snap = SessionContextBreakdown {
        agent: String::from("kimi"),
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

fn update_kimi_anchor(tu: &Map<String, Value>, anchor: &mut i64) {
    let in_tok = first_i64(tu, &["input_other", "inputOther"])
        .unwrap_or(0)
        .max(0);
    let cr = first_i64(tu, &["input_cache_read", "inputCacheRead"])
        .unwrap_or(0)
        .max(0);
    let cw = first_i64(tu, &["input_cache_creation", "inputCacheCreation"])
        .unwrap_or(0)
        .max(0);
    let sum = in_tok.saturating_add(cr).saturating_add(cw);
    if sum > 0 {
        *anchor = sum;
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use crate::usage_common::wrap_zstd_raw_frame;

    use super::{
        collect_dsh_usage_files, collect_kimi_usage_files, parse_dsh_context_breakdown,
        parse_dsh_usage_file, parse_kimi_context_breakdown, parse_kimi_usage_file,
    };

    #[test]
    fn dsh_multiframe_v4_zstd_parses_all_frames_title_and_survives_torn_tail(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let sess_dir = dir.path().join("session-v4-multi");
        fs::create_dir_all(&sess_dir)?;

        // 模拟真实 DeepSeek Harness v4：第 0 帧仅含 session 头，后续帧逐批追加并带半截尾帧。
        let mut payload = Vec::new();
        payload.extend_from_slice(&wrap_zstd_raw_frame(
            b"{\"type\":\"session\",\"version\":4,\"id\":\"sess-v4-1\",\"cwd\":\"D:\\\\work\\\\demo\",\"parentSession\":{\"id\":\"sess-root\"}}\n",
        ));
        payload.extend_from_slice(&wrap_zstd_raw_frame(concat!(
            "{\"type\":\"request/header\",\"seq\":1,\"time\":1798003860181,\"data\":{\"header\":{\"config\":{\"model\":\"deepseek/deepseek-v4.1-flash-1214\"}}}}\n",
            "{\"type\":\"session/title\",\"seq\":2,\"time\":1798003860199,\"data\":{\"title\":\"逆向分析任务\"}}\n",
            "{\"type\":\"step/start\",\"seq\":3,\"time\":1798003860200,\"data\":{\"turn\":1,\"step\":1}}\n"
        ).as_bytes()));
        payload.extend_from_slice(&wrap_zstd_raw_frame(
            b"{\"type\":\"assistant/message\",\"seq\":4,\"time\":1798003865200,\"data\":{\"turn\":1,\"step\":1,\"message\":{\"id\":\"m-1\",\"source\":{\"provider\":\"vercel\",\"model\":\"deepseek/deepseek-v4.1-flash-1214\",\"replayState\":{\"response\":{\"model\":\"deepseek/deepseek-v4.1-flash-1214\"}}}},\"usage\":{\"inputTokens\":37374,\"outputTokens\":438,\"reasoningTokens\":100}}}\n",
        ));
        payload.extend_from_slice(&wrap_zstd_raw_frame(
            b"{\"type\":\"assistant/message\",\"seq\":5,\"time\":1798003870200,\"data\":{\"turn\":1,\"step\":2,\"message\":{\"id\":\"m-2\",\"source\":{\"model\":\"deepseek/deepseek-v4.1-flash-1214\"}},\"usage\":{\"inputTokens\":1200,\"outputTokens\":80}}}\n",
        ));
        // 追加半截未写完的 Zstd 帧，验证已提交帧的数据不会被丢弃。
        payload.extend_from_slice(&[0x28, 0xB5, 0x2F, 0xFD, 0x04]);

        let zstd_path = sess_dir.join("session.v4.jsonl.zstd");
        fs::write(&zstd_path, &payload)?;

        let mut buf = String::new();
        let evs = parse_dsh_usage_file(&zstd_path, &mut buf)?;
        assert_eq!(evs.len(), 2);
        let ev0 = evs.first().ok_or("missing ev0")?;
        assert_eq!(ev0.session_id.as_deref(), Some("sess-v4-1"));
        assert_eq!(ev0.parent_session_id.as_deref(), Some("sess-root"));
        assert_eq!(ev0.session_title.as_deref(), Some("逆向分析任务"));
        assert_eq!(ev0.model.as_deref(), Some("deepseek/deepseek-v4.1-flash-1214"));
        assert_eq!(ev0.input_tokens, 37374);
        assert_eq!(ev0.output_tokens, 338);
        assert_eq!(ev0.reasoning_tokens, 100);
        assert_eq!(ev0.duration_ms, 5000);
        assert!(ev0.is_turn_start);

        let ev1 = evs.get(1).ok_or("missing ev1")?;
        assert_eq!(ev1.input_tokens, 1200);
        assert_eq!(ev1.output_tokens, 80);
        Ok(())
    }

    #[test]
    fn dsh_zstd_seed_skip_slot_overwrite_retry_and_timing()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let sess_dir = dir.path().join("dsh-sess-1");
        fs::create_dir_all(&sess_dir)?;

        let plain_lines = concat!(
            "{\"type\":\"session\",\"id\":\"dsh-fork\",\"cwd\":\"/work/dsh\",\"seedLength\":2}\n",
            "{\"type\":\"step/start\",\"time\":1786669452000,\"data\":{\"turn\":2,\"step\":1}}\n",
            "{\"type\":\"assistant/message\",\"seq\":1,\"time\":1786669450000,\"data\":{\"turn\":1,\"step\":1,\"message\":{\"id\":\"parent-msg\",\"source\":{\"model\":\"deepseek-v4-pro\"}},\"usage\":{\"inputTokens\":999,\"outputTokens\":999}}}\n",
            "{\"type\":\"assistant/message\",\"seq\":2,\"time\":1786669454000,\"data\":{\"turn\":2,\"step\":1,\"message\":{\"id\":\"child-msg-1\",\"source\":{\"model\":\"alias\",\"replayState\":{\"response\":{\"responseModel\":\"deepseek-v4-pro\"}}}},\"usage\":{\"inputTokens\":100,\"outputTokens\":80,\"reasoningTokens\":30,\"cacheReadTokens\":500}}}\n",
            "{\"type\":\"assistant/message\",\"seq\":3,\"time\":1786669455000,\"data\":{\"turn\":2,\"step\":1,\"message\":{\"id\":\"child-msg-1-final\",\"source\":{\"model\":\"deepseek-v4-pro\"}},\"stream\":[{\"time0\":1786669452800,\"type\":\"chunk\"}],\"usage\":{\"inputTokens\":120,\"outputTokens\":90,\"reasoningTokens\":30,\"cacheReadTokens\":500}}}\n",
            "{\"type\":\"llm/retry-started\",\"seq\":4,\"time\":1786669456000,\"data\":{\"turn\":2,\"step\":1}}\n",
            "{\"type\":\"assistant/attempt\",\"seq\":5,\"time\":1786669457000,\"data\":{\"turn\":2,\"step\":1,\"attemptId\":\"att-1\",\"message\":{\"source\":{\"model\":\"deepseek-v4-pro\"}},\"stream\":[{\"type\":\"chunk\",\"chunk\":{\"type\":\"usage\",\"usage\":{\"inputTokens\":50,\"outputTokens\":20}}}]}}\n",
            "{\"type\":\"compaction/summary\",\"seq\":6,\"time\":1786669458000,\"data\":{\"compactionId\":\"cmp-1\",\"message\":{\"source\":{\"model\":\"deepseek-v4-flash\"}},\"usage\":{\"inputTokens\":30,\"outputTokens\":10}}}\n"
        );
        let zstd_path = sess_dir.join("session.jsonl.zstd");
        fs::write(&zstd_path, wrap_zstd_raw_frame(plain_lines.as_bytes()))?;

        let files = collect_dsh_usage_files(&[dir.path().to_path_buf()]);
        assert_eq!(files, vec![zstd_path.clone()]);

        let mut buf = String::new();
        let evs = parse_dsh_usage_file(&zstd_path, &mut buf)?;
        // seq=1 被 seedLength=2 跳过；seq=3 覆盖 seq=2；retry 后 seq=5 独立保留；seq=6 summary 保留 -> 共 3 条
        assert_eq!(evs.len(), 3);

        let ev0 = evs.first().ok_or("missing dsh ev0")?;
        assert_eq!(ev0.input_tokens, 120);
        assert_eq!(ev0.output_tokens, 60);
        assert_eq!(ev0.reasoning_tokens, 30);
        assert_eq!(ev0.cache_read_tokens, 500);
        assert_eq!(ev0.cwd.as_deref(), Some("/work/dsh"));
        assert_eq!(ev0.duration_ms, 3000);
        assert_eq!(ev0.ttft_ms, 800);
        assert_eq!(ev0.streaming_ms, 2200);
        assert!(ev0.is_turn_start);

        let ev1 = evs.get(1).ok_or("missing dsh ev1")?;
        assert_eq!(ev1.input_tokens, 50);
        assert_eq!(ev1.output_tokens, 20);
        assert!(ev1.dedupe_key.starts_with("dsh:attempt:attempt-id:att-1:"));

        let ev2 = evs.get(2).ok_or("missing dsh ev2")?;
        assert_eq!(ev2.model.as_deref(), Some("deepseek-v4-flash"));
        assert!(ev2.dedupe_key.starts_with("dsh:summary:cmp:cmp-1:"));
        Ok(())
    }

    #[test]
    fn dsh_context_preserves_mcp_results_across_repeated_headers()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let sess_dir = dir.path().join("dsh-mcp");
        fs::create_dir_all(&sess_dir)?;

        let result_body = "mcp-doc-result ".repeat(100);
        let plain = format!(
            concat!(
                "{{\"type\":\"session\",\"id\":\"dsh-mcp\",\"time\":1796600000000}}\n",
                "{{\"type\":\"request/context\",\"time\":1796600001000,\"data\":{{\"model\":\"deepseek-v4\",\"contextWindow\":131072}}}}\n",
                "{{\"type\":\"request/header\",\"time\":1796600001000,\"data\":{{\"header\":{{\"config\":{{\"model\":\"deepseek-v4\"}},\"tools\":[\"read\",\"mcp__ctx__search\"]}}}}}}\n",
                "{{\"type\":\"tool/call\",\"time\":1796600002000,\"data\":{{\"callId\":\"c1\",\"name\":\"mcp__ctx__search\"}}}}\n",
                "{{\"type\":\"tool/result\",\"time\":1796600003000,\"data\":{{\"message\":{{\"toolCallId\":\"c1\",\"content\":\"{body}\"}}}}}}\n",
                "{{\"type\":\"request/header\",\"time\":1796600004000,\"data\":{{\"header\":{{\"config\":{{\"model\":\"deepseek-v4\"}},\"tools\":[\"read\",\"mcp__ctx__search\"]}}}}}}\n",
                "{{\"type\":\"assistant/message\",\"time\":1796600005000,\"data\":{{\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"done\"}}]}},\"usage\":{{\"inputTokens\":2000,\"cacheReadTokens\":0,\"outputTokens\":20}}}}}}\n"
            ),
            body = result_body
        );
        let zst_path = sess_dir.join("session.v4.jsonl.zst");
        fs::write(&zst_path, wrap_zstd_raw_frame(plain.as_bytes()))?;

        let mut buf = String::new();
        let cb = parse_dsh_context_breakdown(&zst_path, &mut buf)?
            .ok_or("missing dsh context breakdown")?;
        assert_eq!(cb.context_used, 2000);
        assert_eq!(cb.context_limit, 131_072);
        // Header MCP 定义 (~120) + MCP tool/result (~375) 必须同时保留 (> 400)
        assert!(cb.mcp_tools > 400, "mcp_tools={}", cb.mcp_tools);
        assert_eq!(cb.total_bucket_tokens(), 2000);
        Ok(())
    }

    #[test]
    fn kimi_code_and_legacy_cli_usage_and_context() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;

        // 1. Kimi Code 布局 + workspaces.json
        fs::write(
            dir.path().join("workspaces.json"),
            r#"{"version":1,"workspaces":{"slug-1":{"root":"/work/kimi","name":"kimi"}}}"#,
        )?;
        let code_dir = dir
            .path()
            .join("sessions")
            .join("slug-1")
            .join("k-sess-1")
            .join("agents")
            .join("main");
        fs::create_dir_all(&code_dir)?;
        let code_wire = code_dir.join("wire.jsonl");
        fs::write(
            &code_wire,
            "{\"type\":\"usage.record\",\"timestamp\":\"2026-11-22T12:00:00Z\",\"data\":{\"id\":\"u1\",\"model\":\"kimi-code/kimi-k2.5\",\"usage\":{\"inputOther\":200,\"output\":80,\"inputCacheRead\":500,\"inputCacheCreation\":50}}}\n",
        )?;

        // 2. Legacy Kimi CLI 布局 + config.json + context.jsonl
        let legacy_root = dir.path().join("legacy-kimi");
        let legacy_sess = legacy_root.join("sessions").join("grp").join("k-legacy-1");
        fs::create_dir_all(&legacy_sess)?;
        fs::write(
            legacy_root.join("config.json"),
            r#"{"model":"kimi-code/kimi-k2"}"#,
        )?;
        fs::write(
            legacy_sess.join("context.jsonl"),
            "{\"role\":\"_system_prompt\",\"content\":\"Kimi system prompt\"}\n{\"role\":\"user\",\"content\":\"hi kimi\"}\n",
        )?;
        let legacy_wire = legacy_sess.join("wire.jsonl");
        fs::write(
            &legacy_wire,
            "{\"timestamp\":\"2026-11-22T12:05:00Z\",\"message\":{\"type\":\"StatusUpdate\",\"payload\":{\"message_id\":\"m1\",\"model\":\"__auto__\",\"token_usage\":{\"input_other\":300,\"input_cache_read\":700,\"output\":20}}}}\n",
        )?;

        let found = collect_kimi_usage_files(&[dir.path().to_path_buf()]);
        assert_eq!(found.len(), 2);

        let mut buf = String::new();
        let (evs, _, _, lm, cwd) = parse_kimi_usage_file(&code_wire, 0, "", "", &mut buf)?;
        assert_eq!(evs.len(), 1);
        let ev0 = evs.first().ok_or("missing kimi code event")?;
        assert_eq!(ev0.session_id.as_deref(), Some("k-sess-1"));
        assert_eq!(ev0.model.as_deref(), Some("kimi-k2.5"));
        assert_eq!(lm, "kimi-k2.5");
        assert_eq!(ev0.cwd.as_deref(), Some("/work/kimi"));
        assert_eq!(cwd, "/work/kimi");
        assert_eq!(ev0.input_tokens, 200);
        assert_eq!(ev0.cache_read_tokens, 500);
        assert_eq!(ev0.cache_write_tokens, 50);

        // Legacy CLI: __auto__ 占位符被忽略，回退到 config.json 中的 kimi-k2
        let (leg_evs, _, _, leg_m, _) = parse_kimi_usage_file(&legacy_wire, 0, "", "", &mut buf)?;
        assert_eq!(leg_evs.len(), 1);
        let leg0 = leg_evs.first().ok_or("missing legacy kimi event")?;
        assert_eq!(leg0.session_id.as_deref(), Some("k-legacy-1"));
        assert_eq!(leg0.model.as_deref(), Some("kimi-k2"));
        assert_eq!(leg_m, "kimi-k2");

        let cb = parse_kimi_context_breakdown(&legacy_wire, &mut buf)?
            .ok_or("missing kimi context")?;
        assert_eq!(cb.context_used, 1000);
        assert!(cb.system_prompt > 0);
        assert_eq!(cb.total_bucket_tokens(), 1000);

        // 3. Kimi Code wire.jsonl 上下文事件（profile.bind + compaction + loop_event）与 session_index.jsonl 回退
        let idx_root = dir.path().join("kimi-idx");
        let idx_wire_dir = idx_root
            .join("sessions")
            .join("slug-2")
            .join("k-idx-1")
            .join("agents")
            .join("main");
        fs::create_dir_all(&idx_wire_dir)?;
        fs::write(
            idx_root.join("session_index.jsonl"),
            "{\"sessionId\":\"k-idx-1\",\"workDir\":\"/work/kimi-idx\"}\n",
        )?;
        let idx_wire = idx_wire_dir.join("wire.jsonl");
        let code_ctx_body = concat!(
            "{\"type\":\"profile.bind\",\"timestamp\":\"2026-11-22T12:10:00Z\",\"systemPrompt\":\"Kimi Code System\"}\n",
            "{\"type\":\"context.append_message\",\"timestamp\":\"2026-11-22T12:10:01Z\",\"origin\":{\"kind\":\"task\"},\"message\":{\"content\":\"subagent notice\"}}\n",
            "{\"type\":\"context.apply_compaction\",\"timestamp\":\"2026-11-22T12:10:02Z\",\"summary\":\"compacted digest\"}\n",
            "{\"type\":\"context.append_loop_event\",\"timestamp\":\"2026-11-22T12:10:03Z\",\"event\":{\"type\":\"tool.call\",\"toolCallId\":\"c1\",\"name\":\"mcp__search__docs\",\"args\":{\"q\":\"rust\"}}}\n",
            "{\"type\":\"context.append_loop_event\",\"timestamp\":\"2026-11-22T12:10:04Z\",\"event\":{\"type\":\"tool.result\",\"toolCallId\":\"c1\",\"result\":{\"output\":\"doc match\"}}}\n",
            "{\"type\":\"context.append_loop_event\",\"timestamp\":\"2026-11-22T12:10:05Z\",\"event\":{\"type\":\"step.end\",\"usage\":{\"inputOther\":400,\"inputCacheRead\":600,\"inputCacheCreation\":0}}}\n",
            "{\"type\":\"usage.record\",\"timestamp\":\"2026-11-22T12:10:06Z\",\"data\":{\"id\":\"u2\",\"model\":\"kimi-code/kimi-k2.5\",\"usage\":{\"inputOther\":400,\"output\":50,\"inputCacheRead\":600}}}\n"
        );
        fs::write(&idx_wire, code_ctx_body)?;
        let (idx_evs, _, _, _, idx_cwd) = parse_kimi_usage_file(&idx_wire, 0, "", "", &mut buf)?;
        assert_eq!(idx_evs.len(), 1);
        assert_eq!(idx_cwd, "/work/kimi-idx");
        let code_cb = parse_kimi_context_breakdown(&idx_wire, &mut buf)?
            .ok_or("missing kimi code context")?;
        assert_eq!(code_cb.context_used, 1000);
        assert!(code_cb.system_prompt > 0);
        assert!(code_cb.compaction_summary > 0);
        assert!(code_cb.mcp_tools > 0);
        assert_eq!(code_cb.total_bucket_tokens(), 1000);
        Ok(())
    }
}
