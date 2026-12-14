use std::fs;
use std::path::Path;
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

use core_types::mcp::{McpAgentVisibilityRules, McpEntryToken};
use foldhash::{HashMap, HashMapExt};
use rand::rngs::OsRng;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::McpGatewayError;

pub const ENTRY_TOKEN_PREFIX: &str = "qy_ent_";
const FALLBACK_TOKEN_ID: &str = "local-default";

/// 预计算摘要后的入口令牌快照，供常量时间鉴权使用。
#[derive(Debug, Clone)]
pub struct CompiledEntryToken {
    pub meta: McpEntryToken,
    pub raw: String,
    pub hash: [u8; 32],
}

pub fn now_epoch_ms() -> i64 {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0_u128, |d| d.as_millis());
    i64::try_from(millis).unwrap_or(i64::MAX)
}

pub fn compile_entry_tokens(tokens: &[McpEntryToken]) -> Vec<CompiledEntryToken> {
    let mut out = Vec::with_capacity(tokens.len());
    for tok in tokens {
        let Some(raw) = tok
            .token
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let mut meta = tok.clone();
        meta.token = None;
        if meta.token_suffix.is_empty() {
            meta.token_suffix = format_token_suffix(raw);
        }
        let digest = Sha256::digest(raw.as_bytes());
        let mut hash = [0_u8; 32];
        hash.copy_from_slice(&digest);
        out.push(CompiledEntryToken {
            meta,
            raw: raw.to_owned(),
            hash,
        });
    }
    out
}

pub fn generate_entry_token() -> String {
    let mut raw = [0_u8; 16];
    OsRng.fill_bytes(&mut raw);
    format!("{ENTRY_TOKEN_PREFIX}{}", hex::encode(raw))
}

pub fn format_token_suffix(token: &str) -> String {
    let trimmed = token.trim();
    if trimmed.len() <= 4 {
        return String::from("····");
    }
    let tail_start = trimmed.len().saturating_sub(4);
    if trimmed.is_char_boundary(tail_start) {
        format!("···{}", trimmed.get(tail_start..).unwrap_or(""))
    } else {
        let tail: String = trimmed
            .chars()
            .rev()
            .take(4)
            .collect::<Vec<char>>()
            .into_iter()
            .rev()
            .collect();
        format!("···{tail}")
    }
}

/// 常量时间等长字节切片比较，避免入口令牌校验通过响应耗时侧信道泄漏。
pub fn constant_time_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0_u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// 全量遍历已配置入口令牌并执行常量时间哈希比对（不提前短路退出）。
pub fn match_entry_token<'a>(
    tokens: &'a [CompiledEntryToken],
    candidate: &str,
) -> Option<&'a CompiledEntryToken> {
    let cand = candidate.trim();
    if cand.is_empty() || tokens.is_empty() {
        return None;
    }
    let digest = Sha256::digest(cand.as_bytes());
    let mut cand_hash = [0_u8; 32];
    cand_hash.copy_from_slice(&digest);

    let mut matched_idx: Option<usize> = None;
    for (idx, tok) in tokens.iter().enumerate() {
        if constant_time_eq_32(&tok.hash, &cand_hash) && matched_idx.is_none() {
            matched_idx = Some(idx);
        }
    }
    matched_idx.and_then(|i| tokens.get(i))
}

#[derive(Debug, Serialize, Deserialize)]
struct FallbackTokenFile {
    token: McpEntryToken,
}

