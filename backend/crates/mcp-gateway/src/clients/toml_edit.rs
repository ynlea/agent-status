use std::collections::BTreeMap;

use foldhash::{HashSet, HashSetExt};

use crate::clients::dialects::{
    dedupe_trim_strings, effective_server_key, extract_toml_entry_url, is_gateway_entry,
    MergeOptions, MergeResult,
};
use crate::McpGatewayError;

pub fn parse_toml_document(raw: &[u8]) -> Result<toml::Table, McpGatewayError> {
    let text = std::str::from_utf8(raw)
        .map_err(|err| McpGatewayError::ClientConfig(format!("invalid UTF-8 TOML: {err}")))?;
    let cleaned = text.strip_prefix('\u{FEFF}').unwrap_or(text);
    if cleaned.trim().is_empty() {
        return Ok(toml::Table::new());
    }
    let val: toml::Value = toml::from_str(cleaned)
        .map_err(|err| McpGatewayError::ClientConfig(format!("invalid TOML: {err}")))?;
    match val {
        toml::Value::Table(tbl) => Ok(tbl),
        _ => Err(McpGatewayError::ClientConfig(String::from(
            "TOML root must be a table",
        ))),
    }
}

pub fn extract_toml_mcp_servers(
    raw: &[u8],
) -> Result<BTreeMap<String, toml::Table>, McpGatewayError> {
    let doc = parse_toml_document(raw)?;
    let Some(raw_table) = doc.get("mcp_servers") else {
        return Ok(BTreeMap::new());
    };
    let Some(tbl) = raw_table.as_table() else {
        return Err(McpGatewayError::ClientConfig(String::from(
            "TOML key mcp_servers must be a table",
        )));
    };
    let mut out = BTreeMap::new();
    for (k, v) in tbl {
        if let Some(entry) = v.as_table() {
            out.insert(k.clone(), entry.clone());
        }
    }
    Ok(out)
}

fn is_bare_toml_key(k: &str) -> bool {
    !k.is_empty()
        && k.bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
}

fn format_toml_key(k: &str) -> String {
    if is_bare_toml_key(k) {
        k.to_owned()
    } else {
        format_toml_string(k)
    }
}

