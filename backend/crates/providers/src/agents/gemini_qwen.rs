//! Gemini CLI 与 Qwen Code 增量用量扫描与上下文窗口提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    estimate_any_tokens, estimate_text_tokens, reconcile_context_breakdown,
    ContextBucketAccumulator, ESTIMATED_IMAGE_TOKENS, MAX_CONTEXT_SCAN_BYTES,
    MAX_DOM_CONTEXT_SCAN_BYTES,
};
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_i64, first_non_empty, first_str,
    normalize_disjoint_output, normalize_uncached_input, parse_time_field_ms,
    read_jsonl_incremental, sanitize_response_model,
};
use crate::ProviderError;

/// 收集 Gemini CLI 的单会话 JSON 与 headless JSONL 记录（位于 `chats/` 目录或以 `session-` 开头）。
pub fn collect_gemini_usage_files(roots: &[PathBuf]) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let mut json_files = Vec::new();
    let mut jsonl_files = Vec::new();

    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
        let matched = collect_files_recursive(root, |p| {
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                return false;
            };
            let low = name.to_ascii_lowercase();
            if !low.ends_with(".json") && !low.ends_with(".jsonl") {
                return false;
            }
            let in_chats = p
                .parent()
                .and_then(|d| d.file_name())
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.eq_ignore_ascii_case("chats"));
            in_chats || low.starts_with("session-")
        });
        for p in matched {
            let is_jsonl = p
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("jsonl"));
            if is_jsonl {
                jsonl_files.push(p);
            } else {
                json_files.push(p);
            }
        }
    }

    json_files.sort();
    json_files.dedup();
    jsonl_files.sort();
    jsonl_files.dedup();
    (json_files, jsonl_files)
}

/// 收集 Qwen Code / Qwen CLI 根目录下的所有 `.jsonl` 会话文件。
pub fn collect_qwen_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for root in roots {
        if root.as_os_str().is_empty() {
            continue;
        }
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

/// 解析 Gemini CLI 单文件会话 JSON（文件可能被宿主原地重写）。
pub fn parse_gemini_session_json(path: &Path) -> Result<Vec<UsageEvent>, ProviderError> {
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let fallback_at_ms = fs::metadata(path)
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());

    let doc_opt: Option<Map<String, Value>> = serde_json::from_str(&raw)?;
    let Some(doc) = doc_opt else {
        return Ok(Vec::new());
    };

    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown");
    let sid = first_str(&doc, &["sessionId", "session_id"])
        .unwrap_or_else(|| file_stem.to_owned());
    let cwd = first_str(&doc, &["cwd"]).unwrap_or_default();

    let mut events = Vec::new();
    if let Some(msgs) = doc.get("messages").and_then(Value::as_array) {
        for (idx, item) in msgs.iter().enumerate() {
            if let Some(msg) = item.as_object() {
                if let Some(ev) = build_gemini_event(msg, &sid, "", &cwd, idx, fallback_at_ms) {
                    events.push(ev);
                }
            }
        }
    }
    Ok(events)
}

/// 按字节偏移增量解析 Gemini headless JSONL 会话日志。
pub fn parse_gemini_usage_jsonl(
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

    let (start_offset, mut cur_model, mut cur_cwd) = if from_offset > file_size {
        (0, String::new(), String::new())
    } else {
        (from_offset, last_model.to_owned(), last_cwd.to_owned())
    };

    let mut sid = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown")
        .to_owned();
    let mut events = Vec::new();
    let mut idx: usize = 0;

    let (new_offset, read_size) =
        read_jsonl_incremental(path, start_offset, line_buf, |_off, trimmed| {
            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
                return;
            };
            if let Some(s) = first_str(&rec, &["session_id", "sessionId"]) {
                sid = s;
            }
            if let Some(c) = first_str(&rec, &["cwd"]) {
                cur_cwd = c;
            }
            let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
            if typ == "init" {
                if let Some(m) = first_str(&rec, &["model"]) {
                    cur_model = m;
                }
            } else if let Some(ev) =
                build_gemini_event(&rec, &sid, &cur_model, &cur_cwd, idx, fallback_at_ms)
            {
                if let Some(m) = ev.model.as_deref() {
                    if !m.is_empty() && m != "unknown" {
                        cur_model = m.to_owned();
                    }
                }
                events.push(ev);
            }
            idx = idx.saturating_add(1);
        })?;

    Ok((events, new_offset, read_size, cur_model, cur_cwd))
}

