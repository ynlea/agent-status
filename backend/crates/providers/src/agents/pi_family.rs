//! `pi` / `omp`（Oh My Pi）/ `omo`（Senpi）/ `openclaw-jsonl` 家族增量用量扫描与上下文提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{sanitize_thinking_level, ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    classify_anthropic_blocks, estimate_any_tokens, reconcile_context_breakdown,
    scale_buckets_to_target, ContextBucketAccumulator, MAX_CONTEXT_SCAN_BYTES,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_f64, first_i64, first_str,
    normalize_disjoint_output, parse_time_field_ms, positive_finite_f64, read_jsonl_incremental,
    sanitize_response_model,
};
use crate::ProviderError;

/// 递归收集 `pi` / `omp` / `omo` 根目录下的 `.jsonl` 会话文件。
pub fn collect_pi_family_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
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

/// 从 `<timestamp>_<uuid>.jsonl` 文件名提取 `pi` 会话标识（取最后一个 `_` 后的片段，与实时扩展保持一致）。
pub fn pi_session_id_from_path(path: &Path) -> String {
    let stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("unknown");
    match stem.rsplit_once('_') {
        Some((_, tail)) if !tail.trim().is_empty() => tail.trim().to_owned(),
        _ => stem.to_owned(),
    }
}

/// 跨行保持的 `pi` 家族解析状态。
#[derive(Debug, Clone, Default)]
pub struct PiLineState {
    pub session_id: String,
    pub last_model: String,
    pub last_thinking_level: String,
    pub last_cwd: String,
    pub session_title: String,
    pub expect_turn_start: bool,
}

/// 解析单条 `pi` / `omp` / `omo` / `openclaw` JSONL 记录（供 JSONL 文件与 `openclaw-db` SQLite 共用）。
pub fn parse_pi_family_line_with_turn(
    line: &str,
    agent: &str,
    path_base: &str,
    state: &mut PiLineState,
) -> Option<UsageEvent> {
    let parsed: Value = serde_json::from_str(line).ok()?;
    let rec = parsed.as_object()?;
    let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();

    match typ {
        "session" => {
            if let Some(cwd) = first_str(rec, &["cwd"]) {
                state.last_cwd = cwd;
            }
            // `pi` 严格保留文件名后缀会话 ID 以对齐实时插件；`omp` / `omo` / `openclaw` 优先使用记录内 `id`。
            if agent != "pi" {
                if let Some(id) = first_str(rec, &["id"]) {
                    state.session_id = id;
                }
            }
            None
        }
        "session_info" => {
            if state.session_title.is_empty() {
                if let Some(name) = first_str(rec, &["name"]) {
                    state.session_title = clean_session_title_candidate(&name, 48);
                }
            }
            None
        }
        "thinking_level_change" => {
            if let Some(tl) = first_str(rec, &["thinkingLevel", "thinking_level"])
                .and_then(|s| sanitize_thinking_level(&s))
            {
                state.last_thinking_level = tl;
            }
            None
        }
        "message" => {
            let msg = rec.get("message").and_then(Value::as_object)?;
            let role = msg.get("role").and_then(Value::as_str).unwrap_or("").trim();
            if role == "user" {
                state.expect_turn_start = true;
                if state.session_title.is_empty() {
                    if let Some(content) = msg.get("content") {
                        let text = extract_text_from_content(content);
                        if !text.is_empty() {
                            state.session_title = clean_session_title_candidate(&text, 48);
                        }
                    }
                }
                return None;
            }
            if role != "assistant" && role != "toolResult" {
                return None;
            }
            if let Some(m) = first_str(msg, &["model"]) {
                state.last_model = m;
            }
            let usage = msg.get("usage").and_then(Value::as_object)?;
            build_pi_usage_event(agent, path_base, typ, rec, Some(msg), usage, state)
        }
        "compaction" => {
            let usage = rec.get("usage").and_then(Value::as_object)?;
            build_pi_usage_event(agent, path_base, typ, rec, None, usage, state)
        }
        _ => None,
    }
}

