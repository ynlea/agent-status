use std::net::IpAddr;

use core_types::mcp::{
    McpClientFormat, MCP_DEFAULT_LISTEN_HOST, MCP_DEFAULT_LISTEN_PORT, MCP_DEFAULT_SERVER_KEY,
};
use foldhash::{HashSet, HashSetExt};
use url::Url;

use crate::clients::dsh_yaml::{
    extract_dsh_mcp_servers, merge_dsh_cordis_yaml, remove_dsh_cordis_entry,
};
use crate::clients::jsonc::{
    marshal_ordered_json_indent, parse_ordered_jsonc, OrderedObject, OrderedValue,
};
use crate::clients::presets::{ClientDialect, ClientSpec};
use crate::clients::toml_edit::{
    extract_toml_mcp_servers, merge_codex_toml_config, remove_codex_toml_entry,
};
use crate::McpGatewayError;

#[derive(Debug, Clone, Default)]
pub struct MergeOptions {
    pub mcp_url: String,
    pub token: String,
    pub server_key: String,
    pub archive_upstreams: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct MergeResult {
    pub next_bytes: Vec<u8>,
    pub unchanged: bool,
    pub archived_upstreams: Vec<String>,
    pub server_key: String,
}

pub fn effective_server_key(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        String::from(MCP_DEFAULT_SERVER_KEY)
    } else {
        trimmed.to_owned()
    }
}

pub fn default_gateway_url() -> String {
    format!("http://{MCP_DEFAULT_LISTEN_HOST}:{MCP_DEFAULT_LISTEN_PORT}/mcp")
}

pub fn dedupe_trim_strings(input: &[String]) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::with_capacity(input.len());
    let mut out = Vec::with_capacity(input.len());
    for s in input {
        let trimmed = s.trim();
        if !trimmed.is_empty() && seen.insert(trimmed.to_owned()) {
            out.push(trimmed.to_owned());
        }
    }
    out
}

fn build_json_dialect_entry(
    dialect: ClientDialect,
    mcp_url: &str,
    token: &str,
) -> Result<OrderedValue, McpGatewayError> {
    let mut entry = OrderedObject::new();
    let headers = (!token.trim().is_empty()).then(|| {
        let mut h = OrderedObject::new();
        h.set(
            "Authorization",
            OrderedValue::String(format!("Bearer {}", token.trim())),
        );
        OrderedValue::Object(h)
    });

    match dialect {
        ClientDialect::TypeHttpUrl => {
            entry.set("type", OrderedValue::String(String::from("http")));
            entry.set("url", OrderedValue::String(mcp_url.to_owned()));
            if let Some(h) = headers {
                entry.set("headers", h);
            }
        }
        ClientDialect::BareUrl => {
            entry.set("url", OrderedValue::String(mcp_url.to_owned()));
            if let Some(h) = headers {
                entry.set("headers", h);
            }
        }
        ClientDialect::ServerUrl => {
            entry.set("serverUrl", OrderedValue::String(mcp_url.to_owned()));
            if let Some(h) = headers {
                entry.set("headers", h);
            }
        }
        ClientDialect::HttpUrl => {
            entry.set("httpUrl", OrderedValue::String(mcp_url.to_owned()));
            if let Some(h) = headers {
                entry.set("headers", h);
            }
        }
        ClientDialect::OpenCodeRemote => {
            entry.set("type", OrderedValue::String(String::from("remote")));
            entry.set("url", OrderedValue::String(mcp_url.to_owned()));
            if let Some(h) = headers {
                entry.set("headers", h);
            }
            entry.set("enabled", OrderedValue::Bool(true));
        }
        ClientDialect::KimiHttp => {
            entry.set("url", OrderedValue::String(mcp_url.to_owned()));
            entry.set("transport", OrderedValue::String(String::from("http")));
            if let Some(h) = headers {
                entry.set("headers", h);
            }
        }
        ClientDialect::CodexToml => {
            return Err(McpGatewayError::ClientConfig(String::from(
                "codex_toml dialect cannot be serialized as JSON",
            )));
        }
        ClientDialect::DshCordisYaml => {
            return Err(McpGatewayError::ClientConfig(String::from(
                "dsh_cordis_yaml dialect cannot be serialized as JSON",
            )));
        }
    }
    Ok(OrderedValue::Object(entry))
}