fn build_gemini_event(
    msg: &Map<String, Value>,
    sid: &str,
    model_hint: &str,
    cwd: &str,
    idx: usize,
    fallback_at_ms: i64,
) -> Option<UsageEvent> {
    let toks = msg
        .get("tokens")
        .or_else(|| msg.get("usageMetadata"))
        .and_then(Value::as_object)?;

    let msg_model = first_str(msg, &["model"]).unwrap_or_default();
    let explicit_resp = first_str(msg, &["modelVersion", "responseModel", "response_model"]);
    // Gemini CLI 消息级 model 已反映上游响应版本；回落到会话级 model_hint 时不视为响应模型。
    let response_model = explicit_resp
        .as_deref()
        .and_then(sanitize_response_model)
        .or_else(|| sanitize_response_model(&msg_model));

    let model = first_non_empty(&[
        &msg_model,
        response_model.as_deref().unwrap_or(""),
        model_hint,
    ])?;

    let raw_in = first_i64(
        toks,
        &[
            "input",
            "prompt",
            "input_tokens",
            "prompt_tokens",
            "promptTokenCount",
        ],
    )
    .unwrap_or(0);
    let raw_out = first_i64(
        toks,
        &[
            "output",
            "candidates",
            "output_tokens",
            "completion_tokens",
            "candidatesTokenCount",
        ],
    )
    .unwrap_or(0);
    let cached = first_i64(toks, &["cached", "cached_tokens", "cachedContentTokenCount"])
        .unwrap_or(0);
    let thoughts = first_i64(
        toks,
        &[
            "thoughts",
            "reasoning",
            "thoughts_tokens",
            "thoughtsTokenCount",
        ],
    )
    .unwrap_or(0);
    let tool = first_i64(toks, &["tool", "tool_tokens"]).unwrap_or(0);

    // Gemini 的 input 通常含 cached；当 cached <= raw_in 时拆出非缓存输入，tool 词元并入输入。
    let in_tok =
        normalize_uncached_input(raw_in, cached, 0, cached <= raw_in).saturating_add(tool.max(0));
    let out_tok = raw_out.max(0);
    let re_tok = thoughts.max(0);
    let ch = cached.max(0);
    if in_tok == 0 && out_tok == 0 && re_tok == 0 && ch == 0 {
        return None;
    }

    let occurred_at_ms = parse_time_field_ms(msg, "timestamp").unwrap_or(fallback_at_ms);
    let msg_id = first_str(msg, &["id"]).unwrap_or_else(|| format!("idx-{idx}"));

    Some(UsageEvent {
        dedupe_key: format!("gemini:{sid}:{msg_id}:{occurred_at_ms}"),
        machine_id: None,
        agent: String::from("gemini"),
        account_key: None,
        model: Some(model.to_owned()),
        response_model,
        thinking_level: None,
        session_id: (!sid.is_empty()).then(|| sid.to_owned()),
        parent_session_id: None,
        session_title: None,
        cwd: (!cwd.is_empty()).then(|| cwd.to_owned()),
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out_tok,
        reasoning_tokens: re_tok,
        cache_write_tokens: 0,
        cache_write_1h_tokens: 0,
        cache_read_tokens: ch,
        reported_cost_usd: None,
        duration_ms: 0,
        ttft_ms: 0,
        streaming_ms: 0,
        is_turn_start: false,
    })
}

