use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use utoipa::ToSchema;

/// UTC 毫秒级整数时间戳，贯穿 v2 数据库与网络接口。
pub type TimestampMs = i64;

pub const API_V2_PREFIX: &str = "/api/v2";
pub const HEADER_AUTH_KEY: &str = "X-Qingya-Key";
pub const HEADER_LEGACY_AUTH_KEY: &str = "X-Agent-Status-Key";

/// 轻芽完整支持的 26 个编码代理规范标识。
pub const ALL_CODING_AGENTS: [&str; 26] = [
    "claude",
    "codex",
    "antigravity",
    "gemini",
    "copilot",
    "opencode",
    "pi",
    "omp",
    "omo",
    "dsh",
    "kimi",
    "qwen",
    "openclaw",
    "hermes",
    "cline",
    "roo",
    "kilo",
    "amp",
    "droid",
    "goose",
    "zed",
    "kiro",
    "grok",
    "zcode",
    "codebuddy",
    "workbuddy",
];

/// 轻芽完整支持的 15 个订阅额度探测渠道标识。
pub const ALL_QUOTA_AGENTS: [&str; 15] = [
    "antigravity",
    "codex",
    "claude",
    "amp",
    "kiro",
    "grok",
    "copilot",
    "cline",
    "kilo",
    "opencode",
    "kimi",
    "droid",
    "hermes",
    "zcode",
    "gemini",
];

/// MCP 网关内置支持的 17 个预设客户端标识。
pub const ALL_MCP_PRESET_CLIENTS: [&str; 17] = [
    "claude-code",
    "codex",
    "cursor",
    "antigravity",
    "windsurf",
    "vscode",
    "opencode",
    "gemini-cli",
    "kimi",
    "kiro-cli",
    "pi",
    "trae",
    "qoder",
    "zcode",
    "codebuddy",
    "workbuddy",
    "dsh",
];

pub const DEFAULT_SUMMARY_CHARS: usize = 48;

/// 返回当前 UTC 毫秒时间戳。
pub fn now_timestamp_ms() -> TimestampMs {
    chrono::Utc::now().timestamp_millis()
}

/// 将毫秒时间戳格式化为标准 RFC3339 UTC 字符串（用于落盘标记与就绪文件兼容）。
pub fn format_rfc3339_ms(ts_ms: TimestampMs) -> String {
    chrono::DateTime::from_timestamp_millis(ts_ms)
        .unwrap_or(chrono::DateTime::UNIX_EPOCH)
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

/// 兼容解析 RFC3339 字符串、整数秒或整数毫秒时间戳。
pub fn parse_flex_timestamp_ms(val: &serde_json::Value) -> Option<TimestampMs> {
    match val {
        serde_json::Value::Number(num) => {
            if let Some(i) = num.as_i64() {
                normalize_epoch_number(i as f64)
            } else {
                num.as_f64().and_then(normalize_epoch_number)
            }
        }
        serde_json::Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                return None;
            }
            if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(trimmed) {
                let utc = dt.with_timezone(&chrono::Utc);
                if utc.timestamp() <= 63_072_000 {
                    return None;
                }
                return Some(utc.timestamp_millis());
            }
            if let Ok(date) = chrono::NaiveDate::parse_from_str(trimmed, "%Y-%m-%d") {
                if let Some(ndt) = date.and_hms_opt(0, 0, 0) {
                    let ms = ndt.and_utc().timestamp_millis();
                    if ms > 63_072_000_000 {
                        return Some(ms);
                    }
                }
            }
            trimmed.parse::<f64>().ok().and_then(normalize_epoch_number)
        }
        _ => None,
    }
}

fn normalize_epoch_number(v: f64) -> Option<TimestampMs> {
    if !v.is_finite() || v <= 0.0 {
        return None;
    }
    // 大于 1e12 视为毫秒，否则按秒转换，过滤 1971 年及以前的哨兵零值。
    let ms = if v > 1_000_000_000_000.0 {
        v as i64
    } else {
        (v * 1000.0) as i64
    };
    if ms <= 63_072_000_000 {
        None
    } else {
        Some(ms)
    }
}

