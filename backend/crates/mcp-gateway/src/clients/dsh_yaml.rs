use std::collections::BTreeMap;

use serde_json::{Map, Value};

use crate::clients::dialects::{effective_server_key, MergeOptions, MergeResult};
use crate::McpGatewayError;

/// DeepSeek Harness 官方 MCP 客户端插件包名。
pub const DSH_MCP_PLUGIN_NAME: &str = "@deepseek-ai/dsh-mcp-client";

#[derive(Debug, Clone)]
struct DshEntrySpan {
    /// 对应文件行数组中的起始下标（含）。
    start_line: usize,
    /// 对应文件行数组中的结束下标（不含）。
    end_line: usize,
    /// 若该条目位于 `- insert:` 块内，则记录该 `- insert:` 起始行下标。
    insert_block_start: Option<usize>,
    /// 该条目 `-` 符号前的空格缩进宽度。
    item_indent: usize,
    /// 规范化后的服务键（优先 `config.serverName`，其次去除 `mcp-` 前缀的 `id`）。
    server_key: String,
    /// 原始条目 `id`（若存在）。
    entry_id: String,
    /// 解析出的通用 MCP 定义字段（供导入扫描与探活使用）。
    fields: Map<String, Value>,
}

#[derive(Debug, Clone)]
struct InsertBlockSpan {
    /// `- insert:` 行下标。
    header_line: usize,
    /// 块结束行下标（不含）。
    end_line: usize,
    /// 块内子项 `-` 的缩进宽度（空块默认 4 空格，与 DSH 桌面端配置一致）。
    child_indent: usize,
    /// 是否包含至少一个子项（忽略注释与空行）。
    has_items: bool,
}

fn detect_eol(text: &str) -> &'static str {
    if text.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    }
}

fn split_lines_preserving_trailing(text: &str) -> (Vec<String>, bool) {
    if text.is_empty() {
        return (Vec::new(), false);
    }
    let normalized = text.replace("\r\n", "\n");
    let had_trailing = normalized.ends_with('\n');
    let body = if had_trailing {
        &normalized[..normalized.len() - 1]
    } else {
        &normalized
    };
    let lines = body.split('\n').map(str::to_owned).collect();
    (lines, had_trailing)
}

fn leading_spaces(line: &str) -> usize {
    line.chars().take_while(|&ch| ch == ' ').count()
}

fn is_blank_or_comment(line: &str) -> bool {
    let t = line.trim();
    t.is_empty() || t.starts_with('#')
}

/// 去除未加引号标量尾部的行内注释（保留 URL 中合法的 `#` 片段）。
fn strip_inline_comment(raw: &str) -> &str {
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let bytes = raw.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if in_double {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_double = false;
            }
            continue;
        }
        if in_single {
            if b == b'\'' {
                if bytes.get(i + 1) == Some(&b'\'') {
                    continue;
                }
                in_single = false;
            }
            continue;
        }
        match b {
            b'\'' => in_single = true,
            b'"' => in_double = true,
            b'#' if i > 0 && bytes[i - 1].is_ascii_whitespace() => {
                return raw[..i].trim_end();
            }
            _ => {}
        }
    }
    raw.trim_end()
}

fn unquote_yaml_scalar(raw: &str) -> String {
    let s = strip_inline_comment(raw).trim();
    if s.len() >= 2 && s.starts_with('\'') && s.ends_with('\'') {
        return s[1..s.len() - 1].replace("''", "'");
    }
    if s.len() >= 2 && s.starts_with('"') && s.ends_with('"') {
        if let Ok(decoded) = serde_json::from_str::<String>(s) {
            return decoded;
        }
        return s[1..s.len() - 1].to_owned();
    }
    s.to_owned()
}

/// 拆分 `key: value` 行（忽略引号内部冒号）。
fn split_kv(trimmed: &str) -> Option<(&str, &str)> {
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let bytes = trimmed.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if in_double {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_double = false;
            }
            continue;
        }
        if in_single {
            if b == b'\'' {
                in_single = false;
            }
            continue;
        }
        match b {
            b'\'' => in_single = true,
            b'"' => in_double = true,
            b':' => {
                let is_sep = i + 1 == bytes.len() || bytes[i + 1].is_ascii_whitespace();
                if is_sep {
                    let k = trimmed[..i].trim();
                    let v = trimmed[i + 1..].trim();
                    if !k.is_empty() {
                        return Some((k, v));
                    }
                }
            }
            _ => {}
        }
    }
    None
}

