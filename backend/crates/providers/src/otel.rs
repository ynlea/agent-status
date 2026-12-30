//! 可选本地 OTel 遥测计时补丁发现、OTLP/扁平 JSONL 增量解析与 15 秒窗口打分回填引擎。

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use core_types::usage::{timing_session_ids_compatible, UsageEvent, UsageTimingPatch};
use foldhash::{HashSet, HashSetExt};
use serde_json::{Map, Value};

use crate::config::{split_expanded_paths, MonitorConfig};
use crate::orca_wsl::expand_home_path;
use crate::usage_common::{
    collect_files_recursive, file_mtime_ms, first_f64, first_i64, first_str,
    parse_flexible_timestamp_ms, parse_time_field_ms, sanitize_response_model, unix_smart_time_ms,
    value_as_f64, value_as_i64,
};
use crate::ProviderError;

const OTEL_MATCH_WINDOW_MS: i64 = 15_000;

/// 发现本地可选 OTel 导出文件（手工 `otel_files` + `usage_dirs["<agent>-otel"]` + 环境变量与各代理配置文件）。
pub fn discover_local_otel_files(cfg: &MonitorConfig) -> BTreeMap<String, Vec<PathBuf>> {
    let mut by_agent: BTreeMap<String, Vec<PathBuf>> = BTreeMap::new();
    let home = cfg.home_dir();

    let mut add_target = |agent: &str, raw_target: &str| {
        let slug = agent.trim().to_ascii_lowercase();
        if slug.is_empty() || raw_target.trim().is_empty() {
            return;
        }
        for path in split_expanded_paths(raw_target, home.as_deref()) {
            let expanded = expand_otel_path(&path);
            let entry = by_agent.entry(slug.clone()).or_default();
            entry.extend(expanded);
        }
    };

    for (agent, raw) in &cfg.otel_files {
        add_target(agent, raw);
    }
    for (key, raw) in &cfg.usage_dirs {
        let lower = key.trim().to_ascii_lowercase();
        if let Some(agent) = lower.strip_suffix("-otel") {
            add_target(agent, raw);
        }
    }

    if cfg.usage_auto_discover {
        const ENV_PAIRS: [(&str, &str); 5] = [
            ("qwen", "QWEN_TELEMETRY_OUTFILE"),
            ("gemini", "GEMINI_TELEMETRY_OUTFILE"),
            ("codex", "CODEX_OTEL_FILE"),
            ("copilot", "COPILOT_OTEL_FILE_EXPORTER_PATH"),
            ("claude", "CLAUDE_OTEL_FILE"),
        ];
        for (agent, env_key) in ENV_PAIRS {
            if let Ok(val) = std::env::var(env_key) {
                if !val.trim().is_empty() {
                    add_target(agent, &val);
                }
            }
        }

        if let Some(ref h) = home {
            if let Some(outfile) = read_settings_telemetry_outfile(&h.join(".qwen").join("settings.json")) {
                let p = expand_home_path(&outfile, Some(h));
                by_agent
                    .entry(String::from("qwen"))
                    .or_default()
                    .extend(expand_otel_path(&p));
            }
            if let Some(outfile) =
                read_settings_telemetry_outfile(&h.join(".gemini").join("settings.json"))
            {
                let p = expand_home_path(&outfile, Some(h));
                by_agent
                    .entry(String::from("gemini"))
                    .or_default()
                    .extend(expand_otel_path(&p));
            }
            if let Some(outfile) = read_codex_toml_otel_file(&h.join(".codex").join("config.toml"))
            {
                let p = expand_home_path(&outfile, Some(h));
                by_agent
                    .entry(String::from("codex"))
                    .or_default()
                    .extend(expand_otel_path(&p));
            }
        }
    }

    // 本机 OTLP 接收器落盘文件（Codex 等代理推送的遥测），与文件式 OTel 发现互为补充。
    if cfg.otel_receiver_enabled() {
        let receiver_file = cfg.effective_otel_receiver_file();
        if !receiver_file.as_os_str().is_empty() && receiver_file.is_file() {
            by_agent
                .entry(String::from("codex"))
                .or_default()
                .push(receiver_file);
        }
    }


    for paths in by_agent.values_mut() {
        paths.sort();
        paths.dedup();
    }
    by_agent.retain(|_, paths| !paths.is_empty());
    by_agent
}

fn expand_otel_path(path: &Path) -> Vec<PathBuf> {
    let Ok(meta) = fs::metadata(path) else {
        return Vec::new();
    };
    if meta.is_file() {
        return vec![path.to_path_buf()];
    }
    if meta.is_dir() {
        return collect_files_recursive(path, |p| {
            p.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| {
                    e.eq_ignore_ascii_case("jsonl")
                        || e.eq_ignore_ascii_case("log")
                        || e.eq_ignore_ascii_case("json")
                })
        });
    }
    Vec::new()
}