fn format_toml_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str(r"\\"),
            '"' => out.push_str(r#"\""#),
            '\u{08}' => out.push_str(r"\b"),
            '\t' => out.push_str(r"\t"),
            '\n' => out.push_str(r"\n"),
            '\u{0C}' => out.push_str(r"\f"),
            '\r' => out.push_str(r"\r"),
            c if (c as u32) < 0x20 || c as u32 == 0x7F => {
                out.push_str(&format!("\\u{:04X}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn build_codex_server_section_lines(server_key: &str, mcp_url: &str, token: &str) -> Vec<String> {
    let mut lines = vec![
        format!("[mcp_servers.{}]", format_toml_key(server_key)),
        format!("url = {}", format_toml_string(mcp_url)),
    ];
    if !token.trim().is_empty() {
        lines.push(format!(
            "http_headers = {{ Authorization = {} }}",
            format_toml_string(&format!("Bearer {}", token.trim()))
        ));
    }
    lines
}

#[derive(Debug, Clone, Default)]
struct TomlSection {
    header_path: Vec<String>,
    is_array_table: bool,
    lines: Vec<String>,
}

/// 在感知多行字符串（`"""` / `'''`）的前提下拆分 TOML 节块，完整保留无关配置与用户注释。
fn split_toml_sections(text: &str) -> Vec<TomlSection> {
    let norm = text
        .strip_prefix('\u{FEFF}')
        .unwrap_or(text)
        .replace("\r\n", "\n");
    if norm.trim().is_empty() {
        return Vec::new();
    }
    let body = norm.strip_suffix('\n').unwrap_or(&norm);
    let raw_lines: Vec<&str> = body.split('\n').collect();

    let mut sections = Vec::new();
    let mut cur = TomlSection::default();
    let mut has_cur = false;
    let mut in_multi_basic = false;
    let mut in_multi_literal = false;

    for line in raw_lines {
        if !in_multi_basic && !in_multi_literal {
            if let Some((hdr_path, is_arr)) = parse_toml_header_line(line) {
                if has_cur {
                    sections.push(cur);
                }
                cur = TomlSection {
                    header_path: hdr_path,
                    is_array_table: is_arr,
                    lines: vec![line.to_owned()],
                };
                has_cur = true;
                continue;
            }
        }
        has_cur = true;
        cur.lines.push(line.to_owned());
        (in_multi_basic, in_multi_literal) =
            advance_toml_multiline_state(line, in_multi_basic, in_multi_literal);
    }
    if has_cur {
        sections.push(cur);
    }
    sections
}

fn advance_toml_multiline_state(
    line: &str,
    mut in_multi_basic: bool,
    mut in_multi_literal: bool,
) -> (bool, bool) {
    let bytes = line.as_bytes();
    let mut in_basic = false;
    let mut in_literal = false;
    let mut i = 0_usize;

    while i < bytes.len() {
        let rest = line.get(i..).unwrap_or("");
        let b = bytes.get(i).copied().unwrap_or(0);
        if in_multi_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if rest.starts_with("\"\"\"") {
                in_multi_basic = false;
                i += 3;
                continue;
            }
            i += 1;
            continue;
        }
        if in_multi_literal {
            if rest.starts_with("'''") {
                in_multi_literal = false;
                i += 3;
                continue;
            }
            i += 1;
            continue;
        }
        if in_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_basic = false;
            }
            i += 1;
            continue;
        }
        if in_literal {
            if b == b'\'' {
                in_literal = false;
            }
            i += 1;
            continue;
        }
        if b == b'#' {
            break;
        }
        if rest.starts_with("\"\"\"") {
            in_multi_basic = true;
            i += 3;
            continue;
        }
        if rest.starts_with("'''") {
            in_multi_literal = true;
            i += 3;
            continue;
        }
        if b == b'"' {
            in_basic = true;
        } else if b == b'\'' {
            in_literal = true;
        }
        i += 1;
    }
    (in_multi_basic, in_multi_literal)
}

fn parse_toml_header_line(line: &str) -> Option<(Vec<String>, bool)> {
    let trimmed = line.trim();
    if trimmed.len() < 3 || !trimmed.starts_with('[') {
        return None;
    }
    let is_arr = trimmed.starts_with("[[");
    let start = if is_arr { 2 } else { 1 };
    let bytes = trimmed.as_bytes();
    let mut in_basic = false;
    let mut in_literal = false;
    let mut end_idx: Option<usize> = None;
    let mut i = start;

    while i < bytes.len() {
        let ch = bytes.get(i).copied().unwrap_or(0);
        if in_basic {
            if ch == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if ch == b'"' {
                in_basic = false;
            }
            i += 1;
            continue;
        }
        if in_literal {
            if ch == b'\'' {
                in_literal = false;
            }
            i += 1;
            continue;
        }
        if ch == b'"' {
            in_basic = true;
        } else if ch == b'\'' {
            in_literal = true;
        } else if ch == b']' {
            if is_arr {
                if bytes.get(i + 1) == Some(&b']') {
                    end_idx = Some(i);
                    break;
                }
                return None;
            }
            end_idx = Some(i);
            break;
        }
        i += 1;
    }

    let end = end_idx?;
    let close_len = if is_arr { 2 } else { 1 };
    let rest = trimmed.get(end + close_len..).unwrap_or("").trim();
    if !rest.is_empty() && !rest.starts_with('#') {
        return None;
    }
    let keys = parse_toml_dotted_keys(trimmed.get(start..end).unwrap_or(""))?;
    if keys.is_empty() {
        return None;
    }
    Some((keys, is_arr))
}