/// 将轻芽网关条目按对应客户端方言合并写入配置字节（支持 JSON / JSONC / Codex TOML / DSH Cordis YAML）。
pub fn merge_client_config(
    spec: &ClientSpec,
    existing: &[u8],
    file_exists: bool,
    opts: &MergeOptions,
) -> Result<MergeResult, McpGatewayError> {
    if !spec.supported {
        return Err(McpGatewayError::ClientConfig(format!(
            "client {:?} does not support automatic setup",
            spec.id
        )));
    }
    let mut normalized_opts = opts.clone();
    if normalized_opts.mcp_url.trim().is_empty() {
        normalized_opts.mcp_url = default_gateway_url();
    }
    if spec.dialect == ClientDialect::CodexToml || spec.format == McpClientFormat::Toml {
        return merge_codex_toml_config(existing, file_exists, &normalized_opts);
    }
    if spec.dialect == ClientDialect::DshCordisYaml || spec.format == McpClientFormat::Yaml {
        return merge_dsh_cordis_yaml(existing, file_exists, &normalized_opts);
    }
    merge_json_client_config(spec, existing, file_exists, &normalized_opts)
}

fn merge_json_client_config(
    spec: &ClientSpec,
    existing: &[u8],
    file_exists: bool,
    opts: &MergeOptions,
) -> Result<MergeResult, McpGatewayError> {
    let server_key = effective_server_key(&opts.server_key);
    let mut val = parse_ordered_jsonc(existing)?;
    let Some(root) = val.as_object_mut() else {
        return Err(McpGatewayError::ClientConfig(format!(
            "{} config root must be a JSON object",
            spec.id
        )));
    };

    let container = ensure_ordered_container(root, spec.container_path)?;
    let mut archived = Vec::new();
    for raw_key in dedupe_trim_strings(&opts.archive_upstreams) {
        let Some(entry_val) = container.get(&raw_key) else {
            continue;
        };
        let entry_url = extract_ordered_entry_url(entry_val);
        if is_gateway_entry(&raw_key, &entry_url, &server_key, &opts.mcp_url) {
            continue;
        }
        if container.delete(&raw_key) {
            archived.push(raw_key);
        }
    }

    let entry_obj = build_json_dialect_entry(spec.dialect, &opts.mcp_url, &opts.token)?;
    container.set(server_key.clone(), entry_obj);

    let next_bytes = marshal_ordered_json_indent(&val)?;
    let unchanged = file_exists && existing == next_bytes.as_slice();
    Ok(MergeResult {
        next_bytes,
        unchanged,
        archived_upstreams: archived,
        server_key,
    })
}

fn ensure_ordered_container<'a>(
    root: &'a mut OrderedObject,
    path_segs: &[&str],
) -> Result<&'a mut OrderedObject, McpGatewayError> {
    let mut cur = root;
    for &seg in path_segs {
        if cur.get(seg).is_none() || matches!(cur.get(seg), Some(OrderedValue::Null)) {
            cur.set(seg, OrderedValue::Object(OrderedObject::new()));
        }
        let next = cur
            .get_mut(seg)
            .and_then(OrderedValue::as_object_mut)
            .ok_or_else(|| {
                McpGatewayError::ClientConfig(format!(
                    "config container {:?} must be a JSON object",
                    path_segs.join(".")
                ))
            })?;
        cur = next;
    }
    Ok(cur)
}

pub fn lookup_ordered_container<'a>(
    root: &'a OrderedObject,
    path_segs: &[&str],
) -> Option<&'a OrderedObject> {
    let mut cur = root;
    for &seg in path_segs {
        cur = cur.get(seg)?.as_object()?;
    }
    Some(cur)
}

/// 精准移除配置中的轻芽网关条目，并在父容器变空时自底向上修剪；文档全空时返回 `empty_doc = true`。
pub fn remove_gateway_entry(
    spec: &ClientSpec,
    existing: &[u8],
    server_key: &str,
) -> Result<(Vec<u8>, bool, bool), McpGatewayError> {
    let key = effective_server_key(server_key);
    if spec.dialect == ClientDialect::CodexToml || spec.format == McpClientFormat::Toml {
        return remove_codex_toml_entry(existing, &key);
    }
    if spec.dialect == ClientDialect::DshCordisYaml || spec.format == McpClientFormat::Yaml {
        return remove_dsh_cordis_entry(existing, &key);
    }
    let mut val = parse_ordered_jsonc(existing)?;
    let Some(root) = val.as_object_mut() else {
        return Ok((existing.to_vec(), false, false));
    };
    let changed = remove_from_container_recursive(root, spec.container_path, &key);
    if !changed {
        return Ok((existing.to_vec(), false, root.is_empty()));
    }
    if root.is_empty() {
        return Ok((Vec::new(), true, true));
    }
    let out = marshal_ordered_json_indent(&val)?;
    Ok((out, true, false))
}

