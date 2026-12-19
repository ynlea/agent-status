//! 本地会话上下文窗口 11 桶语义估算、多模态图片折叠、压缩重置与锚点比例校准引擎。

use core_types::usage::SessionContextBreakdown;
use foldhash::HashMap;
use serde_json::{Map, Value};

pub const ESTIMATED_IMAGE_TOKENS: i64 = 1_000;
pub const MAX_CONTEXT_SCAN_BYTES: u64 = 64 * 1024 * 1024;
/// 整文件 DOM 解析（非 JSONL 流式）的字节上限，防止单文件 10 倍膨胀击穿常驻内存。
pub const MAX_DOM_CONTEXT_SCAN_BYTES: u64 = 16 * 1024 * 1024;
pub const CONTEXT_SNAPSHOT_ACTIVE_WINDOW_MS: i64 = 7 * 24 * 3_600 * 1_000;
const MAX_JSON_ESTIMATE_DEPTH: usize = 12;

/// 中英文双语词元启发式估算（约 4 字节 ASCII / 词元，约 1.5 词元 / 非 ASCII 字符），同时折叠 base64 `data:image/` 载荷。
pub fn estimate_text_tokens(text: &str) -> i64 {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return 0;
    }
    if trimmed.starts_with("data:image/") && trimmed.len() > 256 {
        return ESTIMATED_IMAGE_TOKENS;
    }
    let mut ascii: i64 = 0;
    let mut non_ascii: i64 = 0;
    for ch in trimmed.chars() {
        if ch.is_ascii() {
            ascii += 1;
        } else {
            non_ascii += 1;
        }
    }
    let est = (ascii + 3) / 4 + (non_ascii * 3 + 1) / 2;
    est.max(1)
}

/// 递归估算任意 JSON 节点的词元数（限深 12 层，忽略加密签名字段并折叠图片数据）。
pub fn estimate_any_tokens(val: &Value) -> i64 {
    estimate_any_tokens_depth(val, 0)
}

/// 借用对象映射直接估算词元数，避免调用方为复用估算函数而深克隆 `Map`。
pub fn estimate_map_tokens(map: &Map<String, Value>) -> i64 {
    estimate_object_tokens_depth(map, 0)
}

fn estimate_any_tokens_depth(val: &Value, depth: usize) -> i64 {
    if depth > MAX_JSON_ESTIMATE_DEPTH {
        return 0;
    }
    match val {
        Value::Null => 0,
        Value::Bool(_) | Value::Number(_) => 1,
        Value::String(s) => estimate_text_tokens(s),
        Value::Array(arr) => arr
            .iter()
            .fold(0_i64, |acc, item| acc.saturating_add(estimate_any_tokens_depth(item, depth + 1))),
        Value::Object(map) => estimate_object_tokens_depth(map, depth),
    }
}

fn estimate_object_tokens_depth(map: &Map<String, Value>, depth: usize) -> i64 {
    if depth > MAX_JSON_ESTIMATE_DEPTH {
        return 0;
    }
    if let Some(typ) = map.get("type").and_then(Value::as_str) {
        let lt = typ.trim().to_ascii_lowercase();
        if matches!(lt.as_str(), "image" | "image_url" | "input_image") {
            return ESTIMATED_IMAGE_TOKENS;
        }
    }
    if map.contains_key("inlineData") || map.contains_key("inline_data") {
        return ESTIMATED_IMAGE_TOKENS;
    }
    let is_image_media = map
        .get("media_type")
        .or_else(|| map.get("mimeType"))
        .and_then(Value::as_str)
        .is_some_and(|m| m.to_ascii_lowercase().contains("image"));

    let mut total = 0_i64;
    for (k, v) in map {
        let lk = k.to_ascii_lowercase();
        if lk == "data" && is_image_media && v.as_str().is_some_and(|s| s.len() > 1024) {
            total = total.saturating_add(ESTIMATED_IMAGE_TOKENS);
            continue;
        }
        if matches!(
            lk.as_str(),
            "signature" | "encrypted_content" | "thoughtsignature"
        ) {
            continue;
        }
        total = total.saturating_add(estimate_any_tokens_depth(v, depth + 1));
    }
    total
}

pub fn is_mcp_tool_name(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    lower.starts_with("mcp__")
        || lower.starts_with("mcp_")
        || lower.starts_with("mcp-")
        || lower.starts_with("mcp/")
        || matches!(
            lower.as_str(),
            "call_mcp_tool" | "list_resources" | "read_resource"
        )
}