fn parse_toml_dotted_keys(raw: &str) -> Option<Vec<String>> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let bytes = s.as_bytes();
    let mut keys = Vec::new();
    let mut i = 0_usize;
    while i < bytes.len() {
        while matches!(bytes.get(i), Some(b' ' | b'\t')) {
            i += 1;
        }
        let first = bytes.get(i).copied()?;
        let seg = match first {
            b'"' => {
                i += 1;
                let mut buf = String::new();
                let mut closed = false;
                while i < bytes.len() {
                    let b = bytes.get(i).copied().unwrap_or(0);
                    if b == b'\\' && i + 1 < bytes.len() {
                        let next = bytes.get(i + 1).copied().unwrap_or(0);
                        match next {
                            b'"' => buf.push('"'),
                            b'\\' => buf.push('\\'),
                            b'n' => buf.push('\n'),
                            b't' => buf.push('\t'),
                            b'r' => buf.push('\r'),
                            other => buf.push(other as char),
                        }
                        i += 2;
                        continue;
                    }
                    if b == b'"' {
                        i += 1;
                        closed = true;
                        break;
                    }
                    if let Some(ch) = s.get(i..).and_then(|sub| sub.chars().next()) {
                        buf.push(ch);
                        i += ch.len_utf8();
                    } else {
                        break;
                    }
                }
                if !closed {
                    return None;
                }
                buf
            }
            b'\'' => {
                let start = i + 1;
                let rel_end = s.get(start..)?.find('\'')?;
                let seg_str = s.get(start..start + rel_end)?.to_owned();
                i = start + rel_end + 1;
                seg_str
            }
            _ => {
                let start = i;
                while let Some(&b) = bytes.get(i) {
                    if matches!(b, b'.' | b' ' | b'\t') {
                        break;
                    }
                    i += 1;
                }
                let seg_str = s.get(start..i)?;
                if !is_bare_toml_key(seg_str) {
                    return None;
                }
                seg_str.to_owned()
            }
        };
        keys.push(seg);
        while matches!(bytes.get(i), Some(b' ' | b'\t')) {
            i += 1;
        }
        if i == bytes.len() {
            break;
        }
        if bytes.get(i) != Some(&b'.') {
            return None;
        }
        i += 1;
    }
    Some(keys)
}

fn parse_toml_assignment_line(line: &str) -> Option<(Vec<String>, &str)> {
    let trimmed = line.trim();
    if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with('[') {
        return None;
    }
    let bytes = trimmed.as_bytes();
    let mut in_basic = false;
    let mut in_literal = false;
    let mut eq_idx: Option<usize> = None;
    let mut i = 0_usize;

    while i < bytes.len() {
        let ch = bytes.get(i).copied().unwrap_or(0);
        if in_basic {
            if ch == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if ch == b'"' {
                in_basic = false;
            }
            i += 1;
            continue;
        }
        if in_literal {
            if ch == b'\'' {
                in_literal = false;
            }
            i += 1;
            continue;
        }
        match ch {
            b'"' => in_basic = true,
            b'\'' => in_literal = true,
            b'#' => break,
            b'=' => {
                eq_idx = Some(i);
                break;
            }
            _ => {}
        }
        i += 1;
    }
    let eq = eq_idx?;
    if eq == 0 {
        return None;
    }
    let keys = parse_toml_dotted_keys(trimmed.get(..eq).unwrap_or(""))?;
    Some((keys, trimmed.get(eq + 1..).unwrap_or("")))
}

fn track_toml_value_depth(
    s: &str,
    mut in_multi_basic: bool,
    mut in_multi_literal: bool,
    mut brace_depth: usize,
    mut bracket_depth: usize,
) -> (bool, bool, usize, usize) {
    let bytes = s.as_bytes();
    let mut in_basic = false;
    let mut in_literal = false;
    let mut i = 0_usize;

    while i < bytes.len() {
        let rest = s.get(i..).unwrap_or("");
        let b = bytes.get(i).copied().unwrap_or(0);
        if in_multi_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if rest.starts_with("\"\"\"") {
                in_multi_basic = false;
                i += 3;
                continue;
            }
            i += 1;
            continue;
        }
        if in_multi_literal {
            if rest.starts_with("'''") {
                in_multi_literal = false;
                i += 3;
                continue;
            }
            i += 1;
            continue;
        }
        if in_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_basic = false;
            }
            i += 1;
            continue;
        }
        if in_literal {
            if b == b'\'' {
                in_literal = false;
            }
            i += 1;
            continue;
        }
        if b == b'#' {
            break;
        }
        if rest.starts_with("\"\"\"") {
            in_multi_basic = true;
            i += 3;
            continue;
        }
        if rest.starts_with("'''") {
            in_multi_literal = true;
            i += 3;
            continue;
        }
        match b {
            b'"' => in_basic = true,
            b'\'' => in_literal = true,
            b'{' => brace_depth += 1,
            b'}' => brace_depth = brace_depth.saturating_sub(1),
            b'[' => bracket_depth += 1,
            b']' => bracket_depth = bracket_depth.saturating_sub(1),
            _ => {}
        }
        i += 1;
    }
    (in_multi_basic, in_multi_literal, brace_depth, bracket_depth)
}