fn remove_from_container_recursive(
    cur: &mut OrderedObject,
    path_segs: &[&str],
    target_key: &str,
) -> bool {
    let Some((&head, tail)) = path_segs.split_first() else {
        return cur.delete(target_key);
    };
    let changed = match cur.get_mut(head).and_then(OrderedValue::as_object_mut) {
        Some(child) => remove_from_container_recursive(child, tail, target_key),
        None => false,
    };
    if changed {
        let is_now_empty = cur
            .get(head)
            .and_then(OrderedValue::as_object)
            .is_some_and(OrderedObject::is_empty);
        if is_now_empty {
            cur.delete(head);
        }
    }
    changed
}

/// 判断某条目是否为轻芽/Zevan 网关自身，防止导入扫描自引用或归档误删。
pub fn is_gateway_entry(key: &str, raw_url: &str, server_key: &str, gateway_url: &str) -> bool {
    let k = key.trim().to_ascii_lowercase();
    let sk = effective_server_key(server_key).to_ascii_lowercase();

    if !k.is_empty() {
        if k == "qingya"
            || k == "qingya-gateway"
            || k == "zevan"
            || k == "zevan-gateway"
            || k == sk
            || k == format!("{sk}-gateway")
        {
            return true;
        }
        let low_url = raw_url.trim().to_ascii_lowercase();
        if (k.starts_with("qingya-")
            || k.starts_with("zevan-")
            || k.starts_with(&format!("{sk}-")))
            && (low_url.contains("/mcp") || low_url.contains("/gateway"))
        {
            return true;
        }
    }

    let Ok(u) = Url::parse(raw_url.trim()) else {
        return false;
    };
    let Some(host) = u.host_str() else {
        return false;
    };
    if !is_loopback_host(host) {
        return false;
    }
    let path_lower = u.path().to_ascii_lowercase();
    if path_lower == "/gateway" || path_lower.starts_with("/gateway/") {
        return true;
    }
    let (gw_port, gw_path) = parse_gateway_port_and_path(gateway_url);
    let req_port = u.port_or_known_default().unwrap_or(0);
    if req_port != 0 && req_port == gw_port && matches_path_prefix(&path_lower, &gw_path) {
        return true;
    }
    req_port == MCP_DEFAULT_LISTEN_PORT && matches_path_prefix(&path_lower, "/mcp")
}

fn parse_gateway_port_and_path(gateway_url: &str) -> (u16, String) {
    let trimmed = gateway_url.trim();
    if trimmed.is_empty() {
        return (MCP_DEFAULT_LISTEN_PORT, String::from("/mcp"));
    }
    let Ok(u) = Url::parse(trimmed) else {
        return (MCP_DEFAULT_LISTEN_PORT, String::from("/mcp"));
    };
    let port = u.port_or_known_default().unwrap_or(MCP_DEFAULT_LISTEN_PORT);
    let p = u.path().trim().to_ascii_lowercase();
    let eff_p = if p.is_empty() || p == "/" {
        String::from("/mcp")
    } else {
        p
    };
    (port, eff_p)
}

fn matches_path_prefix(path: &str, prefix: &str) -> bool {
    let p = path.trim_end_matches('/');
    let pref = prefix.trim_end_matches('/');
    !pref.is_empty() && (p == pref || p.starts_with(&format!("{pref}/")))
}

