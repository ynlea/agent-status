use foldhash::{HashSet, HashSetExt};

use crate::naming::truncate_utf8_bytes;

pub const MAX_CALL_PAYLOAD_BYTES: usize = 32 * 1024;
pub const MAX_STRING_REDACT_WINDOW_BYTES: usize = 64 * 1024;
pub const MAX_ERROR_BYTES: usize = 1024;

pub const MASK_DISPLAY: &str = "••••••••";
pub const MASK_REDACTED: &str = "<REDACTED>";
pub const MASK_PAYLOAD: &str = "[REDACTED]";

const SECRET_KEY_SUBSTRINGS: &[&str] = &[
    "token",
    "key",
    "secret",
    "password",
    "passwd",
    "auth",
    "signature",
    "credential",
    "bearer",
    "cookie",
];

const SECRET_KEY_SEGMENTS: &[&str] = &["sig", "pwd", "pat", "jwt"];

const SENSITIVE_PAYLOAD_SUBSTRINGS: &[&str] = &[
    "api_key",
    "apikey",
    "password",
    "passwd",
    "secret",
    "authorization",
    "cookie",
    "credential",
    "private_key",
    "access_key",
    "client_secret",
];

const SENSITIVE_PAYLOAD_SEGMENTS: &[&str] = &["pwd", "pat", "jwt"];

struct TokenPrefixSpec {
    prefix: &'static str,
    min_tail: usize,
}

const KNOWN_TOKEN_PREFIXES: &[TokenPrefixSpec] = &[
    TokenPrefixSpec {
        prefix: "qy_ent_",
        min_tail: 4,
    },
    TokenPrefixSpec {
        prefix: "zv_adm_",
        min_tail: 4,
    },
    TokenPrefixSpec {
        prefix: "zv_ent_",
        min_tail: 4,
    },
    TokenPrefixSpec {
        prefix: "github_pat_",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "ghp_",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "gho_",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "ghu_",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "ghs_",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "ghr_",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "sk-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "rk-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "xoxb-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "xoxp-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "xoxa-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "xoxr-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "xoxs-",
        min_tail: 8,
    },
    TokenPrefixSpec {
        prefix: "AIza",
        min_tail: 8,
    },
];

/// 三阶段敏感凭据脱敏器（结构化敏感键 -> URL/Auth/令牌前缀 -> 保险库已知明文替换）。
#[derive(Debug, Clone, Default)]
pub struct Redactor {
    known_secrets: Vec<String>,
}

impl Redactor {
    /// 按长度降序去重排序已知密钥，避免短密钥先替换导致长密钥残余片段泄漏。
    pub fn new(secrets: impl IntoIterator<Item = String>) -> Self {
        let mut seen: HashSet<String> = HashSet::new();
        let mut list: Vec<String> = Vec::new();
        for raw in secrets {
            let s = raw.trim();
            if s.len() < 4 {
                continue;
            }
            if seen.insert(s.to_owned()) {
                list.push(s.to_owned());
            }
        }
        list.sort_unstable_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        Self {
            known_secrets: list,
        }
    }

    pub fn replace_known_secrets(&self, s: &str, mask: &str) -> String {
        if self.known_secrets.is_empty() || s.is_empty() {
            return s.to_owned();
        }
        let mut out = s.to_owned();
        for sec in &self.known_secrets {
            if out.contains(sec.as_str()) {
                out = out.replace(sec.as_str(), mask);
            }
        }
        out
    }

    pub fn redact_error_text(&self, raw: &str) -> String {
        let s = redact_error_text(raw);
        self.replace_known_secrets(&s, MASK_REDACTED)
    }

    pub fn redact_config_text(&self, raw: &str) -> String {
        let s = redact_config_text(raw);
        self.replace_known_secrets(&s, MASK_DISPLAY)
    }

    pub fn truncate_error_1kb(&self, raw: &str) -> String {
        let redacted = self.redact_error_text(raw);
        let (cut, _) = truncate_utf8_bytes(&redacted, MAX_ERROR_BYTES);
        cut.to_owned()
    }

