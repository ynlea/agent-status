use std::collections::BTreeMap;

use core_types::mcp::{McpProject, McpToolFilterRules, MCP_SCOPE_GLOBAL};
use sha2::{Digest, Sha256};

pub const TOOL_NAME_MIN_BUDGET: usize = 16;
pub const TOOL_NAME_MAX_BUDGET: usize = 64;

const TOOL_SCHEMA_BASE_OVERHEAD_TOKENS: usize = 8;
const MAX_SCHEMA_DEPTH: usize = 32;
const SCHEMA_DEPTH_OVERFLOW_TOKENS: usize = 4;

/// 在不超过 `max_bytes` 的前提下按合法 UTF-8 字符边界截断字符串。
pub fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> (&str, bool) {
    if max_bytes == 0 {
        return ("", !s.is_empty());
    }
    if s.len() <= max_bytes {
        return (s, false);
    }
    let mut cut = max_bytes;
    while cut > 0 && !s.is_char_boundary(cut) {
        cut -= 1;
    }
    (s.get(..cut).unwrap_or(""), true)
}

pub fn truncate_chars(s: &str, max_chars: usize) -> String {
    if max_chars == 0 || s.is_empty() {
        return String::new();
    }
    s.chars().take(max_chars).collect()
}

/// 组装 `<upstream>__<suffix>` 并在超出字节预算时以全称 SHA-256 前 6 位做 UTF-8 边界安全截断。
pub fn format_exposed_tool_name(upstream: &str, suffix: &str, budget: usize) -> String {
    let budget = budget.clamp(TOOL_NAME_MIN_BUDGET, TOOL_NAME_MAX_BUDGET);
    let candidate = format!("{upstream}__{suffix}");
    if candidate.len() <= budget {
        return candidate;
    }

    let digest = Sha256::digest(candidate.as_bytes());
    let hex_full = hex::encode(digest);
    let hash6 = hex_full.get(..6).unwrap_or("");
    let tail = format!("_{hash6}");
    let prefix = format!("{upstream}__");

    if prefix.len().saturating_add(tail.len()) >= budget {
        let keep = budget.saturating_sub(tail.len());
        let (head, _) = truncate_utf8_bytes(&candidate, keep);
        return format!("{head}{tail}");
    }

    let max_orig_bytes = budget.saturating_sub(prefix.len()).saturating_sub(tail.len());
    let (cut_suffix, _) = truncate_utf8_bytes(suffix, max_orig_bytes);
    format!("{prefix}{cut_suffix}{tail}")
}

/// 非递归通配符 `*` 匹配，避免极端模式下的回溯栈溢出。
pub fn match_glob(pattern: &str, value: &str) -> bool {
    let p_chars: Vec<char> = pattern.chars().collect();
    let v_chars: Vec<char> = value.chars().collect();
    let mut p_idx = 0_usize;
    let mut v_idx = 0_usize;
    let mut star_idx: Option<usize> = None;
    let mut match_idx = 0_usize;

    while v_idx < v_chars.len() {
        let pc = p_chars.get(p_idx).copied();
        let vc = v_chars.get(v_idx).copied();
        if pc.is_some() && pc == vc {
            p_idx += 1;
            v_idx += 1;
        } else if pc == Some('*') {
            star_idx = Some(p_idx);
            match_idx = v_idx;
            p_idx += 1;
        } else if let Some(si) = star_idx {
            p_idx = si + 1;
            match_idx += 1;
            v_idx = match_idx;
        } else {
            return false;
        }
    }
    while p_chars.get(p_idx) == Some(&'*') {
        p_idx += 1;
    }
    p_idx == p_chars.len()
}

/// 校验工具是否通过上游的 allow / deny 过滤规则（deny 始终优先于 allow）。
pub fn is_tool_allowed(rules: &McpToolFilterRules, original_tool_name: &str) -> bool {
    if !rules.allow.is_empty() {
        let mut has_non_empty = false;
        let mut matched = false;
        for pat in &rules.allow {
            let trimmed = pat.trim();
            if trimmed.is_empty() {
                continue;
            }
            has_non_empty = true;
            if match_glob(trimmed, original_tool_name) {
                matched = true;
                break;
            }
        }
        if has_non_empty && !matched {
            return false;
        }
    }
    for pat in &rules.deny {
        let trimmed = pat.trim();
        if trimmed.is_empty() {
            continue;
        }
        if match_glob(trimmed, original_tool_name) {
            return false;
        }
    }
    true
}

