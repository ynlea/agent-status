//! `SKILL.md` YAML Frontmatter 解析器与 agentskills.io 宽容校验（零额外 YAML 依赖）。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map as JsonMap, Number as JsonNumber, Value as JsonValue};

use crate::hash::{should_exclude_entry_name, slugify_skill_name};
use crate::SkillError;

/// `SKILL.md` 规范前置元数据（6 个标准字段 + 厂商扩展字段完整保留）。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SkillFrontmatter {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub license: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub compatibility: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub metadata: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub extensions: BTreeMap<String, JsonValue>,
}

/// 解析 `SKILL.md` 后的完整输出结构。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ParsedSkillMd {
    pub has_frontmatter: bool,
    pub frontmatter: SkillFrontmatter,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub raw_frontmatter: String,
    pub body: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

/// 从磁盘读取并解析 `SKILL.md`。
pub fn parse_skill_file(path: &Path) -> Result<ParsedSkillMd, SkillError> {
    let data = fs::read(path)?;
    parse_skill_markdown(&data)
}

/// 在指定目录根层查找 `SKILL.md`（优先精确大小写，回退不区分大小写）。
pub fn find_skill_md_in_dir(dir: &Path) -> Option<PathBuf> {
    let exact = dir.join("SKILL.md");
    if fs::metadata(&exact).is_ok_and(|m| m.is_file()) {
        return Some(exact);
    }
    let entries = fs::read_dir(dir).ok()?;
    for entry_res in entries {
        let Ok(ent) = entry_res else {
            continue;
        };
        let path = ent.path();
        if !fs::metadata(&path).is_ok_and(|m| m.is_file()) {
            continue;
        }
        if ent.file_name().to_string_lossy().eq_ignore_ascii_case("SKILL.md") {
            return Some(path);
        }
    }
    None
}

/// 定位解压目录中的技能根目录（支持单层包裹文件夹，如 `my-skill/SKILL.md`）。
pub fn resolve_unpacked_skill_root(tmp_dir: &Path) -> Option<(PathBuf, Option<String>)> {
    if find_skill_md_in_dir(tmp_dir).is_some() {
        return Some((tmp_dir.to_path_buf(), None));
    }
    let entries = fs::read_dir(tmp_dir).ok()?;
    let mut candidate_dirs: Vec<String> = Vec::new();
    for entry_res in entries {
        let Ok(ent) = entry_res else {
            continue;
        };
        let name = ent.file_name().to_string_lossy().into_owned();
        if should_exclude_entry_name(&name) || name.eq_ignore_ascii_case("__MACOSX") {
            continue;
        }
        if !fs::metadata(ent.path()).is_ok_and(|m| m.is_dir()) {
            return None;
        }
        candidate_dirs.push(name);
    }
    if candidate_dirs.len() == 1 {
        if let Some(wrapper) = candidate_dirs.into_iter().next() {
            let sub = tmp_dir.join(&wrapper);
            if find_skill_md_in_dir(&sub).is_some() {
                return Some((sub, Some(wrapper)));
            }
        }
    }
    None
}

/// 根据 frontmatter 与候选提示推导建议 slug。
pub fn derive_skill_slug(fm: &SkillFrontmatter, fallback_hints: &[&str]) -> String {
    let from_name = slugify_skill_name(&fm.name);
    if !from_name.is_empty() {
        return from_name;
    }
    for hint in fallback_hints {
        let s = slugify_skill_name(hint);
        if !s.is_empty() {
            return s;
        }
    }
    "skill".to_owned()
}