fn yaml_double_quote(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| format!("\"{}\"", s.replace('"', "\\\"")))
}

fn sanitize_entry_id_suffix(server_key: &str) -> String {
    let mut out = String::with_capacity(server_key.len());
    for ch in server_key.chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
            out.push(ch);
        } else {
            out.push('-');
        }
    }
    if out.is_empty() {
        String::from("qingya")
    } else {
        out
    }
}

fn render_dsh_entry_lines(
    item_indent: usize,
    server_key: &str,
    mcp_url: &str,
    token: &str,
) -> Vec<String> {
    let pad0 = " ".repeat(item_indent);
    let pad1 = " ".repeat(item_indent + 2);
    let pad2 = " ".repeat(item_indent + 4);
    let pad3 = " ".repeat(item_indent + 6);
    let entry_id = format!("mcp-{}", sanitize_entry_id_suffix(server_key));

    let mut lines = vec![
        format!("{pad0}- id: {entry_id}"),
        format!("{pad1}name: '{DSH_MCP_PLUGIN_NAME}'"),
        format!("{pad1}config:"),
        format!("{pad2}serverName: {}", yaml_double_quote(server_key)),
        format!("{pad2}transport: streamable-http"),
        format!("{pad2}url: {}", yaml_double_quote(mcp_url)),
    ];
    let tok = token.trim();
    if !tok.is_empty() {
        lines.push(format!("{pad2}headers:"));
        lines.push(format!(
            "{pad3}Authorization: {}",
            yaml_double_quote(&format!("Bearer {tok}"))
        ));
    }
    lines
}