fn qwen_session_id_fallback(path: &Path) -> String {
    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown");
    if let Some(chats_dir) = path.parent() {
        let in_chats = chats_dir
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.eq_ignore_ascii_case("chats"));
        if in_chats {
            if let Some(proj_dir) = chats_dir
                .parent()
                .and_then(|p| p.file_name())
                .and_then(|n| n.to_str())
            {
                if !proj_dir.is_empty() && proj_dir != "." {
                    return format!("{proj_dir}-{file_stem}");
                }
            }
        }
    }
    file_stem.to_owned()
}

/// 按字节偏移增量解析 Qwen Code / Qwen CLI 会话 JSONL（兼容 OpenAI 转换器子集推理与原生独立推理口径）。
pub fn parse_qwen_usage_file(
    path: &Path,
    from_offset: u64,
    last_cwd: &str,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64, String), ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = meta.len();
    let fallback_at_ms = file_mtime_ms(&meta);

    let (start_offset, mut cur_cwd) = if from_offset > file_size {
        (0, String::new())
    } else {
        (from_offset, last_cwd.to_owned())
    };

    let fallback_sid = qwen_session_id_fallback(path);
    let mut events = Vec::new();
    let mut seen: HashSet<String> = HashSet::with_capacity(32);

    let (new_offset, read_size) =
        read_jsonl_incremental(path, start_offset, line_buf, |line_start, trimmed| {
            if let Some(ev) = parse_qwen_line(
                trimmed,
                &fallback_sid,
                &mut cur_cwd,
                line_start,
                fallback_at_ms,
            ) {
                if seen.insert(ev.dedupe_key.clone()) {
                    events.push(ev);
                }
            }
        })?;

    Ok((events, new_offset, read_size, cur_cwd))
}

fn parse_qwen_line(
    line: &str,
    fallback_sid: &str,
    last_cwd: &mut String,
    line_start: u64,
    fallback_at_ms: i64,
) -> Option<UsageEvent> {
    let parsed: Value = serde_json::from_str(line).ok()?;
    let rec = parsed.as_object()?;
    if let Some(c) = first_str(rec, &["cwd"]) {
        *last_cwd = c;
    }
    if rec.get("type").and_then(Value::as_str).map(str::trim) != Some("assistant") {
        return None;
    }
    let usage = rec.get("usageMetadata").and_then(Value::as_object)?;

    let prompt = first_i64(usage, &["promptTokenCount"]).unwrap_or(0).max(0);
    let candidates = first_i64(usage, &["candidatesTokenCount"])
        .unwrap_or(0)
        .max(0);
    let thoughts = first_i64(usage, &["thoughtsTokenCount"])
        .unwrap_or(0)
        .max(0);
    let cached = first_i64(usage, &["cachedContentTokenCount"])
        .unwrap_or(0)
        .max(0);

    // promptTokenCount 包含 cachedContentTokenCount，缓存计数不大于总输入时拆出未命中部分。
    let in_tok = normalize_uncached_input(prompt, cached, 0, cached <= prompt);

    // OpenAI 兼容转换器把 thoughts 折入 candidates（total==0 或 total==prompt+candidates），
    // 而原生 Gemini 协议单独统计 thoughts（total==prompt+candidates+thoughts）。
    let has_total = usage.contains_key("totalTokenCount");
    let total = first_i64(usage, &["totalTokenCount"]).unwrap_or(0);
    let thoughts_in_candidates = thoughts > 0
        && has_total
        && ((total == 0 && candidates > 0)
            || (total > 0 && total == prompt.saturating_add(candidates)));
    let (out_tok, re_tok) = normalize_disjoint_output(candidates, thoughts, thoughts_in_candidates);
    if in_tok == 0 && out_tok == 0 && re_tok == 0 && cached == 0 {
        return None;
    }

    let sid = first_str(rec, &["sessionId", "session_id"])
        .unwrap_or_else(|| fallback_sid.to_owned());
    let model = first_str(rec, &["model"]).unwrap_or_else(|| String::from("unknown"));
    let occurred_at_ms = parse_time_field_ms(rec, "timestamp").unwrap_or(fallback_at_ms);
    let ident =
        first_str(rec, &["uuid", "id"]).unwrap_or_else(|| format!("off:{line_start}"));

    Some(UsageEvent {
        dedupe_key: format!("qwen:{sid}:{ident}"),
        machine_id: None,
        agent: String::from("qwen"),
        account_key: None,
        model: Some(model),
        response_model: None,
        thinking_level: None,
        session_id: (!sid.is_empty()).then_some(sid),
        parent_session_id: None,
        session_title: None,
        cwd: (!last_cwd.is_empty()).then(|| last_cwd.clone()),
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out_tok,
        reasoning_tokens: re_tok,
        cache_write_tokens: 0,
        cache_write_1h_tokens: 0,
        cache_read_tokens: cached,
        reported_cost_usd: None,
        duration_ms: 0,
        ttft_ms: 0,
        streaming_ms: 0,
        is_turn_start: false,
    })
}