/// 项目级 `disabled_tools` 仅作用于项目作用域上游，绝不屏蔽全局上游工具。
pub fn is_project_tool_disabled(
    project: Option<&McpProject>,
    defined_in: &str,
    upstream: &str,
    original_name: &str,
    orig_exposed_name: &str,
    effective_exposed_name: &str,
) -> bool {
    let Some(proj) = project else {
        return false;
    };
    if defined_in.is_empty() || defined_in == MCP_SCOPE_GLOBAL || proj.disabled_tools.is_empty() {
        return false;
    }
    let scoped_pair = format!("{upstream}::{original_name}");
    proj.disabled_tools.iter().any(|raw| {
        let entry = raw.trim();
        !entry.is_empty()
            && (entry == scoped_pair
                || entry == orig_exposed_name
                || entry == effective_exposed_name)
    })
}

pub fn format_scoped_resource_uri(upstream: &str, raw_uri: &str) -> String {
    format!("{upstream}::{raw_uri}")
}

/// 解析带上游前缀的资源 URI（支持 `<upstream>::<uri>`、`qingya://<upstream>/<uri>` 与 `zevan://<upstream>/<uri>`）。
pub fn parse_scoped_resource_uri(uri: &str) -> Option<(&str, &str)> {
    let trimmed = uri.trim();
    if trimmed.is_empty() {
        return None;
    }
    for scheme in ["qingya://", "zevan://"] {
        if let Some(rest) = trimmed.strip_prefix(scheme) {
            let (up, inner) = rest.split_once('/')?;
            let up = up.trim();
            if !up.is_empty() && !inner.is_empty() {
                return Some((up, inner));
            }
            return None;
        }
    }
    let (up, inner) = trimmed.split_once("::")?;
    let up = up.trim();
    if !up.is_empty() && !inner.is_empty() {
        Some((up, inner))
    } else {
        None
    }
}

pub fn format_scoped_prompt_name(upstream: &str, raw_prompt: &str) -> String {
    format!("{upstream}__{raw_prompt}")
}

pub fn parse_scoped_prompt_name(name: &str) -> Option<(&str, &str)> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some((up, inner)) = trimmed.split_once("__") {
        let up = up.trim();
        if !up.is_empty() && !inner.is_empty() {
            return Some((up, inner));
        }
    }
    if let Some((up, inner)) = trimmed.split_once("::") {
        let up = up.trim();
        if !up.is_empty() && !inner.is_empty() {
            return Some((up, inner));
        }
    }
    None
}

/// 递归按字典序重排 JSON 对象键，确保 `tools/list` 序列化结果跨重启字节级稳定，最大化 KV-Cache 命中率。
pub fn canonicalize_json_value(val: &serde_json::Value) -> String {
    let mut out = String::with_capacity(128);
    write_canonical_json(&mut out, val);
    out
}

pub fn canonicalize_json_to_value(val: &serde_json::Value) -> serde_json::Value {
    match val {
        serde_json::Value::Object(map) => {
            let mut sorted: BTreeMap<&str, &serde_json::Value> = BTreeMap::new();
            for (k, v) in map {
                sorted.insert(k.as_str(), v);
            }
            let mut out = serde_json::Map::with_capacity(sorted.len());
            for (k, v) in sorted {
                out.insert(k.to_owned(), canonicalize_json_to_value(v));
            }
            serde_json::Value::Object(out)
        }
        serde_json::Value::Array(arr) => {
            serde_json::Value::Array(arr.iter().map(canonicalize_json_to_value).collect())
        }
        other => other.clone(),
    }
}

pub fn canonicalize_json_opt(schema: Option<&serde_json::Value>) -> serde_json::Value {
    match schema {
        Some(v) if !v.is_null() => canonicalize_json_to_value(v),
        _ => default_empty_tool_schema(),
    }
}

pub fn default_empty_tool_schema() -> serde_json::Value {
    let mut map = serde_json::Map::new();
    map.insert(
        String::from("properties"),
        serde_json::Value::Object(serde_json::Map::new()),
    );
    map.insert(
        String::from("type"),
        serde_json::Value::String(String::from("object")),
    );
    serde_json::Value::Object(map)
}

pub fn canonicalize_json_str(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return canonicalize_json_value(&default_empty_tool_schema());
    }
    match serde_json::from_str::<serde_json::Value>(trimmed) {
        Ok(val) => canonicalize_json_value(&val),
        Err(_) => trimmed.to_owned(),
    }
}