fn filter_toml_section_assignments(
    lines: &[String],
    has_header: bool,
    match_prefix: impl Fn(&[String]) -> bool,
) -> Vec<String> {
    let mut out = Vec::with_capacity(lines.len());
    let start_idx = if has_header {
        if let Some(first) = lines.first() {
            out.push(first.clone());
        }
        1
    } else {
        0
    };
    let mut in_multi_basic = false;
    let mut in_multi_literal = false;
    let mut skipping = false;
    let mut brace_depth = 0_usize;
    let mut bracket_depth = 0_usize;

    for line in lines.iter().skip(start_idx) {
        if skipping {
            (in_multi_basic, in_multi_literal, brace_depth, bracket_depth) =
                track_toml_value_depth(
                    line,
                    in_multi_basic,
                    in_multi_literal,
                    brace_depth,
                    bracket_depth,
                );
            if !in_multi_basic && !in_multi_literal && brace_depth == 0 && bracket_depth == 0 {
                skipping = false;
            }
            continue;
        }
        if !in_multi_basic && !in_multi_literal {
            if let Some((keys, val_part)) = parse_toml_assignment_line(line) {
                if match_prefix(&keys) {
                    (in_multi_basic, in_multi_literal, brace_depth, bracket_depth) =
                        track_toml_value_depth(val_part, false, false, 0, 0);
                    if in_multi_basic || in_multi_literal || brace_depth > 0 || bracket_depth > 0 {
                        skipping = true;
                    }
                    continue;
                }
            }
        }
        out.push(line.clone());
        (in_multi_basic, in_multi_literal) =
            advance_toml_multiline_state(line, in_multi_basic, in_multi_literal);
    }
    out
}

fn trim_section_outer_blanks(lines: &[String]) -> &[String] {
    let mut start = 0_usize;
    while lines.get(start).is_some_and(|l| l.trim().is_empty()) {
        start += 1;
    }
    let mut end = lines.len();
    while end > start && lines.get(end - 1).is_some_and(|l| l.trim().is_empty()) {
        end -= 1;
    }
    lines.get(start..end).unwrap_or(&[])
}

fn section_has_meaningful_body(sec: &TomlSection) -> bool {
    let skip = usize::from(!sec.header_path.is_empty());
    sec.lines.iter().skip(skip).any(|l| !l.trim().is_empty())
}

fn join_toml_sections(sections: &[TomlSection]) -> String {
    let mut blocks = Vec::new();
    for sec in sections {
        let trimmed = trim_section_outer_blanks(&sec.lines);
        if trimmed.is_empty() {
            continue;
        }
        blocks.push(trimmed.join("\n"));
    }
    if blocks.is_empty() {
        String::new()
    } else {
        format!("{}\n", blocks.join("\n\n"))
    }
}

fn normalize_line_endings(b: &[u8]) -> Vec<u8> {
    let text = String::from_utf8_lossy(b);
    let clean = text.strip_prefix('\u{FEFF}').unwrap_or(&text);
    clean.replace("\r\n", "\n").into_bytes()
}

