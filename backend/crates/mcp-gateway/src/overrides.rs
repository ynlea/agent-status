use core_types::mcp::{
    format_mcp_service_id, parse_mcp_service_id, McpOverrideScope, McpOverrideSource,
    McpToolOverride, MCP_META_TOOL_CALL_TOOL, MCP_META_TOOL_USE_PROJECT, MCP_SCOPE_GLOBAL,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};

use crate::naming::{estimate_tool_tokens, format_exposed_tool_name};
use crate::tokens::normalize_visibility_agent_id;
use crate::McpGatewayError;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedToolOverride {
    pub original_name: String,
    pub exposed_name: String,
    pub effective_name: String,
    pub alias_suffix: Option<String>,
    pub effective_description: Option<String>,
    pub override_source: McpOverrideSource,
    pub alias_source: McpOverrideSource,
    pub description_source: McpOverrideSource,
    pub estimated_tokens: usize,
    pub original_estimated_tokens: usize,
}

/// 校验工具别名后缀格式：`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`。
pub fn validate_alias_suffix(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty() || s.len() > 64 {
        return false;
    }
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    bytes.all(|c| c.is_ascii_alphanumeric() || c == b'.' || c == b'_' || c == b'-')
}

pub fn normalize_override_client_id(raw: &str) -> String {
    let s = raw.trim();
    if s.is_empty() {
        return String::new();
    }
    let lower = s.to_ascii_lowercase();
    if lower == "all" || lower == "unknown" || lower == "default" {
        return String::new();
    }
    normalize_visibility_agent_id(s)
}

fn override_matches_service(
    record_service_id: &str,
    target_service_id: &str,
    scope: &str,
    upstream_id: &str,
) -> bool {
    let rec = record_service_id.trim();
    if rec.is_empty() {
        return false;
    }
    if rec == target_service_id {
        return true;
    }
    // 兼容旧式全局无前缀 service_id（"<upstream>" 与 "global/<upstream>" 等价）
    scope == MCP_SCOPE_GLOBAL && rec == upstream_id
}

fn override_source_rank(src: McpOverrideSource) -> u8 {
    match src {
        McpOverrideSource::Client => 2,
        McpOverrideSource::Default => 1,
        McpOverrideSource::Upstream => 0,
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "覆写解析需要完整的服务、工具、客户端与字节预算上下文"
)]
pub fn resolve_tool_override(
    service_id: &str,
    scope: &str,
    upstream_id: &str,
    original_tool_name: &str,
    upstream_desc: Option<&str>,
    client_id: &str,
    budget: usize,
    overrides: &[McpToolOverride],
    schema: Option<&serde_json::Value>,
) -> ResolvedToolOverride {
    let (eff_scope, eff_upstream) = if scope.is_empty() {
        if let Some((sc, up)) = parse_mcp_service_id(service_id) {
            (sc, if upstream_id.is_empty() { up } else { upstream_id })
        } else {
            (MCP_SCOPE_GLOBAL, upstream_id)
        }
    } else {
        (scope, upstream_id)
    };
    let eff_service_id = if service_id.is_empty() {
        format_mcp_service_id(eff_scope, eff_upstream)
    } else {
        service_id.to_owned()
    };

    let norm_client = normalize_override_client_id(client_id);

    let mut default_rec: Option<&McpToolOverride> = None;
    let mut client_rec: Option<&McpToolOverride> = None;

    for rec in overrides {
        if rec.original_tool_name != original_tool_name {
            continue;
        }
        if !override_matches_service(&rec.service_id, &eff_service_id, eff_scope, eff_upstream) {
            continue;
        }
        match rec.scope_type {
            McpOverrideScope::Default => {
                if rec.scope_id.as_deref().unwrap_or("").trim().is_empty() {
                    default_rec = Some(rec);
                }
            }
            McpOverrideScope::Client => {
                if !norm_client.is_empty() {
                    let rec_client =
                        normalize_override_client_id(rec.scope_id.as_deref().unwrap_or(""));
                    if rec_client == norm_client {
                        client_rec = Some(rec);
                    }
                }
            }
        }
    }

    let mut alias_suffix: Option<String> = None;
    let mut alias_source = McpOverrideSource::Upstream;
    if let Some(rec) = default_rec {
        if let Some(a) = rec
            .alias_suffix
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            alias_suffix = Some(a.to_owned());
            alias_source = McpOverrideSource::Default;
        }
    }
    if let Some(rec) = client_rec {
        if let Some(a) = rec
            .alias_suffix
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            alias_suffix = Some(a.to_owned());
            alias_source = McpOverrideSource::Client;
        }
    }

    let upstream_desc_clean = upstream_desc.unwrap_or("").trim();
    let mut effective_desc = upstream_desc_clean.to_owned();
    let mut desc_source = McpOverrideSource::Upstream;
    if let Some(rec) = default_rec {
        if let Some(d) = rec
            .description
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            effective_desc = d.to_owned();
            desc_source = McpOverrideSource::Default;
        }
    }
    if let Some(rec) = client_rec {
        if let Some(d) = rec
            .description
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            effective_desc = d.to_owned();
            desc_source = McpOverrideSource::Client;
        }
    }

    let override_source = if override_source_rank(desc_source) > override_source_rank(alias_source)
    {
        desc_source
    } else {
        alias_source
    };

    let orig_exposed = format_exposed_tool_name(eff_upstream, original_tool_name, budget);
    let eff_suffix = alias_suffix.as_deref().unwrap_or(original_tool_name);
    let effective_name = format_exposed_tool_name(eff_upstream, eff_suffix, budget);

    let orig_tokens = estimate_tool_tokens(&orig_exposed, upstream_desc_clean, schema);
    let eff_tokens = estimate_tool_tokens(&effective_name, &effective_desc, schema);

    ResolvedToolOverride {
        original_name: original_tool_name.to_owned(),
        exposed_name: orig_exposed,
        effective_name,
        alias_suffix,
        effective_description: (!effective_desc.is_empty()).then_some(effective_desc),
        override_source,
        alias_source,
        description_source: desc_source,
        estimated_tokens: eff_tokens,
        original_estimated_tokens: orig_tokens,
    }
}