fn build_pi_usage_event(
    agent: &str,
    path_base: &str,
    typ: &str,
    rec: &Map<String, Value>,
    msg: Option<&Map<String, Value>>,
    usage: &Map<String, Value>,
    state: &mut PiLineState,
) -> Option<UsageEvent> {
    let in_tok = first_i64(usage, &["input", "inputTokens"])
        .unwrap_or(0)
        .max(0);
    let raw_out = first_i64(usage, &["output", "outputTokens"])
        .unwrap_or(0)
        .max(0);
    let cw = first_i64(usage, &["cacheWrite", "cacheWriteTokens"])
        .unwrap_or(0)
        .max(0);
    let ch = first_i64(usage, &["cacheRead", "cacheReadTokens"])
        .unwrap_or(0)
        .max(0);
    let raw_re = first_i64(usage, &["reasoning", "reasoningTokens"])
        .unwrap_or(0)
        .max(0);

    // `omp` 与 `omo` 将推理词元计入 `output` 子集；`pi` 与 `openclaw` 维持历史独立口径。
    let reasoning_subset = matches!(agent, "omp" | "omo") && raw_re > 0;
    let (out_tok, re_tok) = normalize_disjoint_output(raw_out, raw_re, reasoning_subset);
    if in_tok == 0 && out_tok == 0 && cw == 0 && ch == 0 && re_tok == 0 {
        return None;
    }

    let reported_cost_usd = usage
        .get("cost")
        .and_then(Value::as_object)
        .and_then(|c| first_f64(c, &["total"]))
        .or_else(|| first_f64(usage, &["costUSD", "cost_usd", "cost"]))
        .and_then(positive_finite_f64);

    let dur_ms = msg
        .and_then(|m| first_i64(m, &["duration", "durationMs", "duration_ms"]))
        .or_else(|| first_i64(rec, &["duration", "durationMs", "duration_ms"]))
        .unwrap_or(0)
        .max(0);
    let ttft_ms = msg
        .and_then(|m| first_i64(m, &["ttft", "ttftMs", "ttft_ms"]))
        .or_else(|| first_i64(rec, &["ttft", "ttftMs", "ttft_ms"]))
        .unwrap_or(0)
        .max(0);
    let streaming_ms = if dur_ms > ttft_ms && ttft_ms > 0 {
        dur_ms.saturating_sub(ttft_ms)
    } else {
        0
    };

    let msg_model = msg.and_then(|m| first_str(m, &["model"]));
    let explicit_resp = msg
        .and_then(|m| first_str(m, &["responseModel", "response_model"]))
        .or_else(|| first_str(rec, &["responseModel", "response_model"]));
    let response_model = explicit_resp
        .as_deref()
        .and_then(sanitize_response_model)
        .or_else(|| {
            if agent == "openclaw" {
                msg_model.as_deref().and_then(sanitize_response_model)
            } else {
                None
            }
        });

    let model = msg_model
        .filter(|s| !s.is_empty())
        .or_else(|| (!state.last_model.is_empty()).then(|| state.last_model.clone()))
        .unwrap_or_else(|| String::from("unknown"));

    let occurred_at_ms = msg
        .and_then(|m| parse_time_field_ms(m, "timestamp"))
        .or_else(|| parse_time_field_ms(rec, "timestamp"))
        .unwrap_or_else(now_timestamp_ms);

    let id_part = if typ == "message" {
        msg.and_then(|m| m.get("timestamp"))
            .and_then(Value::as_f64)
            .filter(|f| f.is_finite() && *f > 0.0)
            .map(|f| (f as i64).to_string())
    } else {
        None
    }
    .or_else(|| first_str(rec, &["id"]))
    .or_else(|| first_str(rec, &["timestamp"]))
    .unwrap_or_else(|| occurred_at_ms.to_string());

    // `openclaw` 去重键不依赖文件名，保证从旧版 sessions/*.jsonl 迁移到 SQLite 时键完全一致。
    let dedupe_key = if agent == "openclaw" {
        format!("openclaw:{}:{id_part}", state.session_id)
    } else {
        format!("{agent}:{path_base}:{id_part}")
    };

    let is_turn_start = if state.expect_turn_start {
        state.expect_turn_start = false;
        true
    } else {
        false
    };

    let thinking_level = msg
        .and_then(|m| first_str(m, &["thinkingLevel", "thinking_level"]))
        .or_else(|| first_str(rec, &["thinkingLevel", "thinking_level"]))
        .and_then(|s| sanitize_thinking_level(&s))
        .or_else(|| sanitize_thinking_level(&state.last_thinking_level));

    Some(UsageEvent {
        dedupe_key,
        machine_id: None,
        agent: agent.to_owned(),
        account_key: None,
        model: Some(model),
        response_model,
        thinking_level,
        session_id: (!state.session_id.is_empty()).then(|| state.session_id.clone()),
        parent_session_id: None,
        session_title: (!state.session_title.is_empty()).then(|| state.session_title.clone()),
        cwd: (!state.last_cwd.is_empty()).then(|| state.last_cwd.clone()),
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out_tok,
        reasoning_tokens: re_tok,
        cache_write_tokens: cw,
        cache_write_1h_tokens: 0,
        cache_read_tokens: ch,
        reported_cost_usd,
        duration_ms: dur_ms,
        ttft_ms,
        streaming_ms,
        is_turn_start,
    })
}

