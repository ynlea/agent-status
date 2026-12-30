//! Cline、Roo Code 与 Kilo Code（VS Code 扩展 `ui_messages.json`、Cline CLI v3 与 Kilo CLI SQLite 发现）用量及上下文解析器。

use std::fs::{self, File};
use std::io::BufReader;
use std::path::{Path, PathBuf};

use core_types::common::now_timestamp_ms;
use core_types::usage::{ContextBreakdownSource, SessionContextBreakdown, UsageEvent};
use foldhash::{HashMap, HashMapExt};
use serde_json::{Map, Value};

use crate::context_estimate::{
    classify_anthropic_blocks, estimate_any_tokens, estimate_text_tokens,
    reconcile_context_breakdown, ContextBucketAccumulator, MAX_DOM_CONTEXT_SCAN_BYTES,
};
use crate::summary::clean_session_title_candidate;
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_f64, first_i64, first_non_empty, first_str,
    normalize_disjoint_output, normalize_uncached_input, parse_time_field_ms, positive_finite_f64,
};
use crate::ProviderError;

const MAX_CLINE_HISTORY_MODEL_BYTES: u64 = 8 * 1024 * 1024;

fn normalize_cline_agent_slug(agent: &str) -> &'static str {
    match agent.trim().to_ascii_lowercase().as_str() {
        "roo" | "roocode" | "roo-code" | "roo code" | "roo-cline" => "roo",
        "kilo" | "kilocode" | "kilo-code" | "kilo code" => "kilo",
        _ => "cline",
    }
}

/// 收集 Cline / Roo Code / Kilo Code 的 `ui_messages.json`、Cline CLI `*.messages.json` 与 Kilo CLI `kilo.db`。
pub fn collect_cline_family_files(
    roots: &[PathBuf],
    agent: &str,
) -> (Vec<PathBuf>, Vec<PathBuf>, Vec<PathBuf>) {
    let agent_slug = normalize_cline_agent_slug(agent);
    let mut ui_files = Vec::new();
    let mut cli_files = Vec::new();
    let mut db_files = Vec::new();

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
            if low == "ui_messages.json" {
                ui_files.push(root.clone());
            } else if low.ends_with(".messages.json") {
                cli_files.push(root.clone());
            } else if agent_slug == "kilo" && low.ends_with(".db") {
                db_files.push(root.clone());
            }
            continue;
        }
        if !meta.is_dir() {
            continue;
        }

        if agent_slug == "kilo" {
            let db_path = root.join("kilo.db");
            if fs::metadata(&db_path).is_ok_and(|m| m.is_file()) {
                db_files.push(db_path);
            }
        }

        let matched = collect_files_recursive(root, |p| {
            let low = p
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            low == "ui_messages.json"
                || (agent_slug == "cline" && low.ends_with(".messages.json"))
                || (agent_slug == "kilo" && low == "kilo.db")
        });

        for p in matched {
            let low = p
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if low == "ui_messages.json" {
                ui_files.push(p);
            } else if low.ends_with(".messages.json") {
                cli_files.push(p);
            } else if low == "kilo.db" {
                db_files.push(p);
            }
        }
    }

    ui_files.sort();
    ui_files.dedup();
    cli_files.sort();
    cli_files.dedup();
    db_files.sort();
    db_files.dedup();
    (ui_files, cli_files, db_files)
}