    /// 递归脱敏 JSON 调用载荷并施加 64 KiB 单字段预截断与 32 KiB 最终存储上限。
    pub fn prepare_payload_for_storage(&self, raw: &serde_json::Value) -> (String, i64, bool) {
        if raw.is_null() {
            return (String::new(), 0, false);
        }
        let mut extra_trimmed = 0_i64;
        let mut any_pre_trimmed = false;
        let cleaned = self.redact_payload_value(raw, &mut extra_trimmed, &mut any_pre_trimmed);
        let Ok(serialized) = serde_json::to_string(&cleaned) else {
            return (String::new(), 0, false);
        };
        let orig_bytes = i64::try_from(serialized.len())
            .unwrap_or(i64::MAX)
            .saturating_add(extra_trimmed);
        let (cut, cut_truncated) = truncate_utf8_bytes(&serialized, MAX_CALL_PAYLOAD_BYTES);
        (cut.to_owned(), orig_bytes, cut_truncated || any_pre_trimmed)
    }

    pub fn redact_json_value(&self, val: &serde_json::Value) -> serde_json::Value {
        let mut extra = 0_i64;
        let mut pre = false;
        self.redact_payload_value(val, &mut extra, &mut pre)
    }

    fn redact_payload_value(
        &self,
        val: &serde_json::Value,
        extra_trimmed: &mut i64,
        any_pre_trimmed: &mut bool,
    ) -> serde_json::Value {
        match val {
            serde_json::Value::Object(map) => {
                let mut out = serde_json::Map::with_capacity(map.len());
                for (k, v) in map {
                    if is_sensitive_payload_key(k) {
                        out.insert(k.clone(), serde_json::Value::String(String::from(MASK_PAYLOAD)));
                    } else {
                        out.insert(
                            k.clone(),
                            self.redact_payload_value(v, extra_trimmed, any_pre_trimmed),
                        );
                    }
                }
                serde_json::Value::Object(out)
            }
            serde_json::Value::Array(items) => serde_json::Value::Array(
                items
                    .iter()
                    .map(|item| self.redact_payload_value(item, extra_trimmed, any_pre_trimmed))
                    .collect(),
            ),
            serde_json::Value::String(s) => {
                let work = if s.len() > MAX_STRING_REDACT_WINDOW_BYTES {
                    let (cut, _) = truncate_utf8_bytes(s, MAX_STRING_REDACT_WINDOW_BYTES);
                    let diff = i64::try_from(s.len().saturating_sub(cut.len())).unwrap_or(0);
                    *extra_trimmed = extra_trimmed.saturating_add(diff);
                    *any_pre_trimmed = true;
                    cut
                } else {
                    s.as_str()
                };
                serde_json::Value::String(self.redact_error_text(work))
            }
            other => other.clone(),
        }
    }
}

pub fn is_secret_key(key: &str) -> bool {
    let k = key.trim().to_ascii_lowercase();
    if k.is_empty() {
        return false;
    }
    if SECRET_KEY_SUBSTRINGS.iter().any(|sub| k.contains(sub)) {
        return true;
    }
    k.split(['_', '-', '.'])
        .any(|part| SECRET_KEY_SEGMENTS.contains(&part))
}

pub fn is_secret_arg_key(key: &str) -> bool {
    let trimmed = key.trim();
    if trimmed == "-p" {
        return true;
    }
    is_secret_key(trimmed.trim_start_matches('-'))
}

fn normalize_payload_key(key: &str) -> String {
    let trimmed = key.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(trimmed.len() + 4);
    let mut prev = 0_u8;
    for (idx, b) in trimmed.bytes().enumerate() {
        if b == b'-' || b == b'.' {
            out.push('_');
            prev = b;
            continue;
        }
        if b.is_ascii_uppercase() {
            if idx > 0 && (prev.is_ascii_lowercase() || prev.is_ascii_digit()) {
                out.push('_');
            }
            out.push((b + (b'a' - b'A')) as char);
            prev = b;
            continue;
        }
        out.push(b as char);
        prev = b;
    }
    out
}