/// 解析 `SKILL.md` 原始字节内容，提取标准字段与扩展字段（含 `triggers` 等）。
pub fn parse_skill_markdown(content: &[u8]) -> Result<ParsedSkillMd, SkillError> {
    let raw_str = String::from_utf8_lossy(content);
    let without_bom = raw_str.strip_prefix('\u{FEFF}').unwrap_or(raw_str.as_ref());
    let text = without_bom.replace("\r\n", "\n").replace('\r', "\n");

    let lines: Vec<&str> = text.split('\n').collect();
    let first_is_fence = lines
        .first()
        .is_some_and(|l| l.trim_end_matches([' ', '\t']) == "---");

    if !first_is_fence {
        let mut res = ParsedSkillMd {
            has_frontmatter: false,
            frontmatter: SkillFrontmatter::default(),
            raw_frontmatter: String::new(),
            body: text,
            warnings: vec!["missing YAML frontmatter".to_owned()],
        };
        res.warnings
            .extend(validate_frontmatter(&res.frontmatter, ""));
        return Ok(res);
    }

    let mut close_idx: Option<usize> = None;
    for (idx, line) in lines.iter().enumerate().skip(1) {
        let trimmed = line.trim_end_matches([' ', '\t']);
        if trimmed == "---" || trimmed == "..." {
            close_idx = Some(idx);
            break;
        }
    }
    let Some(close_pos) = close_idx else {
        return Err(SkillError::InvalidSpec(
            "unclosed YAML frontmatter".to_owned(),
        ));
    };

    let fm_lines = lines.get(1..close_pos).unwrap_or(&[]);
    let raw_fm = fm_lines.join("\n");
    let body = lines
        .get(close_pos + 1..)
        .map_or_else(String::new, |tail| tail.join("\n"));

    let (raw_map, mut parse_warnings) = parse_yaml_mapping(fm_lines);
    let mut fm = SkillFrontmatter::default();
    for (k, v) in raw_map {
        match k.as_str() {
            "name" => {
                fm.name = yaml_value_to_string(&v).trim().to_owned();
            }
            "description" => {
                let raw_desc = yaml_value_to_string(&v);
                let trimmed_nl = raw_desc.trim_end_matches('\n');
                fm.description = if trimmed_nl.contains('\n') {
                    trimmed_nl.to_owned()
                } else {
                    trimmed_nl.trim().to_owned()
                };
            }
            "license" => {
                fm.license = yaml_value_to_string(&v).trim().to_owned();
            }
            "compatibility" => {
                fm.compatibility = yaml_value_to_string(&v).trim().to_owned();
            }
            "metadata" => {
                if let JsonValue::Object(map) = v {
                    for (mk, mv) in map {
                        fm.metadata.insert(mk, yaml_value_to_string(&mv));
                    }
                } else if !v.is_null() {
                    parse_warnings.push("metadata field is not a key-value map".to_owned());
                }
            }
            "allowed-tools" | "allowed_tools" => {
                fm.allowed_tools = parse_allowed_tools(&v);
            }
            _ => {
                fm.extensions.insert(k, v);
            }
        }
    }

    parse_warnings.extend(validate_frontmatter(&fm, ""));
    Ok(ParsedSkillMd {
        has_frontmatter: true,
        frontmatter: fm,
        raw_frontmatter: raw_fm,
        body,
        warnings: parse_warnings,
    })
}

/// 按 agentskills.io 规范对标准字段做宽容校验，返回告警列表而非阻断解析。
pub fn validate_frontmatter(fm: &SkillFrontmatter, dir_slug: &str) -> Vec<String> {
    let mut warnings = Vec::new();
    let name = fm.name.trim();
    if name.is_empty() {
        warnings.push("missing required frontmatter field: name".to_owned());
    } else {
        if name.len() > 64 {
            warnings.push(format!(
                "frontmatter name exceeds 64 characters ({})",
                name.len()
            ));
        }
        if !is_agentskills_name_valid(name) {
            warnings.push(format!(
                "frontmatter name {name:?} does not match agentskills.io lowercase-hyphen convention"
            ));
        }
        let slug = dir_slug.trim();
        if !slug.is_empty() && name != slug {
            warnings.push(format!(
                "frontmatter name {name:?} does not match directory name {slug:?}"
            ));
        }
    }

    let desc = fm.description.trim();
    if desc.is_empty() {
        warnings.push("missing required frontmatter field: description".to_owned());
    } else if desc.len() > 1024 {
        warnings.push(format!(
            "frontmatter description exceeds 1024 characters ({})",
            desc.len()
        ));
    }

    if fm.compatibility.len() > 500 {
        warnings.push(format!(
            "frontmatter compatibility exceeds 500 characters ({})",
            fm.compatibility.len()
        ));
    }

    warnings
}