fn write_canonical_json(out: &mut String, val: &serde_json::Value) {
    match val {
        serde_json::Value::Null => out.push_str("null"),
        serde_json::Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        serde_json::Value::Number(n) => out.push_str(&n.to_string()),
        serde_json::Value::String(s) => {
            if let Ok(encoded) = serde_json::to_string(s) {
                out.push_str(&encoded);
            }
        }
        serde_json::Value::Array(items) => {
            out.push('[');
            for (idx, item) in items.iter().enumerate() {
                if idx > 0 {
                    out.push(',');
                }
                write_canonical_json(out, item);
            }
            out.push(']');
        }
        serde_json::Value::Object(map) => {
            let mut keys: Vec<&str> = map.keys().map(String::as_str).collect();
            keys.sort_unstable();
            out.push('{');
            for (idx, k) in keys.iter().enumerate() {
                if idx > 0 {
                    out.push(',');
                }
                if let Ok(encoded_k) = serde_json::to_string(k) {
                    out.push_str(&encoded_k);
                }
                out.push(':');
                if let Some(v) = map.get(*k) {
                    write_canonical_json(out, v);
                } else {
                    out.push_str("null");
                }
            }
            out.push('}');
        }
    }
}

#[derive(Debug, Default)]
pub struct TokenAccumulator {
    word_tokens: usize,
    cjk_chars: usize,
    punct_chars: usize,
    fixed_tokens: usize,
}

fn is_cjk_char(ch: char) -> bool {
    let code = u32::from(ch);
    (0x3000..=0x303F).contains(&code)
        || (0x3040..=0x30FF).contains(&code)
        || (0x3400..=0x4DBF).contains(&code)
        || (0x4E00..=0x9FFF).contains(&code)
        || (0xAC00..=0xD7AF).contains(&code)
        || (0xF900..=0xFAFF).contains(&code)
        || (0xFF00..=0xFFEF).contains(&code)
        || (0x20000..=0x2A6DF).contains(&code)
}

impl TokenAccumulator {
    pub fn push_text(&mut self, text: &str) {
        let mut ascii_run = 0_usize;
        for ch in text.chars() {
            if ch.is_ascii_alphanumeric() {
                ascii_run += 1;
                continue;
            }
            if ascii_run > 0 {
                self.word_tokens += ascii_run.div_ceil(4);
                ascii_run = 0;
            }
            if is_cjk_char(ch) {
                self.cjk_chars += 1;
            } else if !ch.is_whitespace() {
                self.punct_chars += 1;
            }
        }
        if ascii_run > 0 {
            self.word_tokens += ascii_run.div_ceil(4);
        }
    }

    pub fn push_map(&mut self, obj: &serde_json::Map<String, serde_json::Value>, depth: usize) {
        let commas = obj.len().saturating_sub(1);
        self.punct_chars += 2 + commas;
        for (k, v) in obj {
            self.punct_chars += 3;
            self.push_text(k);
            self.push_value(v, depth + 1);
        }
    }

    pub fn push_value(&mut self, val: &serde_json::Value, depth: usize) {
        if depth >= MAX_SCHEMA_DEPTH {
            self.fixed_tokens += SCHEMA_DEPTH_OVERFLOW_TOKENS;
            return;
        }
        match val {
            serde_json::Value::Null => self.word_tokens += 1,
            serde_json::Value::Bool(b) => self.word_tokens += if *b { 1 } else { 2 },
            serde_json::Value::Number(n) => self.push_text(&n.to_string()),
            serde_json::Value::String(s) => {
                self.punct_chars += 2;
                self.push_text(s);
            }
            serde_json::Value::Array(items) => {
                let commas = items.len().saturating_sub(1);
                self.punct_chars += 2 + commas;
                for item in items {
                    self.push_value(item, depth + 1);
                }
            }
            serde_json::Value::Object(map) => self.push_map(map, depth),
        }
    }

    pub fn finish(&self) -> usize {
        self.word_tokens
            + (self.cjk_chars * 3).div_ceil(2)
            + self.punct_chars.div_ceil(2)
            + self.fixed_tokens
    }
}

pub fn estimate_text_tokens(text: &str) -> usize {
    if text.is_empty() {
        return 0;
    }
    let mut acc = TokenAccumulator::default();
    acc.push_text(text);
    acc.finish()
}

pub fn estimate_schema_tokens(schema: Option<&serde_json::Value>) -> usize {
    let Some(val) = schema else {
        return 0;
    };
    if val.is_null() {
        return 0;
    }
    let mut acc = TokenAccumulator::default();
    if let Some(map) = val.as_object() {
        acc.push_map(map, 0);
    } else {
        acc.push_value(val, 0);
    }
    acc.finish()
}

pub fn estimate_tool_tokens(
    effective_name: &str,
    effective_description: &str,
    schema: Option<&serde_json::Value>,
) -> usize {
    let name_tokens = estimate_text_tokens(effective_name);
    let desc_tokens = estimate_text_tokens(effective_description.trim());
    let schema_tokens = estimate_schema_tokens(schema);
    (TOOL_SCHEMA_BASE_OVERHEAD_TOKENS + name_tokens + desc_tokens + schema_tokens).max(1)
}