/// 保留无关用户节与注释更新 Codex `config.toml` 的 `[mcp_servers.<server_key>]`，并在落盘前通过 `toml` 校验。
pub fn merge_codex_toml_config(
    existing: &[u8],
    file_exists: bool,
    opts: &MergeOptions,
) -> Result<MergeResult, McpGatewayError> {
    let server_key = effective_server_key(&opts.server_key);
    let doc = parse_toml_document(existing)?;
    if let Some(raw_tbl) = doc.get("mcp_servers") {
        if !raw_tbl.is_table() {
            return Err(McpGatewayError::ClientConfig(String::from(
                "TOML key mcp_servers must be a table",
            )));
        }
    }
    let existing_servers = extract_toml_mcp_servers(existing)?;

    let mut archive_set: HashSet<String> = HashSet::new();
    let mut archived = Vec::new();
    for raw_key in dedupe_trim_strings(&opts.archive_upstreams) {
        let Some(entry) = existing_servers.get(&raw_key) else {
            continue;
        };
        let entry_url = extract_toml_entry_url(entry);
        if is_gateway_entry(&raw_key, &entry_url, &server_key, &opts.mcp_url) {
            continue;
        }
        archive_set.insert(raw_key.clone());
        archived.push(raw_key);
    }

    let mut remove_keys: HashSet<String> = archive_set.clone();
    remove_keys.insert(server_key.clone());

    let existing_text = std::str::from_utf8(existing)
        .map_err(|err| McpGatewayError::ClientConfig(format!("invalid UTF-8 TOML: {err}")))?;
    let sections = split_toml_sections(existing_text);
    let mut insert_at: Option<usize> = None;
    let mut kept = Vec::with_capacity(sections.len() + 1);

    for mut sec in sections {
        if sec.header_path.len() >= 2 && sec.header_path.first().map(String::as_str) == Some("mcp_servers") {
            if let Some(key) = sec.header_path.get(1) {
                if remove_keys.contains(key) {
                    if *key == server_key && sec.header_path.len() == 2 && insert_at.is_none() {
                        insert_at = Some(kept.len());
                    }
                    continue;
                }
            }
        }
        if sec.header_path.len() == 1
            && sec.header_path.first().map(String::as_str) == Some("mcp_servers")
            && !sec.is_array_table
        {
            sec.lines = filter_toml_section_assignments(&sec.lines, true, |keys| {
                keys.first().is_some_and(|k| remove_keys.contains(k))
            });
            if !section_has_meaningful_body(&sec) {
                continue;
            }
        } else if sec.header_path.is_empty() {
            sec.lines = filter_toml_section_assignments(&sec.lines, false, |keys| {
                keys.first().map(String::as_str) == Some("mcp_servers")
                    && keys.get(1).is_some_and(|k| remove_keys.contains(k))
            });
            if !section_has_meaningful_body(&sec) {
                continue;
            }
        }
        kept.push(sec);
    }

    let new_sec = TomlSection {
        header_path: vec![String::from("mcp_servers"), server_key.clone()],
        is_array_table: false,
        lines: build_codex_server_section_lines(&server_key, &opts.mcp_url, &opts.token),
    };
    if let Some(pos) = insert_at {
        let clamped = pos.min(kept.len());
        kept.insert(clamped, new_sec);
    } else {
        kept.push(new_sec);
    }

    let next_text = join_toml_sections(&kept);
    let mut next_bytes = next_text.into_bytes();

    // 强制经 `toml` crate 二次解析校验，保证绝不写出损坏 TOML；根级内联表等罕见结构自动回落标准序列化。
    let needs_fallback = match parse_toml_document(&next_bytes) {
        Err(_) => true,
        Ok(parsed) => parsed
            .get("mcp_servers")
            .and_then(toml::Value::as_table)
            .is_some_and(|ms| archive_set.iter().any(|k| ms.contains_key(k))),
    };
    if needs_fallback {
        next_bytes = merge_codex_toml_fallback(&doc, &server_key, &opts.mcp_url, &opts.token, &archive_set)?;
    }

    let unchanged = file_exists && normalize_line_endings(existing) == next_bytes;
    if unchanged {
        next_bytes = existing.to_vec();
    }

    Ok(MergeResult {
        next_bytes,
        unchanged,
        archived_upstreams: archived,
        server_key,
    })
}