/// 规范化代理目录名（仅保留小写字母、数字、`-`、`_`，空值回落为 `unknown`）。
pub fn sanitize_agent_slug(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.trim().chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_lowercase() || lower.is_ascii_digit() || lower == '-' || lower == '_' {
            out.push(lower);
        }
    }
    if out.is_empty() {
        String::from("unknown")
    } else {
        out
    }
}

/// 计算会话标识的 16 位十六进制碰撞安全文件名摘要（SHA-256 前 8 字节）。
pub fn marker_session_hash(session_id: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(session_id.trim().as_bytes());
    let digest = hasher.finalize();
    let mut prefix = [0_u8; 8];
    for (dst, src) in prefix.iter_mut().zip(digest.iter()) {
        *dst = *src;
    }
    hex::encode(prefix)
}

/// 提取首行、折叠连续空白并截断为单行摘要，避免完整用户提示词落入状态标记或网络载荷。
pub fn short_summary(text: &str, max_chars: usize) -> String {
    let limit = if max_chars == 0 {
        DEFAULT_SUMMARY_CHARS
    } else {
        max_chars
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let first_line = trimmed.split(['\n', '\r']).next().unwrap_or("").trim();
    if first_line.is_empty() {
        return String::new();
    }

    let mut collapsed = String::with_capacity(first_line.len());
    let mut prev_space = false;
    for ch in first_line.chars() {
        if ch.is_whitespace() {
            if !prev_space {
                collapsed.push(' ');
                prev_space = true;
            }
        } else {
            prev_space = false;
            collapsed.push(ch);
        }
    }
    let clean = collapsed.trim();
    let char_count = clean.chars().count();
    if char_count <= limit {
        return clean.to_owned();
    }
    if limit == 1 {
        return String::from("…");
    }
    let mut truncated: String = clean.chars().take(limit - 1).collect();
    truncated.push('…');
    truncated
}

/// 判断字符串是否仅为通用事件令牌（防止后续泛化事件名覆盖已有任务摘要）。
pub fn is_generic_status_message(msg: &str) -> bool {
    let trimmed = msg.trim();
    if matches!(
        trimmed,
        "stopped"
            | "permission request"
            | "notification"
            | "user_message"
            | "task_started"
            | "task_complete"
            | "turn_aborted"
            | "turn_started"
            | "turn_completed"
            | "interrupted"
            | "failed"
            | "idle"
            | "exec_approval_request"
            | "apply_patch_approval_request"
            | "request_user_input"
            | "user_input_request"
            | "elicitation_request"
    ) {
        return true;
    }
    let count = trimmed.chars().count();
    if trimmed.is_empty() || count > 48 {
        return false;
    }
    let mut has_ascii_letter = false;
    for ch in trimmed.chars() {
        if !ch.is_ascii() || ch == ' ' {
            return false;
        }
        if matches!(ch, '_' | '-' | ':' | '.') || ch.is_ascii_digit() {
            continue;
        }
        if ch.is_ascii_alphabetic() {
            has_ascii_letter = true;
            continue;
        }
        return false;
    }
    has_ascii_letter
}

/// 邮箱地址脱敏展示（如 `al***@example.com`），绝不展示完整本地用户名。
pub fn redact_email(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if let Some((local, domain)) = trimmed.split_once('@') {
        if !local.is_empty() {
            let local_chars: Vec<char> = local.chars().collect();
            let keep = if local_chars.len() <= 2 { 1 } else { 2 };
            let prefix: String = local_chars.into_iter().take(keep).collect();
            return format!("{prefix}***@{domain}");
        }
    }
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= 3 {
        trimmed.to_owned()
    } else {
        let prefix: String = chars.into_iter().take(2).collect();
        format!("{prefix}***")
    }
}

/// 生成跨设备一致且不可逆的订阅账号标识哈希（前 16 位十六进制）。
pub fn hash_quota_identity(scope: &str, raw: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"agent-status:quota-id:");
    hasher.update(scope.as_bytes());
    hasher.update(b":");
    hasher.update(raw.as_bytes());
    let digest = hasher.finalize();
    let mut prefix = [0_u8; 8];
    for (dst, src) in prefix.iter_mut().zip(digest.iter()) {
        *dst = *src;
    }
    hex::encode(prefix)
}

/// `/healthz` 健康探针响应。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct HealthResponse {
    pub status: String,
    pub version: String,
    pub timestamp_ms: TimestampMs,
}