/// 增量解析单个 `pi` / `omp` / `omo` / `openclaw-jsonl` 文件。
pub fn parse_pi_family_usage_file(
    path: &Path,
    agent: &str,
    from_offset: u64,
    last_model: &str,
    last_cwd: &str,
    last_thinking_level: &str,
    line_buf: &mut String,
) -> Result<(Vec<UsageEvent>, u64, u64, String, String, String), ProviderError> {
    let path_base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("session.jsonl")
        .to_owned();
    let mut state = PiLineState {
        session_id: pi_session_id_from_path(path),
        last_model: last_model.to_owned(),
        last_thinking_level: last_thinking_level.to_owned(),
        last_cwd: last_cwd.to_owned(),
        session_title: String::new(),
        expect_turn_start: false,
    };

    let mut events = Vec::new();
    let (new_offset, file_size) =
        read_jsonl_incremental(path, from_offset, line_buf, |_off, line| {
            if let Some(ev) = parse_pi_family_line_with_turn(line, agent, &path_base, &mut state) {
                events.push(ev);
            }
        })?;

    Ok((
        events,
        new_offset,
        file_size,
        state.last_model,
        state.last_cwd,
        state.last_thinking_level,
    ))
}

/// `pi` 家族及 `openclaw` 共享的上下文窗口累加状态。
#[derive(Debug, Default)]
pub struct PiContextState {
    pub session_id: String,
    pub model: String,
    pub updated_at_ms: i64,
    pub anchor_tokens: i64,
    pub non_message_tokens: i64,
    pub acc: ContextBucketAccumulator,
    pub tool_names: HashMap<String, String>,
}

