//! Antigravity 本地 `conversations/<id>.db` 零拷贝安全 Protobuf 线协议解码器（计时、上游服务模型与原生 11 桶上下文明细）。

use std::path::Path;

use core_types::usage::{ContextBreakdownSource, SessionContextBreakdown};
use foldhash::{HashMap, HashMapExt};

use crate::context_estimate::{
    estimate_text_tokens, scale_buckets_to_target, ContextBucketAccumulator,
};
use crate::usage_common::{open_readonly_sqlite, sanitize_response_model, sqlite_table_exists};
use crate::ProviderError;

const MAX_TIMING_MS: i64 = 3_600_000;
const MAX_AG_GEN_BLOB_BYTES: usize = 16 * 1024 * 1024;
const MAX_AG_STEP_BLOB_BYTES: usize = 2 * 1024 * 1024;
const MAX_AG_META_BLOB_BYTES: usize = 1024 * 1024;
const MAX_AG_TOTAL_STEP_BYTES: usize = 32 * 1024 * 1024;

/// 单条 Protobuf 线协议字段（完全借用输入切片，零拷贝且全边界检查）。
#[derive(Debug, Clone, Copy)]
pub struct PbField<'a> {
    pub num: u32,
    pub wire: u8,
    pub varint: u64,
    pub bytes: &'a [u8],
}

/// 解析原始 Protobuf 字节流，支持线型 `0`（varint，最高 70 位移位保护）、`1`（64 位）、`2`（长度定界）与 `5`（32 位）。
pub fn decode_pb_fields(data: &[u8]) -> Vec<PbField<'_>> {
    let mut fields = Vec::new();
    let mut pos = 0_usize;
    while pos < data.len() {
        let Some((tag, next_pos)) = read_varint(data, pos) else {
            break;
        };
        pos = next_pos;
        let field_num = u32::try_from(tag >> 3).unwrap_or(0);
        let wire = (tag & 0x07) as u8;
        if field_num == 0 {
            break;
        }
        match wire {
            0 => {
                let Some((val, np)) = read_varint(data, pos) else {
                    break;
                };
                pos = np;
                fields.push(PbField {
                    num: field_num,
                    wire,
                    varint: val,
                    bytes: &[],
                });
            }
            1 => {
                let Some(slice) = data.get(pos..pos.saturating_add(8)) else {
                    break;
                };
                let val = slice
                    .try_into()
                    .map(u64::from_le_bytes)
                    .unwrap_or(0);
                pos = pos.saturating_add(8);
                fields.push(PbField {
                    num: field_num,
                    wire,
                    varint: val,
                    bytes: slice,
                });
            }
            2 => {
                let Some((len_u64, np)) = read_varint(data, pos) else {
                    break;
                };
                let Ok(len) = usize::try_from(len_u64) else {
                    break;
                };
                let end = np.saturating_add(len);
                let Some(slice) = data.get(np..end) else {
                    break;
                };
                pos = end;
                fields.push(PbField {
                    num: field_num,
                    wire,
                    varint: 0,
                    bytes: slice,
                });
            }
            5 => {
                let Some(slice) = data.get(pos..pos.saturating_add(4)) else {
                    break;
                };
                let val = slice
                    .try_into()
                    .map(u32::from_le_bytes)
                    .map(u64::from)
                    .unwrap_or(0);
                pos = pos.saturating_add(4);
                fields.push(PbField {
                    num: field_num,
                    wire,
                    varint: val,
                    bytes: slice,
                });
            }
            _ => break,
        }
    }
    fields
}

fn read_varint(data: &[u8], start: usize) -> Option<(u64, usize)> {
    let mut val = 0_u64;
    let mut shift = 0_u32;
    let mut pos = start;
    while shift < 70 {
        let byte = *data.get(pos)?;
        pos = pos.saturating_add(1);
        val |= u64::from(byte & 0x7F) << shift;
        if (byte & 0x80) == 0 {
            return Some((val, pos));
        }
        shift = shift.saturating_add(7);
    }
    None
}

fn decode_packed_varints(data: &[u8]) -> Vec<i64> {
    let mut out = Vec::new();
    let mut pos = 0_usize;
    while pos < data.len() {
        let Some((v, next_pos)) = read_varint(data, pos) else {
            break;
        };
        out.push(v as i64);
        pos = next_pos;
    }
    out
}