fn read_settings_telemetry_outfile(path: &Path) -> Option<String> {
    let raw = fs::read(path).ok()?;
    let stripped = raw.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&raw);
    let parsed: Value = serde_json::from_slice(stripped).ok()?;
    let tel = parsed.get("telemetry")?.as_object()?;
    if tel.get("enabled").and_then(Value::as_bool) == Some(false) {
        return None;
    }
    first_str(tel, &["outfile", "outFile", "file"])
}

fn read_codex_toml_otel_file(path: &Path) -> Option<String> {
    let raw = fs::read_to_string(path).ok()?;
    let doc: toml::Value = toml::from_str(&raw).ok()?;
    let otel = doc.get("otel")?.as_table()?;
    if let Some(p) = extract_toml_otel_path(otel) {
        return Some(p);
    }
    for (_, val) in otel {
        if let Some(sub) = val.as_table() {
            if let Some(p) = extract_toml_otel_path(sub) {
                return Some(p);
            }
        }
    }
    None
}

fn extract_toml_otel_path(tbl: &toml::map::Map<String, toml::Value>) -> Option<String> {
    for key in ["outfile", "file", "file_path", "path"] {
        if let Some(s) = tbl.get(key).and_then(toml::Value::as_str) {
            let t = s.trim();
            if !t.is_empty() {
                return Some(t.to_owned());
            }
        }
    }
    None
}

/// 增量解析本地 OTel JSONL 计时文件（无尾部换行符时若整行已是合法 JSON 对象则直接消费并推进偏移）。
pub fn parse_otel_timing_file(
    path: &Path,
    agent: &str,
    from_offset: u64,
    line_buf: &mut String,
) -> Result<(Vec<UsageTimingPatch>, u64, u64), ProviderError> {
    let mut file = File::open(path).map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let meta = file.metadata().map_err(|source| ProviderError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let file_size = meta.len();
    let fallback_ms = file_mtime_ms(&meta);
    let start_offset = if from_offset > file_size {
        0
    } else {
        from_offset
    };
    // Codex OTel 日志按批分多次上报，请求的 SSE 事件常跨多行/多批到达；
    // 解析时回看一段已消费尾部，保证跨批事件能拼成完整请求（只为新行末尾的请求产出补丁）。
    let read_start = if agent == "codex" {
        start_offset.saturating_sub(CODEX_OTEL_LOOKBACK_BYTES)
    } else {
        start_offset
    };
    file.seek(SeekFrom::Start(read_start))
        .map_err(|source| ProviderError::Io {
            path: path.to_path_buf(),
            source,
        })?;

    let mut reader = BufReader::new(file);
    let mut scan_pos = read_start;
    let mut new_offset = start_offset;
    let mut patches = Vec::new();
    let mut codex_accum = (agent == "codex").then(CodexOtelAccum::default);

    loop {
        line_buf.clear();
        let bytes_read = reader
            .read_line(line_buf)
            .map_err(|source| ProviderError::Io {
                path: path.to_path_buf(),
                source,
            })?;
        if bytes_read == 0 {
            break;
        }
        let bytes = u64::try_from(bytes_read).unwrap_or(0);
        let has_newline = line_buf.ends_with('\n');
        let trimmed = line_buf.trim();
        if !has_newline {
            if trimmed.is_empty() {
                scan_pos = scan_pos.saturating_add(bytes);
                new_offset = new_offset.max(scan_pos);
                break;
            }
            if trimmed.starts_with('{') {
                if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                    scan_pos = scan_pos.saturating_add(bytes);
                    let line_is_new = scan_pos > start_offset;
                    new_offset = new_offset.max(scan_pos);
                    collect_otel_line(
                        &val,
                        agent,
                        fallback_ms,
                        line_is_new,
                        &mut patches,
                        codex_accum.as_mut(),
                    );
                }
            }
            break;
        }

        scan_pos = scan_pos.saturating_add(bytes);
        let line_is_new = scan_pos > start_offset;
        new_offset = new_offset.max(scan_pos);
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            collect_otel_line(
                &val,
                agent,
                fallback_ms,
                line_is_new,
                &mut patches,
                codex_accum.as_mut(),
            );
        }
    }

    if let Some(accum) = codex_accum {
        accum.finish(&mut patches);
    }

    Ok((patches, new_offset, file_size))
}

fn collect_otel_line(
    val: &Value,
    agent: &str,
    fallback_ms: i64,
    line_is_new: bool,
    out: &mut Vec<UsageTimingPatch>,
    codex_accum: Option<&mut CodexOtelAccum>,
) {
    let Some(obj) = val.as_object() else {
        return;
    };
    if let Some(accum) = codex_accum {
        // 回看旧行只用于拼装请求，不重复产出通用补丁。
        accum.push_payload(obj, line_is_new);
    }
    if line_is_new {
        collect_otel_patches_from_value(val, agent, fallback_ms, out);
    }
}