/// 将单条 `pi` / `omp` / `omo` / `openclaw` JSON 记录合入上下文窗口累加器。
pub fn apply_pi_family_context_record(
    rec: &Map<String, Value>,
    agent: &str,
    state: &mut PiContextState,
) {
    let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
    if let Some(ts) = parse_time_field_ms(rec, "timestamp") {
        state.updated_at_ms = state.updated_at_ms.max(ts);
    }

    match typ {
        "session" => {
            if agent != "pi" {
                if let Some(id) = first_str(rec, &["id"]) {
                    state.session_id = id;
                }
            }
        }
        "compaction" => {
            let summary_tokens = rec
                .get("summary")
                .map(estimate_any_tokens)
                .unwrap_or(0);
            state.acc.reset_for_compaction(summary_tokens);
            if let Some(after) = first_i64(rec, &["tokensAfter", "tokens_after"]) {
                if after > 0 {
                    state.anchor_tokens = after;
                }
            }
        }
        "branch_summary" => {
            if let Some(summary) = rec.get("summary") {
                state.acc.compaction_summary = state
                    .acc
                    .compaction_summary
                    .saturating_add(estimate_any_tokens(summary));
            }
        }
        "custom_message" => {
            if let Some(content) = rec.get("content") {
                state.acc.system_overhead = state
                    .acc
                    .system_overhead
                    .saturating_add(estimate_any_tokens(content));
            }
        }
        "bashExecution" => {
            let mut toks = 0_i64;
            for k in ["command", "output", "stdout", "stderr"] {
                if let Some(v) = rec.get(k) {
                    toks = toks.saturating_add(estimate_any_tokens(v));
                }
            }
            state.acc.tool_results = state.acc.tool_results.saturating_add(toks);
        }
        "message" => {
            let Some(msg) = rec.get("message").and_then(Value::as_object) else {
                return;
            };
            if let Some(ts) = parse_time_field_ms(msg, "timestamp") {
                state.updated_at_ms = state.updated_at_ms.max(ts);
            }
            if let Some(m) = first_str(msg, &["model"]) {
                state.model = m;
            }
            let role = msg.get("role").and_then(Value::as_str).unwrap_or("").trim();
            if role == "toolResult" {
                let tname = first_str(msg, &["toolName", "name"]).unwrap_or_default();
                let mut toks = 0_i64;
                if let Some(c) = msg.get("content") {
                    toks = toks.saturating_add(estimate_any_tokens(c));
                }
                state.acc.add_tool_tokens(&tname, toks);
            } else if let Some(content) = msg.get("content") {
                classify_anthropic_blocks(role, content, &mut state.tool_names, &mut state.acc);
            }

            if let Some(usage) = msg.get("usage").and_then(Value::as_object) {
                let in_tok = first_i64(usage, &["input", "inputTokens"])
                    .unwrap_or(0)
                    .max(0);
                let cr = first_i64(usage, &["cacheRead", "cacheReadTokens"])
                    .unwrap_or(0)
                    .max(0);
                let cw = first_i64(usage, &["cacheWrite", "cacheWriteTokens"])
                    .unwrap_or(0)
                    .max(0);
                let sum = in_tok.saturating_add(cr).saturating_add(cw);
                if sum > 0 {
                    state.anchor_tokens = sum;
                }
            }
            if let Some(cs) = msg.get("contextSnapshot").and_then(Value::as_object) {
                if let Some(pt) = first_i64(cs, &["promptTokens", "prompt_tokens"]) {
                    if pt > 0 && state.anchor_tokens <= 0 {
                        state.anchor_tokens = pt;
                    }
                }
                if let Some(nm) = first_i64(cs, &["nonMessageTokens", "non_message_tokens"]) {
                    if nm > 0 {
                        state.non_message_tokens = nm;
                    }
                }
            }
        }
        _ => {}
    }
}

/// 将 `PiContextState` 收口为最终的 `SessionContextBreakdown`（含 OMP `nonMessageTokens` 精准缩放规则）。
pub fn finalize_pi_context_breakdown(
    agent: &str,
    state: &PiContextState,
    source: ContextBreakdownSource,
    fallback_updated_ms: i64,
) -> Option<SessionContextBreakdown> {
    let mut snap = SessionContextBreakdown {
        agent: agent.to_owned(),
        session_id: state.session_id.clone(),
        model: (!state.model.is_empty()).then(|| state.model.clone()),
        context_used: 0,
        context_limit: 0,
        request_budget: 0,
        source,
        updated_at_ms: if state.updated_at_ms > 0 {
            state.updated_at_ms
        } else {
            fallback_updated_ms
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
    state.acc.copy_into(&mut snap);

    if agent == "omp" && state.non_message_tokens > 0 && state.anchor_tokens > state.non_message_tokens
    {
        // OMP 提供了精确的 nonMessageTokens，先将对话桶按比例缩放到消息预算，再叠加精确系统开销。
        let msg_target = state.anchor_tokens.saturating_sub(state.non_message_tokens);
        scale_buckets_to_target(&mut snap, msg_target);
        snap.system_overhead = snap
            .system_overhead
            .saturating_add(state.non_message_tokens);
        snap.context_used = state.anchor_tokens;
        return (snap.context_used > 0 && snap.total_bucket_tokens() > 0).then_some(snap);
    }

    reconcile_context_breakdown(&mut snap, state.anchor_tokens, true).then_some(snap)
}

/// 从单个 `pi` / `omp` / `omo` / `openclaw-jsonl` 文件提取上下文窗口构成快照。
pub fn parse_pi_family_context_breakdown(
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
    let mut state = PiContextState {
        session_id: pi_session_id_from_path(path),
        tool_names: HashMap::with_capacity(16),
        ..PiContextState::default()
    };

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
            apply_pi_family_context_record(&rec, agent, &mut state);
        }
    }

    let fallback_ts = file_mtime_ms(&meta);
    Ok(finalize_pi_context_breakdown(
        agent,
        &state,
        ContextBreakdownSource::Estimated,
        fallback_ts,
    ))
}