/// 判定 JSON 载荷键名是否敏感，显式豁免 `tokens` / `progress_token` 等非凭据指标字段。
pub fn is_sensitive_payload_key(key: &str) -> bool {
    let norm = normalize_payload_key(key);
    if norm.is_empty() {
        return false;
    }
    if SENSITIVE_PAYLOAD_SUBSTRINGS
        .iter()
        .any(|sub| norm.contains(sub))
    {
        return true;
    }
    if norm
        .split('_')
        .any(|seg| SENSITIVE_PAYLOAD_SEGMENTS.contains(&seg))
    {
        return true;
    }
    if norm.contains("token") {
        if norm == "tokens"
            || norm == "progress_token"
            || norm.ends_with("_tokens")
            || norm.ends_with("token_count")
            || norm.ends_with("token_limit")
            || norm.ends_with("tokens_used")
        {
            return false;
        }
        return true;
    }
    false
}

pub fn is_cookie_header_key(key: &str) -> bool {
    matches!(
        key.trim().to_ascii_lowercase().as_str(),
        "cookie" | "set-cookie" | "set_cookie"
    )
}

pub fn is_template_placeholder(val: &str) -> bool {
    let v = val.trim();
    if let Some(inner) = v.strip_prefix("${").and_then(|s| s.strip_suffix('}')) {
        return !inner.contains("${");
    }
    false
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn is_token_tail_byte(b: u8) -> bool {
    is_word_byte(b) || b == b'-'
}

fn is_bearer_stop_byte(b: u8) -> bool {
    matches!(
        b,
        b' ' | b'\t'
            | b'\r'
            | b'\n'
            | b'"'
            | b'\''
            | b','
            | b';'
            | b')'
            | b']'
            | b'}'
    )
}

fn is_scheme_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.')
}

fn is_url_stop_byte(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b'"' | b'\'' | b'<' | b'>')
}

fn is_inline_flag_stop(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b'=')
}

fn is_inline_key_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.')
}

fn match_known_secret_token_at(bytes: &[u8], pos: usize) -> Option<usize> {
    if pos > 0 && bytes.get(pos - 1).copied().is_some_and(is_word_byte) {
        return None;
    }
    let rest = bytes.get(pos..)?;
    for spec in KNOWN_TOKEN_PREFIXES {
        let pref = spec.prefix.as_bytes();
        if !rest.starts_with(pref) {
            continue;
        }
        let mut j = pref.len();
        while let Some(&b) = rest.get(j) {
            if is_token_tail_byte(b) {
                j += 1;
            } else {
                break;
            }
        }
        if j.saturating_sub(pref.len()) >= spec.min_tail {
            return Some(pos + j);
        }
    }
    None
}

fn starts_with_ignore_ascii_case(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .get(..needle.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(needle))
}

fn scan_unquoted_token_end(bytes: &[u8], start: usize) -> usize {
    if bytes.get(start..start + 2) == Some(b"${") {
        let mut end = start + 2;
        while let Some(&b) = bytes.get(end) {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b'"' | b'\'') {
                return end;
            }
            if b == b'}' {
                return end + 1;
            }
            end += 1;
        }
        return end;
    }
    let mut end = start;
    while let Some(&b) = bytes.get(end) {
        if is_bearer_stop_byte(b) {
            break;
        }
        end += 1;
    }
    end
}