fn collect_otel_patches_from_value(
    val: &Value,
    agent: &str,
    fallback_ms: i64,
    out: &mut Vec<UsageTimingPatch>,
) {
    let Some(obj) = val.as_object() else {
        return;
    };
    let mut handled_nested = false;

    if let Some(rs_arr) = obj.get("resourceSpans").and_then(Value::as_array) {
        handled_nested = true;
        for rs in rs_arr {
            if let Some(ss_arr) = rs.get("scopeSpans").and_then(Value::as_array) {
                for ss in ss_arr {
                    if let Some(spans) = ss.get("spans").and_then(Value::as_array) {
                        for span in spans {
                            if let Some(smap) = span.as_object() {
                                if let Some(p) = parse_otel_record_map(smap, agent, fallback_ms) {
                                    out.push(p);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if let Some(rl_arr) = obj.get("resourceLogs").and_then(Value::as_array) {
        handled_nested = true;
        for rl in rl_arr {
            if let Some(sl_arr) = rl.get("scopeLogs").and_then(Value::as_array) {
                for sl in sl_arr {
                    if let Some(recs) = sl.get("logRecords").and_then(Value::as_array) {
                        for rec in recs {
                            if let Some(rmap) = rec.as_object() {
                                // Codex 业务事件由 CodexOtelAccum 重建，避免把单条日志误当独立计时。
                                if agent == "codex" && is_codex_otel_record(rmap) {
                                    continue;
                                }
                                if let Some(p) = parse_otel_record_map(rmap, agent, fallback_ms) {
                                    out.push(p);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if !handled_nested {
        if let Some(p) = parse_otel_record_map(obj, agent, fallback_ms) {
            out.push(p);
        }
    }
}

/// Codex OTLP 日志里的 `codex.*` 业务事件（`codex.sse_event` / `codex.api_request` 等）。
fn is_codex_otel_record(rec: &Map<String, Value>) -> bool {
    let attrs = otel_attr_map(rec);
    attrs
        .get("event.name")
        .and_then(Value::as_str)
        .is_some_and(|name| name.starts_with("codex."))
}

const CODEX_OTEL_LOOKBACK_BYTES: u64 = 512 * 1024;

#[derive(Default)]
struct CodexOtelAccum {
    sse: Vec<CodexSseLog>,
    api: Vec<CodexApiLog>,
}

struct CodexSseLog {
    ts_ms: i64,
    kind: String,
    duration_ms: i64,
    conversation_id: String,
    model: String,
    line_is_new: bool,
}

struct CodexApiLog {
    end_ms: i64,
    duration_ms: i64,
    conversation_id: String,
}

impl CodexOtelAccum {
    fn push_payload(&mut self, payload: &Map<String, Value>, line_is_new: bool) {
        let Some(rl_arr) = payload.get("resourceLogs").and_then(Value::as_array) else {
            return;
        };
        for rl in rl_arr {
            let Some(sl_arr) = rl.get("scopeLogs").and_then(Value::as_array) else {
                continue;
            };
            for sl in sl_arr {
                let Some(recs) = sl.get("logRecords").and_then(Value::as_array) else {
                    continue;
                };
                for rec in recs {
                    let Some(rmap) = rec.as_object() else {
                        continue;
                    };
                    let attrs = otel_attr_map(rmap);
                    let name = attrs
                        .get("event.name")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let conversation_id = attrs
                        .get("conversation.id")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_owned();
                    if name == "codex.sse_event" {
                        let Some(ts_ms) = otel_log_time_ms(rmap, &attrs) else {
                            continue;
                        };
                        self.sse.push(CodexSseLog {
                            ts_ms,
                            kind: attrs
                                .get("event.kind")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_owned(),
                            duration_ms: first_i64(&attrs, &["duration_ms"]).unwrap_or(0).max(0),
                            conversation_id,
                            model: attrs
                                .get("model")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_owned(),
                            line_is_new,
                        });
                    } else if name == "codex.api_request" {
                        let endpoint = attrs.get("endpoint").and_then(Value::as_str).unwrap_or("");
                        if !endpoint.ends_with("/responses") {
                            continue;
                        }
                        let Some(end_ms) = otel_log_time_ms(rmap, &attrs) else {
                            continue;
                        };
                        self.api.push(CodexApiLog {
                            end_ms,
                            duration_ms: first_i64(&attrs, &["duration_ms"]).unwrap_or(0).max(0),
                            conversation_id,
                        });
                    }
                }
            }
        }
    }

    /// 按会话聚合 SSE 事件重建每次请求的计时补丁；只为本次新读到末尾事件的请求产出。
    fn finish(mut self, out: &mut Vec<UsageTimingPatch>) {
        if self.sse.is_empty() {
            return;
        }
        self.sse.sort_by_key(|e| e.ts_ms);
        let mut by_conv: BTreeMap<String, Vec<CodexSseLog>> = BTreeMap::new();
        for ev in self.sse.drain(..) {
            by_conv
                .entry(ev.conversation_id.clone())
                .or_default()
                .push(ev);
        }
        for (conversation_id, events) in by_conv {
            let mut groups: Vec<Vec<CodexSseLog>> = Vec::new();
            for ev in events {
                let prev_ended = groups.last().is_some_and(|g| {
                    g.last().is_some_and(|last| {
                        matches!(last.kind.as_str(), "response.completed" | "response.failed")
                    })
                });
                if ev.kind == "response.created" || prev_ended || groups.is_empty() {
                    groups.push(Vec::new());
                }
                if let Some(group) = groups.last_mut() {
                    group.push(ev);
                }
            }
            for group in groups {
                if let Some(patch) = codex_request_patch(&conversation_id, &group, &self.api) {
                    out.push(patch);
                }
            }
        }
    }
}

fn is_codex_content_kind(kind: &str) -> bool {
    kind == "response.in_progress"
        || kind.starts_with("response.output_item")
        || kind.starts_with("response.content_part")
        || kind.starts_with("response.output_text")
        || kind.starts_with("response.reasoning")
}

fn codex_request_patch(
    conversation_id: &str,
    group: &[CodexSseLog],
    api: &[CodexApiLog],
) -> Option<UsageTimingPatch> {
    let first = group.first()?;
    let last = group.last()?;
    if !last.line_is_new {
        return None;
    }
    let has_created = group.iter().any(|e| e.kind == "response.created");
    let has_completed = group
        .iter()
        .any(|e| matches!(e.kind.as_str(), "response.completed" | "response.failed"));
    if !has_created || !has_completed {
        return None;
    }
    let first_content = group.iter().find(|e| is_codex_content_kind(&e.kind))?;
    let stream_start_ms = first.ts_ms.saturating_sub(first.duration_ms);
    // api_request 的结束时刻≈SSE 流起点，同会话内取最接近的一条估算请求起点。
    let mut request_start_ms = stream_start_ms;
    let mut best_diff = i64::MAX;
    for entry in api {
        if entry.conversation_id != conversation_id || entry.duration_ms <= 0 {
            continue;
        }
        let diff = (entry.end_ms - stream_start_ms).abs();
        if diff <= 5_000 && diff < best_diff {
            best_diff = diff;
            request_start_ms = entry.end_ms.saturating_sub(entry.duration_ms);
        }
    }
    let ttft_ms = first_content.ts_ms.saturating_sub(request_start_ms).max(0);
    let duration_ms = last.ts_ms.saturating_sub(request_start_ms).max(0);
    if ttft_ms <= 0 || duration_ms <= 0 {
        return None;
    }
    Some(UsageTimingPatch {
        agent: String::from("codex"),
        model: (!first.model.is_empty()).then(|| first.model.clone()),
        response_model: None,
        session_id: (!conversation_id.is_empty()).then(|| conversation_id.to_owned()),
        occurred_at_ms: last.ts_ms,
        input_tokens: 0,
        output_tokens: 0,
        duration_ms,
        ttft_ms,
        streaming_ms: duration_ms.saturating_sub(ttft_ms),
    })
}

fn otel_log_time_ms(rec: &Map<String, Value>, attrs: &Map<String, Value>) -> Option<i64> {
    if let Some(s) = attrs.get("event.timestamp").and_then(Value::as_str) {
        if let Some(ms) = parse_flexible_timestamp_ms(s) {
            return Some(ms);
        }
    }
    parse_otel_time_field(attrs, &["event.timestamp"])
        .or_else(|| parse_otel_time_field(rec, &["timeUnixNano", "observedTimeUnixNano"]))
}

fn otel_attr_map(rec: &Map<String, Value>) -> Map<String, Value> {
    if let Some(attrs) = rec.get("attributes") {
        match attrs {
            Value::Object(map) => return map.clone(),
            Value::Array(items) => {
                let mut out = Map::with_capacity(items.len());
                for item in items {
                    let Some(kv) = item.as_object() else {
                        continue;
                    };
                    let Some(key) = kv.get("key").and_then(Value::as_str) else {
                        continue;
                    };
                    let Some(val) = kv.get("value") else {
                        continue;
                    };
                    let unwrapped = unwrap_otlp_any_value(val);
                    out.insert(key.to_owned(), unwrapped);
                }
                return out;
            }
            _ => {}
        }
    }
    rec.clone()
}

fn unwrap_otlp_any_value(val: &Value) -> Value {
    let Some(obj) = val.as_object() else {
        return val.clone();
    };
    for key in ["stringValue", "intValue", "doubleValue", "boolValue"] {
        if let Some(v) = obj.get(key) {
            return v.clone();
        }
    }
    val.clone()
}

/// 从 OTel Span/Log 对象及其属性字典提取标准化计时三元组 `(duration_ms, ttft_ms, streaming_ms, occurred_at_ms)`。
pub fn extract_otel_timing_from_map(
    rec: &Map<String, Value>,
    attrs: &Map<String, Value>,
    fallback_ms: i64,
) -> (i64, i64, i64, i64) {
    let ttft_ms = first_i64(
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
    .or_else(|| {
        first_i64(
            rec,
            &[
                "ttft_ms",
                "ttftMs",
                "time_to_first_token_ms",
                "first_token_ms",
            ],
        )
    })
    .or_else(|| {
        first_f64(
            attrs,
            &[
                "gen_ai.server.time_to_first_token",
                "gen_ai.response.time_to_first_chunk",
                "github.copilot.time_to_first_chunk",
                "time_to_first_chunk",
            ],
        )
        .filter(|s| *s > 0.0)
        .map(|s| (s * 1000.0).round() as i64)
    })
    .unwrap_or(0)
    .max(0);

    let start_ms = parse_otel_time_field(rec, &["startTime", "startTimeUnixNano", "start_time"])
        .or_else(|| parse_otel_time_field(attrs, &["startTime", "startTimeUnixNano", "start_time"]));
    let end_ms = parse_otel_time_field(rec, &["endTime", "endTimeUnixNano", "end_time"])
        .or_else(|| parse_otel_time_field(attrs, &["endTime", "endTimeUnixNano", "end_time"]));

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
    .or_else(|| {
        first_i64(
            rec,
            &[
                "duration_ms",
                "durationMs",
                "latency_ms",
                "api_latency_ms",
                "total_duration_ms",
            ],
        )
    })
    .or_else(|| parse_hrtime_duration_ms(rec.get("duration")))
    .or_else(|| parse_hrtime_duration_ms(attrs.get("duration")))
    .or_else(|| match (start_ms, end_ms) {
        (Some(s), Some(e)) if e > s => Some(e.saturating_sub(s)),
        _ => None,
    })
    .or_else(|| {
        first_f64(
            attrs,
            &[
                "gen_ai.client.operation.duration",
                "http.client.duration",
                "duration_sec",
            ],
        )
        .filter(|s| *s > 0.0)
        .map(|s| (s * 1000.0).round() as i64)
    })
    .unwrap_or(0)
    .max(0);

    let mut stream_ms = first_i64(
        attrs,
        &["streaming_ms", "streamingMs", "decode_ms", "generation_ms"],
    )
    .or_else(|| {
        first_i64(
            rec,
            &["streaming_ms", "streamingMs", "decode_ms", "generation_ms"],
        )
    })
    .unwrap_or(0)
    .max(0);

    if stream_ms == 0 && ttft_ms > 0 && dur_ms > ttft_ms {
        stream_ms = dur_ms.saturating_sub(ttft_ms);
    }
    if dur_ms == 0 && ttft_ms > 0 && stream_ms > 0 {
        dur_ms = ttft_ms.saturating_add(stream_ms);
    }

    let occurred_at_ms = end_ms
        .or_else(|| {
            parse_otel_time_field(
                rec,
                &["timestamp", "timeUnixNano", "observedTimeUnixNano"],
            )
        })
        .or(start_ms)
        .unwrap_or(fallback_ms);

    (dur_ms, ttft_ms, stream_ms, occurred_at_ms)
}

fn parse_otel_time_field(map: &Map<String, Value>, keys: &[&str]) -> Option<i64> {
    for key in keys {
        let Some(val) = map.get(*key) else {
            continue;
        };
        if let Some(arr) = val.as_array() {
            if let (Some(sec), Some(nsec)) = (
                arr.first().and_then(value_as_i64),
                arr.get(1).and_then(value_as_i64),
            ) {
                if sec > 1_000_000_000 {
                    return Some(sec.saturating_mul(1_000).saturating_add(nsec / 1_000_000));
                }
            }
        } else if let Some(i) = value_as_i64(val) {
            if let Some(ms) = unix_smart_time_ms(i) {
                return Some(ms);
            }
        } else if let Some(s) = val.as_str() {
            if let Some(ms) = parse_flexible_timestamp_ms(s) {
                return Some(ms);
            }
        } else if let Some(ms) = parse_time_field_ms(map, key) {
            return Some(ms);
        }
    }
    None
}

fn parse_hrtime_duration_ms(val: Option<&Value>) -> Option<i64> {
    let v = val?;
    if let Some(arr) = v.as_array() {
        let sec = arr.first().and_then(value_as_i64)?;
        let nsec = arr.get(1).and_then(value_as_i64).unwrap_or(0);
        if sec >= 0 {
            return Some(sec.saturating_mul(1_000).saturating_add(nsec / 1_000_000));
        }
    }
    if let Some(f) = value_as_f64(v) {
        if f > 0.0 {
            return Some(f.round() as i64);
        }
    }
    None
}

fn parse_otel_record_map(
    rec: &Map<String, Value>,
    agent: &str,
    fallback_ms: i64,
) -> Option<UsageTimingPatch> {
    let attrs = otel_attr_map(rec);
    let (dur_ms, ttft_ms, stream_ms, occurred_at_ms) =
        extract_otel_timing_from_map(rec, &attrs, fallback_ms);

    let req_model = first_str(
        &attrs,
        &[
            "gen_ai.request.model",
            "model",
            "llm.request.model",
            "model_name",
        ],
    )
    .or_else(|| first_str(rec, &["model"]));

    let resp_model = first_str(
        &attrs,
        &[
            "gen_ai.response.model",
            "response_model",
            "responseModel",
            "llm.response.model",
        ],
    )
    .or_else(|| first_str(rec, &["response_model", "responseModel"]))
    .as_deref()
    .and_then(sanitize_response_model);

    if dur_ms <= 0 && ttft_ms <= 0 && stream_ms <= 0 && resp_model.is_none() {
        return None;
    }

    let in_tok = first_i64(
        &attrs,
        &[
            "gen_ai.usage.input_tokens",
            "gen_ai.usage.prompt_tokens",
            "input_tokens",
            "prompt_tokens",
        ],
    )
    .unwrap_or(0)
    .max(0);
    let out_tok = first_i64(
        &attrs,
        &[
            "gen_ai.usage.output_tokens",
            "gen_ai.usage.completion_tokens",
            "output_tokens",
            "completion_tokens",
        ],
    )
    .unwrap_or(0)
    .max(0);

    let name = first_str(rec, &["name"])
        .or_else(|| first_str(&attrs, &["event.name"]))
        .or_else(|| first_str(rec, &["event"]))
        .unwrap_or_default()
        .to_ascii_lowercase();

    let is_llm_event = req_model.is_some()
        || resp_model.is_some()
        || in_tok > 0
        || out_tok > 0
        || ttft_ms > 0
        || [
            "llm",
            "api_response",
            "api_request",
            "api.request",
            "gen_ai",
            "chat",
            "sse_event",
            "response.completed",
        ]
        .iter()
        .any(|kw| name.contains(kw));
    if !is_llm_event {
        return None;
    }

    let session_id = first_str(
        &attrs,
        &[
            "session.id",
            "session_id",
            "sessionId",
            "gen_ai.conversation.id",
            "conversation_id",
        ],
    )
    .or_else(|| first_str(rec, &["session_id", "sessionId"]));

    Some(UsageTimingPatch {
        agent: agent.to_owned(),
        model: req_model,
        response_model: resp_model,
        session_id,
        occurred_at_ms,
        input_tokens: in_tok,
        output_tokens: out_tok,
        duration_ms: dur_ms,
        ttft_ms,
        streaming_ms: stream_ms,
    })
}

/// 在内存批次内将 OTel 计时补丁绑定到现有 `UsageEvent`（15 秒窗口打分匹配），返回未命中的剩余补丁交由服务端跨周期回填。
pub fn bind_timing_patches_to_events(
    events: &mut [UsageEvent],
    patches: Vec<UsageTimingPatch>,
) -> Vec<UsageTimingPatch> {
    let mut remaining = Vec::new();
    let mut matched_events = HashSet::with_capacity(patches.len());

    for patch in patches {
        let mut best_idx: Option<usize> = None;
        let mut best_score = -1_i64;
        let mut best_diff_ms = i64::MAX;

        for (idx, ev) in events.iter().enumerate() {
            if matched_events.contains(&idx) {
                continue;
            }
            if !ev.agent.eq_ignore_ascii_case(&patch.agent) {
                continue;
            }
            let diff_ms = ev.occurred_at_ms.saturating_sub(patch.occurred_at_ms).abs();
            if diff_ms > OTEL_MATCH_WINDOW_MS {
                continue;
            }
            let can_fill = (patch.duration_ms > 0 && ev.duration_ms == 0)
                || (patch.ttft_ms > 0 && ev.ttft_ms == 0)
                || (patch.streaming_ms > 0 && ev.streaming_ms == 0)
                || (patch.response_model.is_some() && ev.response_model.is_none());
            if !can_fill {
                continue;
            }

            let patch_sid = patch.session_id.as_deref().unwrap_or("").trim();
            let ev_sid = ev.session_id.as_deref().unwrap_or("").trim();
            if !timing_session_ids_compatible(patch_sid, ev_sid) {
                continue;
            }

            let ev_model = ev.model.as_deref().unwrap_or("");
            let patch_model = patch.model.as_deref().unwrap_or("");
            let patch_resp = patch.response_model.as_deref().unwrap_or("");
            if !otel_models_compatible(patch_model, ev_model)
                && !otel_models_compatible(patch_resp, ev_model)
            {
                continue;
            }

            let mut score = 100_i64;
            if !patch_sid.is_empty()
                && !ev_sid.is_empty()
                && patch_sid.eq_ignore_ascii_case(ev_sid)
            {
                score += 500;
            } else if !patch_sid.is_empty() && !ev_sid.is_empty() {
                score += 300;
            }
            if (!patch_model.is_empty() && patch_model.eq_ignore_ascii_case(ev_model))
                || (!patch_resp.is_empty() && patch_resp.eq_ignore_ascii_case(ev_model))
            {
                score += 300;
            }

            let eff_out = ev.output_tokens.saturating_add(ev.reasoning_tokens);
            if patch.output_tokens > 0 && eff_out > 0 {
                if patch.output_tokens == ev.output_tokens || patch.output_tokens == eff_out {
                    score += 1000;
                } else {
                    let tol = (eff_out / 10).max(10);
                    let out_diff = eff_out.saturating_sub(patch.output_tokens).abs();
                    if out_diff <= tol {
                        score += 200;
                    } else {
                        continue;
                    }
                }
            }

            if score > best_score || (score == best_score && diff_ms < best_diff_ms) {
                best_score = score;
                best_diff_ms = diff_ms;
                best_idx = Some(idx);
            }
        }

        if let Some(idx) = best_idx {
            if let Some(ev) = events.get_mut(idx) {
                if ev.duration_ms == 0 && patch.duration_ms > 0 {
                    ev.duration_ms = patch.duration_ms;
                }
                if ev.ttft_ms == 0 && patch.ttft_ms > 0 {
                    ev.ttft_ms = patch.ttft_ms;
                }
                if ev.streaming_ms == 0 && patch.streaming_ms > 0 {
                    ev.streaming_ms = patch.streaming_ms;
                }
                if ev.streaming_ms == 0 && ev.ttft_ms > 0 && ev.duration_ms > ev.ttft_ms {
                    ev.streaming_ms = ev.duration_ms.saturating_sub(ev.ttft_ms);
                }
                if ev.response_model.is_none() {
                    ev.response_model = patch.response_model;
                }
                matched_events.insert(idx);
            }
        } else {
            remaining.push(patch);
        }
    }

    remaining
}

fn otel_models_compatible(a: &str, b: &str) -> bool {
    let na = normalize_otel_model(a);
    let nb = normalize_otel_model(b);
    if na.is_empty() || nb.is_empty() {
        return true;
    }
    na == nb || na.starts_with(&nb) || nb.starts_with(&na)
}

fn normalize_otel_model(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() || trimmed == "unknown" {
        return String::new();
    }
    trimmed
        .rsplit_once('/')
        .map_or(trimmed.as_str(), |(_, tail)| tail)
        .to_owned()
}

#[cfg(test)]
mod tests {
    use std::fs;

    use core_types::usage::UsageEvent;

    use super::{
        bind_timing_patches_to_events, discover_local_otel_files, parse_otel_timing_file,
        CodexOtelAccum,
    };
    use crate::config::MonitorConfig;

    #[test]
    fn otel_partial_trailing_json_and_scored_patch_binding(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let otel_path = dir.path().join("otel.jsonl");
        // 完整无换行符 JSON 应立即消费并推进偏移；半截残行不推进偏移。
        let line_valid = r#"{"name":"gen_ai.chat","attributes":{"session.id":"s1","gen_ai.request.model":"claude-sonnet-4-6","gen_ai.response.model":"claude-sonnet-4-6-20260501","gen_ai.usage.output_tokens":120,"ttft_ms":250,"duration_ms":1000},"timestamp":1765700002000}"#;
        fs::write(&otel_path, line_valid)?;

        let mut buf = String::new();
        let (patches, off1, _) = parse_otel_timing_file(&otel_path, "kimi", 0, &mut buf)?;
        assert_eq!(patches.len(), 1);
        assert_eq!(off1, line_valid.len() as u64);
        assert_eq!(patches.first().map(|p| p.agent.as_str()), Some("kimi"));

        // 追加半截 JSON
        let partial = format!("{line_valid}\n{{\"name\":\"gen_ai.chat\"");
        fs::write(&otel_path, &partial)?;
        let (patches2, off2, _) = parse_otel_timing_file(&otel_path, "kimi", off1 + 1, &mut buf)?;
        assert!(patches2.is_empty());
        assert_eq!(off2, off1 + 1);

        let mut events = vec![UsageEvent {
            dedupe_key: String::from("kimi:s1:m1:1765700000000"),
            machine_id: None,
            agent: String::from("kimi"),
            account_key: None,
            model: Some(String::from("claude-sonnet-4-6")),
            response_model: None,
            thinking_level: None,
            session_id: Some(String::from("s1")),
            parent_session_id: None,
            session_title: None,
            cwd: None,
            occurred_at_ms: 1_765_700_000_000,
            input_tokens: 500,
            output_tokens: 120,
            reasoning_tokens: 0,
            cache_write_tokens: 0,
            cache_write_1h_tokens: 0,
            cache_read_tokens: 0,
            reported_cost_usd: None,
            duration_ms: 0,
            ttft_ms: 0,
            streaming_ms: 0,
            is_turn_start: true,
        }];

        let remaining = bind_timing_patches_to_events(&mut events, patches);
        assert!(remaining.is_empty());
        let ev = events.first().ok_or("missing event")?;
        assert_eq!(ev.ttft_ms, 250);
        assert_eq!(ev.duration_ms, 1000);
        assert_eq!(ev.streaming_ms, 750);
        assert_eq!(
            ev.response_model.as_deref(),
            Some("claude-sonnet-4-6-20260501")
        );

        // 自定义 otel_files["kimi"] 保留 agent = "kimi" 且跳过 telemetry.enabled == false。
        let home = dir.path().join("home");
        fs::create_dir_all(home.join(".qwen"))?;
        fs::write(
            home.join(".qwen").join("settings.json"),
            r#"{"telemetry":{"enabled":false,"outfile":"/tmp/should_skip.jsonl"}}"#,
        )?;
        let mut cfg = MonitorConfig {
            home_dir_override: Some(home),
            usage_auto_discover: true,
            ..MonitorConfig::default()
        };
        cfg.otel_files
            .insert(String::from("kimi"), otel_path.display().to_string());
        let discovered = discover_local_otel_files(&cfg);
        assert!(discovered.contains_key("kimi"));
        assert!(!discovered.contains_key("qwen"));
        Ok(())
    }
    /// Codex OTLP 日志：按会话聚合 SSE 事件并配对 api_request 起点，重建每次请求的首字与耗时。
    #[test]
    fn codex_otel_logs_rebuild_per_request_timing() -> Result<(), Box<dyn std::error::Error>> {
        let payload: serde_json::Value = serde_json::from_str(
            r#"{
          "resourceLogs": [{
            "resource": {"attributes": [{"key":"service.name","value":{"stringValue":"codex-cli"}}]},
            "scopeLogs": [{"logRecords": [
              {"observedTimeUnixNano": "1765706405000000000", "attributes": [
                {"key":"event.name","value":{"stringValue":"codex.api_request"}},
                {"key":"endpoint","value":{"stringValue":"/responses"}},
                {"key":"conversation.id","value":{"stringValue":"sess-1"}},
                {"key":"duration_ms","value":{"stringValue":"5000"}}]},
              {"observedTimeUnixNano": "1765706400000000000", "attributes": [
                {"key":"event.name","value":{"stringValue":"codex.api_request"}},
                {"key":"endpoint","value":{"stringValue":"/models"}},
                {"key":"duration_ms","value":{"stringValue":"9999"}}]},
              {"observedTimeUnixNano": "1765706405300000000", "attributes": [
                {"key":"event.name","value":{"stringValue":"codex.sse_event"}},
                {"key":"event.kind","value":{"stringValue":"response.created"}},
                {"key":"duration_ms","value":{"stringValue":"300"}},
                {"key":"event.timestamp","value":{"stringValue":"2025-12-14T10:00:05.300Z"}},
                {"key":"conversation.id","value":{"stringValue":"sess-1"}},
                {"key":"model","value":{"stringValue":"gpt-6.3-astra"}}]},
              {"observedTimeUnixNano": "1765706408000000000", "attributes": [
                {"key":"event.name","value":{"stringValue":"codex.sse_event"}},
                {"key":"event.kind","value":{"stringValue":"response.in_progress"}},
                {"key":"duration_ms","value":{"stringValue":"2700"}},
                {"key":"event.timestamp","value":{"stringValue":"2025-12-14T10:00:08.000Z"}},
                {"key":"conversation.id","value":{"stringValue":"sess-1"}},
                {"key":"model","value":{"stringValue":"gpt-6.3-astra"}}]},
              {"observedTimeUnixNano": "1765706409000000000", "attributes": [
                {"key":"event.name","value":{"stringValue":"codex.sse_event"}},
                {"key":"event.kind","value":{"stringValue":"response.completed"}},
                {"key":"duration_ms","value":{"stringValue":"900"}},
                {"key":"event.timestamp","value":{"stringValue":"2025-12-14T10:00:09.000Z"}},
                {"key":"conversation.id","value":{"stringValue":"sess-1"}},
                {"key":"model","value":{"stringValue":"gpt-6.3-astra"}}]}
            ]}]
          }]
        }"#,
        )?;
        let obj = payload.as_object().ok_or("payload object")?;
        let mut patches = Vec::new();
        let mut accum = CodexOtelAccum::default();
        accum.push_payload(obj, true);
        accum.finish(&mut patches);
        assert_eq!(patches.len(), 1);
        let patch = patches.first().ok_or("missing patch")?;
        assert_eq!(patch.agent, "codex");
        assert_eq!(patch.session_id.as_deref(), Some("sess-1"));
        assert_eq!(patch.model.as_deref(), Some("gpt-6.3-astra"));
        assert_eq!(patch.ttft_ms, 8000);
        assert_eq!(patch.duration_ms, 9000);
        assert_eq!(patch.streaming_ms, 1000);
        Ok(())
    }
}