fn merge_codex_toml_fallback(
    doc: &toml::Table,
    server_key: &str,
    mcp_url: &str,
    token: &str,
    archive_set: &HashSet<String>,
) -> Result<Vec<u8>, McpGatewayError> {
    let mut clone = doc.clone();
    let mut new_ms = toml::Table::new();
    if let Some(existing_ms) = clone.get("mcp_servers").and_then(toml::Value::as_table) {
        for (k, v) in existing_ms {
            if archive_set.contains(k) || k == server_key {
                continue;
            }
            new_ms.insert(k.clone(), v.clone());
        }
    }
    let mut entry = toml::Table::new();
    entry.insert(
        String::from("url"),
        toml::Value::String(mcp_url.to_owned()),
    );
    if !token.trim().is_empty() {
        let mut hdrs = toml::Table::new();
        hdrs.insert(
            String::from("Authorization"),
            toml::Value::String(format!("Bearer {}", token.trim())),
        );
        entry.insert(String::from("http_headers"), toml::Value::Table(hdrs));
    }
    new_ms.insert(server_key.to_owned(), toml::Value::Table(entry));
    clone.insert(String::from("mcp_servers"), toml::Value::Table(new_ms));

    let mut out = toml::to_string_pretty(&clone)
        .map_err(|err| McpGatewayError::ClientConfig(format!("serialize TOML fallback: {err}")))?;
    if !out.ends_with('\n') {
        out.push('\n');
    }
    Ok(out.into_bytes())
}

/// 从 Codex `config.toml` 精准移除指定网关条目，并保留无关用户节与注释。
pub fn remove_codex_toml_entry(
    existing: &[u8],
    server_key: &str,
) -> Result<(Vec<u8>, bool, bool), McpGatewayError> {
    let key = effective_server_key(server_key);
    let mut doc = parse_toml_document(existing)?;
    let servers = extract_toml_mcp_servers(existing)?;
    if !servers.contains_key(&key) {
        let is_empty = doc.is_empty() && String::from_utf8_lossy(existing).trim().is_empty();
        return Ok((existing.to_vec(), false, is_empty));
    }

    let text = std::str::from_utf8(existing)
        .map_err(|err| McpGatewayError::ClientConfig(format!("invalid UTF-8 TOML: {err}")))?;
    let sections = split_toml_sections(text);
    let mut kept = Vec::with_capacity(sections.len());

    for mut sec in sections {
        if sec.header_path.len() >= 2
            && sec.header_path.first().map(String::as_str) == Some("mcp_servers")
            && sec.header_path.get(1).map(String::as_str) == Some(key.as_str())
        {
            continue;
        }
        if sec.header_path.len() == 1
            && sec.header_path.first().map(String::as_str) == Some("mcp_servers")
            && !sec.is_array_table
        {
            sec.lines = filter_toml_section_assignments(&sec.lines, true, |keys| {
                keys.first().map(String::as_str) == Some(key.as_str())
            });
            if !section_has_meaningful_body(&sec) {
                continue;
            }
        } else if sec.header_path.is_empty() {
            sec.lines = filter_toml_section_assignments(&sec.lines, false, |keys| {
                keys.first().map(String::as_str) == Some("mcp_servers")
                    && keys.get(1).map(String::as_str) == Some(key.as_str())
            });
            if !section_has_meaningful_body(&sec) {
                continue;
            }
        }
        kept.push(sec);
    }

    let next_text = join_toml_sections(&kept);
    let next_bytes = next_text.as_bytes().to_vec();

    let check = parse_toml_document(&next_bytes);
    let still_present = check
        .as_ref()
        .ok()
        .and_then(|d| d.get("mcp_servers"))
        .and_then(toml::Value::as_table)
        .is_some_and(|ms| ms.contains_key(&key));

    if check.is_err() || still_present {
        if let Some(ms) = doc
            .get_mut("mcp_servers")
            .and_then(toml::Value::as_table_mut)
        {
            ms.remove(&key);
            if ms.is_empty() {
                doc.remove("mcp_servers");
            }
        }
        if doc.is_empty() {
            return Ok((Vec::new(), true, true));
        }
        let mut out = toml::to_string_pretty(&doc)
            .map_err(|err| McpGatewayError::ClientConfig(format!("serialize TOML remove: {err}")))?;
        if !out.ends_with('\n') {
            out.push('\n');
        }
        return Ok((out.into_bytes(), true, false));
    }

    let empty_doc = check.is_ok_and(|d| d.is_empty()) && next_text.trim().is_empty();
    Ok((next_bytes, true, empty_doc))
}