fn parse_entry_fields(lines: &[String], start: usize, end: usize) -> (String, String, String, Map<String, Value>) {
    let mut entry_id = String::new();
    let mut plugin_name = String::new();
    let mut fields = Map::new();
    let mut server_name = String::new();

    let mut config_indent: Option<usize> = None;
    let mut section: Option<(&'static str, usize)> = None;
    let mut args_list: Vec<Value> = Vec::new();
    let mut env_map = Map::new();
    let mut headers_map = Map::new();

    for (idx, line) in lines.iter().enumerate().take(end).skip(start) {
        if is_blank_or_comment(line) {
            continue;
        }
        let indent = leading_spaces(line);
        let mut trimmed = line.trim();
        if idx == start {
            if let Some(rest) = trimmed.strip_prefix("- ") {
                trimmed = rest.trim();
            } else if trimmed == "-" {
                continue;
            }
        }

        if let Some((sec_name, sec_indent)) = section {
            if indent <= sec_indent {
                section = None;
            } else {
                match sec_name {
                    "args" => {
                        if let Some(rest) = trimmed.strip_prefix("- ") {
                            args_list.push(Value::String(unquote_yaml_scalar(rest)));
                        }
                        continue;
                    }
                    "env" => {
                        if let Some((k, v)) = split_kv(trimmed) {
                            let key = unquote_yaml_scalar(k);
                            let val = v.trim();
                            // 保留 `!!js` 动态表达式原样字符串，供用户审查且避免破坏语义。
                            let s = if val.starts_with("!!js") {
                                val.to_owned()
                            } else {
                                unquote_yaml_scalar(val)
                            };
                            env_map.insert(key, Value::String(s));
                        }
                        continue;
                    }
                    "headers" => {
                        if let Some((k, v)) = split_kv(trimmed) {
                            let key = unquote_yaml_scalar(k);
                            let val = v.trim();
                            let s = if val.starts_with("!!js") {
                                val.to_owned()
                            } else {
                                unquote_yaml_scalar(val)
                            };
                            headers_map.insert(key, Value::String(s));
                        }
                        continue;
                    }
                    _ => {}
                }
            }
        }

        if let Some(cfg_ind) = config_indent {
            if indent <= cfg_ind {
                config_indent = None;
            } else if let Some((raw_k, raw_v)) = split_kv(trimmed) {
                let k = unquote_yaml_scalar(raw_k);
                match k.as_str() {
                    "serverName" => {
                        server_name = unquote_yaml_scalar(raw_v);
                    }
                    "transport" => {
                        let t = unquote_yaml_scalar(raw_v);
                        if !t.is_empty() {
                            fields.insert(String::from("transport"), Value::String(t));
                        }
                    }
                    "url" => {
                        let u = unquote_yaml_scalar(raw_v);
                        if !u.is_empty() {
                            fields.insert(String::from("url"), Value::String(u));
                        }
                    }
                    "command" => {
                        let cmd = unquote_yaml_scalar(raw_v);
                        if !cmd.is_empty() {
                            fields.insert(String::from("command"), Value::String(cmd));
                        }
                    }
                    "args" => {
                        if raw_v.trim().is_empty() {
                            section = Some(("args", indent));
                        } else if raw_v.trim().starts_with('[') && raw_v.trim().ends_with(']') {
                            let inner = &raw_v.trim()[1..raw_v.trim().len() - 1];
                            for part in inner.split(',') {
                                let p = part.trim();
                                if !p.is_empty() {
                                    args_list.push(Value::String(unquote_yaml_scalar(p)));
                                }
                            }
                        }
                    }
                    "env" => {
                        if raw_v.trim().is_empty() {
                            section = Some(("env", indent));
                        }
                    }
                    "headers" => {
                        if raw_v.trim().is_empty() {
                            section = Some(("headers", indent));
                        }
                    }
                    _ => {}
                }
                continue;
            }
        }

        if let Some((raw_k, raw_v)) = split_kv(trimmed) {
            let k = unquote_yaml_scalar(raw_k);
            match k.as_str() {
                "id" => entry_id = unquote_yaml_scalar(raw_v),
                "name" => plugin_name = unquote_yaml_scalar(raw_v),
                "config" => {
                    if raw_v.trim().is_empty() {
                        config_indent = Some(indent);
                    }
                }
                _ => {}
            }
        }
    }

    if !args_list.is_empty() {
        fields.insert(String::from("args"), Value::Array(args_list));
    }
    if !env_map.is_empty() {
        fields.insert(String::from("env"), Value::Object(env_map));
    }
    if !headers_map.is_empty() {
        fields.insert(String::from("headers"), Value::Object(headers_map));
    }

    let derived_key = if !server_name.trim().is_empty() {
        server_name.trim().to_owned()
    } else if let Some(rest) = entry_id.strip_prefix("mcp-") {
        rest.trim().to_owned()
    } else {
        entry_id.trim().to_owned()
    };

    (plugin_name, entry_id, derived_key, fields)
}

fn find_block_end(lines: &[String], start: usize, base_indent: usize, limit: usize) -> usize {
    let mut end = start + 1;
    while end < limit {
        let line = &lines[end];
        if !is_blank_or_comment(line) {
            let ind = leading_spaces(line);
            let t = line.trim();
            if ind < base_indent || (ind == base_indent && (t.starts_with("- ") || t == "-")) {
                break;
            }
        }
        end += 1;
    }
    // 保留条目末尾的空行，避免删改时误吞后续块前的分隔空行或注释。
    while end > start + 1 && is_blank_or_comment(&lines[end - 1]) {
        end -= 1;
    }
    end
}

fn scan_cordis_patch(lines: &[String]) -> (Vec<InsertBlockSpan>, Vec<DshEntrySpan>) {
    let mut insert_blocks = Vec::new();
    let mut mcp_entries = Vec::new();

    let mut i = 0_usize;
    while i < lines.len() {
        let line = &lines[i];
        if is_blank_or_comment(line) {
            i += 1;
            continue;
        }
        let indent = leading_spaces(line);
        let trimmed = line.trim();
        if indent == 0 && (trimmed.starts_with("- ") || trimmed == "-") {
            let top_end = find_block_end(lines, i, 0, lines.len());
            let after_dash = trimmed.strip_prefix('-').unwrap_or("").trim();
            if after_dash == "insert:" {
                let mut child_indent: Option<usize> = None;
                let mut j = i + 1;
                while j < top_end {
                    let sub = &lines[j];
                    if is_blank_or_comment(sub) {
                        j += 1;
                        continue;
                    }
                    let sub_ind = leading_spaces(sub);
                    let sub_trim = sub.trim();
                    if sub_ind > 0 && (sub_trim.starts_with("- ") || sub_trim == "-") {
                        let ci = *child_indent.get_or_insert(sub_ind);
                        if sub_ind == ci {
                            let item_end = find_block_end(lines, j, ci, top_end);
                            let (plugin_name, entry_id, server_key, fields) =
                                parse_entry_fields(lines, j, item_end);
                            if plugin_name == DSH_MCP_PLUGIN_NAME && !server_key.is_empty() {
                                mcp_entries.push(DshEntrySpan {
                                    start_line: j,
                                    end_line: item_end,
                                    insert_block_start: Some(i),
                                    item_indent: ci,
                                    server_key,
                                    entry_id,
                                    fields,
                                });
                            }
                            j = item_end;
                            continue;
                        }
                    }
                    j += 1;
                }
                insert_blocks.push(InsertBlockSpan {
                    header_line: i,
                    end_line: top_end,
                    child_indent: child_indent.unwrap_or(4),
                    has_items: child_indent.is_some(),
                });
            } else {
                let (plugin_name, entry_id, server_key, fields) =
                    parse_entry_fields(lines, i, top_end);
                if plugin_name == DSH_MCP_PLUGIN_NAME && !server_key.is_empty() {
                    mcp_entries.push(DshEntrySpan {
                        start_line: i,
                        end_line: top_end,
                        insert_block_start: None,
                        item_indent: 0,
                        server_key,
                        entry_id,
                        fields,
                    });
                }
            }
            i = top_end;
            continue;
        }
        i += 1;
    }

    (insert_blocks, mcp_entries)
}

fn entry_matches_server_key(entry: &DshEntrySpan, server_key: &str) -> bool {
    let expected_id = format!("mcp-{}", sanitize_entry_id_suffix(server_key));
    entry.server_key == server_key || entry.entry_id == expected_id
}

fn join_lines_with_eol(lines: &[String], eol: &str, trailing_newline: bool) -> Vec<u8> {
    if lines.is_empty() {
        return Vec::new();
    }
    let mut out = lines.join(eol);
    if trailing_newline {
        out.push_str(eol);
    }
    out.into_bytes()
}

/// 从 DSH `cordis.patch.yml` 中提取全部 `@deepseek-ai/dsh-mcp-client` 条目（保留顺序按名称排序）。
pub fn extract_dsh_mcp_servers(raw: &[u8]) -> Result<BTreeMap<String, Map<String, Value>>, McpGatewayError> {
    if raw.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok(BTreeMap::new());
    }
    let text = std::str::from_utf8(raw)
        .map_err(|e| McpGatewayError::ClientConfig(format!("invalid UTF-8 in cordis.patch.yml: {e}")))?;
    let (lines, _) = split_lines_preserving_trailing(text);
    let (_, entries) = scan_cordis_patch(&lines);
    let mut out = BTreeMap::new();
    for entry in entries {
        out.insert(entry.server_key, entry.fields);
    }
    Ok(out)
}