pub fn is_loopback_host(host: &str) -> bool {
    let h = host.trim().trim_matches(['[', ']']).to_ascii_lowercase();
    if h.is_empty() {
        return false;
    }
    if h == "localhost" {
        return true;
    }
    h.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

pub fn extract_ordered_entry_url(val: &OrderedValue) -> String {
    let Some(obj) = val.as_object() else {
        return String::new();
    };
    for k in ["url", "httpUrl", "serverUrl"] {
        if let Some(s) = obj.get(k).and_then(OrderedValue::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    if let Some(t_obj) = obj.get("transport").and_then(OrderedValue::as_object) {
        if let Some(s) = t_obj.get("url").and_then(OrderedValue::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    String::new()
}

pub fn extract_toml_entry_url(tbl: &toml::Table) -> String {
    for k in ["url", "httpUrl", "serverUrl"] {
        if let Some(s) = tbl.get(k).and_then(toml::Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    if let Some(t_tbl) = tbl.get("transport").and_then(toml::Value::as_table) {
        if let Some(s) = t_tbl.get("url").and_then(toml::Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    String::new()
}

pub fn build_enabled_key_set(keys: &[String]) -> HashSet<String> {
    let mut set = HashSet::with_capacity(keys.len());
    for k in keys {
        let norm = normalize_match_key(k);
        if !norm.is_empty() {
            set.insert(norm);
        }
    }
    set
}

fn normalize_match_key(raw: &str) -> String {
    raw.trim()
        .to_ascii_lowercase()
        .replace([' ', '_'], "-")
}

/// 探测客户端配置文件中是否已接入轻芽网关，并返回可复用的旧 MCP 条目名列表。
pub fn probe_config_entries(
    spec: &ClientSpec,
    raw: &[u8],
    server_key: &str,
    gateway_url: &str,
    enabled_keys: &HashSet<String>,
) -> (bool, Vec<String>) {
    if raw.iter().all(|b| b.is_ascii_whitespace()) {
        return (false, Vec::new());
    }
    let mut configured = false;
    let mut reusable = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    if spec.dialect == ClientDialect::CodexToml || spec.format == McpClientFormat::Toml {
        let Ok(servers) = extract_toml_mcp_servers(raw) else {
            return (false, Vec::new());
        };
        for (k, entry) in &servers {
            let url = extract_toml_entry_url(entry);
            if is_gateway_entry(k, &url, server_key, gateway_url) {
                configured = true;
                continue;
            }
            if enabled_keys.contains(&normalize_match_key(k)) && seen.insert(k.clone()) {
                reusable.push(k.clone());
            }
        }
        reusable.sort_unstable();
        return (configured, reusable);
    }

    if spec.dialect == ClientDialect::DshCordisYaml || spec.format == McpClientFormat::Yaml {
        let Ok(servers) = extract_dsh_mcp_servers(raw) else {
            return (false, Vec::new());
        };
        for (k, map) in &servers {
            let url = map
                .get("url")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("");
            if is_gateway_entry(k, url, server_key, gateway_url) {
                configured = true;
                continue;
            }
            if enabled_keys.contains(&normalize_match_key(k)) && seen.insert(k.clone()) {
                reusable.push(k.clone());
            }
        }
        reusable.sort_unstable();
        return (configured, reusable);
    }

    let Ok(val) = parse_ordered_jsonc(raw) else {
        return (false, Vec::new());
    };
    let Some(root) = val.as_object() else {
        return (false, Vec::new());
    };
    let Some(container) = lookup_ordered_container(root, spec.container_path) else {
        return (false, Vec::new());
    };
    for (k, entry_val) in container.entries() {
        let url = extract_ordered_entry_url(entry_val);
        if is_gateway_entry(k, &url, server_key, gateway_url) {
            configured = true;
            continue;
        }
        if enabled_keys.contains(&normalize_match_key(k)) && seen.insert(k.clone()) {
            reusable.push(k.clone());
        }
    }
    (configured, reusable)
}

/// 生成简洁标准的统一 diff 预览文本（用于配置接入前人工核对）。
pub fn unified_diff(old_label: &str, new_label: &str, before: &str, after: &str) -> String {
    if before == after {
        return String::new();
    }
    let old_lines: Vec<&str> = before.lines().collect();
    let new_lines: Vec<&str> = after.lines().collect();

    let mut prefix = 0_usize;
    while prefix < old_lines.len()
        && prefix < new_lines.len()
        && old_lines.get(prefix) == new_lines.get(prefix)
    {
        prefix += 1;
    }

    let mut suffix = 0_usize;
    while suffix + prefix < old_lines.len()
        && suffix + prefix < new_lines.len()
        && old_lines.get(old_lines.len() - 1 - suffix)
            == new_lines.get(new_lines.len() - 1 - suffix)
    {
        suffix += 1;
    }

    let old_start = prefix.saturating_sub(2);
    let old_end = (old_lines.len().saturating_sub(suffix) + 2).min(old_lines.len());
    let new_start = prefix.saturating_sub(2);
    let new_end = (new_lines.len().saturating_sub(suffix) + 2).min(new_lines.len());

    let mut out = format!(
        "--- {old_label}\n+++ {new_label}\n@@ -{},{} +{},{} @@\n",
        old_start + 1,
        old_end.saturating_sub(old_start),
        new_start + 1,
        new_end.saturating_sub(new_start)
    );

    for idx in old_start..prefix {
        if let Some(&line) = old_lines.get(idx) {
            out.push(' ');
            out.push_str(line);
            out.push('\n');
        }
    }
    let old_mid_end = old_lines.len().saturating_sub(suffix);
    for idx in prefix..old_mid_end {
        if let Some(&line) = old_lines.get(idx) {
            out.push('-');
            out.push_str(line);
            out.push('\n');
        }
    }
    let new_mid_end = new_lines.len().saturating_sub(suffix);
    for idx in prefix..new_mid_end {
        if let Some(&line) = new_lines.get(idx) {
            out.push('+');
            out.push_str(line);
            out.push('\n');
        }
    }
    for idx in old_mid_end..old_end {
        if let Some(&line) = old_lines.get(idx) {
            out.push(' ');
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}