fn apply_gemini_parts(role: &str, raw_parts: Option<&Value>, acc: &mut ContextBucketAccumulator) {
    let Some(parts) = raw_parts.and_then(Value::as_array) else {
        return;
    };
    for item in parts {
        let Some(p) = item.as_object() else {
            continue;
        };
        if let Some(fc) = p.get("functionCall").and_then(Value::as_object) {
            let name = first_str(fc, &["name"]).unwrap_or_default();
            let toks = estimate_text_tokens(&name)
                .saturating_add(fc.get("args").map_or(0, estimate_any_tokens));
            acc.add_tool_tokens(&name, toks);
        } else if let Some(fr) = p.get("functionResponse").and_then(Value::as_object) {
            let name = first_str(fr, &["name"]).unwrap_or_default();
            let toks = estimate_text_tokens(&name)
                .saturating_add(fr.get("response").map_or(0, estimate_any_tokens));
            acc.add_tool_tokens(&name, toks);
        } else if p.get("thought").and_then(Value::as_bool).unwrap_or(false) {
            if let Some(txt) = p.get("text").and_then(Value::as_str) {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(estimate_text_tokens(txt));
            }
        } else if let Some(txt) = p.get("text").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            if role == "user" {
                acc.add_user_text_tokens(txt);
            } else {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(estimate_text_tokens(txt));
            }
        } else if p.contains_key("inlineData") {
            if role == "user" {
                acc.user_messages = acc.user_messages.saturating_add(ESTIMATED_IMAGE_TOKENS);
            } else {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(ESTIMATED_IMAGE_TOKENS);
            }
        }
    }
}