/// 解码 `google.protobuf.Duration` 或 `google.protobuf.Timestamp` 子消息为毫秒数。
pub fn pb_duration_or_timestamp_ms(data: &[u8]) -> Option<i64> {
    let mut secs = 0_i64;
    let mut nanos = 0_i64;
    let mut seen = false;
    for f in decode_pb_fields(data) {
        if f.wire != 0 {
            continue;
        }
        if f.num == 1 {
            secs = f.varint as i64;
            seen = true;
        } else if f.num == 2 {
            nanos = f.varint as i64;
            seen = true;
        }
    }
    if !seen {
        return None;
    }
    let ms_f = (secs as f64) * 1000.0 + (nanos as f64) / 1_000_000.0;
    if !ms_f.is_finite() || ms_f < 0.0 {
        return None;
    }
    Some(ms_f.round() as i64)
}

/// 单个 Antigravity 步骤从 Protobuf 还原的计时与上游服务模型元数据。
#[derive(Debug, Clone, Default)]
pub struct AgStepTiming {
    pub ttft_ms: i64,
    pub streaming_ms: i64,
    pub duration_ms: i64,
    pub response_model: Option<String>,
}

#[derive(Debug, Clone, Copy, Default)]
struct StepTimestamps {
    created_ms: i64,
    started_ms: i64,
    viewable_ms: i64,
    finished_ms: i64,
    completed_ms: i64,
}

impl StepTimestamps {
    fn derive_timing(self) -> AgStepTiming {
        let start = if self.created_ms > 0 {
            self.created_ms
        } else {
            self.started_ms
        };
        let end = if self.finished_ms > 0 {
            self.finished_ms
        } else {
            self.completed_ms
        };
        let mut out = AgStepTiming::default();
        if start > 0 && self.viewable_ms > start {
            let d = self.viewable_ms.saturating_sub(start);
            if d <= MAX_TIMING_MS {
                out.ttft_ms = d;
            }
        }
        if self.viewable_ms > 0 && end > self.viewable_ms {
            let d = end.saturating_sub(self.viewable_ms);
            if d <= MAX_TIMING_MS {
                out.streaming_ms = d;
            }
        }
        if start > 0 && end > start {
            let d = end.saturating_sub(start);
            if d <= MAX_TIMING_MS {
                out.duration_ms = d;
            }
        }
        out
    }
}

/// 从 `<appDir>/conversations/<convID>.db` 读取各步骤的 TTFT / 流式耗时 / 总耗时与上游 `response_model`。
pub fn load_antigravity_conv_timing(
    conv_db: &Path,
) -> Result<HashMap<i64, AgStepTiming>, ProviderError> {
    if !conv_db.is_file() {
        return Ok(HashMap::new());
    }
    let conn = open_readonly_sqlite(conv_db)?;
    let mut step_times: HashMap<i64, StepTimestamps> = HashMap::with_capacity(32);

    if sqlite_table_exists(&conn, "steps") {
        if let Ok(mut stmt) = conn.prepare("SELECT idx, metadata FROM steps ORDER BY idx") {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((row.get::<_, i64>(0)?, row.get::<_, Option<Vec<u8>>>(1)?))
            }) {
                for (idx, meta_opt) in rows.flatten() {
                    let Some(meta_bytes) = meta_opt else {
                        continue;
                    };
                    if meta_bytes.is_empty() || meta_bytes.len() > MAX_AG_META_BLOB_BYTES {
                        continue;
                    }
                    let mut st = StepTimestamps::default();
                    for f in decode_pb_fields(&meta_bytes) {
                        if f.wire != 2 {
                            continue;
                        }
                        if let Some(ms) = pb_duration_or_timestamp_ms(f.bytes) {
                            match f.num {
                                1 => st.created_ms = ms,
                                6 => st.viewable_ms = ms,
                                7 => st.finished_ms = ms,
                                8 => st.completed_ms = ms,
                                32 => st.started_ms = ms,
                                _ => {}
                            }
                        }
                    }
                    step_times.insert(idx, st);
                }
            }
        }
    }

    let mut result: HashMap<i64, AgStepTiming> = HashMap::with_capacity(step_times.len());

    if sqlite_table_exists(&conn, "gen_metadata") {
        if let Ok(mut stmt) = conn.prepare("SELECT data FROM gen_metadata ORDER BY idx") {
            if let Ok(rows) = stmt.query_map([], |row| row.get::<_, Option<Vec<u8>>>(0)) {
                for blob_opt in rows.flatten().flatten() {
                    if blob_opt.is_empty() || blob_opt.len() > MAX_AG_GEN_BLOB_BYTES {
                        continue;
                    }
                    let mut step_indices: Vec<i64> = Vec::new();
                    let mut ttft_ms = 0_i64;
                    let mut streaming_ms = 0_i64;
                    let mut resp_model: Option<String> = None;

                    for f in decode_pb_fields(&blob_opt) {
                        match (f.num, f.wire) {
                            (2, 0) => step_indices.push(f.varint as i64),
                            (2, 2) => step_indices.extend(decode_packed_varints(f.bytes)),
                            (1, 2) => {
                                for cm in decode_pb_fields(f.bytes) {
                                    if cm.wire != 2 {
                                        continue;
                                    }
                                    match cm.num {
                                        11 => {
                                            if let Some(v) = pb_duration_or_timestamp_ms(cm.bytes) {
                                                if v > 0 && v <= MAX_TIMING_MS {
                                                    ttft_ms = v;
                                                }
                                            }
                                        }
                                        12 => {
                                            if let Some(v) = pb_duration_or_timestamp_ms(cm.bytes) {
                                                if v > 0 && v <= MAX_TIMING_MS {
                                                    streaming_ms = v;
                                                }
                                            }
                                        }
                                        19 => {
                                            if let Ok(s) = std::str::from_utf8(cm.bytes) {
                                                resp_model = sanitize_response_model(s);
                                            }
                                        }
                                        _ => {}
                                    }
                                }
                            }
                            _ => {}
                        }
                    }

                    let mut timing = AgStepTiming {
                        ttft_ms,
                        streaming_ms,
                        duration_ms: 0,
                        response_model: resp_model,
                    };
                    if step_indices.len() == 1 {
                        if let Some(&only_idx) = step_indices.first() {
                            if let Some(st) = step_times.get(&only_idx) {
                                let derived = st.derive_timing();
                                if timing.ttft_ms == 0 {
                                    timing.ttft_ms = derived.ttft_ms;
                                }
                                if timing.streaming_ms == 0 {
                                    timing.streaming_ms = derived.streaming_ms;
                                }
                                if timing.duration_ms == 0 {
                                    timing.duration_ms = derived.duration_ms;
                                }
                            }
                        }
                    }
                    if timing.duration_ms == 0 && timing.ttft_ms > 0 && timing.streaming_ms > 0 {
                        timing.duration_ms = timing.ttft_ms.saturating_add(timing.streaming_ms);
                    }
                    for si in step_indices {
                        result.insert(si, timing.clone());
                    }
                }
            }
        }
    }

    for (idx, st) in step_times {
        result.entry(idx).or_insert_with(|| st.derive_timing());
    }

    Ok(result)
}