/// 解析 VS Code `globalStorage` 下 Cline / Roo / Kilo 的 `ui_messages.json`（仅统计 `say == "api_req_started"`）。
pub fn parse_cline_vscode_ui_messages(
    path: &Path,
    agent: &str,
) -> Result<Vec<UsageEvent>, ProviderError> {
    let agent_slug = normalize_cline_agent_slug(agent);
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let Ok(Value::Array(entries)) = serde_json::from_str::<Value>(&raw) else {
        return Ok(Vec::new());
    };
    let fallback_at_ms = fs::metadata(path)
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());

    let task_dir = path.parent();
    let task_id = task_dir
        .and_then(|d| d.file_name())
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty() && *s != ".")
        .unwrap_or("unknown");
    let fallback_model = task_dir
        .map(|d| read_cline_history_model(&d.join("api_conversation_history.json")))
        .unwrap_or_default();

    let mut events = Vec::new();
    let mut expect_turn_start = true;

    for (idx, item) in entries.iter().enumerate() {
        let Some(entry) = item.as_object() else {
            continue;
        };
        let typ = entry.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let say = entry.get("say").and_then(Value::as_str).unwrap_or("").trim();
        if say == "user_feedback" || say == "user_feedback_diff" || (typ == "say" && say == "task")
        {
            expect_turn_start = true;
            continue;
        }
        if typ != "say" || say != "api_req_started" {
            continue;
        }
        let text_raw = entry
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if !text_raw.starts_with('{') {
            continue;
        }
        let Ok(Value::Object(payload)) = serde_json::from_str::<Value>(text_raw) else {
            continue;
        };

        let in_tok = first_i64(&payload, &["tokensIn", "inputTokens", "input_tokens"])
            .unwrap_or(0)
            .max(0);
        let out_tok = first_i64(&payload, &["tokensOut", "outputTokens", "output_tokens"])
            .unwrap_or(0)
            .max(0);
        let cr = first_i64(&payload, &["cacheReads", "cacheReadTokens", "cache_read_tokens"])
            .unwrap_or(0)
            .max(0);
        let cw = first_i64(
            &payload,
            &["cacheWrites", "cacheWriteTokens", "cache_write_tokens"],
        )
        .unwrap_or(0)
        .max(0);
        let re = first_i64(&payload, &["reasoningTokens", "reasoning_tokens"])
            .unwrap_or(0)
            .max(0);
        let cost = first_f64(&payload, &["cost", "totalCost"]).and_then(positive_finite_f64);
        if in_tok == 0 && out_tok == 0 && cr == 0 && cw == 0 && re == 0 && cost.is_none() {
            continue;
        }

        let payload_model = first_str(&payload, &["model", "modelId"]).unwrap_or_default();
        let model = first_non_empty(&[&payload_model, &fallback_model, "unknown"])
            .unwrap_or("unknown")
            .to_owned();
        let occurred_at_ms = parse_time_field_ms(entry, "ts")
            .or_else(|| parse_time_field_ms(entry, "timestamp"))
            .unwrap_or(fallback_at_ms);

        events.push(UsageEvent {
            dedupe_key: format!("{agent_slug}:ui:{task_id}:{idx}:{occurred_at_ms}"),
            machine_id: None,
            agent: agent_slug.to_owned(),
            account_key: None,
            model: Some(model),
            response_model: None,
            thinking_level: None,
            session_id: Some(task_id.to_owned()),
            parent_session_id: None,
            session_title: None,
            cwd: None,
            occurred_at_ms,
            input_tokens: in_tok,
            output_tokens: out_tok,
            reasoning_tokens: re,
            cache_write_tokens: cw,
            cache_write_1h_tokens: 0,
            cache_read_tokens: cr,
            reported_cost_usd: cost,
            duration_ms: 0,
            ttft_ms: 0,
            streaming_ms: 0,
            is_turn_start: expect_turn_start,
        });
        expect_turn_start = false;
    }

    Ok(events)
}

fn read_cline_history_model(path: &Path) -> String {
    let Ok(meta) = fs::metadata(path) else {
        return String::new();
    };
    if !meta.is_file() || meta.len() > MAX_CLINE_HISTORY_MODEL_BYTES {
        return String::new();
    }
    let Ok(raw) = fs::read_to_string(path) else {
        return String::new();
    };
    let Ok(Value::Array(msgs)) = serde_json::from_str::<Value>(&raw) else {
        return String::new();
    };
    for item in msgs.iter().rev() {
        let Some(m) = item.as_object() else {
            continue;
        };
        if let Some(model) = first_str(m, &["model", "modelId"]) {
            return model;
        }
        if let Some(mi) = m.get("modelInfo").and_then(Value::as_object) {
            if let Some(model) = first_str(mi, &["id", "model"]) {
                return model;
            }
        }
    }
    String::new()
}