fn apply_gemini_style_message(
    msg: &Map<String, Value>,
    acc: &mut ContextBucketAccumulator,
    anchor: &mut i64,
    ctx_limit: &mut i64,
    model: &mut String,
    last_at_ms: &mut i64,
) {
    if let Some(ts) = parse_time_field_ms(msg, "timestamp") {
        *last_at_ms = (*last_at_ms).max(ts);
    }
    if let Some(m) = first_str(msg, &["model"]) {
        *model = m;
    }
    if let Some(cw) = first_i64(msg, &["contextWindowSize"]) {
        if cw > 0 {
            *ctx_limit = cw;
        }
    }
    if let Some(toks) = msg
        .get("tokens")
        .or_else(|| msg.get("usageMetadata"))
        .and_then(Value::as_object)
    {
        let raw_in = first_i64(
            toks,
            &[
                "input",
                "prompt",
                "input_tokens",
                "prompt_tokens",
                "promptTokenCount",
            ],
        )
        .unwrap_or(0)
        .max(0);
        let tool_tok = first_i64(toks, &["tool", "tool_tokens"])
            .unwrap_or(0)
            .max(0);
        let total_in = raw_in.saturating_add(tool_tok);
        if total_in > 0 {
            *anchor = total_in;
        }
    }

    let typ = first_str(msg, &["type", "role"])
        .unwrap_or_default()
        .to_ascii_lowercase();
    match typ.as_str() {
        "user" => {
            if let Some(m_obj) = msg.get("message").and_then(Value::as_object) {
                apply_gemini_parts("user", m_obj.get("parts"), acc);
            }
            if let Some(content) = msg.get("content") {
                acc.user_messages = acc
                    .user_messages
                    .saturating_add(estimate_any_tokens(content));
            }
        }
        "gemini" | "model" | "assistant" => {
            if let Some(content) = msg.get("content") {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(estimate_any_tokens(content));
            }
            if let Some(thoughts) = msg.get("thoughts") {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(estimate_any_tokens(thoughts));
            }
            if let Some(m_obj) = msg.get("message").and_then(Value::as_object) {
                apply_gemini_parts("assistant", m_obj.get("parts"), acc);
            }
            if let Some(tcs) = msg.get("toolCalls").and_then(Value::as_array) {
                for item in tcs {
                    if let Some(tc) = item.as_object() {
                        let name = first_str(tc, &["name"]).unwrap_or_default();
                        let toks = estimate_text_tokens(&name)
                            .saturating_add(tc.get("args").map_or(0, estimate_any_tokens))
                            .saturating_add(tc.get("result").map_or(0, estimate_any_tokens))
                            .saturating_add(tc.get("resultDisplay").map_or(0, estimate_any_tokens));
                        acc.add_tool_tokens(&name, toks);
                    }
                }
            }
        }
        "system" => {
            let sub = first_str(msg, &["subtype"])
                .unwrap_or_default()
                .to_ascii_lowercase();
            if sub.contains("compact") || sub.contains("compress") {
                let toks = msg.get("content").map_or(0, estimate_any_tokens);
                acc.reset_for_compaction(toks);
            }
        }
        _ => {}
    }
}