#[derive(Debug, Default)]
struct ParsedStepInfo {
    step_type_id: i64,
    status: i64,
    checkpoint_idx: i64,
    checkpoint_summary_tokens: i64,
    est_tokens: i64,
    bucket_kind: AgStepBucket,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
enum AgStepBucket {
    User,
    Assistant,
    Mcp,
    Subagent,
    Checkpoint,
    System,
    #[default]
    Tool,
}

fn ag_step_bucket_from_name_or_id(name: &str, id: i64) -> AgStepBucket {
    let upper = name.trim().to_ascii_uppercase();
    if !upper.is_empty() {
        if upper.contains("USER_INPUT") || upper.contains("USER_MESSAGE") {
            return AgStepBucket::User;
        }
        if upper.contains("PLANNER_RESPONSE") || upper.contains("ASSISTANT") {
            return AgStepBucket::Assistant;
        }
        if upper.contains("MCP") || upper.contains("LIST_RESOURCES") || upper.contains("READ_RESOURCE")
        {
            return AgStepBucket::Mcp;
        }
        if upper.contains("SUBAGENT") {
            return AgStepBucket::Subagent;
        }
        if upper.contains("CHECKPOINT") {
            return AgStepBucket::Checkpoint;
        }
        if upper.contains("SYSTEM_MESSAGE") {
            return AgStepBucket::System;
        }
        return AgStepBucket::Tool;
    }

    match id {
        14 => AgStepBucket::User,
        15 => AgStepBucket::Assistant,
        23 => AgStepBucket::Checkpoint,
        38 | 51 | 52 => AgStepBucket::Mcp,
        85 | 127 => AgStepBucket::Subagent,
        101 => AgStepBucket::System,
        _ => AgStepBucket::Tool,
    }
}

fn add_to_ag_bucket(acc: &mut ContextBucketAccumulator, bucket: AgStepBucket, tokens: i64) {
    let t = tokens.max(0);
    if t == 0 {
        return;
    }
    match bucket {
        AgStepBucket::User => acc.user_messages = acc.user_messages.saturating_add(t),
        AgStepBucket::Assistant => acc.assistant_replies = acc.assistant_replies.saturating_add(t),
        AgStepBucket::Mcp => acc.mcp_tools = acc.mcp_tools.saturating_add(t),
        AgStepBucket::Subagent => acc.subagent_notices = acc.subagent_notices.saturating_add(t),
        AgStepBucket::Checkpoint => {
            acc.compaction_summary = acc.compaction_summary.saturating_add(t);
        }
        AgStepBucket::System => acc.system_overhead = acc.system_overhead.saturating_add(t),
        AgStepBucket::Tool => acc.tool_results = acc.tool_results.saturating_add(t),
    }
}

/// 根据 Antigravity 原生模型标识与请求预算返回最大上下文窗口容量。
pub fn ag_native_context_limit(model_slug: &str, req_budget: i64) -> i64 {
    let lower = model_slug.trim().to_ascii_lowercase();
    if lower.starts_with("claude-opus-4-6") || lower.starts_with("claude-sonnet-4-6") {
        250_000
    } else if lower.starts_with("claude-") {
        1_000_000
    } else if lower.starts_with("gpt-oss-") {
        131_072
    } else if lower.starts_with("gemini-") {
        1_048_576
    } else {
        req_budget.max(0)
    }
}

/// 从 `conversations/<convID>.db` 解码 Antigravity 原生 `TokenBreakdown` 上下文窗口明细（`exact` 或 `hybrid`）。
pub fn parse_antigravity_native_context_breakdown(
    conv_db: &Path,
    conv_id: &str,
    now_ms: i64,
) -> Result<Option<SessionContextBreakdown>, ProviderError> {
    if !conv_db.is_file() {
        return Ok(None);
    }
    let conn = open_readonly_sqlite(conv_db)?;
    if !sqlite_table_exists(&conn, "gen_metadata") {
        return Ok(None);
    }

    let latest_blob: Option<Vec<u8>> = conn
        .query_row(
            "SELECT CASE WHEN LENGTH(data) <= ?1 THEN data ELSE NULL END FROM gen_metadata ORDER BY idx DESC LIMIT 1",
            [i64::try_from(MAX_AG_GEN_BLOB_BYTES).unwrap_or(i64::MAX)],
            |row| row.get(0),
        )
        .ok()
        .flatten();
    let Some(gen_bytes) = latest_blob.filter(|b| !b.is_empty()) else {
        return Ok(None);
    };

    let mut model_slug = String::new();
    let mut response_model = String::new();
    let mut model_display = String::new();
    let mut chat_usage_in = 0_i64;
    let mut chat_usage_cr = 0_i64;
    let mut gen_ck_idx = -1_i64;
    let mut req_budget = 0_i64;
    let mut has_breakdown = false;

    let mut acc = ContextBucketAccumulator::default();
    let mut seen_prompt = false;
    let mut seen_tools = false;
    let mut chat_tok = 0_i64;
    let mut chat_items: Vec<(String, i64)> = Vec::new();

    for f in decode_pb_fields(&gen_bytes) {
        if f.wire != 2 {
            continue;
        }
        match f.num {
            3 => {
                // PlannerConfig -> field 28: model_slug
                for pf in decode_pb_fields(f.bytes) {
                    if pf.num == 28 && pf.wire == 2 {
                        if let Ok(s) = std::str::from_utf8(pf.bytes) {
                            let t = s.trim();
                            if !t.is_empty() {
                                model_slug = t.to_owned();
                            }
                        }
                    }
                }
            }
            1 => {
                // ChatModelMetadata
                for cm in decode_pb_fields(f.bytes) {
                    if cm.wire != 2 {
                        continue;
                    }
                    match cm.num {
                        4 => {
                            for uf in decode_pb_fields(cm.bytes) {
                                if uf.wire == 0 {
                                    if uf.num == 2 {
                                        chat_usage_in = (uf.varint as i64).max(0);
                                    } else if uf.num == 5 {
                                        chat_usage_cr = (uf.varint as i64).max(0);
                                    }
                                }
                            }
                        }
                        19 => {
                            if let Ok(s) = std::str::from_utf8(cm.bytes) {
                                if let Some(clean) = sanitize_response_model(s) {
                                    response_model = clean;
                                }
                            }
                        }
                        21 => {
                            if let Ok(s) = std::str::from_utf8(cm.bytes) {
                                let t = s.trim();
                                if !t.is_empty() {
                                    model_display = t.to_owned();
                                }
                            }
                        }
                        9 => {
                            // ChatStartMetadata
                            for cs in decode_pb_fields(cm.bytes) {
                                if cs.num == 2 && cs.wire == 0 {
                                    gen_ck_idx = (cs.varint as u32) as i32 as i64;
                                } else if cs.num == 10 && cs.wire == 2 {
                                    // ContextWindowMetadata
                                    for cwm in decode_pb_fields(cs.bytes) {
                                        if cwm.num == 4 && cwm.wire == 0 {
                                            req_budget =
                                                i64::from((cwm.varint as u32) as i32).max(0);
                                        } else if cwm.num == 3 && cwm.wire == 2 {
                                            // TokenBreakdown -> repeated field 1 TopLevelTokenGroup
                                            for tb in decode_pb_fields(cwm.bytes) {
                                                if tb.num != 1 || tb.wire != 2 {
                                                    continue;
                                                }
                                                has_breakdown = true;
                                                let mut group_type = 0_u64;
                                                let mut g_tok = 0_i64;
                                                let mut children: Vec<(String, i64)> = Vec::new();
                                                for gf in decode_pb_fields(tb.bytes) {
                                                    match (gf.num, gf.wire) {
                                                        (2, 0) => group_type = gf.varint,
                                                        (4, 0) => {
                                                            g_tok = i64::from(
                                                                (gf.varint as u32) as i32,
                                                            )
                                                            .max(0);
                                                        }
                                                        (5, 2) => {
                                                            let mut cname = String::new();
                                                            let mut ctok = 0_i64;
                                                            for cf in decode_pb_fields(gf.bytes) {
                                                                if cf.num == 1 && cf.wire == 2 {
                                                                    if let Ok(s) =
                                                                        std::str::from_utf8(
                                                                            cf.bytes,
                                                                        )
                                                                    {
                                                                        cname =
                                                                            s.trim().to_owned();
                                                                    }
                                                                } else if cf.num == 3
                                                                    && cf.wire == 0
                                                                {
                                                                    ctok = i64::from(
                                                                        (cf.varint as u32) as i32,
                                                                    )
                                                                    .max(0);
                                                                }
                                                            }
                                                            children.push((cname, ctok));
                                                        }
                                                        _ => {}
                                                    }
                                                }
                                                match group_type {
                                                    1 => {
                                                        seen_prompt = true;
                                                        // SystemPrompt 组常内嵌 skills/subagents/flows 子项，必须扣除后再归入 system_prompt 防双计。
                                                        let mut extracted = 0_i64;
                                                        for (cname, ctok) in children {
                                                            let lc = cname.to_ascii_lowercase();
                                                            if lc.contains("skill") {
                                                                acc.skills = acc
                                                                    .skills
                                                                    .saturating_add(ctok);
                                                                extracted =
                                                                    extracted.saturating_add(ctok);
                                                            } else if lc.contains("subagent") {
                                                                acc.subagent_notices = acc
                                                                    .subagent_notices
                                                                    .saturating_add(ctok);
                                                                extracted =
                                                                    extracted.saturating_add(ctok);
                                                            } else if lc.contains("flow") {
                                                                acc.system_overhead = acc
                                                                    .system_overhead
                                                                    .saturating_add(ctok);
                                                                extracted =
                                                                    extracted.saturating_add(ctok);
                                                            }
                                                        }
                                                        acc.system_prompt = acc
                                                            .system_prompt
                                                            .saturating_add(
                                                                g_tok.saturating_sub(extracted).max(0),
                                                            );
                                                    }
                                                    2 => {
                                                        seen_tools = true;
                                                        acc.system_tools =
                                                            acc.system_tools.saturating_add(g_tok);
                                                    }
                                                    3 => {
                                                        acc.user_rules =
                                                            acc.user_rules.saturating_add(g_tok);
                                                    }
                                                    4 => {
                                                        acc.mcp_tools =
                                                            acc.mcp_tools.saturating_add(g_tok);
                                                    }
                                                    5 => {
                                                        acc.skills =
                                                            acc.skills.saturating_add(g_tok);
                                                    }
                                                    6 => {
                                                        acc.subagent_notices = acc
                                                            .subagent_notices
                                                            .saturating_add(g_tok);
                                                    }
                                                    7 => {
                                                        chat_tok = chat_tok.saturating_add(g_tok);
                                                        chat_items.extend(children);
                                                    }
                                                    8..=10 => {
                                                        acc.system_overhead = acc
                                                            .system_overhead
                                                            .saturating_add(g_tok);
                                                    }
                                                    _ => {}
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }

    if !has_breakdown {
        return Ok(None);
    }

    if !seen_prompt && !seen_tools && chat_tok > 0 {
        let total_usage = chat_usage_in.saturating_add(chat_usage_cr);
        if total_usage > chat_tok {
            acc.system_overhead = acc
                .system_overhead
                .saturating_add(total_usage.saturating_sub(chat_tok));
        }
    }

    let steps = load_ag_steps_for_context(&conn);

    // 检查是否存在晚于最新 gen_metadata 检查点且之后尚未有新 planner 响应的 DONE 检查点。
    let mut latest_done_ck_pos: Option<usize> = None;
    let mut latest_done_planner_pos: Option<usize> = None;
    for (idx, st) in steps.iter().enumerate() {
        if st.status == 3 {
            if st.step_type_id == 23 {
                latest_done_ck_pos = Some(idx);
            } else if st.step_type_id == 15 {
                latest_done_planner_pos = Some(idx);
            }
        }
    }

    let mut source = ContextBreakdownSource::Exact;
    let use_post_checkpoint = match latest_done_ck_pos {
        Some(ck_pos) => {
            let no_later_planner =
                latest_done_planner_pos.map_or(true, |p_pos| p_pos < ck_pos);
            let newer_ck = steps
                .get(ck_pos)
                .is_some_and(|ck| ck.checkpoint_idx > gen_ck_idx);
            no_later_planner && newer_ck
        }
        None => false,
    };

    if use_post_checkpoint {
        source = ContextBreakdownSource::Hybrid;
        if let Some(ck_pos) = latest_done_ck_pos {
            if let Some(ck) = steps.get(ck_pos) {
                acc.compaction_summary = acc
                    .compaction_summary
                    .saturating_add(ck.checkpoint_summary_tokens.max(1));
            }
            for st in steps.get(ck_pos.saturating_add(1)..).unwrap_or(&[]) {
                add_to_ag_bucket(&mut acc, st.bucket_kind, st.est_tokens);
            }
        }
    } else if !chat_items.is_empty() {
        for (label, ctok) in &chat_items {
            if *ctok <= 0 {
                continue;
            }
            let type_name = match label.split_once(':') {
                Some((left, right)) if left.trim().parse::<i64>().is_ok() => right.trim(),
                _ => label.trim(),
            };
            let b = ag_step_bucket_from_name_or_id(type_name, -1);
            add_to_ag_bucket(&mut acc, b, *ctok);
        }
    } else if chat_tok > 0 {
        let est_sum: i64 = steps.iter().fold(0_i64, |s, st| s.saturating_add(st.est_tokens));
        if est_sum > 0 {
            let mut chat_acc = ContextBucketAccumulator::default();
            for st in &steps {
                add_to_ag_bucket(&mut chat_acc, st.bucket_kind, st.est_tokens);
            }
            let mut tmp_snap = SessionContextBreakdown {
                agent: String::from("antigravity"),
                session_id: conv_id.to_owned(),
                model: None,
                context_used: chat_tok,
                context_limit: 0,
                request_budget: 0,
                source,
                updated_at_ms: now_ms,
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
            chat_acc.copy_into(&mut tmp_snap);
            scale_buckets_to_target(&mut tmp_snap, chat_tok);
            acc.tool_results = acc.tool_results.saturating_add(tmp_snap.tool_results);
            acc.assistant_replies = acc
                .assistant_replies
                .saturating_add(tmp_snap.assistant_replies);
            acc.subagent_notices = acc
                .subagent_notices
                .saturating_add(tmp_snap.subagent_notices);
            acc.compaction_summary = acc
                .compaction_summary
                .saturating_add(tmp_snap.compaction_summary);
            acc.mcp_tools = acc.mcp_tools.saturating_add(tmp_snap.mcp_tools);
            acc.user_messages = acc.user_messages.saturating_add(tmp_snap.user_messages);
            acc.system_overhead = acc.system_overhead.saturating_add(tmp_snap.system_overhead);
        } else {
            acc.assistant_replies = acc.assistant_replies.saturating_add(chat_tok);
        }
    }

    let final_model = if !model_slug.is_empty() {
        model_slug.clone()
    } else if !response_model.is_empty() {
        response_model
    } else {
        model_display
    };
    let context_used = acc.total_tokens();
    if context_used <= 0 {
        return Ok(None);
    }
    let context_limit = ag_native_context_limit(&final_model, req_budget);

    let mut snap = SessionContextBreakdown {
        agent: String::from("antigravity"),
        session_id: conv_id.to_owned(),
        model: (!final_model.is_empty()).then_some(final_model),
        context_used,
        context_limit,
        request_budget: req_budget,
        source,
        updated_at_ms: now_ms,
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
    Ok(Some(snap))
}

fn load_ag_steps_for_context(conn: &rusqlite::Connection) -> Vec<ParsedStepInfo> {
    if !sqlite_table_exists(conn, "steps") {
        return Vec::new();
    }
    let sql = "SELECT COALESCE(step_type, 0), COALESCE(status, 0), \
               CASE WHEN LENGTH(metadata) <= ?1 THEN metadata ELSE NULL END, \
               CASE WHEN LENGTH(step_payload) <= ?2 THEN step_payload ELSE NULL END \
               FROM steps ORDER BY idx";
    let Ok(mut stmt) = conn.prepare(sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(
        [
            i64::try_from(MAX_AG_META_BLOB_BYTES).unwrap_or(i64::MAX),
            i64::try_from(MAX_AG_STEP_BLOB_BYTES).unwrap_or(i64::MAX),
        ],
        |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, Option<Vec<u8>>>(2)?,
                row.get::<_, Option<Vec<u8>>>(3)?,
            ))
        },
    ) else {
        return Vec::new();
    };

    let mut out = Vec::new();
    let mut total_bytes = 0_usize;

    for (col_type, col_status, meta_opt, payload_opt) in rows.flatten() {
        let mut info = ParsedStepInfo {
            step_type_id: col_type,
            status: col_status,
            checkpoint_idx: -1,
            checkpoint_summary_tokens: 0,
            est_tokens: 0,
            bucket_kind: ag_step_bucket_from_name_or_id("", col_type),
        };

        let mut inline_meta: Option<&[u8]> = None;
        if let Some(ref payload) = payload_opt {
            total_bytes = total_bytes.saturating_add(payload.len());
            if total_bytes > MAX_AG_TOTAL_STEP_BYTES {
                break;
            }
            for f in decode_pb_fields(payload) {
                match (f.num, f.wire) {
                    (1, 0) => info.step_type_id = f.varint as i64,
                    (4, 0) => info.status = f.varint as i64,
                    (5, 2) => inline_meta = Some(f.bytes),
                    (19, 2) => {
                        for uf in decode_pb_fields(f.bytes) {
                            if uf.num == 2 && uf.wire == 2 {
                                if let Ok(s) = std::str::from_utf8(uf.bytes) {
                                    info.est_tokens =
                                        info.est_tokens.saturating_add(estimate_text_tokens(s));
                                }
                            }
                        }
                    }
                    (20, 2) => {
                        for pf in decode_pb_fields(f.bytes) {
                            if pf.num == 1 && pf.wire == 2 {
                                if let Ok(s) = std::str::from_utf8(pf.bytes) {
                                    info.est_tokens =
                                        info.est_tokens.saturating_add(estimate_text_tokens(s));
                                }
                            }
                        }
                    }
                    (30, 2) => {
                        for cf in decode_pb_fields(f.bytes) {
                            if cf.num == 1 && cf.wire == 0 {
                                info.checkpoint_idx = cf.varint as i64;
                            } else if matches!(cf.num, 4..=6) && cf.wire == 2 {
                                if let Ok(s) = std::str::from_utf8(cf.bytes) {
                                    let t = estimate_text_tokens(s);
                                    info.checkpoint_summary_tokens =
                                        info.checkpoint_summary_tokens.saturating_add(t);
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        }

        let meta_slice = inline_meta.or(meta_opt.as_deref());
        if let Some(md) = meta_slice {
            for mf in decode_pb_fields(md) {
                match (mf.num, mf.wire) {
                    (4, 2) => {
                        for tc in decode_pb_fields(mf.bytes) {
                            if tc.num == 3 && tc.wire == 2 {
                                if let Ok(s) = std::str::from_utf8(tc.bytes) {
                                    info.est_tokens =
                                        info.est_tokens.saturating_add(estimate_text_tokens(s));
                                }
                            }
                        }
                    }
                    (9, 2) => {
                        let tok = extract_model_usage_tokens(mf.bytes);
                        if tok > 0 {
                            info.est_tokens = info.est_tokens.max(tok);
                        }
                    }
                    (23, 0) => {
                        let short_out = i64::from((mf.varint as u32) as i32).max(0);
                        if short_out > 0 {
                            info.est_tokens = info.est_tokens.max(short_out);
                        }
                    }
                    (28, 2) => {
                        for rf in decode_pb_fields(mf.bytes) {
                            if rf.num == 2 && rf.wire == 2 {
                                let tok = extract_model_usage_tokens(rf.bytes);
                                if tok > 0 {
                                    info.est_tokens = info.est_tokens.max(tok);
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        }

        info.bucket_kind = ag_step_bucket_from_name_or_id("", info.step_type_id);
        out.push(info);
    }

    out
}

fn extract_model_usage_tokens(bytes: &[u8]) -> i64 {
    let mut out = 0_i64;
    let mut think = 0_i64;
    let mut resp = 0_i64;
    for f in decode_pb_fields(bytes) {
        if f.wire != 0 {
            continue;
        }
        match f.num {
            3 => out = (f.varint as i64).max(0),
            9 => think = (f.varint as i64).max(0),
            10 => resp = (f.varint as i64).max(0),
            _ => {}
        }
    }
    out.max(think.saturating_add(resp))
}

#[cfg(test)]
mod tests {
    use core_types::usage::ContextBreakdownSource;

    use super::{
        ag_native_context_limit, load_antigravity_conv_timing,
        parse_antigravity_native_context_breakdown,
    };

    fn pb_varint(mut v: u64, out: &mut Vec<u8>) {
        loop {
            let mut b = (v & 0x7F) as u8;
            v >>= 7;
            if v != 0 {
                b |= 0x80;
            }
            out.push(b);
            if v == 0 {
                break;
            }
        }
    }

    fn pb_tag(num: u32, wire: u8, out: &mut Vec<u8>) {
        pb_varint((u64::from(num) << 3) | u64::from(wire), out);
    }

    fn pb_bytes(num: u32, payload: &[u8], out: &mut Vec<u8>) {
        pb_tag(num, 2, out);
        pb_varint(payload.len() as u64, out);
        out.extend_from_slice(payload);
    }

    fn pb_u64(num: u32, val: u64, out: &mut Vec<u8>) {
        pb_tag(num, 0, out);
        pb_varint(val, out);
    }

    fn pb_duration(secs: u64, nanos: u64) -> Vec<u8> {
        let mut buf = Vec::new();
        pb_u64(1, secs, &mut buf);
        pb_u64(2, nanos, &mut buf);
        buf
    }

    #[test]
    fn antigravity_protobuf_timing_and_native_context_breakdown(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("conv-1.db");
        let conn = rusqlite::Connection::open(&db_path)?;
        conn.execute_batch(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB);
             CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);",
        )?;

        // 构造 SystemPrompt 组（总 2000，含 skills=300 与 subagents=200，必须扣除后归入 system_prompt=1500）。
        let mut child_skill = Vec::new();
        pb_bytes(1, b"skills", &mut child_skill);
        pb_u64(3, 300, &mut child_skill);

        let mut child_sub = Vec::new();
        pb_bytes(1, b"subagents", &mut child_sub);
        pb_u64(3, 200, &mut child_sub);

        let mut grp_sp = Vec::new();
        pb_u64(2, 1, &mut grp_sp);
        pb_u64(4, 2000, &mut grp_sp);
        pb_bytes(5, &child_skill, &mut grp_sp);
        pb_bytes(5, &child_sub, &mut grp_sp);

        // ChatMessages 组含细粒度子项 "1: USER_INPUT" = 400
        let mut child_user = Vec::new();
        pb_bytes(1, b"1: USER_INPUT", &mut child_user);
        pb_u64(3, 400, &mut child_user);

        let mut grp_chat = Vec::new();
        pb_u64(2, 7, &mut grp_chat);
        pb_u64(4, 400, &mut grp_chat);
        pb_bytes(5, &child_user, &mut grp_chat);

        let mut tb = Vec::new();
        pb_bytes(1, &grp_sp, &mut tb);
        pb_bytes(1, &grp_chat, &mut tb);

        let mut cwm = Vec::new();
        pb_bytes(3, &tb, &mut cwm);
        pb_u64(4, 512_000, &mut cwm);

        let mut csm = Vec::new();
        pb_bytes(10, &cwm, &mut csm);

        let mut cmm = Vec::new();
        pb_bytes(9, &csm, &mut cmm);
        pb_bytes(11, &pb_duration(0, 450_000_000), &mut cmm); // 450ms TTFT
        pb_bytes(12, &pb_duration(1, 200_000_000), &mut cmm); // 1200ms streaming
        pb_bytes(19, b"gemini-4-neon", &mut cmm);

        let mut planner_cfg = Vec::new();
        pb_bytes(28, b"claude-sonnet-4-6", &mut planner_cfg);

        // packed step_indices = [3, 4]
        let mut packed_steps = Vec::new();
        pb_varint(3, &mut packed_steps);
        pb_varint(4, &mut packed_steps);

        let mut gen_msg = Vec::new();
        pb_bytes(1, &cmm, &mut gen_msg);
        pb_bytes(2, &packed_steps, &mut gen_msg);
        pb_bytes(3, &planner_cfg, &mut gen_msg);

        conn.execute("INSERT INTO gen_metadata VALUES (0, ?1)", [&gen_msg])?;

        let timings = load_antigravity_conv_timing(&db_path)?;
        let t3 = timings.get(&3).ok_or("missing step 3")?;
        assert_eq!(t3.ttft_ms, 450);
        assert_eq!(t3.streaming_ms, 1200);
        assert_eq!(t3.duration_ms, 1650);
        assert_eq!(t3.response_model.as_deref(), Some("gemini-4-neon"));

        let snap = parse_antigravity_native_context_breakdown(&db_path, "conv-1", 1_765_700_000_000)?
            .ok_or("missing native breakdown")?;
        assert_eq!(snap.source, ContextBreakdownSource::Exact);
        assert_eq!(snap.request_budget, 512_000);
        assert_eq!(snap.context_limit, 250_000);
        assert_eq!(snap.system_prompt, 1500);
        assert_eq!(snap.skills, 300);
        assert_eq!(snap.subagent_notices, 200);
        assert_eq!(snap.user_messages, 400);
        assert_eq!(snap.context_used, 2400);
        assert_eq!(ag_native_context_limit("gemini-2.5-pro", 0), 1_048_576);
        Ok(())
    }
}