fn extract_text_from_content(content: &Value) -> String {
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

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{parse_pi_family_context_breakdown, parse_pi_family_usage_file};

    #[test]
    fn pi_vs_omp_reasoning_and_session_id_rules() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("1765000000_sess-file-id.jsonl");
        let content = concat!(
            "{\"type\":\"session\",\"id\":\"sess-inner-id\",\"cwd\":\"/work/app\"}\n",
            "{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"high\"}\n",
            "{\"type\":\"message\",\"timestamp\":1765000001000,\"message\":{\"role\":\"user\",\"content\":\"修复状态栏\" }}\n",
            "{\"type\":\"message\",\"id\":\"m1\",\"timestamp\":1765000002000,\"message\":{\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"thinkingLevel\":\"max\",\"timestamp\":1765000002000,\"content\":\"done\",\"usage\":{\"input\":1000,\"output\":500,\"reasoning\":200,\"cacheRead\":3000,\"cacheWrite\":100},\"duration\":1200,\"ttft\":300,\"contextSnapshot\":{\"nonMessageTokens\":400}}}\n"
        );
        fs::write(&path, content)?;

        let mut buf = String::new();
        let (pi_events, _, _, _, _, pi_tl) =
            parse_pi_family_usage_file(&path, "pi", 0, "", "", "", &mut buf)?;
        assert_eq!(pi_events.len(), 1);
        let pi_ev = pi_events.first().ok_or("missing pi event")?;
        // pi 保留文件名会话 ID，推理词元不从 output 中扣除。
        assert_eq!(pi_ev.session_id.as_deref(), Some("sess-file-id"));
        assert_eq!(pi_ev.output_tokens, 500);
        assert_eq!(pi_ev.reasoning_tokens, 200);
        assert_eq!(pi_ev.thinking_level.as_deref(), Some("max"));
        assert_eq!(pi_tl, "high");
        assert_eq!(pi_ev.dedupe_key, "pi:1765000000_sess-file-id.jsonl:1765000002000");

        let (omp_events, _, _, _, _, _) =
            parse_pi_family_usage_file(&path, "omp", 0, "", "", "", &mut buf)?;
        let omp_ev = omp_events.first().ok_or("missing omp event")?;
        // omp 使用记录内 session.id，并从 output 中扣除推理子集。
        assert_eq!(omp_ev.session_id.as_deref(), Some("sess-inner-id"));
        assert_eq!(omp_ev.output_tokens, 300);
        assert_eq!(omp_ev.reasoning_tokens, 200);
        assert_eq!(omp_ev.streaming_ms, 900);

        let ctx = parse_pi_family_context_breakdown(&path, "omp", &mut buf)?
            .ok_or("missing omp context")?;
        assert_eq!(ctx.context_used, 4100);
        assert_eq!(ctx.system_overhead, 400);
        assert_eq!(ctx.total_bucket_tokens(), 4100);
        Ok(())
    }
}