/// 将轻芽 MCP 网关条目按 Cordis YAML patch 格式合并写入 `cordis.patch.yml`，完整保留注释与 `!!js` 标签。
pub fn merge_dsh_cordis_yaml(
    existing: &[u8],
    file_exists: bool,
    opts: &MergeOptions,
) -> Result<MergeResult, McpGatewayError> {
    let server_key = effective_server_key(&opts.server_key);
    let orig_text = if file_exists && !existing.is_empty() {
        std::str::from_utf8(existing).map_err(|e| {
            McpGatewayError::ClientConfig(format!("invalid UTF-8 in cordis.patch.yml: {e}"))
        })?
    } else {
        ""
    };
    let eol = if orig_text.is_empty() {
        "\n"
    } else {
        detect_eol(orig_text)
    };
    let (mut lines, had_trailing) = split_lines_preserving_trailing(orig_text);
    let trailing = if lines.is_empty() { true } else { had_trailing };

    let archive_set: foldhash::HashSet<String> = opts
        .archive_upstreams
        .iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect();

    let mut archived_upstreams = Vec::new();
    let (insert_blocks, entries) = scan_cordis_patch(&lines);

    // 收集需要归档删除的旧条目，按行号从后向前删除避免下标偏移。
    let mut replace_span: Option<(usize, usize, usize)> = None;
    let mut delete_spans: Vec<(usize, usize)> = Vec::new();

    for entry in &entries {
        if entry_matches_server_key(entry, &server_key) {
            if replace_span.is_none() {
                replace_span = Some((entry.start_line, entry.end_line, entry.item_indent));
            } else {
                delete_spans.push((entry.start_line, entry.end_line));
            }
            continue;
        }
        if !archive_set.is_empty() && archive_set.contains(&entry.server_key.to_ascii_lowercase()) {
            archived_upstreams.push(entry.server_key.clone());
            delete_spans.push((entry.start_line, entry.end_line));
        }
    }

    if let Some((start, end, indent)) = replace_span {
        let replacement = render_dsh_entry_lines(indent, &server_key, &opts.mcp_url, &opts.token);
        lines.splice(start..end, replacement);
        // 若同次操作还有重复或待归档条目，重新定位后按倒序删除。
        if !delete_spans.is_empty() {
            let (_, after_entries) = scan_cordis_patch(&lines);
            let mut kept_primary = false;
            let mut rem = Vec::new();
            for e in after_entries {
                if entry_matches_server_key(&e, &server_key) {
                    if !kept_primary {
                        kept_primary = true;
                    } else {
                        rem.push((e.start_line, e.end_line));
                    }
                } else if !archive_set.is_empty()
                    && archive_set.contains(&e.server_key.to_ascii_lowercase())
                {
                    rem.push((e.start_line, e.end_line));
                }
            }
            rem.sort_unstable_by(|a, b| b.0.cmp(&a.0));
            for (ds, de) in rem {
                lines.drain(ds..de);
            }
        }
    } else {
        // 先删归档条目，再重新扫描 `- insert:` 块位置。
        if !delete_spans.is_empty() {
            delete_spans.sort_unstable_by(|a, b| b.0.cmp(&a.0));
            for (ds, de) in delete_spans {
                lines.drain(ds..de);
            }
        }
        let (fresh_blocks, _) = scan_cordis_patch(&lines);
        if let Some(last_block) = fresh_blocks.last() {
            let rendered =
                render_dsh_entry_lines(last_block.child_indent, &server_key, &opts.mcp_url, &opts.token);
            let insert_pos = if last_block.has_items {
                last_block.end_line
            } else {
                last_block.header_line + 1
            };
            lines.splice(insert_pos..insert_pos, rendered);
        } else {
            let rendered = render_dsh_entry_lines(4, &server_key, &opts.mcp_url, &opts.token);
            // 仅在原文件有非空内容且未以空行结尾时补一个空行作为视觉分隔。
            if !lines.is_empty() && !lines.last().is_some_and(|l| l.trim().is_empty()) {
                lines.push(String::new());
            }
            let _ = insert_blocks;
            lines.push(String::from("- insert:"));
            lines.extend(rendered);
        }
    }

    archived_upstreams.sort_unstable();
    archived_upstreams.dedup();

    let next_bytes = join_lines_with_eol(&lines, eol, trailing);
    let unchanged = file_exists && next_bytes == existing;

    Ok(MergeResult {
        next_bytes,
        unchanged,
        archived_upstreams,
        server_key,
    })
}