fn redact_bearer_and_token_prefixes(raw: &str, mask: &str, preserve_template: bool) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0_usize;

    while i < bytes.len() {
        let rest = bytes.get(i..).unwrap_or(&[]);
        let prev_is_word = i > 0 && bytes.get(i - 1).copied().is_some_and(is_word_byte);
        if !prev_is_word
            && rest.len() >= 7
            && starts_with_ignore_ascii_case(rest, b"bearer")
            && matches!(rest.get(6), Some(b' ' | b'\t'))
        {
            let mut ws_end = i + 6;
            while matches!(bytes.get(ws_end), Some(b' ' | b'\t')) {
                ws_end += 1;
            }
            if let Some(&first_val_byte) = bytes.get(ws_end) {
                let (quote, val_start) = if first_val_byte == b'"' || first_val_byte == b'\'' {
                    (Some(first_val_byte), ws_end + 1)
                } else {
                    (None, ws_end)
                };
                let val_end = if let Some(q) = quote {
                    let mut end = val_start;
                    while let Some(&b) = bytes.get(end) {
                        if b == q || b == b'\r' || b == b'\n' {
                            break;
                        }
                        end += 1;
                    }
                    end
                } else {
                    scan_unquoted_token_end(bytes, val_start)
                };
                let val = raw.get(val_start..val_end).unwrap_or("");
                if !val.is_empty()
                    && val != mask
                    && !(preserve_template && is_template_placeholder(val))
                {
                    out.push_str(raw.get(i..ws_end).unwrap_or(""));
                    if let Some(q) = quote {
                        out.push(q as char);
                    }
                    out.push_str(mask);
                    if let Some(q) = quote {
                        if bytes.get(val_end) == Some(&q) {
                            out.push(q as char);
                            i = val_end + 1;
                            continue;
                        }
                    }
                    i = val_end;
                    continue;
                }
            }
        }

        if let Some(end) = match_known_secret_token_at(bytes, i) {
            out.push_str(mask);
            i = end;
            continue;
        }

        if let Some(ch) = raw.get(i..).and_then(|s| s.chars().next()) {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out
}

pub fn redact_url(raw: &str, mask: &str, redact_all: bool, preserve_template: bool) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return raw.to_owned();
    }
    let (prefix, work) = if trimmed
        .get(..5)
        .is_some_and(|p| p.eq_ignore_ascii_case("jdbc:"))
    {
        (trimmed.get(..5).unwrap_or(""), trimmed.get(5..).unwrap_or(""))
    } else {
        ("", trimmed)
    };
    let Some(scheme_idx) = work.find("://") else {
        return raw.to_owned();
    };
    if scheme_idx == 0 {
        return raw.to_owned();
    }
    let scheme = work.get(..scheme_idx + 3).unwrap_or("");
    let mut rest = work.get(scheme_idx + 3..).unwrap_or("");

    let fragment = if let Some(hash_idx) = rest.find('#') {
        let frag = rest.get(hash_idx + 1..).unwrap_or("");
        rest = rest.get(..hash_idx).unwrap_or("");
        Some(frag)
    } else {
        None
    };

    let query = if let Some(q_idx) = rest.find('?') {
        let q = rest.get(q_idx + 1..).unwrap_or("");
        rest = rest.get(..q_idx).unwrap_or("");
        Some(q)
    } else {
        None
    };

    let mut auth_end = rest.len();
    if let Some(slash_idx) = rest.find('/') {
        auth_end = auth_end.min(slash_idx);
    }
    if let Some(semi_idx) = rest.find(';') {
        auth_end = auth_end.min(semi_idx);
    }
    let authority_raw = rest.get(..auth_end).unwrap_or("");
    let path_raw = rest.get(auth_end..).unwrap_or("");

    let authority = if let Some(at_idx) = authority_raw.rfind('@') {
        let userinfo = authority_raw.get(..at_idx).unwrap_or("");
        let host_part = authority_raw.get(at_idx + 1..).unwrap_or("");
        format!(
            "{}@{host_part}",
            redact_userinfo(userinfo, mask, redact_all, preserve_template)
        )
    } else {
        authority_raw.to_owned()
    };

    let path_part = if !prefix.is_empty() {
        if let Some(semi_idx) = path_raw.find(';') {
            let head = path_raw.get(..semi_idx + 1).unwrap_or("");
            let tail = path_raw.get(semi_idx + 1..).unwrap_or("");
            format!(
                "{head}{}",
                redact_kv_pairs(tail, ';', mask, redact_all, preserve_template)
            )
        } else {
            path_raw.to_owned()
        }
    } else {
        path_raw.to_owned()
    };

    let mut out = String::with_capacity(raw.len());
    out.push_str(prefix);
    out.push_str(scheme);
    out.push_str(&authority);
    out.push_str(&path_part);
    if let Some(q) = query {
        out.push('?');
        out.push_str(&redact_kv_pairs(q, '&', mask, redact_all, preserve_template));
    }
    if let Some(frag) = fragment {
        out.push('#');
        if frag.contains('=') {
            out.push_str(&redact_kv_pairs(
                frag,
                '&',
                mask,
                redact_all,
                preserve_template,
            ));
        } else {
            out.push_str(frag);
        }
    }
    out
}