pub fn is_subagent_tool_name(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    lower.contains("subagent")
        || matches!(
            lower.as_str(),
            "agent"
                | "task"
                | "invoke_subagent"
                | "spawn_agent"
                | "subagent"
                | "subagent_fork"
                | "send_message"
                | "wait_agent"
                | "delegate"
                | "delegate_task"
                | "run_workflow"
                | "swarm"
        )
}

pub fn is_skill_tool_name(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    matches!(lower.as_str(), "skill" | "skills" | "load_skill" | "use_skill")
}

pub fn is_subagent_notification_text(text: &str) -> bool {
    let head = take_utf8_prefix(text, 240).to_ascii_lowercase();
    head.contains("<task-notification>")
        || head.contains("async_delegation_complete")
        || head.contains("background_notification")
        || (head.contains("subagent")
            && (head.contains("completed")
                || head.contains("notification")
                || head.contains("message from")))
}

pub fn is_injected_rules_text(text: &str) -> bool {
    let head = take_utf8_prefix(text, 300).to_ascii_lowercase();
    head.contains("<user_rules>")
        || head.contains("# agents.md")
        || head.contains("agents.md instructions")
        || head.contains("# claude.md")
        || (head.contains("contents of ")
            && (head.contains("claude.md")
                || head.contains("agents.md")
                || head.contains("gemini.md")))
}

fn take_utf8_prefix(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut boundary = max_bytes;
    while boundary > 0 && !text.is_char_boundary(boundary) {
        boundary -= 1;
    }
    text.get(..boundary).unwrap_or("")
}

/// 11 个互斥语义桶累加器，支持压缩重置（保留系统常驻桶，清零历史对话桶）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ContextBucketAccumulator {
    pub tool_results: i64,
    pub assistant_replies: i64,
    pub subagent_notices: i64,
    pub system_tools: i64,
    pub user_rules: i64,
    pub system_prompt: i64,
    pub compaction_summary: i64,
    pub skills: i64,
    pub mcp_tools: i64,
    pub user_messages: i64,
    pub system_overhead: i64,
}

impl ContextBucketAccumulator {
    pub fn add_tool_tokens(&mut self, tool_name: &str, tokens: i64) {
        let t = tokens.max(0);
        if t == 0 {
            return;
        }
        if is_mcp_tool_name(tool_name) {
            self.mcp_tools = self.mcp_tools.saturating_add(t);
        } else if is_subagent_tool_name(tool_name) {
            self.subagent_notices = self.subagent_notices.saturating_add(t);
        } else if is_skill_tool_name(tool_name) {
            self.skills = self.skills.saturating_add(t);
        } else {
            self.tool_results = self.tool_results.saturating_add(t);
        }
    }

    pub fn add_user_text_tokens(&mut self, text: &str) {
        let t = estimate_text_tokens(text);
        if t == 0 {
            return;
        }
        if is_subagent_notification_text(text) {
            self.subagent_notices = self.subagent_notices.saturating_add(t);
        } else if is_injected_rules_text(text) {
            self.user_rules = self.user_rules.saturating_add(t);
        } else {
            self.user_messages = self.user_messages.saturating_add(t);
        }
    }

    /// 触发会话压缩时清零历史对话桶，保留系统提示词、工具定义、规则与技能等常驻桶。
    pub fn reset_for_compaction(&mut self, summary_tokens: i64) {
        self.tool_results = 0;
        self.assistant_replies = 0;
        self.subagent_notices = 0;
        self.user_messages = 0;
        self.compaction_summary = summary_tokens.max(0);
    }

    pub fn total_tokens(&self) -> i64 {
        self.tool_results
            .saturating_add(self.assistant_replies)
            .saturating_add(self.subagent_notices)
            .saturating_add(self.system_tools)
            .saturating_add(self.user_rules)
            .saturating_add(self.system_prompt)
            .saturating_add(self.compaction_summary)
            .saturating_add(self.skills)
            .saturating_add(self.mcp_tools)
            .saturating_add(self.user_messages)
            .saturating_add(self.system_overhead)
    }

    pub fn copy_into(&self, snap: &mut SessionContextBreakdown) {
        snap.tool_results = self.tool_results;
        snap.assistant_replies = self.assistant_replies;
        snap.subagent_notices = self.subagent_notices;
        snap.system_tools = self.system_tools;
        snap.user_rules = self.user_rules;
        snap.system_prompt = self.system_prompt;
        snap.compaction_summary = self.compaction_summary;
        snap.skills = self.skills;
        snap.mcp_tools = self.mcp_tools;
        snap.user_messages = self.user_messages;
        snap.system_overhead = self.system_overhead;
    }
}