/// 精准移除 DSH `cordis.patch.yml` 中的轻芽网关条目；若 `- insert:` 块变空则一并清理块头。
pub fn remove_dsh_cordis_entry(
    existing: &[u8],
    server_key: &str,
) -> Result<(Vec<u8>, bool, bool), McpGatewayError> {
    if existing.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok((existing.to_vec(), false, true));
    }
    let key = effective_server_key(server_key);
    let orig_text = std::str::from_utf8(existing).map_err(|e| {
        McpGatewayError::ClientConfig(format!("invalid UTF-8 in cordis.patch.yml: {e}"))
    })?;
    let eol = detect_eol(orig_text);
    let (mut lines, had_trailing) = split_lines_preserving_trailing(orig_text);

    let (_, entries) = scan_cordis_patch(&lines);
    let mut to_remove: Vec<(usize, usize, Option<usize>)> = entries
        .into_iter()
        .filter(|e| entry_matches_server_key(e, &key))
        .map(|e| (e.start_line, e.end_line, e.insert_block_start))
        .collect();
    if to_remove.is_empty() {
        return Ok((existing.to_vec(), false, false));
    }

    let had_insert_parent = to_remove.iter().any(|(_, _, p)| p.is_some());
    to_remove.sort_unstable_by(|a, b| b.0.cmp(&a.0));
    for (s, e, _) in to_remove {
        lines.drain(s..e);
    }

    // 清理因删除最后一条子项而变空的 `- insert:` 块头。
    if had_insert_parent {
        let (blocks, _) = scan_cordis_patch(&lines);
        let mut empty_headers: Vec<usize> = blocks
            .into_iter()
            .filter(|b| !b.has_items)
            .map(|b| b.header_line)
            .collect();
        empty_headers.sort_unstable_by(|a, b| b.cmp(a));
        for h in empty_headers {
            lines.remove(h);
            // 若块头前恰好留下孤立尾随空行则顺手清理。
            if h == lines.len() && h > 0 && lines[h - 1].trim().is_empty() {
                lines.pop();
            }
        }
    }

    let empty_doc = lines.iter().all(|l| l.trim().is_empty());
    if empty_doc {
        return Ok((Vec::new(), true, true));
    }
    let out = join_lines_with_eol(&lines, eol, had_trailing);
    Ok((out, true, false))
}