/// 解析 Cline CLI v3 会话文件（`<sid>.messages.json` 及同目录 `<sid>.json` 清单）。
pub fn parse_cline_cli_messages(path: &Path) -> Result<Vec<UsageEvent>, ProviderError> {
    let raw = fs::read_to_string(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let Ok(Value::Object(doc)) = serde_json::from_str::<Value>(&raw) else {
        return Ok(Vec::new());
    };
    let fallback_at_ms = fs::metadata(path)
        .map(|m| file_mtime_ms(&m))
        .unwrap_or_else(|_| now_timestamp_ms());

    let base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("unknown");
    let stem = base.strip_suffix(".messages.json").unwrap_or(base);
    let manifest: Option<Map<String, Value>> = path
        .parent()
        .map(|dir| dir.join(format!("{stem}.json")))
        .and_then(|mp| fs::read_to_string(mp).ok())
        .and_then(|mraw| serde_json::from_str::<Value>(&mraw).ok())
        .and_then(|v| v.as_object().cloned());

    let sid = first_str(&doc, &["sessionId"])
        .or_else(|| manifest.as_ref().and_then(|m| first_str(m, &["session_id"])))
        .or_else(|| (!stem.is_empty()).then(|| stem.to_owned()))
        .unwrap_or_else(|| String::from("unknown"));
    let cwd = manifest
        .as_ref()
        .and_then(|m| first_str(m, &["workspace_root", "cwd"]))
        .unwrap_or_default();
    let title = manifest
        .as_ref()
        .and_then(|m| m.get("metadata"))
        .and_then(Value::as_object)
        .and_then(|meta| first_str(meta, &["title"]))
        .map(|t| clean_session_title_candidate(&t, 48))
        .unwrap_or_default();
    let mut current_model = manifest
        .as_ref()
        .and_then(|m| first_str(m, &["model"]))
        .unwrap_or_else(|| String::from("unknown"));

    let mut events = Vec::new();
    let mut pending_turn_start = false;
    let mut assistant_idx: usize = 0;

    if let Some(msgs) = doc.get("messages").and_then(Value::as_array) {
        for raw_item in msgs {
            let Some(item) = raw_item.as_object() else {
                continue;
            };
            let role = item
                .get("role")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if role == "user" {
                if item
                    .get("content")
                    .is_some_and(is_cline_human_user_prompt)
                {
                    pending_turn_start = true;
                }
                continue;
            }
            if role != "assistant" {
                continue;
            }
            if let Some(m) = item
                .get("modelInfo")
                .and_then(Value::as_object)
                .and_then(|mi| first_str(mi, &["id"]))
            {
                current_model = m;
            }
            let Some(metrics) = item.get("metrics").and_then(Value::as_object) else {
                continue;
            };
            let raw_in = first_i64(metrics, &["inputTokens", "input_tokens"])
                .unwrap_or(0)
                .max(0);
            let raw_out = first_i64(metrics, &["outputTokens", "output_tokens"])
                .unwrap_or(0)
                .max(0);
            let cr = first_i64(metrics, &["cacheReadTokens", "cache_read_tokens"])
                .unwrap_or(0)
                .max(0);
            let cw = first_i64(metrics, &["cacheWriteTokens", "cache_write_tokens"])
                .unwrap_or(0)
                .max(0);
            let raw_re = first_i64(metrics, &["reasoningTokens", "reasoning_tokens"])
                .unwrap_or(0)
                .max(0);
            // Cline CLI 的 metrics.inputTokens 包含缓存读/写，metrics.outputTokens 包含推理词元。
            let in_tok = normalize_uncached_input(raw_in, cr, cw, true);
            let (out_tok, re_tok) = normalize_disjoint_output(raw_out, raw_re, raw_re > 0);
            let cost = first_f64(metrics, &["cost"]).and_then(positive_finite_f64);
            if in_tok == 0 && out_tok == 0 && re_tok == 0 && cr == 0 && cw == 0 && cost.is_none() {
                continue;
            }

            let occurred_at_ms = parse_time_field_ms(item, "ts")
                .or_else(|| parse_time_field_ms(item, "timestamp"))
                .unwrap_or(fallback_at_ms);
            let msg_id = first_str(item, &["id"]).unwrap_or_else(|| assistant_idx.to_string());

            events.push(UsageEvent {
                dedupe_key: format!("cline-cli:{sid}:{msg_id}"),
                machine_id: None,
                agent: String::from("cline"),
                account_key: None,
                model: Some(current_model.clone()),
                response_model: None,
                thinking_level: None,
                session_id: Some(sid.clone()),
                parent_session_id: None,
                session_title: (!title.is_empty()).then(|| title.clone()),
                cwd: (!cwd.is_empty()).then(|| cwd.clone()),
                occurred_at_ms,
                input_tokens: in_tok,
                output_tokens: out_tok,
                reasoning_tokens: re_tok,
                cache_write_tokens: cw,
                cache_write_1h_tokens: 0,
                cache_read_tokens: cr,
                reported_cost_usd: cost,
                duration_ms: 0,
                ttft_ms: 0,
                streaming_ms: 0,
                is_turn_start: pending_turn_start,
            });
            assistant_idx = assistant_idx.saturating_add(1);
            pending_turn_start = false;
        }
    }

    Ok(events)
}

fn is_cline_human_user_prompt(content: &Value) -> bool {
    match content {
        Value::String(_) => true,
        Value::Array(blocks) => {
            let mut has_text = false;
            for b in blocks {
                let Some(m) = b.as_object() else {
                    continue;
                };
                match m.get("type").and_then(Value::as_str).unwrap_or("").trim() {
                    "tool_result" => return false,
                    "text" => has_text = true,
                    _ => {}
                }
            }
            has_text
        }
        _ => false,
    }
}

/// 结合 `ui_messages.json` 实报锚点与 `api_conversation_history.json` 正文估算上下文窗口构成。
/// 自动跳过被非破坏性压缩或滑动窗口隐藏的 `condenseParent` / `truncationParent` 历史消息。
pub fn parse_cline_ui_context_breakdown(
    path: &Path,
    agent: &str,
) -> Result<Option<SessionContextBreakdown>, ProviderError> {
    let agent_slug = normalize_cline_agent_slug(agent);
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
    let Ok(Value::Array(entries)) =
        serde_json::from_reader::<_, Value>(BufReader::with_capacity(64 * 1024, file))
    else {
        return Ok(None);
    };

    let task_dir = path.parent();
    let task_id = task_dir
        .and_then(|d| d.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("unknown")
        .to_owned();

    let mut anchor = 0_i64;
    let mut model = String::new();
    let mut last_at_ms = 0_i64;

    for item in &entries {
        let Some(entry) = item.as_object() else {
            continue;
        };
        let typ = entry.get("type").and_then(Value::as_str).unwrap_or("").trim();
        let say = entry.get("say").and_then(Value::as_str).unwrap_or("").trim();
        if typ != "say" || say != "api_req_started" {
            continue;
        }
        let text_raw = entry
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if !text_raw.starts_with('{') {
            continue;
        }
        let Ok(Value::Object(payload)) = serde_json::from_str::<Value>(text_raw) else {
            continue;
        };

        let in_tok = first_i64(&payload, &["tokensIn", "inputTokens", "input_tokens"])
            .unwrap_or(0)
            .max(0);
        let cr = first_i64(&payload, &["cacheReads", "cacheReadTokens", "cache_read_tokens"])
            .unwrap_or(0)
            .max(0);
        let cw = first_i64(
            &payload,
            &["cacheWrites", "cacheWriteTokens", "cache_write_tokens"],
        )
        .unwrap_or(0)
        .max(0);
        let cache_sum = cr.saturating_add(cw);
        // Roo/Kilo 新版 tokensIn 已含缓存；Cline 互斥。按保守口径还原当次总上下文输入。
        let ctx_in = if (agent_slug == "roo" || agent_slug == "kilo")
            && in_tok >= cache_sum
            && cache_sum > 0
        {
            in_tok
        } else {
            in_tok.saturating_add(cache_sum)
        };
        if ctx_in > 0 {
            anchor = ctx_in;
        }
        if let Some(m) = first_str(&payload, &["model", "modelId"]) {
            model = m;
        }
        if let Some(ts) = parse_time_field_ms(entry, "ts") {
            last_at_ms = last_at_ms.max(ts);
        }
    }

    if anchor <= 0 {
        return Ok(None);
    }
    // 提前释放 ui_messages.json DOM 树，避免与 api_conversation_history.json 双树并存拉高峰值内存。
    drop(entries);

    let mut acc = ContextBucketAccumulator::default();
    let mut tool_names: HashMap<String, String> = HashMap::with_capacity(16);
    if let Some(hist_path) = task_dir.map(|d| d.join("api_conversation_history.json")) {
        if let Ok(hmeta) = fs::metadata(&hist_path) {
            if hmeta.is_file() && hmeta.len() <= MAX_DOM_CONTEXT_SCAN_BYTES {
                if let Ok(hfile) = File::open(&hist_path) {
                    if let Ok(Value::Array(msgs)) = serde_json::from_reader::<_, Value>(
                        BufReader::with_capacity(64 * 1024, hfile),
                    ) {
                        for item in &msgs {
                            let Some(m) = item.as_object() else {
                                continue;
                            };
                            // 跳过被 Roo/Cline 非破坏性压缩或滑动窗口隐藏的历史消息。
                            if first_str(m, &["condenseParent", "truncationParent"]).is_some() {
                                continue;
                            }
                            if model.is_empty() {
                                if let Some(mm) = first_str(m, &["model", "modelId"]) {
                                    model = mm;
                                }
                            }
                            let is_summary = m
                                .get("isSummary")
                                .and_then(Value::as_bool)
                                .unwrap_or(false)
                                || first_str(m, &["condenseId"]).is_some();
                            if is_summary {
                                let tok = m.get("content").map_or(0, estimate_any_tokens);
                                acc.compaction_summary =
                                    acc.compaction_summary.saturating_add(tok);
                                continue;
                            }
                            let role = m
                                .get("role")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim()
                                .to_ascii_lowercase();
                            if let Some(content) = m.get("content") {
                                classify_anthropic_blocks(
                                    &role,
                                    content,
                                    &mut tool_names,
                                    &mut acc,
                                );
                            }
                            if let Some(rc) = first_str(m, &["reasoning_content"]) {
                                acc.assistant_replies = acc
                                    .assistant_replies
                                    .saturating_add(estimate_text_tokens(&rc));
                            }
                        }
                    }
                }
            }
        }
    }

    let updated_at_ms = if last_at_ms > 0 {
        last_at_ms
    } else {
        file_mtime_ms(&meta)
    };
    let mut snap = SessionContextBreakdown {
        agent: agent_slug.to_owned(),
        session_id: task_id,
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

/// 解析 Cline CLI 3.x（`*.messages.json`，含顶层 `system_prompt`）上下文窗口构成快照。
pub fn parse_cline_cli_context_breakdown(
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

    let base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("unknown");
    let stem = base.strip_suffix(".messages.json").unwrap_or(base);
    let sid = first_str(&doc, &["sessionId"]).unwrap_or_else(|| stem.to_owned());

    let mut acc = ContextBucketAccumulator::default();
    if let Some(sp) = first_str(&doc, &["system_prompt"]) {
        acc.system_prompt = estimate_text_tokens(&sp);
    }

    let mut tool_names: HashMap<String, String> = HashMap::with_capacity(16);
    let mut anchor = 0_i64;
    let mut model = String::new();
    let mut last_at_ms = 0_i64;

    if let Some(msgs) = doc.get("messages").and_then(Value::as_array) {
        for item in msgs {
            let Some(m) = item.as_object() else {
                continue;
            };
            if let Some(ts) = parse_time_field_ms(m, "ts")
                .or_else(|| parse_time_field_ms(m, "timestamp"))
            {
                last_at_ms = last_at_ms.max(ts);
            }
            if let Some(mm) = m
                .get("modelInfo")
                .and_then(Value::as_object)
                .and_then(|mi| first_str(mi, &["id"]))
            {
                model = mm;
            }
            if let Some(metrics) = m.get("metrics").and_then(Value::as_object) {
                if let Some(raw_in) = first_i64(metrics, &["inputTokens", "input_tokens"]) {
                    if raw_in > 0 {
                        anchor = raw_in;
                    }
                }
            }
            let role = m
                .get("role")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            if role == "user" || role == "assistant" {
                if let Some(content) = m.get("content") {
                    classify_anthropic_blocks(&role, content, &mut tool_names, &mut acc);
                }
            }
        }
    }

    let updated_at_ms = if last_at_ms > 0 {
        last_at_ms
    } else {
        file_mtime_ms(&meta)
    };
    let mut snap = SessionContextBreakdown {
        agent: String::from("cline"),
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
        collect_cline_family_files, parse_cline_cli_context_breakdown, parse_cline_cli_messages,
        parse_cline_ui_context_breakdown, parse_cline_vscode_ui_messages,
    };

    #[test]
    fn cline_roo_kilo_ui_condensed_history_skip_and_cli_v3()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let task_dir = dir.path().join("tasks").join("task-1");
        fs::create_dir_all(&task_dir)?;

        let ui_path = task_dir.join("ui_messages.json");
        let ui_body = r#"[
            {"type":"say","say":"api_req_started","ts":"2026-12-05T10:00:00Z","text":"{\"cost\":0.05,\"tokensIn\":1000,\"tokensOut\":150,\"cacheReads\":600,\"cacheWrites\":100}"},
            {"type":"say","say":"text","ts":"2026-12-05T10:00:01Z","text":"ignored"}
        ]"#;
        fs::write(&ui_path, ui_body)?;

        // 含 condenseParent / truncationParent 的历史旧消息必须被跳过，condenseId 摘要归入 compaction_summary
        let huge_hidden = "hidden history text ".repeat(500);
        let hist_body = format!(
            r#"[
                {{"role":"user","condenseParent":"c-1","content":"{huge_hidden}"}},
                {{"role":"assistant","truncationParent":"t-1","content":"{huge_hidden}"}},
                {{"role":"assistant","condenseId":"c-1","content":"Compacted task digest"}},
                {{"role":"user","model":"claude-sonnet-4-5","content":"next step"}}
            ]"#
        );
        fs::write(task_dir.join("api_conversation_history.json"), hist_body)?;

        let (ui_found, _, _) = collect_cline_family_files(&[dir.path().to_path_buf()], "roo");
        assert_eq!(ui_found, vec![ui_path.clone()]);

        let roo_evs = parse_cline_vscode_ui_messages(&ui_path, "roo")?;
        assert_eq!(roo_evs.len(), 1);
        let r0 = roo_evs.first().ok_or("missing roo ev")?;
        assert_eq!(r0.agent, "roo");
        assert_eq!(r0.model.as_deref(), Some("claude-sonnet-4-5"));
        assert_eq!(r0.input_tokens, 1000);
        assert_eq!(r0.reported_cost_usd, Some(0.05));
        assert!(r0.dedupe_key.starts_with("roo:ui:task-1:0:"));

        // Roo tokensIn=1000 >= cache(600+100=700) -> 锚点采用 1000 而非 1700，且跳过隐藏历史消息
        let roo_ctx = parse_cline_ui_context_breakdown(&ui_path, "roo")?
            .ok_or("missing roo context")?;
        assert_eq!(roo_ctx.context_used, 1000);
        assert!(roo_ctx.compaction_summary > 0);
        assert!(roo_ctx.user_messages < 100, "hidden history leaked: {}", roo_ctx.user_messages);
        assert_eq!(roo_ctx.total_bucket_tokens(), 1000);

        // Cline CLI v3
        let cli_dir = dir.path().join("sessions").join("c-sess-1");
        fs::create_dir_all(&cli_dir)?;
        fs::write(
            cli_dir.join("c-sess-1.json"),
            r#"{"session_id":"c-sess-1","model":"glm-5.2","workspace_root":"/work/cline","metadata":{"title":"CLI Job"}}"#,
        )?;
        let msg_path = cli_dir.join("c-sess-1.messages.json");
        let msg_body = r#"{"sessionId":"c-sess-1","system_prompt":"Cline system","messages":[
            {"role":"user","content":[{"type":"text","text":"inspect"}]},
            {"id":"m1","role":"assistant","ts":1764928800000,"modelInfo":{"id":"glm-5.2"},"metrics":{"inputTokens":1000,"outputTokens":100,"reasoningTokens":25,"cacheReadTokens":200,"cacheWriteTokens":50,"cost":0.011}},
            {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1"}]},
            {"id":"m2","role":"assistant","ts":1764928805000,"metrics":{"inputTokens":100,"outputTokens":20}}
        ]}"#;
        fs::write(&msg_path, msg_body)?;

        let cli_evs = parse_cline_cli_messages(&msg_path)?;
        assert_eq!(cli_evs.len(), 2);
        let c0 = cli_evs.first().ok_or("missing cline cli ev0")?;
        assert_eq!(c0.dedupe_key, "cline-cli:c-sess-1:m1");
        assert_eq!(c0.input_tokens, 750);
        assert_eq!(c0.output_tokens, 75);
        assert_eq!(c0.reasoning_tokens, 25);
        assert_eq!(c0.cwd.as_deref(), Some("/work/cline"));
        assert_eq!(c0.session_title.as_deref(), Some("CLI Job"));
        assert!(c0.is_turn_start);
        // tool_result 用户消息不得触发下一条助手消息的 turn_start
        let c1 = cli_evs.get(1).ok_or("missing cline cli ev1")?;
        assert!(!c1.is_turn_start);

        // Cline 的 tokensIn 与 cache 互斥：锚点采用 1000 + 600 + 100 = 1700
        let cline_ctx = parse_cline_ui_context_breakdown(&ui_path, "cline")?
            .ok_or("missing cline context")?;
        assert_eq!(cline_ctx.context_used, 1700);

        // Kilo CLI DB 与 Cline CLI 文件发现验证
        let kilo_root = dir.path().join("kilo-root");
        fs::create_dir_all(&kilo_root)?;
        let kilo_db = kilo_root.join("kilo.db");
        fs::write(&kilo_db, b"")?;
        let (_, _, k_dbs) = collect_cline_family_files(&[kilo_root], "kilo");
        assert_eq!(k_dbs, vec![kilo_db]);

        let cli_ctx = parse_cline_cli_context_breakdown(&msg_path)?
            .ok_or("missing cline cli context")?;
        assert_eq!(cli_ctx.context_used, 100);
        assert!(cli_ctx.system_prompt > 0);
        assert_eq!(cli_ctx.total_bucket_tokens(), 100);
        Ok(())
    }
}