/// 校验同一上游服务在默认与各客户端作用域下是否存在别名或截断暴露名碰撞。
pub fn validate_tool_override_conflicts(
    service_id: &str,
    scope: &str,
    upstream_id: &str,
    catalog_tools: &[String],
    overrides: &[McpToolOverride],
    budget: usize,
) -> Result<(), McpGatewayError> {
    let (eff_scope, eff_upstream) = if scope.is_empty() {
        if let Some((sc, up)) = parse_mcp_service_id(service_id) {
            (sc, if upstream_id.is_empty() { up } else { upstream_id })
        } else {
            (MCP_SCOPE_GLOBAL, upstream_id)
        }
    } else {
        (scope, upstream_id)
    };
    let eff_service_id = if service_id.is_empty() {
        format_mcp_service_id(eff_scope, eff_upstream)
    } else {
        service_id.to_owned()
    };

    let mut tool_set: HashSet<String> =
        HashSet::with_capacity(catalog_tools.len() + overrides.len());
    for t in catalog_tools {
        if !t.trim().is_empty() {
            tool_set.insert(t.clone());
        }
    }
    let mut client_scopes: HashSet<String> = HashSet::with_capacity(4);
    client_scopes.insert(String::new());

    for rec in overrides {
        if !override_matches_service(&rec.service_id, &eff_service_id, eff_scope, eff_upstream) {
            continue;
        }
        if !rec.original_tool_name.trim().is_empty() {
            tool_set.insert(rec.original_tool_name.clone());
        }
        if let Some(alias) = rec.alias_suffix.as_deref() {
            if !alias.trim().is_empty() && !validate_alias_suffix(alias) {
                return Err(McpGatewayError::RouteNotFound(format!(
                    "invalid alias_suffix {alias:?} for tool {}",
                    rec.original_tool_name
                )));
            }
        }
        if rec.scope_type == McpOverrideScope::Client {
            let cid = normalize_override_client_id(rec.scope_id.as_deref().unwrap_or(""));
            if !cid.is_empty() {
                client_scopes.insert(cid);
            }
        }
    }

    let mut tools: Vec<String> = tool_set.into_iter().collect();
    tools.sort_unstable();

    for client_id in client_scopes {
        let mut seen: HashMap<String, String> = HashMap::with_capacity(tools.len());
        for orig in &tools {
            let resolved = resolve_tool_override(
                &eff_service_id,
                eff_scope,
                eff_upstream,
                orig,
                None,
                &client_id,
                budget,
                overrides,
                None,
            );
            if resolved.effective_name == MCP_META_TOOL_USE_PROJECT
                || resolved.effective_name == MCP_META_TOOL_CALL_TOOL
            {
                return Err(McpGatewayError::RouteNotFound(format!(
                    "tool {orig} collides with reserved meta tool {}",
                    resolved.effective_name
                )));
            }
            if let Some(prev) = seen.insert(resolved.effective_name.clone(), orig.clone()) {
                return Err(McpGatewayError::RouteNotFound(format!(
                    "exposed tool name collision `{}` between `{prev}` and `{orig}`",
                    resolved.effective_name
                )));
            }
        }
    }
    Ok(())
}
