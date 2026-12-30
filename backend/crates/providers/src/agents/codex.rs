//! Codex CLI `rollout-*.jsonl` 增量用量扫描、累计饱和差分、子代理复放前缀跳过、跨周期 `task_complete` 耗时回填与上下文提取器。

use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};

use chrono::{DateTime, SecondsFormat, Utc};
use core_types::common::now_timestamp_ms;
use core_types::usage::{sanitize_thinking_level, ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    estimate_any_tokens, estimate_map_tokens, estimate_text_tokens, reconcile_context_breakdown,
    ContextBucketAccumulator, MAX_CONTEXT_SCAN_BYTES,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_i64, first_str, parse_time_field_ms,
    read_jsonl_incremental, sanitize_response_model, CodexTotalBaseline, CodexTurnState,
};
use crate::ProviderError;

/// 收集 Codex `sessions` 及同级 `archived_sessions` 目录下的 `rollout-*.jsonl` 文件。
pub fn collect_codex_usage_files(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut scan_dirs = Vec::with_capacity(roots.len() * 2);
    for root in roots {
        scan_dirs.push(root.clone());
        if let Some(parent) = root.parent() {
            let archived = parent.join("archived_sessions");
            if archived.is_dir() {
                scan_dirs.push(archived);
            }
        }
    }

    let mut out = Vec::new();
    for dir in scan_dirs {
        out.extend(collect_files_recursive(&dir, |p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(".jsonl"))
        }));
    }
    out.sort();
    out.dedup();
    out
}

/// 从 `rollout-<stem>.jsonl` 提取规范化会话 ID。
pub fn codex_session_id_from_path(path: &Path) -> String {
    let base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("unknown");
    base.strip_prefix("rollout-")
        .unwrap_or(base)
        .strip_suffix(".jsonl")
        .unwrap_or(base)
        .to_owned()
}

/// 从 Codex `session_meta.payload` 提取父线程标识。
pub fn codex_parent_from_session_meta(payload: &Map<String, Value>) -> Option<String> {
    first_str(payload, &["parent_thread_id", "forked_from_id"]).or_else(|| {
        payload
            .get("source")
            .and_then(Value::as_object)
            .and_then(|s| s.get("subagent"))
            .and_then(Value::as_object)
            .and_then(|sa| sa.get("thread_spawn"))
            .and_then(Value::as_object)
            .and_then(|ts| first_str(ts, &["parent_thread_id"]))
    })
}

/// 从 Codex `turn_context.payload` 按 4 层优先级提取模型名。
pub fn codex_model_from_payload(payload: &Map<String, Value>) -> Option<String> {
    first_str(payload, &["model"])
        .or_else(|| {
            payload
                .get("thread_settings")
                .and_then(Value::as_object)
                .and_then(|ts| first_str(ts, &["model"]))
        })
        .or_else(|| {
            payload
                .get("thread_settings")
                .and_then(Value::as_object)
                .and_then(|ts| ts.get("collaboration_mode"))
                .and_then(Value::as_object)
                .and_then(|cm| cm.get("settings"))
                .and_then(Value::as_object)
                .and_then(|st| first_str(st, &["model"]))
        })
        .or_else(|| {
            payload
                .get("collaboration_mode")
                .and_then(Value::as_object)
                .and_then(|cm| cm.get("settings"))
                .and_then(Value::as_object)
                .and_then(|st| first_str(st, &["model"]))
        })
}

/// 从 Codex `turn_context` 或 `thread_settings_applied` 载荷提取推理强度。
fn codex_effort_from_payload(payload: &Map<String, Value>) -> Option<String> {
    first_str(payload, &["effort", "reasoning_effort"])
        .or_else(|| {
            payload
                .get("thread_settings")
                .and_then(Value::as_object)
                .and_then(|ts| first_str(ts, &["reasoning_effort", "effort"]))
        })
        .or_else(|| {
            payload
                .get("thread_settings")
                .and_then(Value::as_object)
                .and_then(|ts| ts.get("collaboration_mode"))
                .and_then(Value::as_object)
                .and_then(|cm| cm.get("settings"))
                .and_then(Value::as_object)
                .and_then(|st| first_str(st, &["reasoning_effort", "effort"]))
        })
        .or_else(|| {
            payload
                .get("collaboration_mode")
                .and_then(Value::as_object)
                .and_then(|cm| cm.get("settings"))
                .and_then(Value::as_object)
                .and_then(|st| first_str(st, &["reasoning_effort", "effort"]))
        })
        .or_else(|| {
            payload
                .get("item")
                .and_then(Value::as_object)
                .and_then(|item| first_str(item, &["reasoning_effort", "effort"]))
        })
        .and_then(|s| sanitize_thinking_level(&s))
}