fn is_agentskills_name_valid(s: &str) -> bool {
    if s.is_empty() || s.len() > 64 {
        return false;
    }
    let bytes = s.as_bytes();
    let mut prev_hyphen = false;
    for (idx, &c) in bytes.iter().enumerate() {
        if c == b'-' {
            if idx == 0 || idx + 1 == bytes.len() || prev_hyphen {
                return false;
            }
            prev_hyphen = true;
            continue;
        }
        if c.is_ascii_lowercase() || c.is_ascii_digit() {
            prev_hyphen = false;
            continue;
        }
        return false;
    }
    true
}

fn parse_allowed_tools(v: &JsonValue) -> Vec<String> {
    match v {
        JsonValue::Null => Vec::new(),
        JsonValue::Array(arr) => arr
            .iter()
            .filter_map(|item| {
                let s = yaml_value_to_string(item);
                let trimmed = s.trim();
                (!trimmed.is_empty()).then(|| trimmed.to_owned())
            })
            .collect(),
        other => split_allowed_tools_string(&yaml_value_to_string(other)),
    }
}

fn split_allowed_tools_string(raw: &str) -> Vec<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut depth: usize = 0;
    for ch in trimmed.chars() {
        match ch {
            '(' | '[' => {
                depth = depth.saturating_add(1);
                cur.push(ch);
            }
            ')' | ']' => {
                depth = depth.saturating_sub(1);
                cur.push(ch);
            }
            c if depth == 0 && (c.is_whitespace() || c == ',') => {
                if !cur.is_empty() {
                    out.push(std::mem::take(&mut cur));
                }
            }
            c => cur.push(c),
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn yaml_value_to_string(v: &JsonValue) -> String {
    match v {
        JsonValue::Null => String::new(),
        JsonValue::String(s) => s.clone(),
        JsonValue::Bool(b) => {
            if *b {
                "true".to_owned()
            } else {
                "false".to_owned()
            }
        }
        JsonValue::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

// ---- 零依赖轻量 YAML Frontmatter 解析器 ----

fn parse_yaml_mapping(lines: &[&str]) -> (BTreeMap<String, JsonValue>, Vec<String>) {
    let (map, _next, warnings) = parse_yaml_map_at(lines, 0, -1);
    (map, warnings)
}

fn leading_indent(line: &str) -> isize {
    let count = line.bytes().take_while(|&b| b == b' ').count();
    isize::try_from(count).unwrap_or(isize::MAX)
}

fn is_blank_or_comment(line: &str) -> bool {
    let t = line.trim();
    t.is_empty() || t.starts_with('#')
}

fn next_significant_line(lines: &[&str], start: usize) -> usize {
    let mut i = start;
    while let Some(line) = lines.get(i) {
        if !is_blank_or_comment(line) {
            return i;
        }
        i += 1;
    }
    lines.len()
}

fn parse_yaml_map_at(
    lines: &[&str],
    mut idx: usize,
    parent_indent: isize,
) -> (BTreeMap<String, JsonValue>, usize, Vec<String>) {
    let mut result = BTreeMap::new();
    let mut warnings = Vec::new();
    let mut block_indent: Option<isize> = None;

    while let Some(&line) = lines.get(idx) {
        if is_blank_or_comment(line) {
            idx += 1;
            continue;
        }
        let indent = leading_indent(line);
        if indent <= parent_indent {
            break;
        }
        match block_indent {
            None => block_indent = Some(indent),
            Some(bi) if indent < bi => break,
            Some(_) => {}
        }

        let trimmed = line.trim();
        if trimmed == "-" || trimmed.starts_with("- ") {
            break;
        }

        let Some((raw_key, raw_rest)) = split_yaml_key_value(trimmed) else {
            warnings.push(format!("ignored malformed frontmatter line {}", idx + 1));
            idx += 1;
            continue;
        };
        let key = unquote_simple_key(raw_key);
        let rest = strip_inline_yaml_comment(raw_rest).trim();

        if is_block_scalar_header(rest) {
            let (val, next_idx) = parse_yaml_block_scalar(lines, idx + 1, indent, rest);
            result.insert(key, JsonValue::String(val));
            idx = next_idx;
            continue;
        }

        if rest.is_empty() {
            let next_sig = next_significant_line(lines, idx + 1);
            if let Some(&child_line) = lines.get(next_sig) {
                let child_indent = leading_indent(child_line);
                let child_trim = child_line.trim();
                let is_list_item = child_trim == "-" || child_trim.starts_with("- ");
                if child_indent > indent || (child_indent == indent && is_list_item) {
                    if is_list_item {
                        let (list, next_idx, w) = parse_yaml_list_at(lines, next_sig, indent);
                        result.insert(key, JsonValue::Array(list));
                        warnings.extend(w);
                        idx = next_idx;
                        continue;
                    }
                    if child_indent > indent {
                        let (sub_map, next_idx, w) = parse_yaml_map_at(lines, next_sig, indent);
                        let obj: JsonMap<String, JsonValue> = sub_map.into_iter().collect();
                        result.insert(key, JsonValue::Object(obj));
                        warnings.extend(w);
                        idx = next_idx;
                        continue;
                    }
                }
            }
            result.insert(key, JsonValue::String(String::new()));
            idx += 1;
            continue;
        }

        result.insert(key, parse_yaml_value(rest));
        idx += 1;
    }

    (result, idx, warnings)
}

fn parse_yaml_list_at(
    lines: &[&str],
    mut idx: usize,
    parent_indent: isize,
) -> (Vec<JsonValue>, usize, Vec<String>) {
    let mut items = Vec::new();
    let mut warnings = Vec::new();
    let mut list_indent: Option<isize> = None;

    while let Some(&line) = lines.get(idx) {
        if is_blank_or_comment(line) {
            idx += 1;
            continue;
        }
        let indent = leading_indent(line);
        if indent < parent_indent {
            break;
        }
        let trimmed = line.trim();
        match list_indent {
            None => list_indent = Some(indent),
            Some(li) if indent != li => break,
            Some(_) => {}
        }
        if trimmed != "-" && !trimmed.starts_with("- ") {
            break;
        }

        let after_dash = trimmed.strip_prefix("- ").unwrap_or("").trim();
        let item_rest = strip_inline_yaml_comment(after_dash).trim();

        if item_rest.is_empty() {
            let next_sig = next_significant_line(lines, idx + 1);
            if let Some(&child_line) = lines.get(next_sig) {
                if leading_indent(child_line) > indent {
                    let child_trim = child_line.trim();
                    if child_trim == "-" || child_trim.starts_with("- ") {
                        let (sub_list, next_idx, w) =
                            parse_yaml_list_at(lines, next_sig, indent + 1);
                        items.push(JsonValue::Array(sub_list));
                        warnings.extend(w);
                        idx = next_idx;
                        continue;
                    }
                    let (sub_map, next_idx, w) = parse_yaml_map_at(lines, next_sig, indent);
                    let obj: JsonMap<String, JsonValue> = sub_map.into_iter().collect();
                    items.push(JsonValue::Object(obj));
                    warnings.extend(w);
                    idx = next_idx;
                    continue;
                }
            }
            items.push(JsonValue::String(String::new()));
            idx += 1;
            continue;
        }

        if is_block_scalar_header(item_rest) {
            let (val, next_idx) = parse_yaml_block_scalar(lines, idx + 1, indent, item_rest);
            items.push(JsonValue::String(val));
            idx = next_idx;
            continue;
        }

        if let Some((raw_k, raw_v)) = split_yaml_key_value(item_rest) {
            let mut obj = JsonMap::new();
            let k = unquote_simple_key(raw_k);
            let v_rest = strip_inline_yaml_comment(raw_v).trim();
            if v_rest.is_empty() {
                obj.insert(k, JsonValue::String(String::new()));
            } else {
                obj.insert(k, parse_yaml_value(v_rest));
            }
            idx += 1;
            let next_sig = next_significant_line(lines, idx);
            if let Some(&child_line) = lines.get(next_sig) {
                if leading_indent(child_line) > indent {
                    let (more, next_idx, w) = parse_yaml_map_at(lines, next_sig, indent);
                    for (mk, mv) in more {
                        obj.insert(mk, mv);
                    }
                    warnings.extend(w);
                    idx = next_idx;
                }
            }
            items.push(JsonValue::Object(obj));
            continue;
        }

        items.push(parse_yaml_value(item_rest));
        idx += 1;
    }

    (items, idx, warnings)
}

fn split_yaml_key_value(trimmed: &str) -> Option<(&str, &str)> {
    let bytes = trimmed.as_bytes();
    let mut in_single = false;
    let mut in_double = false;
    for (i, &c) in bytes.iter().enumerate() {
        if c == b'\'' && !in_double {
            in_single = !in_single;
            continue;
        }
        if c == b'"' && !in_single {
            let escaped = i > 0 && bytes.get(i - 1) == Some(&b'\\');
            if !escaped {
                in_double = !in_double;
            }
            continue;
        }
        if !in_single && !in_double && c == b':' {
            let next = bytes.get(i + 1).copied();
            if next.is_none() || matches!(next, Some(b' ' | b'\t')) {
                let key = trimmed.get(..i)?.trim();
                if key.is_empty() {
                    return None;
                }
                let rest = trimmed.get(i + 1..).unwrap_or("");
                return Some((key, rest));
            }
        }
    }
    None
}

fn unquote_simple_key(k: &str) -> String {
    let trimmed = k.trim();
    if let Some(inner) = trimmed.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
        return inner.to_owned();
    }
    if let Some(inner) = trimmed
        .strip_prefix('\'')
        .and_then(|s| s.strip_suffix('\''))
    {
        return inner.to_owned();
    }
    trimmed.to_owned()
}

fn strip_inline_yaml_comment(s: &str) -> &str {
    let bytes = s.as_bytes();
    let mut in_single = false;
    let mut in_double = false;
    for (i, &c) in bytes.iter().enumerate() {
        if c == b'\'' && !in_double {
            in_single = !in_single;
            continue;
        }
        if c == b'"' && !in_single {
            let escaped = i > 0 && bytes.get(i - 1) == Some(&b'\\');
            if !escaped {
                in_double = !in_double;
            }
            continue;
        }
        if !in_single && !in_double && c == b'#' {
            let prev = if i == 0 { None } else { bytes.get(i - 1).copied() };
            if prev.is_none() || matches!(prev, Some(b' ' | b'\t')) {
                return s.get(..i).unwrap_or(s).trim_end_matches([' ', '\t']);
            }
        }
    }
    s
}

fn is_block_scalar_header(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if first != '|' && first != '>' {
        return false;
    }
    chars.all(|c| c == '-' || c == '+' || ('1'..='9').contains(&c))
}

fn parse_yaml_block_scalar(
    lines: &[&str],
    mut idx: usize,
    parent_indent: isize,
    header: &str,
) -> (String, usize) {
    let mut chars = header.chars();
    let style = chars.next().unwrap_or('|');
    let mut chomp = '\0';
    let mut explicit_indent: isize = 0;
    for c in chars {
        if c == '-' || c == '+' {
            chomp = c;
        } else if let Some(d) = c.to_digit(10) {
            explicit_indent = isize::try_from(d).unwrap_or(0);
        }
    }

    let mut raw_lines: Vec<String> = Vec::new();
    let mut content_indent: Option<isize> = if explicit_indent > 0 {
        Some(parent_indent + explicit_indent)
    } else {
        None
    };

    while let Some(&line) = lines.get(idx) {
        if line.trim().is_empty() {
            raw_lines.push(String::new());
            idx += 1;
            continue;
        }
        let indent = leading_indent(line);
        if indent <= parent_indent {
            break;
        }
        let ci = match content_indent {
            Some(v) => v,
            None => {
                content_indent = Some(indent);
                indent
            }
        };
        if indent < ci {
            break;
        }
        let cut = usize::try_from(ci).unwrap_or(0);
        let content = line.get(cut..).unwrap_or("");
        raw_lines.push(content.to_owned());
        idx += 1;
    }

    let mut trailing_blanks: usize = 0;
    while raw_lines.last().is_some_and(String::is_empty) {
        let _ = raw_lines.pop();
        trailing_blanks += 1;
    }

    let body = if style == '|' {
        raw_lines.join("\n")
    } else {
        let mut folded = String::new();
        for (i, line) in raw_lines.iter().enumerate() {
            if i == 0 {
                folded.push_str(line);
                continue;
            }
            let prev = raw_lines.get(i - 1).map_or("", String::as_str);
            let cur_indented = line.starts_with([' ', '\t']);
            let prev_indented = prev.starts_with([' ', '\t']);
            if line.is_empty() {
                folded.push('\n');
            } else if prev.is_empty() || cur_indented || prev_indented {
                folded.push('\n');
                folded.push_str(line);
            } else {
                folded.push(' ');
                folded.push_str(line);
            }
        }
        folded
    };

    let out = match chomp {
        '-' => body,
        '+' => {
            if !body.is_empty() || trailing_blanks > 0 {
                format!("{body}{}", "\n".repeat(trailing_blanks + 1))
            } else {
                String::new()
            }
        }
        _ => {
            if body.is_empty() {
                String::new()
            } else {
                format!("{body}\n")
            }
        }
    };
    (out, idx)
}

fn parse_yaml_value(raw: &str) -> JsonValue {
    let s = raw.trim();
    if s.is_empty() {
        return JsonValue::String(String::new());
    }
    if let Some(inner) = s.strip_prefix('[').and_then(|v| v.strip_suffix(']')) {
        let inner_trim = inner.trim();
        if inner_trim.is_empty() {
            return JsonValue::Array(Vec::new());
        }
        let parts = split_flow_top_level(inner_trim, b',');
        let items = parts
            .into_iter()
            .filter_map(|p| {
                let pt = p.trim();
                (!pt.is_empty()).then(|| parse_yaml_value(pt))
            })
            .collect();
        return JsonValue::Array(items);
    }
    if let Some(inner) = s.strip_prefix('{').and_then(|v| v.strip_suffix('}')) {
        let inner_trim = inner.trim();
        let mut obj = JsonMap::new();
        if inner_trim.is_empty() {
            return JsonValue::Object(obj);
        }
        for part in split_flow_top_level(inner_trim, b',') {
            let pt = part.trim();
            if pt.is_empty() {
                continue;
            }
            if let Some((k, v)) = split_yaml_key_value(pt) {
                obj.insert(unquote_simple_key(k), parse_yaml_value(v));
            }
        }
        return JsonValue::Object(obj);
    }
    if let Some(inner) = s.strip_prefix('"').and_then(|v| v.strip_suffix('"')) {
        return JsonValue::String(unescape_double_quoted(inner));
    }
    if let Some(inner) = s.strip_prefix('\'').and_then(|v| v.strip_suffix('\'')) {
        return JsonValue::String(inner.replace("''", "'"));
    }
    match s.to_ascii_lowercase().as_str() {
        "true" => return JsonValue::Bool(true),
        "false" => return JsonValue::Bool(false),
        "null" | "~" => return JsonValue::Null,
        _ => {}
    }
    if let Ok(iv) = s.parse::<i64>() {
        return JsonValue::Number(JsonNumber::from(iv));
    }
    if s.contains(['.', 'e', 'E']) {
        if let Ok(fv) = s.parse::<f64>() {
            if let Some(n) = JsonNumber::from_f64(fv) {
                return JsonValue::Number(n);
            }
        }
    }
    JsonValue::String(s.to_owned())
}

fn split_flow_top_level(s: &str, sep: u8) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let bytes = s.as_bytes();
    let mut in_single = false;
    let mut in_double = false;
    let mut depth: usize = 0;

    for (i, ch) in s.char_indices() {
        if ch == '\'' && !in_double {
            in_single = !in_single;
            cur.push(ch);
            continue;
        }
        if ch == '"' && !in_single {
            let escaped = i > 0 && bytes.get(i - 1) == Some(&b'\\');
            if !escaped {
                in_double = !in_double;
            }
            cur.push(ch);
            continue;
        }
        if !in_single && !in_double {
            if ch == '[' || ch == '{' {
                depth = depth.saturating_add(1);
            } else if ch == ']' || ch == '}' {
                depth = depth.saturating_sub(1);
            } else if ch == char::from(sep) && depth == 0 {
                out.push(std::mem::take(&mut cur));
                continue;
            }
        }
        cur.push(ch);
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn unescape_double_quoted(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            match chars.next() {
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('t') => out.push('\t'),
                Some('"') => out.push('"'),
                Some('\\') => out.push('\\'),
                Some('/') => out.push('/'),
                Some('u') => {
                    let mut hex_buf = String::with_capacity(4);
                    for _ in 0..4 {
                        if let Some(hc) = chars.next() {
                            hex_buf.push(hc);
                        }
                    }
                    if hex_buf.len() == 4 {
                        if let Some(decoded) = u32::from_str_radix(&hex_buf, 16)
                            .ok()
                            .and_then(char::from_u32)
                        {
                            out.push(decoded);
                            continue;
                        }
                    }
                    out.push_str("\\u");
                    out.push_str(&hex_buf);
                }
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(ch);
        }
    }
    out
}