/// 从 Gemini CLI 单文件会话 JSON 提取上下文窗口构成快照。
pub fn parse_gemini_session_json_context_breakdown(
    path: &Path,
) -> Result<Option<SessionContextBreakdown>, ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    if meta.is_dir() || meta.len() == 0 || meta.len() > MAX_DOM_CONTEXT_SCAN_BYTES {
        return Ok(None);
    }
    let file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let Ok(Value::Object(doc)) =
        serde_json::from_reader::<_, Value>(BufReader::with_capacity(64 * 1024, file))
    else {
        return Ok(None);
    };

    let file_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown");
    let sid = first_str(&doc, &["sessionId", "session_id"])
        .unwrap_or_else(|| file_stem.to_owned());

    let mut acc = ContextBucketAccumulator::default();
    let mut anchor = 0_i64;
    let mut ctx_limit = 0_i64;
    let mut model = String::new();
    let mut last_at_ms = 0_i64;

    if let Some(msgs) = doc.get("messages").and_then(Value::as_array) {
        for item in msgs {
            if let Some(m) = item.as_object() {
                apply_gemini_style_message(
                    m,
                    &mut acc,
                    &mut anchor,
                    &mut ctx_limit,
                    &mut model,
                    &mut last_at_ms,
                );
            }
        }
    }

    let updated_at_ms = if last_at_ms > 0 {
        last_at_ms
    } else {
        file_mtime_ms(&meta)
    };
    let mut snap = SessionContextBreakdown {
        agent: String::from("gemini"),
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

/// 从 Gemini JSONL 或 Qwen Code JSONL 提取上下文窗口构成快照。
pub fn parse_gemini_or_qwen_jsonl_context_breakdown(
    path: &Path,
    agent: &str,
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

    let mut sid = if agent == "qwen" {
        qwen_session_id_fallback(path)
    } else {
        path.file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("unknown")
            .to_owned()
    };

    let mut acc = ContextBucketAccumulator::default();
    let mut anchor = 0_i64;
    let mut ctx_limit = 0_i64;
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
        if let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) {
            if let Some(s) = first_str(&rec, &["sessionId", "session_id"]) {
                sid = s;
            }
            apply_gemini_style_message(
                &rec,
                &mut acc,
                &mut anchor,
                &mut ctx_limit,
                &mut model,
                &mut last_at_ms,
            );
        }
    }

    let updated_at_ms = if last_at_ms > 0 {
        last_at_ms
    } else {
        file_mtime_ms(&meta)
    };
    let mut snap = SessionContextBreakdown {
        agent: agent.to_owned(),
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

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{
        collect_gemini_usage_files, collect_qwen_usage_files,
        parse_gemini_or_qwen_jsonl_context_breakdown, parse_gemini_session_json,
        parse_gemini_session_json_context_breakdown, parse_gemini_usage_jsonl,
        parse_qwen_usage_file,
    };

    #[test]
    fn gemini_json_and_jsonl_tokens_response_model_and_context()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let chat_dir = dir.path().join("projhash").join("chats");
        fs::create_dir_all(&chat_dir)?;

        let json_path = chat_dir.join("session-1.json");
        let json_body = r#"{
  "sessionId": "gem-s1",
  "cwd": "/work/gem",
  "messages": [
    {"id":"u1","type":"user","content":"explain architecture"},
    {"id":"a1","type":"gemini","timestamp":"2026-11-20T10:00:00Z","model":"gemini-2.5-pro","tokens":{"input":1000,"cached":600,"output":200,"thoughts":80,"tool":50}}
  ]
}"#;
        fs::write(&json_path, json_body)?;

        let jsonl_path = chat_dir.join("session-2.jsonl");
        let jsonl_body = concat!(
            "{\"type\":\"init\",\"session_id\":\"gem-s2\",\"model\":\"gemini-2.5-flash\",\"cwd\":\"/work/g\"}\n",
            "{\"type\":\"message\",\"id\":\"m1\",\"timestamp\":\"2026-11-20T10:01:00Z\",\"tokens\":{\"promptTokenCount\":500,\"cachedContentTokenCount\":100,\"candidatesTokenCount\":40,\"thoughtsTokenCount\":10}}\n"
        );
        fs::write(&jsonl_path, jsonl_body)?;
        // 忽略不位于 chats 且非 session- 前缀的无关文件
        fs::write(dir.path().join("other.json"), "{}")?;

        let (jsons, jsonls) = collect_gemini_usage_files(&[dir.path().to_path_buf()]);
        assert_eq!(jsons, vec![json_path.clone()]);
        assert_eq!(jsonls, vec![jsonl_path.clone()]);

        let evs = parse_gemini_session_json(&json_path)?;
        assert_eq!(evs.len(), 1);
        let ev0 = evs.first().ok_or("missing gemini json event")?;
        // uncached = (1000 - 600) + tool(50) = 450
        assert_eq!(ev0.input_tokens, 450);
        assert_eq!(ev0.output_tokens, 200);
        assert_eq!(ev0.reasoning_tokens, 80);
        assert_eq!(ev0.cache_read_tokens, 600);
        assert_eq!(ev0.response_model.as_deref(), Some("gemini-2.5-pro"));
        assert_eq!(ev0.dedupe_key, "gemini:gem-s1:a1:1795168800000");

        let mut buf = String::new();
        let (evs2, off, _, last_model, last_cwd) =
            parse_gemini_usage_jsonl(&jsonl_path, 0, "", "", &mut buf)?;
        assert!(off > 0);
        assert_eq!(evs2.len(), 1);
        let ev2 = evs2.first().ok_or("missing gemini jsonl event")?;
        assert_eq!(ev2.model.as_deref(), Some("gemini-2.5-flash"));
        // 回落到会话 init 的 modelHint 时不得写入 response_model
        assert_eq!(ev2.response_model, None);
        assert_eq!(ev2.input_tokens, 400);
        assert_eq!(last_model, "gemini-2.5-flash");
        assert_eq!(last_cwd, "/work/g");

        let ctx = parse_gemini_session_json_context_breakdown(&json_path)?
            .ok_or("missing gemini json context")?;
        assert_eq!(ctx.context_used, 1050);
        assert_eq!(ctx.total_bucket_tokens(), 1050);
        Ok(())
    }

    #[test]
    fn qwen_subset_vs_disjoint_thoughts_and_context() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let chats_dir = dir.path().join("demo").join("chats");
        fs::create_dir_all(&chats_dir)?;
        let qwen_path = chats_dir.join("chat1.jsonl");
        let body = concat!(
            "{\"type\":\"user\",\"sessionId\":\"q-s1\",\"cwd\":\"/work/qwen\",\"timestamp\":\"2026-11-22T12:09:00Z\",\"content\":\"inspect code\"}\n",
            "{\"type\":\"assistant\",\"uuid\":\"u1\",\"sessionId\":\"q-s1\",\"model\":\"qwen3-coder\",\"contextWindowSize\":262144,\"timestamp\":\"2026-11-22T12:10:00Z\",\"usageMetadata\":{\"promptTokenCount\":1000,\"cachedContentTokenCount\":400,\"candidatesTokenCount\":120,\"thoughtsTokenCount\":40,\"totalTokenCount\":1120}}\n",
            "{\"type\":\"assistant\",\"uuid\":\"u2\",\"sessionId\":\"q-s1\",\"model\":\"gemini-2.5-pro\",\"timestamp\":\"2026-11-22T12:11:00Z\",\"usageMetadata\":{\"promptTokenCount\":500,\"cachedContentTokenCount\":100,\"candidatesTokenCount\":100,\"thoughtsTokenCount\":30,\"totalTokenCount\":630}}\n",
            "{\"type\":\"assistant\",\"uuid\":\"u3\",\"sessionId\":\"q-s1\",\"model\":\"qwen3-coder\",\"timestamp\":\"2026-11-22T12:12:00Z\",\"usageMetadata\":{\"promptTokenCount\":300,\"cachedContentTokenCount\":0,\"candidatesTokenCount\":90,\"thoughtsTokenCount\":25,\"totalTokenCount\":0}}\n"
        );
        fs::write(&qwen_path, body)?;

        let found = collect_qwen_usage_files(&[dir.path().to_path_buf()]);
        assert_eq!(found, vec![qwen_path.clone()]);

        let mut buf = String::new();
        let (evs, _, _, last_cwd) = parse_qwen_usage_file(&qwen_path, 0, "", &mut buf)?;
        assert_eq!(last_cwd, "/work/qwen");
        assert_eq!(evs.len(), 3);

        // 第 1 条 OpenAI 转换器（total == prompt + candidates）：thoughts 从 candidates 拆出 -> 80 + 40
        let e0 = evs.first().ok_or("missing qwen e0")?;
        assert_eq!(e0.dedupe_key, "qwen:q-s1:u1");
        assert_eq!(e0.input_tokens, 600);
        assert_eq!(e0.output_tokens, 80);
        assert_eq!(e0.reasoning_tokens, 40);
        assert_eq!(e0.cache_read_tokens, 400);

        // 第 2 条 Gemini 原生（total == prompt + candidates + thoughts）：output 与 reasoning 独立
        let e1 = evs.get(1).ok_or("missing qwen e1")?;
        assert_eq!(e1.input_tokens, 400);
        assert_eq!(e1.output_tokens, 100);
        assert_eq!(e1.reasoning_tokens, 30);

        // 第 3 条 OpenAI 转换器（total == 0 且 candidates > 0）：thoughts 从 candidates 拆出 -> 65 + 25
        let e2 = evs.get(2).ok_or("missing qwen e2")?;
        assert_eq!(e2.output_tokens, 65);
        assert_eq!(e2.reasoning_tokens, 25);

        let ctx = parse_gemini_or_qwen_jsonl_context_breakdown(&qwen_path, "qwen", &mut buf)?
            .ok_or("missing qwen context")?;
        assert_eq!(ctx.context_used, 300);
        assert_eq!(ctx.context_limit, 262_144);
        assert_eq!(ctx.total_bucket_tokens(), 300);
        Ok(())
    }
}