/// 加载或自动生成离线兜底入口令牌，并以 `0600` 原子写入磁盘。
pub fn load_or_create_fallback_token(path: Option<&Path>) -> Result<McpEntryToken, McpGatewayError> {
    if let Some(file_path) = path {
        if let Ok(data) = fs::read(file_path) {
            if let Ok(mut doc) = serde_json::from_slice::<FallbackTokenFile>(&data) {
                let has_raw = doc
                    .token
                    .token
                    .as_deref()
                    .map(str::trim)
                    .is_some_and(|s| !s.is_empty());
                if has_raw {
                    if doc.token.id.is_empty() {
                        doc.token.id = String::from(FALLBACK_TOKEN_ID);
                    }
                    if doc.token.name.is_empty() {
                        doc.token.name = String::from("default");
                    }
                    if doc.token.token_suffix.is_empty() {
                        if let Some(raw) = doc.token.token.as_deref() {
                            doc.token.token_suffix = format_token_suffix(raw);
                        }
                    }
                    doc.token.is_default = true;
                    return Ok(doc.token);
                }
            }
        }
    }

    let raw = generate_entry_token();
    let now = now_epoch_ms();
    let tok = McpEntryToken {
        id: String::from(FALLBACK_TOKEN_ID),
        name: String::from("default"),
        token_suffix: format_token_suffix(&raw),
        token: Some(raw),
        agent: None,
        client_kind: None,
        color: None,
        machine_id: None,
        is_default: true,
        created_at_ms: now,
        updated_at_ms: now,
    };

    if let Some(file_path) = path {
        let doc = FallbackTokenFile { token: tok.clone() };
        let mut encoded = serde_json::to_vec_pretty(&doc).map_err(|err| {
            McpGatewayError::ClientConfig(format!("serialize fallback token: {err}"))
        })?;
        encoded.push(b'\n');
        sys::fs_atomic::write_atomic_mode(file_path, &encoded, 0o600)?;
    }

    Ok(tok)
}

// ---- 客户端别名归一化与可见性规则 ----

const PRESET_CLIENT_ALIASES: &[(&str, &[&str])] = &[
    ("claude-code", &["claude-code", "claude code", "claude", "cc"]),
    (
        "codex",
        &["codex", "codex-mcp-client", "openai-codex", "openai codex"],
    ),
    (
        "cursor",
        &[
            "cursor",
            "cursor-agent",
            "cursor-local",
            "cursor-cli",
            "cursor cli",
            "cursor-vscode",
        ],
    ),
    (
        "antigravity",
        &[
            "antigravity",
            "antigravity-app",
            "antigravity-agent",
            "antigravity-cli",
            "antigravity-client",
            "agy",
        ],
    ),
    ("windsurf", &["windsurf", "windsurf-ide", "codeium-windsurf"]),
    (
        "vscode",
        &[
            "vscode",
            "vs-code",
            "vs code",
            "visual-studio-code",
            "visual studio code",
        ],
    ),
    ("opencode", &["opencode", "open-code", "open code"]),
    ("gemini-cli", &["gemini-cli", "gemini cli", "gemini"]),
    (
        "kimi",
        &["kimi", "kimi-code", "kimi code", "kimi-cli", "kimi cli"],
    ),
    (
        "kiro-cli",
        &["kiro-cli", "kiro cli", "kiro", "kiro-ide", "kiro ide"],
    ),
    ("pi", &["pi", "pi-mcp-adapter", "pi-desktop"]),
    ("trae", &["trae", "trae-ide", "trae ide", "trae-cn", "trae cn"]),
    (
        "qoder",
        &["qoder", "qoder-cli", "qoder cli", "qodercli", "qoder-cn"],
    ),
    ("zcode", &["zcode", "z-code", "z code"]),
    (
        "codebuddy",
        &[
            "codebuddy",
            "code-buddy",
            "code buddy",
            "codebuddy-ai",
            "codebuddy-cli",
            "codebuddy cli",
        ],
    ),
    (
        "workbuddy",
        &[
            "workbuddy",
            "workbuddy-ai",
            "work-buddy",
            "work buddy",
            "workbuddy ai",
            "workbuddyai",
            "workbuddy-intl",
        ],
    ),
    ("dsh", &["dsh", "deepseek-harness", "deepseek harness", "dsh-desktop"]),
    ("cline", &["cline", "cline-cli", "cline cli", "claude-dev"]),
    ("zed", &["zed", "zed-editor", "zed editor"]),
];