/// 分类 Anthropic/Claude 风格的 `content` 字符串或内容块数组。
pub fn classify_anthropic_blocks(
    role: &str,
    content: &Value,
    tool_names: &mut HashMap<String, String>,
    acc: &mut ContextBucketAccumulator,
) {
    let is_user = role.eq_ignore_ascii_case("user");
    match content {
        Value::String(s) => {
            if is_user {
                acc.add_user_text_tokens(s);
            } else {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(estimate_text_tokens(s));
            }
        }
        Value::Array(items) => {
            for item in items {
                match item {
                    Value::String(s) => {
                        if is_user {
                            acc.add_user_text_tokens(s);
                        } else {
                            acc.assistant_replies = acc
                                .assistant_replies
                                .saturating_add(estimate_text_tokens(s));
                        }
                    }
                    Value::Object(block) => {
                        classify_single_anthropic_block(is_user, block, tool_names, acc);
                    }
                    _ => {}
                }
            }
        }
        Value::Object(block) => {
            classify_single_anthropic_block(is_user, block, tool_names, acc);
        }
        _ => {}
    }
}

fn classify_single_anthropic_block(
    is_user: bool,
    block: &Map<String, Value>,
    tool_names: &mut HashMap<String, String>,
    acc: &mut ContextBucketAccumulator,
) {
    let typ = block
        .get("type")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();

    match typ.as_str() {
        "" | "text" | "input_text" | "output_text" => {
            if let Some(txt) = block.get("text").and_then(Value::as_str) {
                if is_user {
                    acc.add_user_text_tokens(txt);
                } else {
                    acc.assistant_replies = acc
                        .assistant_replies
                        .saturating_add(estimate_text_tokens(txt));
                }
            }
        }
        "tool_use" | "toolcall" | "tool-call" | "server_tool_use" | "function_call" => {
            let id = block
                .get("id")
                .or_else(|| block.get("callId"))
                .or_else(|| block.get("call_id"))
                .or_else(|| block.get("toolCallId"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            let name = block
                .get("name")
                .or_else(|| block.get("toolName"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if !id.is_empty() && !name.is_empty() {
                tool_names.insert(id.to_owned(), name.to_owned());
            }
            let mut toks = estimate_text_tokens(name);
            if let Some(inp) = block.get("input") {
                toks = toks.saturating_add(estimate_any_tokens(inp));
            }
            if let Some(args) = block.get("arguments") {
                toks = toks.saturating_add(estimate_any_tokens(args));
            }
            acc.add_tool_tokens(name, toks);
        }
        "tool_result" | "tool-result" | "function_call_result" => {
            let ref_id = block
                .get("tool_use_id")
                .or_else(|| block.get("toolCallId"))
                .or_else(|| block.get("callId"))
                .or_else(|| block.get("call_id"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            let name = block
                .get("name")
                .or_else(|| block.get("toolName"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| tool_names.get(ref_id).map(String::as_str))
                .unwrap_or("");
            let mut toks = 0_i64;
            for key in ["content", "output", "result"] {
                if let Some(v) = block.get(key) {
                    toks = toks.saturating_add(estimate_any_tokens(v));
                }
            }
            acc.add_tool_tokens(name, toks);
        }
        "thinking" | "reasoning" | "think" => {
            let mut toks = 0_i64;
            for key in ["thinking", "text", "think", "summary"] {
                if let Some(v) = block.get(key) {
                    toks = toks.saturating_add(estimate_any_tokens(v));
                }
            }
            acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
        }
        "image" | "image_url" | "input_image" => {
            if is_user {
                acc.user_messages = acc.user_messages.saturating_add(ESTIMATED_IMAGE_TOKENS);
            } else {
                acc.assistant_replies = acc
                    .assistant_replies
                    .saturating_add(ESTIMATED_IMAGE_TOKENS);
            }
        }
        _ => {
            let toks = estimate_map_tokens(block);
            if is_user {
                acc.user_messages = acc.user_messages.saturating_add(toks);
            } else {
                acc.assistant_replies = acc.assistant_replies.saturating_add(toks);
            }
        }
    }
}

/// 按真实请求提示词锚点校准 11 个上下文桶：不足时差额归入 `system_overhead` 或等比缩放，超额时等比缩回目标值。
pub fn reconcile_context_breakdown(
    snap: &mut SessionContextBreakdown,
    anchor_prompt_tokens: i64,
    residual_to_overhead: bool,
) -> bool {
    let raw_sum = snap.total_bucket_tokens();
    let anchor = anchor_prompt_tokens.max(0);
    if anchor > 0 {
        snap.context_used = anchor;
        if raw_sum <= 0 {
            snap.system_overhead = anchor;
        } else if raw_sum < anchor {
            if residual_to_overhead {
                snap.system_overhead = snap
                    .system_overhead
                    .saturating_add(anchor.saturating_sub(raw_sum));
            } else {
                scale_buckets_to_target(snap, anchor);
            }
        } else if raw_sum > anchor {
            scale_buckets_to_target(snap, anchor);
        }
    } else {
        snap.context_used = raw_sum;
    }
    snap.context_used > 0 && snap.total_bucket_tokens() > 0
}

/// 将所有正数桶按比例缩放至严格等于 `target`，并将舍入误差吸收到最大桶中。
pub fn scale_buckets_to_target(snap: &mut SessionContextBreakdown, target: i64) {
    if target <= 0 {
        return;
    }
    let sum = snap.total_bucket_tokens();
    if sum <= 0 || sum == target {
        return;
    }
    let scale = target as f64 / sum as f64;
    let mut vals = [
        snap.tool_results,
        snap.assistant_replies,
        snap.subagent_notices,
        snap.system_tools,
        snap.user_rules,
        snap.system_prompt,
        snap.compaction_summary,
        snap.skills,
        snap.mcp_tools,
        snap.user_messages,
        snap.system_overhead,
    ];

    let mut scaled_sum = 0_i64;
    let mut max_idx: Option<usize> = None;
    let mut max_val = -1_i64;

    for (idx, val) in vals.iter_mut().enumerate() {
        if *val > 0 {
            let scaled = ((*val as f64) * scale).round() as i64;
            let clamped = scaled.max(1);
            *val = clamped;
            scaled_sum = scaled_sum.saturating_add(clamped);
            if clamped > max_val {
                max_val = clamped;
                max_idx = Some(idx);
            }
        } else {
            *val = 0;
        }
    }

    let diff = target.saturating_sub(scaled_sum);
    if diff != 0 {
        if let Some(idx) = max_idx {
            if let Some(slot) = vals.get_mut(idx) {
                if slot.saturating_add(diff) >= 0 {
                    *slot = slot.saturating_add(diff);
                }
            }
        }
    }

    let [tr, ar, sn, st, ur, sp, cs, sk, mt, um, so] = vals;
    snap.tool_results = tr;
    snap.assistant_replies = ar;
    snap.subagent_notices = sn;
    snap.system_tools = st;
    snap.user_rules = ur;
    snap.system_prompt = sp;
    snap.compaction_summary = cs;
    snap.skills = sk;
    snap.mcp_tools = mt;
    snap.user_messages = um;
    snap.system_overhead = so;
}

#[cfg(test)]
mod tests {
    use core_types::usage::{ContextBreakdownSource, SessionContextBreakdown};
    use serde_json::json;

    use super::{
        estimate_any_tokens, estimate_text_tokens, reconcile_context_breakdown,
        ContextBucketAccumulator, ESTIMATED_IMAGE_TOKENS,
    };

    #[test]
    fn image_folding_and_anchor_reconciliation() {
        let huge_data_uri = format!("data:image/png;base64,{}", "A".repeat(4096));
        assert_eq!(estimate_text_tokens(&huge_data_uri), ESTIMATED_IMAGE_TOKENS);

        let obj = json!({
            "type": "image_url",
            "image_url": { "url": huge_data_uri },
            "signature": "should_be_ignored_completely"
        });
        assert_eq!(estimate_any_tokens(&obj), ESTIMATED_IMAGE_TOKENS);

        let mut acc = ContextBucketAccumulator {
            system_prompt: 500,
            user_messages: 300,
            assistant_replies: 200,
            ..ContextBucketAccumulator::default()
        };
        acc.reset_for_compaction(150);
        assert_eq!(acc.system_prompt, 500);
        assert_eq!(acc.user_messages, 0);
        assert_eq!(acc.compaction_summary, 150);

        let mut snap = SessionContextBreakdown {
            agent: String::from("claude"),
            session_id: String::from("s1"),
            model: Some(String::from("claude-sonnet-4-6")),
            context_used: 0,
            context_limit: 0,
            request_budget: 0,
            source: ContextBreakdownSource::Estimated,
            updated_at_ms: 1_765_700_000_000,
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
        assert!(reconcile_context_breakdown(&mut snap, 1000, true));
        assert_eq!(snap.total_bucket_tokens(), 1000);
        assert_eq!(snap.system_overhead, 350);

        assert!(reconcile_context_breakdown(&mut snap, 500, false));
        assert_eq!(snap.total_bucket_tokens(), 500);
    }
}