/// Codex rollout 元数据（用于构建父子线程索引与复放前缀去重）。
#[derive(Debug, Clone, Default)]
pub struct CodexRolloutMeta {
    pub thread_id: String,
    pub root_timestamp_ms: i64,
    pub parent_thread_id: String,
    pub is_subagent: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct CodexTokenSig {
    input: i64,
    cached: i64,
    output: i64,
    reasoning: i64,
    total: i64,
    has_total: bool,
    has_last: bool,
}

/// 读取 Codex rollout 头部元数据（优先取 `session_meta`，回落文件名尾部 36 位 UUID）。
pub fn read_codex_rollout_meta(path: &Path) -> CodexRolloutMeta {
    let mut meta = CodexRolloutMeta::default();
    let stem = codex_session_id_from_path(path);
    if stem.len() >= 36 {
        let start = stem.len().saturating_sub(36);
        if let Some(tail) = stem.get(start..) {
            if tail.chars().filter(|c| *c == '-').count() == 4 {
                meta.thread_id = tail.to_owned();
            }
        }
    }

    let Ok(file) = File::open(path) else {
        return meta;
    };
    let mut reader = BufReader::new(file.take(64 * 1024));
    let mut line = String::new();
    for _ in 0..32 {
        line.clear();
        let Ok(n) = reader.read_line(&mut line) else {
            break;
        };
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if !trimmed.contains("session_meta") {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if rec.get("type").and_then(Value::as_str) != Some("session_meta") {
            continue;
        }
        if let Some(ts) = parse_time_field_ms(&rec, "timestamp") {
            meta.root_timestamp_ms = ts;
        }
        if let Some(payload) = rec.get("payload").and_then(Value::as_object) {
            if let Some(id) = first_str(payload, &["id"]) {
                meta.thread_id = id;
            }
            if let Some(parent) = codex_parent_from_session_meta(payload) {
                meta.parent_thread_id = parent;
                meta.is_subagent = true;
            }
            if payload
                .get("source")
                .and_then(Value::as_object)
                .is_some_and(|s| s.get("subagent").is_some_and(|v| !v.is_null()))
                || first_str(payload, &["thread_source"]).as_deref() == Some("subagent")
            {
                meta.is_subagent = true;
            }
        }
        break;
    }
    meta
}

/// 构建 `thread_uuid -> rollout_path` 索引（优先保留非子代理根会话路径）。
pub fn build_codex_root_index(files: &[PathBuf]) -> HashMap<String, PathBuf> {
    let mut index: HashMap<String, (PathBuf, bool)> = HashMap::with_capacity(files.len());
    for path in files {
        let meta = read_codex_rollout_meta(path);
        if meta.thread_id.is_empty() {
            continue;
        }
        let replace = match index.get(&meta.thread_id) {
            None => true,
            Some((_, existing_is_sub)) => *existing_is_sub && !meta.is_subagent,
        };
        if replace {
            index.insert(meta.thread_id, (path.clone(), meta.is_subagent));
        }
    }
    index
        .into_iter()
        .map(|(k, (p, _))| (k, p))
        .collect()
}

/// 计算子代理 rollout 顶部复制自父会话的 `token_count` 复放前缀条数。
pub fn compute_codex_replay_skip(
    child_path: &Path,
    root_index: &HashMap<String, PathBuf>,
    line_buf: &mut String,
) -> usize {
    let meta = read_codex_rollout_meta(child_path);
    if !meta.is_subagent || meta.parent_thread_id.is_empty() {
        return 0;
    }
    let Some(parent_path) = root_index.get(&meta.parent_thread_id) else {
        return 0;
    };
    if parent_path == child_path {
        return 0;
    }
    let parent_sigs = collect_codex_token_sigs(parent_path, meta.root_timestamp_ms, line_buf);
    if parent_sigs.is_empty() {
        return 0;
    }
    let child_sigs = collect_codex_token_sigs(child_path, 0, line_buf);
    matching_codex_replay_prefix(&child_sigs, &parent_sigs)
}

fn collect_codex_token_sigs(
    path: &Path,
    max_ts_ms: i64,
    line_buf: &mut String,
) -> Vec<CodexTokenSig> {
    let Ok(file) = File::open(path) else {
        return Vec::new();
    };
    let mut reader = BufReader::new(file);
    let mut out = Vec::new();
    loop {
        line_buf.clear();
        let Ok(n) = reader.read_line(line_buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        if !line_buf.contains("token_count") {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(line_buf.trim()) else {
            continue;
        };
        if rec.get("type").and_then(Value::as_str) != Some("event_msg") {
            continue;
        }
        if max_ts_ms > 0 {
            if let Some(ts) = parse_time_field_ms(&rec, "timestamp") {
                if ts > max_ts_ms {
                    continue;
                }
            }
        }
        let Some(payload) = rec.get("payload").and_then(Value::as_object) else {
            continue;
        };
        if payload.get("type").and_then(Value::as_str) != Some("token_count") {
            continue;
        }
        let Some(info) = payload.get("info").and_then(Value::as_object) else {
            continue;
        };
        let total = info.get("total_token_usage").and_then(Value::as_object);
        let last = info.get("last_token_usage").and_then(Value::as_object);
        let src = total.or(last);
        if let Some(u) = src {
            out.push(CodexTokenSig {
                input: first_i64(u, &["input_tokens"]).unwrap_or(0),
                cached: first_i64(u, &["cached_input_tokens", "cache_read_input_tokens"])
                    .unwrap_or(0),
                output: first_i64(u, &["output_tokens"]).unwrap_or(0),
                reasoning: first_i64(u, &["reasoning_output_tokens"]).unwrap_or(0),
                total: first_i64(u, &["total_tokens"]).unwrap_or(0),
                has_total: total.is_some(),
                has_last: last.is_some(),
            });
        }
    }
    out
}

fn matching_codex_replay_prefix(
    child_sigs: &[CodexTokenSig],
    parent_sigs: &[CodexTokenSig],
) -> usize {
    let mut parent_offset = 0_usize;
    let mut matched = 0_usize;
    for cs in child_sigs {
        let mut found = None;
        for (rel_idx, ps) in parent_sigs.get(parent_offset..).unwrap_or(&[]).iter().enumerate() {
            if ps == cs {
                found = Some(parent_offset.saturating_add(rel_idx));
                break;
            }
        }
        match found {
            Some(pos) => {
                matched = matched.saturating_add(1);
                parent_offset = pos.saturating_add(1);
            }
            None => break,
        }
    }
    matched
}

/// Codex 单次增量扫描状态输出。
#[derive(Debug, Clone)]
pub struct CodexParseResult {
    pub events: Vec<UsageEvent>,
    pub new_offset: u64,
    pub file_size: u64,
    pub last_model: String,
    pub last_cwd: String,
    pub last_parent: String,
    pub last_total: CodexTotalBaseline,
    pub codex_turn: CodexTurnState,
}

/// 记录本步骤内的一条模型输出事件时间，首次命中时锁定步骤起始锚点。
fn codex_mark_step_item(turn_state: &mut CodexTurnState, ts_ns: i64) {
    if ts_ns <= 0 {
        return;
    }
    if turn_state.step_first_item_ns == 0 {
        turn_state.step_start_ns = turn_state.turn_start_ns.max(turn_state.last_tool_output_ns);
        turn_state.step_first_item_ns = ts_ns;
    }
    turn_state.step_last_item_ns = ts_ns;
}

/// 由事件时间戳推算本步 `(ttft_ms, duration_ms)`；缺少锚点时返回 `(0, 0)`。
fn codex_step_timing(turn_state: &CodexTurnState) -> (i64, i64) {
    let start = turn_state.step_start_ns;
    let first = turn_state.step_first_item_ns;
    let last = turn_state.step_last_item_ns;
    if start <= 0 || first <= start || last < first {
        return (0, 0);
    }
    let ttft = (first - start).saturating_add(500_000) / 1_000_000;
    let duration = (last - start).saturating_add(500_000) / 1_000_000;
    (ttft.max(0), duration.max(0))
}

/// 增量解析单个 Codex `rollout-*.jsonl` 文件（含中断偏移前缀恢复、累计饱和差分、子代理复放跳过与跨周期耗时回填）。
#[expect(clippy::too_many_arguments, reason = "显式传递增量游标持久化字段避免隐式状态")]
pub fn parse_codex_usage_file_with_state(
    path: &Path,
    from_offset: u64,
    start_model: &str,
    start_cwd: &str,
    start_parent: &str,
    start_total: Option<CodexTotalBaseline>,
    start_turn: Option<CodexTurnState>,
    replay_skip: usize,
    line_buf: &mut String,
) -> Result<CodexParseResult, ProviderError> {
    let meta = fs::metadata(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = meta.len();
    let effective_offset = if from_offset > file_size {
        0
    } else {
        from_offset
    };

    let mut cur_model = if effective_offset == 0 {
        String::new()
    } else {
        start_model.to_owned()
    };
    let mut cur_cwd = if effective_offset == 0 {
        String::new()
    } else {
        start_cwd.to_owned()
    };
    let mut cur_parent = if effective_offset == 0 {
        String::new()
    } else {
        start_parent.to_owned()
    };
    let mut last_total = if effective_offset == 0 {
        CodexTotalBaseline::default()
    } else {
        start_total.unwrap_or_default()
    };
    let mut turn_state = if effective_offset == 0 {
        CodexTurnState::default()
    } else {
        start_turn.unwrap_or_default()
    };

    // 断点续扫时若模型或累计基线缺失，扫描 [0, effective_offset) 恢复上下文基线，防止误将整场累计用量当作增量上报。
    if effective_offset > 0
        && (cur_model.is_empty() || cur_model == "unknown" || !last_total.valid)
    {
        recover_codex_prefix(
            path,
            effective_offset,
            &mut cur_model,
            &mut cur_cwd,
            &mut cur_parent,
            &mut turn_state.thinking_level,
            &mut last_total,
            line_buf,
        )?;
    }

    let path_base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("rollout.jsonl")
        .to_owned();
    let sid = codex_session_id_from_path(path);

    let mut events: Vec<UsageEvent> = Vec::new();
    let mut session_title = String::new();
    let mut token_ordinal = 0_usize;
    let mut first_in_batch_idx: Option<usize> = None;

    let (new_offset, _) =
        read_jsonl_incremental(path, effective_offset, line_buf, |_off, line| {
            let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(line) else {
                return;
            };
            let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
            let Some(payload) = rec.get("payload").and_then(Value::as_object) else {
                return;
            };

            match typ {
                "session_meta" => {
                    if let Some(c) = first_str(payload, &["cwd"]) {
                        cur_cwd = c;
                    }
                    if let Some(p) = codex_parent_from_session_meta(payload) {
                        cur_parent = p;
                    }
                }
                "turn_context" => {
                    // 回合计时锚点由 task_started / 上一步工具输出维护，复位状态时保留思考等级。
                    let turn_start_ns = turn_state.turn_start_ns;
                    let last_tool_output_ns = turn_state.last_tool_output_ns;
                    let saved_thinking = turn_state.thinking_level.clone();
                    turn_state = CodexTurnState {
                        expect_turn_start: true,
                        turn_start_ns,
                        last_tool_output_ns,
                        thinking_level: codex_effort_from_payload(payload)
                            .unwrap_or(saved_thinking),
                        ..CodexTurnState::default()
                    };
                    first_in_batch_idx = None;
                    if let Some(c) = first_str(payload, &["cwd"]) {
                        cur_cwd = c;
                    }
                    if let Some(m) = codex_model_from_payload(payload) {
                        cur_model = m;
                    }
                }
                "response_item" => {
                    let Some(ts_ns) = parse_rfc3339_ns(&rec, "timestamp") else {
                        return;
                    };
                    let item_type = payload
                        .get("type")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .trim();
                    match item_type {
                        // 工具输出写入时刻即下一轮模型请求的起点。
                        "function_call_output" | "custom_tool_call_output" => {
                            turn_state.last_tool_output_ns = ts_ns;
                        }
                        "reasoning"
                        | "function_call"
                        | "custom_tool_call"
                        | "local_shell_call"
                        | "web_search_call" => {
                            codex_mark_step_item(&mut turn_state, ts_ns);
                        }
                        "message"
                            if payload.get("role").and_then(Value::as_str)
                                == Some("assistant") =>
                        {
                            codex_mark_step_item(&mut turn_state, ts_ns);
                        }
                        _ => {}
                    }
                }
                "event_msg" => {
                    let ptype = payload
                        .get("type")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .trim();
                    match ptype {
                        "task_started" => {
                            if let Some(ts_ns) = parse_rfc3339_ns(&rec, "timestamp") {
                                turn_state.turn_start_ns = ts_ns;
                            }
                            turn_state.step_start_ns = 0;
                            turn_state.step_first_item_ns = 0;
                            turn_state.step_last_item_ns = 0;
                            turn_state.last_tool_output_ns = 0;
                        }
                        "thread_settings_applied" => {
                            if let Some(eff) = codex_effort_from_payload(payload) {
                                turn_state.thinking_level = eff;
                            }
                        }
                        "user_message" => {
                            let turn_start_ns = parse_rfc3339_ns(&rec, "timestamp").unwrap_or(0);
                            let saved_thinking = turn_state.thinking_level.clone();
                            turn_state = CodexTurnState {
                                expect_turn_start: true,
                                turn_start_ns,
                                thinking_level: saved_thinking,
                                ..CodexTurnState::default()
                            };
                            first_in_batch_idx = None;
                            if session_title.is_empty() {
                                if let Some(msg) = first_str(payload, &["message"]) {
                                    session_title = clean_session_title_candidate(&msg, 48);
                                }
                            }
                        }
                        "token_count" => {
                            let Some(info) = payload.get("info").and_then(Value::as_object) else {
                                return;
                            };
                            if let Some(m) = first_str(info, &["model"]) {
                                cur_model = m;
                            }
                            // 本步用量落账：先按事件时间戳取出本步首字与耗时，再切换到下一步锚点。
                            let (step_ttft_ms, step_dur_ms) = codex_step_timing(&turn_state);
                            let step_stream_ms = if step_ttft_ms > 0 && step_dur_ms > step_ttft_ms {
                                step_dur_ms - step_ttft_ms
                            } else {
                                0
                            };
                            turn_state.step_start_ns = 0;
                            turn_state.step_first_item_ns = 0;
                            turn_state.step_last_item_ns = 0;
                            let total = info.get("total_token_usage").and_then(Value::as_object);
                            let last = info.get("last_token_usage").and_then(Value::as_object);
                            if total.is_none() && last.is_none() {
                                return;
                            }

                            token_ordinal = token_ordinal.saturating_add(1);
                            let (raw_in, raw_cached, raw_out, raw_reason, key_in, key_out) =
                                if let Some(tot) = total {
                                    let t_in = first_i64(tot, &["input_tokens"]).unwrap_or(0);
                                    let t_cached = first_i64(
                                        tot,
                                        &["cached_input_tokens", "cache_read_input_tokens"],
                                    )
                                    .unwrap_or(0);
                                    let t_out = first_i64(tot, &["output_tokens"]).unwrap_or(0);
                                    let t_re =
                                        first_i64(tot, &["reasoning_output_tokens"]).unwrap_or(0);
                                    if t_in < 0 || t_cached < 0 || t_out < 0 || t_re < 0 {
                                        return;
                                    }
                                    // 累计值饱和相减：即使上游计数短时回落也绝不把历史累计总量重算一遍。
                                    let (d_in, d_cached, d_out, d_re) = if last_total.valid {
                                        (
                                            t_in.saturating_sub(last_total.input).max(0),
                                            t_cached.saturating_sub(last_total.cached).max(0),
                                            t_out.saturating_sub(last_total.output).max(0),
                                            t_re.saturating_sub(last_total.reasoning).max(0),
                                        )
                                    } else {
                                        (t_in, t_cached, t_out, t_re)
                                    };
                                    last_total = CodexTotalBaseline {
                                        input: t_in,
                                        cached: t_cached,
                                        output: t_out,
                                        reasoning: t_re,
                                        valid: true,
                                    };
                                    (d_in, d_cached, d_out, d_re, t_in, t_out)
                                } else if let Some(lu) = last {
                                    let l_in = first_i64(lu, &["input_tokens"]).unwrap_or(0);
                                    let l_cached = first_i64(
                                        lu,
                                        &["cached_input_tokens", "cache_read_input_tokens"],
                                    )
                                    .unwrap_or(0);
                                    let l_out = first_i64(lu, &["output_tokens"]).unwrap_or(0);
                                    let l_re =
                                        first_i64(lu, &["reasoning_output_tokens"]).unwrap_or(0);
                                    if l_in < 0 || l_cached < 0 || l_out < 0 || l_re < 0 {
                                        return;
                                    }
                                    (l_in, l_cached, l_out, l_re, l_in, l_out)
                                } else {
                                    return;
                                };

                            // 子代理复放前缀仅推进累计基线，不产出重复事件。
                            if effective_offset == 0 && token_ordinal <= replay_skip {
                                return;
                            }

                            let cached = raw_cached.min(raw_in).max(0);
                            let billed_in = raw_in.saturating_sub(cached).max(0);
                            if billed_in == 0 && raw_out == 0 && raw_reason == 0 && cached == 0 {
                                return;
                            }

                            let occurred_at_ns = parse_rfc3339_ns(&rec, "timestamp")
                                .unwrap_or_else(|| now_timestamp_ms().saturating_mul(1_000_000));
                            let occurred_at_ms = occurred_at_ns / 1_000_000;
                            let at_rfc = format_rfc3339_nano_from_ns(occurred_at_ns);
                            let dedupe_key =
                                format!("codex:{path_base}:{at_rfc}:{key_in}+{key_out}");

                            let model = if cur_model.is_empty() {
                                String::from("unknown")
                            } else {
                                cur_model.clone()
                            };
                            let response_model = first_str(info, &["served_model", "response_model"])
                                .or_else(|| first_str(payload, &["served_model", "response_model"]))
                                .as_deref()
                                .and_then(sanitize_response_model);

                            let is_turn_start = if turn_state.expect_turn_start {
                                turn_state.expect_turn_start = false;
                                true
                            } else {
                                false
                            };
                            let clean_parent = if !cur_parent.is_empty() && cur_parent != sid {
                                Some(cur_parent.clone())
                            } else {
                                None
                            };

                            let ev = UsageEvent {
                                dedupe_key: dedupe_key.clone(),
                                machine_id: None,
                                agent: String::from("codex"),
                                account_key: None,
                                model: Some(model.clone()),
                                response_model,
                                thinking_level: sanitize_thinking_level(&turn_state.thinking_level),
                                session_id: Some(sid.clone()),
                                parent_session_id: clean_parent.clone(),
                                session_title: (!session_title.is_empty())
                                    .then(|| session_title.clone()),
                                cwd: (!cur_cwd.is_empty()).then(|| cur_cwd.clone()),
                                occurred_at_ms,
                                input_tokens: billed_in,
                                output_tokens: raw_out,
                                reasoning_tokens: raw_reason,
                                cache_write_tokens: 0,
                                cache_write_1h_tokens: 0,
                                cache_read_tokens: cached,
                                reported_cost_usd: None,
                                duration_ms: step_dur_ms,
                                ttft_ms: step_ttft_ms,
                                streaming_ms: step_stream_ms,
                                is_turn_start,
                            };

                            turn_state.event_count = turn_state.event_count.saturating_add(1);
                            if turn_state.event_count == 1 {
                                turn_state.dedupe_key = dedupe_key;
                                turn_state.model = model;
                                turn_state.session_id = sid.clone();
                                turn_state.parent_session_id =
                                    clean_parent.unwrap_or_default();
                                turn_state.cwd = cur_cwd.clone();
                                turn_state.occurred_at_ns = occurred_at_ns;
                                turn_state.input_tokens = billed_in;
                                turn_state.output_tokens = raw_out;
                                turn_state.reasoning_tokens = raw_reason;
                                turn_state.cache_hit_tokens = cached;
                                turn_state.is_turn_start = is_turn_start;
                                first_in_batch_idx = Some(events.len());
                            }
                            events.push(ev);
                        }
                        "task_complete" => {
                            let ttft_ms =
                                first_i64(payload, &["time_to_first_token_ms", "ttft_ms"])
                                    .unwrap_or(0)
                                    .max(0);
                            let dur_ms = first_i64(payload, &["duration_ms", "durationMs"])
                                .unwrap_or(0)
                                .max(0);
                            if turn_state.event_count < 1 || (ttft_ms == 0 && dur_ms == 0) {
                                return;
                            }
                            // 多步回合包含工具执行耗时，仅单步回合才回填 duration_ms；首步始终允许回填 ttft_ms。
                            let apply_dur = if turn_state.event_count == 1 {
                                dur_ms
                            } else {
                                0
                            };
                            let apply_stream = if apply_dur > ttft_ms && ttft_ms > 0 {
                                apply_dur.saturating_sub(ttft_ms)
                            } else {
                                0
                            };

                            if let Some(idx) = first_in_batch_idx {
                                if let Some(ev) = events.get_mut(idx) {
                                    // task_complete 的回合首字是精确值，覆盖解析期按事件时间戳推算的近似值。
                                    if ttft_ms > 0 {
                                        ev.ttft_ms = ttft_ms;
                                    }
                                    if apply_dur > 0 {
                                        ev.duration_ms = apply_dur;
                                        if apply_stream > 0 {
                                            ev.streaming_ms = apply_stream;
                                        }
                                    }
                                }
                            } else if !turn_state.dedupe_key.is_empty()
                                && (ttft_ms > 0 || apply_dur > 0)
                            {
                                // 首步已在上个 5s 周期上报：用完全相同的 dedupe_key 补发计时，依赖服务端幂等更新。
                                events.push(UsageEvent {
                                    dedupe_key: turn_state.dedupe_key.clone(),
                                    machine_id: None,
                                    agent: String::from("codex"),
                                    account_key: None,
                                    model: (!turn_state.model.is_empty())
                                        .then(|| turn_state.model.clone()),
                                    response_model: None,
                                    thinking_level: sanitize_thinking_level(
                                        &turn_state.thinking_level,
                                    ),
                                    session_id: (!turn_state.session_id.is_empty())
                                        .then(|| turn_state.session_id.clone()),
                                    parent_session_id: (!turn_state.parent_session_id.is_empty())
                                        .then(|| turn_state.parent_session_id.clone()),
                                    session_title: (!session_title.is_empty())
                                        .then(|| session_title.clone()),
                                    cwd: (!turn_state.cwd.is_empty())
                                        .then(|| turn_state.cwd.clone()),
                                    occurred_at_ms: turn_state.occurred_at_ns / 1_000_000,
                                    input_tokens: turn_state.input_tokens,
                                    output_tokens: turn_state.output_tokens,
                                    reasoning_tokens: turn_state.reasoning_tokens,
                                    cache_write_tokens: 0,
                                    cache_write_1h_tokens: 0,
                                    cache_read_tokens: turn_state.cache_hit_tokens,
                                    reported_cost_usd: None,
                                    duration_ms: apply_dur,
                                    ttft_ms,
                                    streaming_ms: apply_stream,
                                    is_turn_start: turn_state.is_turn_start,
                                });
                            }
                            turn_state.first_ttft_ms = ttft_ms;
                            turn_state.first_duration_ms = apply_dur;
                        }
                        _ => {}
                    }
                }
                _ => {}
            }
        })?;

    Ok(CodexParseResult {
        events,
        new_offset,
        file_size,
        last_model: cur_model,
        last_cwd: cur_cwd,
        last_parent: cur_parent,
        last_total,
        codex_turn: turn_state,
    })
}

fn recover_codex_prefix(
    path: &Path,
    limit_offset: u64,
    cur_model: &mut String,
    cur_cwd: &mut String,
    cur_parent: &mut String,
    cur_thinking_level: &mut String,
    last_total: &mut CodexTotalBaseline,
    line_buf: &mut String,
) -> Result<(), ProviderError> {
    let file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let mut reader = BufReader::new(file.take(limit_offset));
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
        let typ = rec.get("type").and_then(Value::as_str).unwrap_or("");
        let Some(payload) = rec.get("payload").and_then(Value::as_object) else {
            continue;
        };
        match typ {
            "session_meta" => {
                if let Some(c) = first_str(payload, &["cwd"]) {
                    *cur_cwd = c;
                }
                if let Some(p) = codex_parent_from_session_meta(payload) {
                    *cur_parent = p;
                }
            }
            "turn_context" => {
                if let Some(m) = codex_model_from_payload(payload) {
                    *cur_model = m;
                }
                if let Some(eff) = codex_effort_from_payload(payload) {
                    *cur_thinking_level = eff;
                }
                if let Some(c) = first_str(payload, &["cwd"]) {
                    *cur_cwd = c;
                }
            }
            "event_msg"
                if payload.get("type").and_then(Value::as_str)
                    == Some("thread_settings_applied") =>
            {
                if let Some(eff) = codex_effort_from_payload(payload) {
                    *cur_thinking_level = eff;
                }
            }
            "event_msg"
                if payload.get("type").and_then(Value::as_str) == Some("token_count") =>
            {
                if let Some(info) = payload.get("info").and_then(Value::as_object) {
                    if let Some(m) = first_str(info, &["model"]) {
                        *cur_model = m;
                    }
                    if let Some(tot) = info.get("total_token_usage").and_then(Value::as_object) {
                        *last_total = CodexTotalBaseline {
                            input: first_i64(tot, &["input_tokens"]).unwrap_or(0).max(0),
                            cached: first_i64(
                                tot,
                                &["cached_input_tokens", "cache_read_input_tokens"],
                            )
                            .unwrap_or(0)
                            .max(0),
                            output: first_i64(tot, &["output_tokens"]).unwrap_or(0).max(0),
                            reasoning: first_i64(tot, &["reasoning_output_tokens"])
                                .unwrap_or(0)
                                .max(0),
                            valid: true,
                        };
                    }
                }
            }
            _ => {}
        }
    }
    Ok(())
}

fn parse_rfc3339_ns(rec: &Map<String, Value>, key: &str) -> Option<i64> {
    if let Some(s) = rec.get(key).and_then(Value::as_str) {
        if let Ok(dt) = DateTime::parse_from_rfc3339(s.trim()) {
            return dt.with_timezone(&Utc).timestamp_nanos_opt();
        }
    }
    parse_time_field_ms(rec, key).map(|ms| ms.saturating_mul(1_000_000))
}

fn format_rfc3339_nano_from_ns(ns: i64) -> String {
    let dt = DateTime::from_timestamp_nanos(ns);
    dt.to_rfc3339_opts(SecondsFormat::AutoSi, true)
}

/// 从单个 Codex `rollout-*.jsonl` 提取 11 桶上下文窗口明细。
pub fn parse_codex_context_breakdown(
    path: &Path,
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
    let sid = codex_session_id_from_path(path);
    let mut latest_model = String::new();
    let mut latest_ts = file_mtime_ms(&meta);
    let mut anchor = 0_i64;
    let mut context_limit = 0_i64;
    let mut acc = ContextBucketAccumulator::default();
    let mut call_names: HashMap<String, String> = HashMap::with_capacity(32);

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
        let typ = rec.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let Some(payload) = rec.get("payload").and_then(Value::as_object) else {
            continue;
        };

        match typ {
            "session_meta" => {
                if let Some(bi) = payload.get("base_instructions") {
                    acc.system_prompt = acc.system_prompt.max(estimate_any_tokens(bi));
                }
            }
            "turn_context" => {
                if let Some(m) = codex_model_from_payload(payload) {
                    latest_model = m;
                }
                if let Some(ui) = payload.get("user_instructions") {
                    acc.user_rules = acc.user_rules.max(estimate_any_tokens(ui));
                }
                if let Some(di) = payload.get("developer_instructions") {
                    acc.system_prompt = acc.system_prompt.max(estimate_any_tokens(di));
                }
            }
            "compacted" => {
                let mut sum = 0_i64;
                if let Some(m) = payload.get("message") {
                    sum = sum.saturating_add(estimate_any_tokens(m));
                }
                if let Some(rh) = payload.get("replacement_history") {
                    sum = sum.saturating_add(estimate_any_tokens(rh));
                }
                acc.reset_for_compaction(sum);
            }
            "event_msg" => {
                if payload.get("type").and_then(Value::as_str) == Some("token_count") {
                    if let Some(info) = payload.get("info").and_then(Value::as_object) {
                        if let Some(m) = first_str(info, &["model"]) {
                            latest_model = m;
                        }
                        if let Some(cw) = first_i64(info, &["model_context_window"]) {
                            if cw > 0 {
                                context_limit = cw;
                            }
                        }
                        if let Some(lu) = info.get("last_token_usage").and_then(Value::as_object) {
                            let inp = first_i64(lu, &["input_tokens"]).unwrap_or(0).max(0);
                            if inp > 0 {
                                anchor = inp;
                            }
                        }
                    }
                }
            }
            "response_item" => {
                let ptype = payload.get("type").and_then(Value::as_str).unwrap_or("");
                match ptype {
                    "message" => {
                        let role = payload.get("role").and_then(Value::as_str).unwrap_or("");
                        if let Some(content) = payload.get("content") {
                            let toks = estimate_any_tokens(content);
                            if role == "user" {
                                acc.user_messages = acc.user_messages.saturating_add(toks);
                            } else if role == "developer" || role == "system" {
                                acc.system_prompt = acc.system_prompt.saturating_add(toks);
                            } else {
                                acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
                            }
                        }
                    }
                    "reasoning" => {
                        let toks = estimate_map_tokens(payload);
                        acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
                    }
                    "function_call" | "custom_tool_call" | "mcp_tool_call" => {
                        let name = first_str(payload, &["name", "tool_name"]).unwrap_or_default();
                        if let Some(cid) = first_str(payload, &["call_id", "id"]) {
                            call_names.insert(cid, name.clone());
                        }
                        let mut toks = estimate_text_tokens(&name);
                        for k in ["arguments", "input"] {
                            if let Some(v) = payload.get(k) {
                                toks = toks.saturating_add(estimate_any_tokens(v));
                            }
                        }
                        if ptype == "mcp_tool_call" {
                            acc.mcp_tools = acc.mcp_tools.saturating_add(toks);
                        } else {
                            acc.add_tool_tokens(&name, toks);
                        }
                    }
                    "function_call_output" | "custom_tool_call_output" | "mcp_tool_call_output" => {
                        let cid = first_str(payload, &["call_id", "id"]).unwrap_or_default();
                        let name = call_names.get(&cid).map(String::as_str).unwrap_or("");
                        let toks = payload
                            .get("output")
                            .map(estimate_any_tokens)
                            .unwrap_or(0);
                        if ptype == "mcp_tool_call_output" {
                            acc.mcp_tools = acc.mcp_tools.saturating_add(toks);
                        } else {
                            acc.add_tool_tokens(name, toks);
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    let mut snap = SessionContextBreakdown {
        agent: String::from("codex"),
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

#[cfg(test)]
mod tests {
    use std::fs;
    use std::io::Write;

    use super::{
        build_codex_root_index, compute_codex_replay_skip, parse_codex_usage_file_with_state,
    };

    #[test]
    fn codex_saturating_delta_prefix_recovery_and_cross_tick_task_complete(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("rollout-2026-12-14-sess1.jsonl");
        let tick1 = concat!(
            "{\"type\":\"turn_context\",\"timestamp\":\"2026-12-14T10:00:00Z\",\"payload\":{\"model\":\"gpt-5.2\",\"cwd\":\"/work\"}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:01Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":800,\"output_tokens\":20,\"reasoning_output_tokens\":5},\"last_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":800,\"output_tokens\":20,\"reasoning_output_tokens\":5}}}}\n",
            // 相同 total_token_usage 重复行不应二次计费
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:02Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":800,\"output_tokens\":20,\"reasoning_output_tokens\":5},\"last_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":800,\"output_tokens\":20,\"reasoning_output_tokens\":5}}}}\n"
        );
        fs::write(&path, tick1)?;

        let mut buf = String::new();
        let res1 = parse_codex_usage_file_with_state(&path, 0, "", "", "", None, None, 0, &mut buf)?;
        assert_eq!(res1.events.len(), 1);
        let ev1 = res1.events.first().ok_or("missing ev1")?;
        assert_eq!(ev1.input_tokens, 200);
        assert_eq!(ev1.cache_read_tokens, 800);
        assert_eq!(ev1.output_tokens, 20);
        assert_eq!(ev1.reasoning_tokens, 5);
        assert_eq!(ev1.model.as_deref(), Some("gpt-5.2"));

        // Tick 2: 追加 task_complete -> 跨周期同 dedupe_key 回填 ttft + duration（因为 EventCount == 1）。
        let mut f = fs::OpenOptions::new().append(true).open(&path)?;
        f.write_all(
            b"{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:04Z\",\"payload\":{\"type\":\"task_complete\",\"time_to_first_token_ms\":300,\"duration_ms\":1500}}\n",
        )?;
        drop(f);

        let res2 = parse_codex_usage_file_with_state(
            &path,
            res1.new_offset,
            &res1.last_model,
            &res1.last_cwd,
            &res1.last_parent,
            Some(res1.last_total),
            Some(res1.codex_turn),
            0,
            &mut buf,
        )?;
        assert_eq!(res2.events.len(), 1);
        let ev2 = res2.events.first().ok_or("missing ev2")?;
        assert_eq!(ev2.dedupe_key, ev1.dedupe_key);
        assert_eq!(ev2.ttft_ms, 300);
        assert_eq!(ev2.duration_ms, 1500);
        assert_eq!(ev2.streaming_ms, 1200);

        // 累计回落测试（1000 -> 800 -> 1200）：饱和相减得 0 与 +400，绝不重发 1200。
        let dip_path = dir.path().join("rollout-dip.jsonl");
        fs::write(
            &dip_path,
            concat!(
                "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:01Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":0,\"output_tokens\":10}}}}\n",
                "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:02Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":800,\"cached_input_tokens\":0,\"output_tokens\":10}}}}\n",
                "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:03Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1200,\"cached_input_tokens\":0,\"output_tokens\":10}}}}\n"
            ),
        )?;
        let dip_res =
            parse_codex_usage_file_with_state(&dip_path, 0, "", "", "", None, None, 0, &mut buf)?;
        assert_eq!(dip_res.events.len(), 2);
        assert_eq!(dip_res.events.get(1).map(|e| e.input_tokens), Some(400));

        // 子代理复放前缀跳过测试
        let parent_p = dir
            .path()
            .join("rollout-2026-12-14-11111111-1111-1111-1111-111111111111.jsonl");
        let child_p = dir
            .path()
            .join("rollout-2026-12-14-22222222-2222-2222-2222-222222222222.jsonl");
        fs::write(
            &parent_p,
            concat!(
                "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-14T09:00:00Z\",\"payload\":{\"id\":\"11111111-1111-1111-1111-111111111111\"}}\n",
                "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T09:01:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":500,\"cached_input_tokens\":0,\"output_tokens\":50}}}}\n"
            ),
        )?;
        fs::write(
            &child_p,
            concat!(
                "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-14T09:05:00Z\",\"payload\":{\"id\":\"22222222-2222-2222-2222-222222222222\",\"parent_thread_id\":\"11111111-1111-1111-1111-111111111111\"}}\n",
                "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T09:01:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":500,\"cached_input_tokens\":0,\"output_tokens\":50}}}}\n",
                "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T09:06:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":700,\"cached_input_tokens\":0,\"output_tokens\":80}}}}\n"
            ),
        )?;
        let root_idx = build_codex_root_index(&[parent_p, child_p.clone()]);
        let skip = compute_codex_replay_skip(&child_p, &root_idx, &mut buf);
        assert_eq!(skip, 1);
        let child_res =
            parse_codex_usage_file_with_state(&child_p, 0, "", "", "", None, None, skip, &mut buf)?;
        assert_eq!(child_res.events.len(), 1);
        assert_eq!(child_res.events.first().map(|e| e.input_tokens), Some(200));
        assert_eq!(child_res.events.first().map(|e| e.output_tokens), Some(30));
        Ok(())
    }

    /// 多步回合：每步按事件时间戳推算首字与耗时（≈ 每步均有 TPS），单步回合由 task_complete 精确覆盖。
    #[test]
    fn codex_multistep_step_timing_from_event_timestamps(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("rollout-2026-12-14-steps.jsonl");
        let body = concat!(
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:00Z\",\"payload\":{\"type\":\"task_started\"}}\n",
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:00.100Z\",\"payload\":{\"type\":\"message\",\"role\":\"user\"}}\n",
            "{\"type\":\"turn_context\",\"timestamp\":\"2026-12-14T10:00:00.200Z\",\"payload\":{\"model\":\"gpt-6.3-astra\"}}\n",
            // 第一步：02.000 首字 -> 03.000 结束，工具 05.500 返回
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:02.000Z\",\"payload\":{\"type\":\"reasoning\"}}\n",
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:03.000Z\",\"payload\":{\"type\":\"custom_tool_call\"}}\n",
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:05.500Z\",\"payload\":{\"type\":\"custom_tool_call_output\"}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:05.501Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":0,\"output_tokens\":100},\"last_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":0,\"output_tokens\":100}}}}\n",
            // 第二步：07.000 首字 -> 09.000 结束
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:07.000Z\",\"payload\":{\"type\":\"reasoning\"}}\n",
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:09.000Z\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\"}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:09.001Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1500,\"cached_input_tokens\":0,\"output_tokens\":150},\"last_token_usage\":{\"input_tokens\":500,\"cached_input_tokens\":0,\"output_tokens\":50}}}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:09.100Z\",\"payload\":{\"type\":\"task_complete\",\"time_to_first_token_ms\":2000,\"duration_ms\":9100}}\n"
        );
        fs::write(&path, body)?;

        let mut buf = String::new();
        let res = parse_codex_usage_file_with_state(&path, 0, "", "", "", None, None, 0, &mut buf)?;
        assert_eq!(res.events.len(), 2);
        let ev1 = res.events.first().ok_or("missing ev1")?;
        assert_eq!(ev1.ttft_ms, 2000);
        assert_eq!(ev1.duration_ms, 3000);
        assert_eq!(ev1.streaming_ms, 1000);
        assert!(ev1.is_turn_start);
        let ev2 = res.events.get(1).ok_or("missing ev2")?;
        assert_eq!(ev2.ttft_ms, 1500);
        assert_eq!(ev2.duration_ms, 3500);
        assert_eq!(ev2.streaming_ms, 2000);
        assert!(!ev2.is_turn_start);
        Ok(())
    }

    /// 单步回合：task_complete 的精确耗时覆盖解析期推算值，工具输出不污染下一步。
    #[test]
    fn codex_single_step_task_complete_overrides_derived_timing(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("rollout-2026-12-14-single.jsonl");
        let body = concat!(
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:00Z\",\"payload\":{\"type\":\"task_started\"}}\n",
            "{\"type\":\"turn_context\",\"timestamp\":\"2026-12-14T10:00:00.100Z\",\"payload\":{\"model\":\"gpt-6.3-astra\",\"effort\":\"xhigh\"}}\n",
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:02.000Z\",\"payload\":{\"type\":\"reasoning\"}}\n",
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-14T10:00:03.000Z\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\"}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:03.001Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":0,\"output_tokens\":100},\"last_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":0,\"output_tokens\":100}}}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-14T10:00:03.100Z\",\"payload\":{\"type\":\"task_complete\",\"time_to_first_token_ms\":2100,\"duration_ms\":3300}}\n"
        );
        fs::write(&path, body)?;

        let mut buf = String::new();
        let res = parse_codex_usage_file_with_state(&path, 0, "", "", "", None, None, 0, &mut buf)?;
        assert_eq!(res.events.len(), 1);
        let ev = res.events.first().ok_or("missing ev")?;
        assert_eq!(ev.ttft_ms, 2100);
        assert_eq!(ev.duration_ms, 3300);
        assert_eq!(ev.streaming_ms, 1200);
        assert_eq!(ev.thinking_level.as_deref(), Some("xhigh"));
        Ok(())
    }
}