fn preset_alias_lookup() -> &'static HashMap<String, &'static str> {
    static LOOKUP: OnceLock<HashMap<String, &'static str>> = OnceLock::new();
    LOOKUP.get_or_init(|| {
        let mut map = HashMap::with_capacity(128);
        for &(canonical, aliases) in PRESET_CLIENT_ALIASES {
            map.insert(canonical.to_ascii_lowercase(), canonical);
            map.insert(collapse_client_alias_key(canonical), canonical);
            for &alias in aliases {
                let lower = alias.trim().to_ascii_lowercase();
                if !lower.is_empty() {
                    map.insert(lower, canonical);
                }
                let collapsed = collapse_client_alias_key(alias);
                if !collapsed.is_empty() {
                    map.insert(collapsed, canonical);
                }
            }
        }
        map
    })
}

pub fn collapse_client_alias_key(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let parts: Vec<String> = trimmed
        .split(|c: char| c.is_whitespace() || c == '_' || c == '-')
        .filter(|p| !p.is_empty())
        .map(|p| p.to_ascii_lowercase())
        .collect();
    parts.join("-")
}

pub fn resolve_preset_client_id(raw: &str) -> Option<&'static str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let table = preset_alias_lookup();
    if let Some(&id) = table.get(&trimmed.to_ascii_lowercase()) {
        return Some(id);
    }
    table.get(&collapse_client_alias_key(trimmed)).copied()
}

pub fn normalize_visibility_agent_id(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::from("unknown");
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower == "unknown" || lower == "default" {
        return String::from("unknown");
    }
    if let Some(canonical) = resolve_preset_client_id(trimmed) {
        return canonical.to_owned();
    }
    lower
}

pub fn normalize_client_kind(raw: &str) -> Option<String> {
    let s = raw.trim().to_ascii_lowercase();
    if s.is_empty() || s.len() > 32 {
        return None;
    }
    if s.starts_with('-') || s.ends_with('-') {
        return None;
    }
    if s.bytes()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
    {
        Some(s)
    } else {
        None
    }
}

pub fn resolve_client_identity(
    bound_agent: Option<&str>,
    token_name: Option<&str>,
    client_info_name: Option<&str>,
) -> String {
    if let Some(s) = bound_agent.map(str::trim).filter(|s| !s.is_empty()) {
        return s.to_owned();
    }
    if let Some(s) = token_name
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"))
    {
        return s.to_owned();
    }
    if let Some(s) = client_info_name.map(str::trim).filter(|s| !s.is_empty()) {
        return s.to_owned();
    }
    String::from("default")
}

pub fn resolve_client_visibility_id(
    client_kind: Option<&str>,
    bound_agent: Option<&str>,
    token_name: Option<&str>,
    client_info_name: Option<&str>,
) -> String {
    for raw in [client_kind, bound_agent, token_name, client_info_name]
        .into_iter()
        .flatten()
    {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        if lower == "default" || lower == "unknown" {
            continue;
        }
        return normalize_visibility_agent_id(trimmed);
    }
    String::from("unknown")
}

pub fn canonical_monitor_agent_slug(raw: &str) -> Option<String> {
    let norm = normalize_visibility_agent_id(raw);
    if norm.is_empty() || norm == "unknown" || norm == "default" {
        return None;
    }
    let slug = match norm.as_str() {
        "claude-code" => "claude",
        "gemini-cli" => "gemini",
        "kiro-cli" => "kiro",
        other => other,
    };
    Some(slug.to_owned())
}

pub fn is_visible_to_agent(rules: &McpAgentVisibilityRules, normalized_client: &str) -> bool {
    if rules.only.is_empty() && rules.deny.is_empty() {
        return true;
    }
    let client = normalize_visibility_agent_id(normalized_client);
    if !rules.deny.is_empty() && client != "unknown" {
        for entry in &rules.deny {
            if normalize_visibility_agent_id(entry) == client {
                return false;
            }
        }
    }
    if rules.only.is_empty() {
        return true;
    }
    if client == "unknown" {
        return false;
    }
    rules
        .only
        .iter()
        .any(|entry| normalize_visibility_agent_id(entry) == client)
}