fn redact_userinfo(
    userinfo: &str,
    mask: &str,
    redact_all: bool,
    preserve_template: bool,
) -> String {
    if userinfo.is_empty() {
        return String::new();
    }
    if redact_all {
        return mask.to_owned();
    }
    let bytes = userinfo.as_bytes();
    let mut colon_idx: Option<usize> = None;
    let mut in_template = false;
    let mut i = 0_usize;
    while i < bytes.len() {
        let b = bytes.get(i).copied().unwrap_or(0);
        if b == b'$' && bytes.get(i + 1) == Some(&b'{') {
            in_template = true;
            i += 2;
            continue;
        }
        if in_template && b == b'}' {
            in_template = false;
            i += 1;
            continue;
        }
        if !in_template && b == b':' {
            colon_idx = Some(i);
            break;
        }
        i += 1;
    }
    let Some(cidx) = colon_idx else {
        if preserve_template && is_template_placeholder(userinfo) {
            return userinfo.to_owned();
        }
        return mask.to_owned();
    };
    let user = userinfo.get(..cidx).unwrap_or("");
    let pass = userinfo.get(cidx + 1..).unwrap_or("");
    if pass.is_empty() {
        return userinfo.to_owned();
    }
    if preserve_template && is_template_placeholder(pass) {
        return userinfo.to_owned();
    }
    format!("{user}:{mask}")
}

fn redact_kv_pairs(
    raw: &str,
    sep: char,
    mask: &str,
    redact_all: bool,
    preserve_template: bool,
) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let mut parts: Vec<String> = Vec::new();
    for part in raw.split(sep) {
        if part.is_empty() {
            parts.push(String::new());
            continue;
        }
        let Some((k, v)) = part.split_once('=') else {
            if redact_all && !part.trim().is_empty() {
                parts.push(mask.to_owned());
            } else {
                parts.push(part.to_owned());
            }
            continue;
        };
        if v.is_empty() {
            parts.push(part.to_owned());
            continue;
        }
        if redact_all {
            parts.push(format!("{k}={mask}"));
            continue;
        }
        let decoded_k = percent_decode_simple(k);
        if is_secret_key(k) || is_secret_key(&decoded_k) {
            if preserve_template && is_template_placeholder(v) {
                parts.push(part.to_owned());
            } else {
                parts.push(format!("{k}={mask}"));
            }
            continue;
        }
        if v.contains(';') && v.contains('=') {
            parts.push(format!(
                "{k}={}",
                redact_kv_pairs(v, ';', mask, false, preserve_template)
            ));
        } else {
            parts.push(part.to_owned());
        }
    }
    let sep_str = sep.to_string();
    parts.join(&sep_str)
}

fn percent_decode_simple(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0_usize;
    while i < bytes.len() {
        let b = bytes.get(i).copied().unwrap_or(0);
        if b == b'+' {
            out.push(b' ');
            i += 1;
        } else if b == b'%' {
            if let Some(hex_slice) = raw.get(i + 1..i + 3) {
                if let Ok(val) = u8::from_str_radix(hex_slice, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
            out.push(b);
            i += 1;
        } else {
            out.push(b);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| raw.to_owned())
}

fn redact_embedded_urls(
    raw: &str,
    mask: &str,
    strip_all_query: bool,
    preserve_template: bool,
) -> String {
    if !raw.contains("://") {
        return raw.to_owned();
    }
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0_usize;
    while i < raw.len() {
        let Some(rel_idx) = raw.get(i..).and_then(|s| s.find("://")) else {
            out.push_str(raw.get(i..).unwrap_or(""));
            break;
        };
        let scheme_pos = i + rel_idx;
        let mut start = scheme_pos;
        while start > i && bytes.get(start - 1).copied().is_some_and(is_scheme_byte) {
            start -= 1;
        }
        if start >= i + 5
            && raw
                .get(start - 5..start)
                .is_some_and(|s| s.eq_ignore_ascii_case("jdbc:"))
        {
            start -= 5;
        }
        if start == scheme_pos {
            out.push_str(raw.get(i..scheme_pos + 3).unwrap_or(""));
            i = scheme_pos + 3;
            continue;
        }
        let mut end = scheme_pos + 3;
        while let Some(&b) = bytes.get(end) {
            if is_url_stop_byte(b) {
                break;
            }
            end += 1;
        }
        while end > scheme_pos + 3
            && matches!(
                bytes.get(end - 1),
                Some(b'.' | b',' | b')' | b']' | b'}')
            )
        {
            end -= 1;
        }
        out.push_str(raw.get(i..start).unwrap_or(""));
        let url_slice = raw.get(start..end).unwrap_or("");
        out.push_str(&redact_url(
            url_slice,
            mask,
            strip_all_query,
            preserve_template,
        ));
        i = end;
    }
    out
}

fn is_key_start(bytes: &[u8], i: usize) -> bool {
    let Some(&c) = bytes.get(i) else {
        return false;
    };
    if c == b'"' || c == b'\'' {
        return true;
    }
    if !(c.is_ascii_alphabetic() || c == b'_') {
        return false;
    }
    if i > 0 && bytes.get(i - 1).copied().is_some_and(is_inline_key_byte) {
        return false;
    }
    true
}

fn scan_inline_value(bytes: &[u8], start: usize, extend_to_eol: bool) -> (usize, Option<u8>) {
    let Some(&first) = bytes.get(start) else {
        return (start, None);
    };
    if first == b'"' || first == b'\'' {
        let mut end = start + 1;
        while let Some(&b) = bytes.get(end) {
            if b == b'\r' || b == b'\n' {
                break;
            }
            if b == b'\\' && end + 1 < bytes.len() {
                end += 2;
                continue;
            }
            if b == first {
                return (end + 1, Some(first));
            }
            end += 1;
        }
        return (end, Some(first));
    }
    if extend_to_eol {
        let mut end = start;
        while let Some(&b) = bytes.get(end) {
            if matches!(b, b'\r' | b'\n' | b'"' | b'\'') {
                break;
            }
            end += 1;
        }
        return (end, None);
    }
    (scan_unquoted_token_end(bytes, start), None)
}

fn strip_quote_char(s: &str, quote: Option<u8>) -> &str {
    let Some(q) = quote else {
        return s;
    };
    let qc = q as char;
    s.strip_prefix(qc)
        .unwrap_or(s)
        .strip_suffix(qc)
        .unwrap_or(s)
}

fn write_masked_value(out: &mut String, mask: &str, quote: Option<u8>) {
    if let Some(q) = quote {
        out.push(q as char);
        out.push_str(mask);
        out.push(q as char);
    } else {
        out.push_str(mask);
    }
}

fn redact_inline_key_values(raw: &str, mask: &str, preserve_template: bool) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0_usize;

    while i < bytes.len() {
        // 配置预览脱敏时完整保留 `${...}` 模板占位符，避免内部的 `secret:NAME` 被误判为内联键值。
        if preserve_template && bytes.get(i..i + 2) == Some(b"${") {
            let end = scan_unquoted_token_end(bytes, i);
            let seg = raw.get(i..end).unwrap_or("");
            if is_template_placeholder(seg) {
                out.push_str(seg);
                i = end;
                continue;
            }
        }

        let prev_ws = i == 0
            || bytes
                .get(i - 1)
                .copied()
                .is_some_and(|b| b.is_ascii_whitespace());

        // 1. CLI 参数 `-p <val>` / `--password <val>` / `--token <val>`
        if prev_ws && bytes.get(i) == Some(&b'-') {
            let mut flag_end = i;
            while let Some(&b) = bytes.get(flag_end) {
                if is_inline_flag_stop(b) {
                    break;
                }
                flag_end += 1;
            }
            let flag = raw.get(i..flag_end).unwrap_or("");
            if matches!(bytes.get(flag_end), Some(b' ' | b'\t')) && is_secret_arg_key(flag) {
                let mut ws_end = flag_end;
                while matches!(bytes.get(ws_end), Some(b' ' | b'\t')) {
                    ws_end += 1;
                }
                if bytes.get(ws_end).is_some_and(|&b| b != b'-') {
                    let (val_end, quote) = scan_inline_value(bytes, ws_end, false);
                    let val = strip_quote_char(raw.get(ws_end..val_end).unwrap_or(""), quote);
                    if !val.is_empty() && !(preserve_template && is_template_placeholder(val)) {
                        out.push_str(raw.get(i..ws_end).unwrap_or(""));
                        write_masked_value(&mut out, mask, quote);
                        i = val_end;
                        continue;
                    }
                }
            }
        }

        // 2. JSON 风格 `"key": "val"` 或内联 `key=val` / `key: val`
        if is_key_start(bytes, i) {
            let first = bytes.get(i).copied().unwrap_or(0);
            let key_quoted = first == b'"' || first == b'\'';
            let key_start = if key_quoted { i + 1 } else { i };
            let mut key_end = key_start;
            if key_quoted {
                while let Some(&b) = bytes.get(key_end) {
                    if b == first || b == b'\r' || b == b'\n' {
                        break;
                    }
                    key_end += 1;
                }
            } else {
                while let Some(&b) = bytes.get(key_end) {
                    if !is_inline_key_byte(b) {
                        break;
                    }
                    key_end += 1;
                }
            }
            let mut after_key = key_end;
            if key_quoted && bytes.get(after_key) == Some(&first) {
                after_key += 1;
            }
            let key_name = raw.get(key_start..key_end).unwrap_or("");
            let mut sep_pos = after_key;
            while matches!(bytes.get(sep_pos), Some(b' ' | b'\t')) {
                sep_pos += 1;
            }
            if !key_name.is_empty() && matches!(bytes.get(sep_pos), Some(b'=' | b':')) {
                let is_cookie = is_cookie_header_key(key_name);
                let is_auth_header = key_name.trim().eq_ignore_ascii_case("authorization");
                let mut is_sensitive = is_cookie
                    || is_auth_header
                    || is_sensitive_payload_key(key_name)
                    || is_secret_key(key_name);
                if !is_cookie
                    && !is_auth_header
                    && key_name.to_ascii_lowercase().contains("token")
                    && !is_sensitive_payload_key(key_name)
                {
                    is_sensitive = false;
                }
                if is_sensitive {
                    let mut val_pos = sep_pos + 1;
                    while matches!(bytes.get(val_pos), Some(b' ' | b'\t')) {
                        val_pos += 1;
                    }
                    if bytes
                        .get(val_pos)
                        .is_some_and(|&b| b != b'\r' && b != b'\n')
                    {
                        let mut auth_prefix = String::new();
                        let mut val_scan_start = val_pos;
                        let mut handled_quoted_auth = false;
                        if is_auth_header {
                            let val_first = bytes.get(val_pos).copied().unwrap_or(0);
                            let (quote, inner_start) =
                                if val_first == b'"' || val_first == b'\'' {
                                    (Some(val_first), val_pos + 1)
                                } else {
                                    (None, val_pos)
                                };
                            let inner_bytes = bytes.get(inner_start..).unwrap_or(&[]);
                            for scheme in ["Bearer ", "Basic ", "Token ", "Digest "] {
                                if starts_with_ignore_ascii_case(inner_bytes, scheme.as_bytes()) {
                                    let matched = raw
                                        .get(inner_start..inner_start + scheme.len())
                                        .unwrap_or(scheme);
                                    if let Some(q) = quote {
                                        auth_prefix.push(q as char);
                                    }
                                    auth_prefix.push_str(matched);
                                    val_scan_start = inner_start + scheme.len();
                                    if let Some(q) = quote {
                                        let mut val_end = val_scan_start;
                                        while let Some(&b) = bytes.get(val_end) {
                                            if b == q || b == b'\r' || b == b'\n' {
                                                break;
                                            }
                                            val_end += 1;
                                        }
                                        let val = raw.get(val_scan_start..val_end).unwrap_or("");
                                        if !val.is_empty()
                                            && !(preserve_template && is_template_placeholder(val))
                                        {
                                            out.push_str(raw.get(i..val_pos).unwrap_or(""));
                                            out.push_str(&auth_prefix);
                                            out.push_str(mask);
                                            if bytes.get(val_end) == Some(&q) {
                                                out.push(q as char);
                                                i = val_end + 1;
                                            } else {
                                                i = val_end;
                                            }
                                            handled_quoted_auth = true;
                                        }
                                    }
                                    break;
                                }
                            }
                        }
                        if handled_quoted_auth {
                            continue;
                        }
                        let (val_end, quote) = scan_inline_value(bytes, val_scan_start, is_cookie);
                        let val =
                            strip_quote_char(raw.get(val_scan_start..val_end).unwrap_or(""), quote);
                        if !val.is_empty()
                            && val != mask
                            && !(preserve_template && is_template_placeholder(val))
                        {
                            out.push_str(raw.get(i..val_pos).unwrap_or(""));
                            out.push_str(&auth_prefix);
                            write_masked_value(&mut out, mask, quote);
                            i = val_end;
                            continue;
                        }
                    }
                }
            }
        }

        if let Some(ch) = raw.get(i..).and_then(|s| s.chars().next()) {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out
}

pub fn redact_args(args: &[String], mask: &str, preserve_template: bool) -> Vec<String> {
    let mut out = args.to_vec();
    let mut i = 0_usize;
    while i < out.len() {
        let arg = out.get(i).cloned().unwrap_or_default();
        if arg.is_empty() {
            i += 1;
            continue;
        }
        if arg.contains("://") {
            if let Some(slot) = out.get_mut(i) {
                *slot = redact_url(&arg, mask, false, preserve_template);
            }
            i += 1;
            continue;
        }
        if let Some((k, v)) = arg.split_once('=') {
            if is_secret_arg_key(k) {
                if !(preserve_template && is_template_placeholder(v)) {
                    if let Some(slot) = out.get_mut(i) {
                        *slot = format!("{k}={mask}");
                    }
                }
            } else if let Some(slot) = out.get_mut(i) {
                *slot = format!("{k}={}", redact_positional_arg_value(v, mask, preserve_template));
            }
            i += 1;
            continue;
        }
        if arg.starts_with('-')
            && is_secret_arg_key(&arg)
            && out.get(i + 1).is_some_and(|next| !next.starts_with('-'))
        {
            if let Some(next_slot) = out.get_mut(i + 1) {
                if !(preserve_template && is_template_placeholder(next_slot)) {
                    *next_slot = mask.to_owned();
                }
            }
            i += 2;
            continue;
        }
        if let Some(slot) = out.get_mut(i) {
            *slot = redact_positional_arg_value(&arg, mask, preserve_template);
        }
        i += 1;
    }
    out
}

fn redact_positional_arg_value(val: &str, mask: &str, preserve_template: bool) -> String {
    let mut v = if val.contains("://") {
        redact_embedded_urls(val, mask, false, preserve_template)
    } else {
        val.to_owned()
    };
    v = redact_bearer_and_token_prefixes(&v, mask, preserve_template);
    redact_inline_key_values(&v, mask, preserve_template)
}

/// 三阶段错误与日志脱敏（强制全量脱敏 URL userinfo / query，不保留模板占位符）。
pub fn redact_error_text(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let s = redact_embedded_urls(raw, MASK_REDACTED, true, false);
    let s = redact_bearer_and_token_prefixes(&s, MASK_REDACTED, false);
    redact_inline_key_values(&s, MASK_REDACTED, false)
}

/// 面向配置预览的三阶段脱敏（保留 `${secret:...}` 等模板占位符）。
pub fn redact_config_text(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let s = redact_embedded_urls(raw, MASK_DISPLAY, false, true);
    let s = redact_bearer_and_token_prefixes(&s, MASK_DISPLAY, true);
    redact_inline_key_values(&s, MASK_DISPLAY, true)
}
