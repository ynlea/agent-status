//! MCP 网关 10 张域表持久化、加密密钥库与入口令牌管理、配置同步信封、客户端导入提交与调用分析。

use std::collections::BTreeMap;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use chrono::{TimeZone, Utc};
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::mcp::{
    format_mcp_service_id, is_valid_mcp_slug, parse_mcp_service_id, McpActiveSession,
    McpAgentVisibilityBatchRequest, McpAgentVisibilityBatchResponse,
    McpAnalyticsGroup, McpAnalyticsQuery, McpAnalyticsResponse, McpCallStatus,
    McpCallStatusCounts, McpCallSummary, McpCallsListResponse, McpCallsQuery,
    McpClientImportResult, McpClientSetupStatus, McpConfigSnapshot, McpConfigSyncEnvelope,
    McpDeviceOverride, McpEntryToken, McpEntryTokenUpsertRequest, McpGatewayReportRequest,
    McpGatewaySettings, McpGatewayState, McpImportCommitRequest, McpMachineDetailResponse,
    McpMachineOverviewItem, McpMachineSummary, McpMachinesOverviewResponse, McpOverrideScope,
    McpProject, McpSecretMeta, McpToolOverride, McpTransport, McpUpstreamRuntime,
    McpUpstreamTemplate, with_agent_visibility, MCP_DEFAULT_LISTEN_HOST, MCP_DEFAULT_SERVER_KEY,
    MCP_SCOPE_GLOBAL,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{params, Connection, OptionalExtension};

use crate::crypto::{
    decrypt_secret, encrypt_secret, generate_mcp_entry_token, mask_secret, mcp_entry_token_aad,
    mcp_secret_aad, new_mcp_entry_token_id, sha256_hex, ENC_VERSION_V1,
};
use crate::devices::{load_machine_name_map, upsert_mcp_machine_summary_tx};
use crate::sqlite::{truncate_utf8_bytes, SqliteStore};
use crate::usage::clamp_tz_offset_min;
use crate::{McpStore, StoreError};

pub(crate) fn validate_mcp_secret_scope(raw: &str) -> Result<String, StoreError> {
    let sc = raw.trim();
    if sc.is_empty() || sc == MCP_SCOPE_GLOBAL {
        return Ok(String::from(MCP_SCOPE_GLOBAL));
    }
    if let Some(mid) = sc.strip_prefix("machine:") {
        let mid_clean = mid.trim();
        if mid_clean.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine secret scope requires machine_id",
            )));
        }
        return Ok(format!("machine:{mid_clean}"));
    }
    Err(StoreError::InvalidInput(String::from(
        "secret scope must be global or machine:<machine_id>",
    )))
}

pub(crate) fn validate_mcp_secret_name(raw: &str) -> Result<String, StoreError> {
    let name = raw.trim();
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return Err(StoreError::InvalidInput(format!(
            "invalid secret name {name:?}"
        )));
    }
    let Some(&first) = bytes.first() else {
        return Err(StoreError::InvalidInput(String::from("empty secret name")));
    };
    if !first.is_ascii_alphabetic() && first != b'_' {
        return Err(StoreError::InvalidInput(format!(
            "secret name {name:?} must start with letter or underscore"
        )));
    }
    if !bytes
        .iter()
        .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
    {
        return Err(StoreError::InvalidInput(format!(
            "secret name {name:?} contains invalid characters"
        )));
    }
    Ok(name.to_owned())
}

fn validate_alias_suffix(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    bytes
        .iter()
        .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

fn normalize_mcp_settings(mut s: McpGatewaySettings) -> Result<McpGatewaySettings, StoreError> {
    let key = s.default_server_key.trim().to_ascii_lowercase();
    if !key.is_empty() && !is_valid_mcp_slug(&key) {
        return Err(StoreError::InvalidInput(format!(
            "invalid default_server_key {key:?}"
        )));
    }
    s.default_server_key = if key.is_empty() {
        String::from(MCP_DEFAULT_SERVER_KEY)
    } else {
        key
    };
    if s.default_listen_port == 0 {
        s.default_listen_port = core_types::mcp::MCP_DEFAULT_LISTEN_PORT;
    }
    if s.tool_name_budget == 0 {
        s.tool_name_budget = core_types::mcp::MCP_DEFAULT_TOOL_NAME_BUDGET;
    }
    s.tool_name_budget = s.tool_name_budget.clamp(16, 64);
    if s.call_log_retention_days == 0 {
        s.call_log_retention_days = core_types::mcp::MCP_DEFAULT_CALL_LOG_RETENTION_DAYS;
    }
    s.call_log_retention_days = s.call_log_retention_days.clamp(1, 365);
    if s.drain_timeout_sec == 0 {
        s.drain_timeout_sec = core_types::mcp::MCP_DEFAULT_DRAIN_TIMEOUT_SEC;
    }
    Ok(s)
}

fn normalize_mcp_upstream(
    mut u: McpUpstreamTemplate,
    forced_scope: Option<&str>,
) -> Result<McpUpstreamTemplate, StoreError> {
    u.id = u.id.trim().to_ascii_lowercase();
    if !is_valid_mcp_slug(&u.id) {
        return Err(StoreError::InvalidInput(format!(
            "invalid mcp upstream id {:?}",
            u.id
        )));
    }
    let scope = match forced_scope {
        Some(sc) => sc.trim().to_ascii_lowercase(),
        None => u
            .scope
            .as_deref()
            .unwrap_or(MCP_SCOPE_GLOBAL)
            .trim()
            .to_ascii_lowercase(),
    };
    if !scope.is_empty() && scope != MCP_SCOPE_GLOBAL && !is_valid_mcp_slug(&scope) {
        return Err(StoreError::InvalidInput(format!(
            "invalid mcp scope {scope:?}"
        )));
    }
    u.scope = if scope.is_empty() { None } else { Some(scope) };
    match u.transport {
        McpTransport::Stdio => {
            if u.command
                .as_deref()
                .map_or(true, |c| c.trim().is_empty())
            {
                return Err(StoreError::InvalidInput(format!(
                    "stdio upstream {:?} requires command",
                    u.id
                )));
            }
        }
        McpTransport::StreamableHttp | McpTransport::Sse => {
            if u.url.as_deref().map_or(true, |x| x.trim().is_empty()) {
                return Err(StoreError::InvalidInput(format!(
                    "http/sse upstream {:?} requires url",
                    u.id
                )));
            }
        }
    }
    Ok(u)
}

fn normalize_mcp_project(mut p: McpProject) -> Result<McpProject, StoreError> {
    p.id = p.id.trim().to_ascii_lowercase();
    if !is_valid_mcp_slug(&p.id) {
        return Err(StoreError::InvalidInput(format!(
            "invalid mcp project id {:?}",
            p.id
        )));
    }
    p.name = p.name.trim().to_owned();
    if p.name.is_empty() {
        p.name = p.id.clone();
    }
    let mut norm_upstreams = Vec::with_capacity(p.upstreams.len());
    for u in p.upstreams {
        norm_upstreams.push(normalize_mcp_upstream(u, Some(&p.id))?);
    }
    p.upstreams = norm_upstreams;
    Ok(p)
}

fn normalize_mcp_device_override(mut ov: McpDeviceOverride) -> Result<McpDeviceOverride, StoreError> {
    ov.machine_id = ov.machine_id.trim().to_owned();
    if ov.machine_id.is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "machine_id is required",
        )));
    }
    if let Some(sk) = ov.server_key.as_deref() {
        let low = sk.trim().to_ascii_lowercase();
        if !low.is_empty() && !is_valid_mcp_slug(&low) {
            return Err(StoreError::InvalidInput(format!(
                "invalid server_key {low:?}"
            )));
        }
        ov.server_key = (!low.is_empty()).then_some(low);
    }
    let mut locals = Vec::with_capacity(ov.local_upstreams.len());
    for u in ov.local_upstreams {
        locals.push(normalize_mcp_upstream(u, Some(""))?);
    }
    ov.local_upstreams = locals;
    Ok(ov)
}

fn normalize_mcp_tool_override(mut o: McpToolOverride) -> Result<McpToolOverride, StoreError> {
    let Some((sc, uid)) = parse_mcp_service_id(&o.service_id) else {
        return Err(StoreError::InvalidInput(format!(
            "invalid service_id {:?}",
            o.service_id
        )));
    };
    let sc_low = sc.to_ascii_lowercase();
    let uid_low = uid.to_ascii_lowercase();
    if (sc_low != MCP_SCOPE_GLOBAL && !is_valid_mcp_slug(&sc_low)) || !is_valid_mcp_slug(&uid_low) {
        return Err(StoreError::InvalidInput(format!(
            "invalid service_id {:?}",
            o.service_id
        )));
    }
    o.service_id = format_mcp_service_id(&sc_low, &uid_low);
    o.original_tool_name = o.original_tool_name.trim().to_owned();
    if o.original_tool_name.is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "original_tool_name is required",
        )));
    }
    let scope_id = o
        .scope_id
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    match o.scope_type {
        McpOverrideScope::Default => {
            if !scope_id.is_empty() {
                return Err(StoreError::InvalidInput(String::from(
                    "scope_id must be empty when scope_type is default",
                )));
            }
            o.scope_id = None;
        }
        McpOverrideScope::Client => {
            if scope_id.is_empty() || !is_valid_mcp_slug(&scope_id) {
                return Err(StoreError::InvalidInput(String::from(
                    "scope_id must be a valid client slug when scope_type is client",
                )));
            }
            o.scope_id = Some(scope_id);
        }
    }
    o.alias_suffix = o
        .alias_suffix
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    o.description = o
        .description
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    if let Some(ref alias) = o.alias_suffix {
        if !validate_alias_suffix(alias) {
            return Err(StoreError::InvalidInput(format!(
                "invalid alias_suffix {alias:?}"
            )));
        }
    }
    if o.alias_suffix.is_none() && o.description.is_none() {
        return Err(StoreError::InvalidInput(String::from(
            "alias_suffix or description must be non-empty",
        )));
    }
    Ok(o)
}

fn read_mcp_settings_conn(
    conn: &Connection,
) -> Result<(i64, McpGatewaySettings, TimestampMs), StoreError> {
    let row: Option<(i64, String, i64)> = conn
        .query_row(
            "SELECT config_version, settings_json, updated_at_ms FROM mcp_settings WHERE id = 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    match row {
        Some((ver, raw, upd)) => {
            let mut settings = serde_json::from_str::<McpGatewaySettings>(&raw).unwrap_or_default();
            if settings.updated_at_ms.is_none() && upd > 0 {
                settings.updated_at_ms = Some(upd);
            }
            Ok((ver.max(1), settings, upd))
        }
        None => Ok((1, McpGatewaySettings::default(), 0)),
    }
}

fn bump_mcp_version_conn(conn: &Connection, now_ms: TimestampMs) -> Result<i64, StoreError> {
    conn.execute(
        "UPDATE mcp_settings SET config_version = config_version + 1, updated_at_ms = ?1 WHERE id = 1",
        params![now_ms],
    )?;
    let ver: i64 = conn.query_row(
        "SELECT config_version FROM mcp_settings WHERE id = 1",
        [],
        |r| r.get(0),
    )?;
    Ok(ver)
}

fn read_mcp_upstreams_by_scope(
    conn: &Connection,
    scope: &str,
) -> Result<Vec<McpUpstreamTemplate>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT def_json, updated_at_ms FROM mcp_upstreams WHERE scope = ?1 ORDER BY upstream_id ASC",
    )?;
    let rows = stmt.query_map(params![scope], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
    })?;
    let mut out = Vec::new();
    for item in rows {
        let (raw, upd) = item?;
        if let Ok(mut u) = serde_json::from_str::<McpUpstreamTemplate>(&raw) {
            if u.updated_at_ms.is_none() && upd > 0 {
                u.updated_at_ms = Some(upd);
            }
            out.push(u);
        }
    }
    Ok(out)
}

fn read_all_mcp_projects(conn: &Connection) -> Result<Vec<McpProject>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT project_id, project_json, updated_at_ms FROM mcp_projects ORDER BY project_id ASC",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
        ))
    })?;
    let mut projects = Vec::new();
    for item in rows {
        let (pid, raw, upd) = item?;
        if let Ok(mut p) = serde_json::from_str::<McpProject>(&raw) {
            p.id = pid.clone();
            if p.updated_at_ms.is_none() && upd > 0 {
                p.updated_at_ms = Some(upd);
            }
            p.upstreams = read_mcp_upstreams_by_scope(conn, &pid)?;
            projects.push(p);
        }
    }
    Ok(projects)
}

pub(crate) fn read_mcp_device_override_conn(
    conn: &Connection,
    machine_id: &str,
) -> Result<(McpDeviceOverride, bool), StoreError> {
    let row: Option<(String, i64)> = conn
        .query_row(
            "SELECT override_json, updated_at_ms FROM mcp_device_overrides WHERE machine_id = ?1",
            params![machine_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    match row {
        Some((raw, upd)) => {
            let mut ov = serde_json::from_str::<McpDeviceOverride>(&raw).unwrap_or_default();
            ov.machine_id = machine_id.to_owned();
            if ov.updated_at_ms.is_none() && upd > 0 {
                ov.updated_at_ms = Some(upd);
            }
            Ok((ov, true))
        }
        None => Ok((
            McpDeviceOverride {
                machine_id: machine_id.to_owned(),
                ..McpDeviceOverride::default()
            },
            false,
        )),
    }
}

fn read_all_mcp_device_overrides(conn: &Connection) -> Result<Vec<McpDeviceOverride>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT machine_id, override_json, updated_at_ms FROM mcp_device_overrides ORDER BY machine_id ASC",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
        ))
    })?;
    let mut out = Vec::new();
    for item in rows {
        let (mid, raw, upd) = item?;
        if let Ok(mut ov) = serde_json::from_str::<McpDeviceOverride>(&raw) {
            ov.machine_id = mid;
            if ov.updated_at_ms.is_none() && upd > 0 {
                ov.updated_at_ms = Some(upd);
            }
            out.push(ov);
        }
    }
    Ok(out)
}

fn read_mcp_secrets_meta(
    conn: &Connection,
    scope_filter: Option<&str>,
) -> Result<Vec<McpSecretMeta>, StoreError> {
    let mut out = Vec::new();
    let mapper = |row: &rusqlite::Row<'_>| -> rusqlite::Result<McpSecretMeta> {
        let desc: String = row.get(2)?;
        Ok(McpSecretMeta {
            scope: row.get(0)?,
            name: row.get(1)?,
            description: (!desc.is_empty()).then_some(desc),
            masked_hint: row.get(3)?,
            has_value: true,
            updated_at_ms: row.get(4)?,
        })
    };
    if let Some(sc) = scope_filter {
        let mut stmt = conn.prepare(
            "SELECT scope, name, description, masked_hint, updated_at_ms
             FROM mcp_secrets WHERE scope = ?1 ORDER BY name ASC",
        )?;
        for item in stmt.query_map(params![sc], mapper)? {
            out.push(item?);
        }
    } else {
        let mut stmt = conn.prepare(
            "SELECT scope, name, description, masked_hint, updated_at_ms
             FROM mcp_secrets ORDER BY scope ASC, name ASC",
        )?;
        for item in stmt.query_map([], mapper)? {
            out.push(item?);
        }
    }
    Ok(out)
}

fn read_mcp_entry_tokens_masked(conn: &Connection) -> Result<Vec<McpEntryToken>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT id, name, token_suffix, agent, client_kind, color, machine_id, is_default,
                created_at_ms, updated_at_ms
         FROM mcp_entry_tokens
         ORDER BY is_default DESC, created_at_ms ASC, id ASC",
    )?;
    let rows = stmt.query_map([], |row| {
        let agent: String = row.get(3)?;
        let client_kind: String = row.get(4)?;
        let color: String = row.get(5)?;
        let machine_id: String = row.get(6)?;
        let is_default: i64 = row.get(7)?;
        Ok(McpEntryToken {
            id: row.get(0)?,
            name: row.get(1)?,
            token_suffix: row.get(2)?,
            token: None,
            agent: (!agent.is_empty()).then_some(agent),
            client_kind: (!client_kind.is_empty()).then_some(client_kind),
            color: (!color.is_empty()).then_some(color),
            machine_id: (!machine_id.is_empty()).then_some(machine_id),
            is_default: is_default != 0,
            created_at_ms: row.get(8)?,
            updated_at_ms: row.get(9)?,
        })
    })?;
    let mut out = Vec::new();
    for item in rows {
        out.push(item?);
    }
    Ok(out)
}

fn parse_override_scope(raw: &str) -> McpOverrideScope {
    match raw.trim().to_ascii_lowercase().as_str() {
        "client" => McpOverrideScope::Client,
        _ => McpOverrideScope::Default,
    }
}

fn override_scope_str(scope: McpOverrideScope) -> &'static str {
    match scope {
        McpOverrideScope::Default => "default",
        McpOverrideScope::Client => "client",
    }
}

fn read_mcp_tool_overrides(
    conn: &Connection,
    service_id: Option<&str>,
) -> Result<Vec<McpToolOverride>, StoreError> {
    let mut out = Vec::new();
    let mapper = |row: &rusqlite::Row<'_>| -> rusqlite::Result<McpToolOverride> {
        let st: String = row.get(2)?;
        let sid: String = row.get(3)?;
        let alias: String = row.get(4)?;
        let desc: String = row.get(5)?;
        Ok(McpToolOverride {
            service_id: row.get(0)?,
            original_tool_name: row.get(1)?,
            scope_type: parse_override_scope(&st),
            scope_id: (!sid.is_empty()).then_some(sid),
            alias_suffix: (!alias.is_empty()).then_some(alias),
            description: (!desc.is_empty()).then_some(desc),
            updated_at_ms: row.get(6)?,
        })
    };
    if let Some(svc) = service_id.map(str::trim).filter(|s| !s.is_empty()) {
        let mut stmt = conn.prepare(
            "SELECT service_id, original_tool_name, scope_type, scope_id, alias_suffix, description, updated_at_ms
             FROM mcp_tool_overrides WHERE service_id = ?1
             ORDER BY original_tool_name ASC, scope_type ASC, scope_id ASC",
        )?;
        for item in stmt.query_map(params![svc], mapper)? {
            out.push(item?);
        }
    } else {
        let mut stmt = conn.prepare(
            "SELECT service_id, original_tool_name, scope_type, scope_id, alias_suffix, description, updated_at_ms
             FROM mcp_tool_overrides
             ORDER BY service_id ASC, original_tool_name ASC, scope_type ASC, scope_id ASC",
        )?;
        for item in stmt.query_map([], mapper)? {
            out.push(item?);
        }
    }
    Ok(out)
}

pub fn compute_mcp_config_hash(env: &McpConfigSyncEnvelope) -> Result<String, StoreError> {
    let mut canon = env.clone();
    canon.config_hash.clear();
    canon.generated_at_ms = 0;
    let bytes = serde_json::to_vec(&canon)?;
    Ok(sha256_hex(&bytes))
}

fn call_status_str(st: McpCallStatus) -> &'static str {
    match st {
        McpCallStatus::Ok => "ok",
        McpCallStatus::ToolError => "tool_error",
        McpCallStatus::Failed => "failed",
        McpCallStatus::Blocked => "blocked",
        McpCallStatus::Cancelled => "cancelled",
    }
}

fn parse_call_status(raw: &str) -> McpCallStatus {
    match raw.trim().to_ascii_lowercase().as_str() {
        "tool_error" => McpCallStatus::ToolError,
        "failed" => McpCallStatus::Failed,
        "blocked" => McpCallStatus::Blocked,
        "cancelled" => McpCallStatus::Cancelled,
        _ => McpCallStatus::Ok,
    }
}

fn default_mcp_machine_summary(
    settings: &McpGatewaySettings,
    ov: &McpDeviceOverride,
) -> McpMachineSummary {
    let enabled = ov.enabled.unwrap_or(settings.default_enabled);
    let host = ov
        .listen_host
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(MCP_DEFAULT_LISTEN_HOST);
    let port = ov
        .listen_port
        .filter(|&p| p > 0)
        .unwrap_or(settings.default_listen_port);
    let server_key = ov
        .server_key
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(&settings.default_server_key);
    let addr = if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    };
    McpMachineSummary {
        enabled,
        state: if enabled {
            McpGatewayState::Running
        } else {
            McpGatewayState::Disabled
        },
        listen_addr: Some(addr.clone()),
        endpoint_url: Some(format!("http://{addr}/mcp")),
        server_key: Some(server_key.to_owned()),
        ..McpMachineSummary::default()
    }
}

fn encode_mcp_calls_cursor(occurred_at_ms: TimestampMs, call_id: &str) -> String {
    URL_SAFE_NO_PAD.encode(format!("{occurred_at_ms}\n{call_id}").as_bytes())
}

fn decode_mcp_calls_cursor(raw: &str) -> Result<(TimestampMs, String), StoreError> {
    let decoded = URL_SAFE_NO_PAD
        .decode(raw.trim())
        .map_err(|_| StoreError::InvalidInput(String::from("invalid mcp calls cursor")))?;
    let text = String::from_utf8(decoded)
        .map_err(|_| StoreError::InvalidInput(String::from("invalid mcp calls cursor")))?;
    let (ts_s, id_s) = text
        .split_once('\n')
        .ok_or_else(|| StoreError::InvalidInput(String::from("invalid mcp calls cursor")))?;
    let ts_ms = ts_s
        .trim()
        .parse::<i64>()
        .map_err(|_| StoreError::InvalidInput(String::from("invalid mcp calls cursor")))?;
    let cid = id_s.trim();
    if ts_ms <= 0 || cid.is_empty() {
        return Err(StoreError::InvalidInput(String::from(
            "invalid mcp calls cursor",
        )));
    }
    Ok((ts_ms, cid.to_owned()))
}

fn build_mcp_calls_where(
    q: &McpCallsQuery,
    include_status: bool,
) -> (String, Vec<rusqlite::types::Value>) {
    let mut parts: Vec<&str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if let Some(from_ms) = q.from_ms.filter(|&v| v > 0) {
        parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(from_ms));
    }
    if let Some(to_ms) = q.to_ms.filter(|&v| v > 0) {
        parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(to_ms));
    }
    if let Some(mid) = q
        .machine_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        parts.push("machine_id = ?");
        args.push(rusqlite::types::Value::Text(mid.to_owned()));
    }
    let ag_sid = q
        .agent_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let sid = q
        .session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(asid) = ag_sid {
        parts.push("agent_session_id = ?");
        args.push(rusqlite::types::Value::Text(asid.to_owned()));
        if let Some(s) = sid {
            parts.push("session_id = ?");
            args.push(rusqlite::types::Value::Text(s.to_owned()));
        }
    } else if let Some(s) = sid {
        parts.push("(session_id = ? OR agent_session_id = ?)");
        args.push(rusqlite::types::Value::Text(s.to_owned()));
        args.push(rusqlite::types::Value::Text(s.to_owned()));
    }
    if let Some(cl) = q
        .client
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
    {
        parts.push("(LOWER(client_kind) = ? OR LOWER(client_name) = ?)");
        args.push(rusqlite::types::Value::Text(cl.clone()));
        args.push(rusqlite::types::Value::Text(cl));
    }
    if let Some(pid) = q
        .project_id
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
    {
        parts.push("LOWER(project_id) = ?");
        args.push(rusqlite::types::Value::Text(pid));
    }
    if let Some(uid) = q
        .upstream_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        parts.push("(upstream_id = ? OR service_id = ?)");
        args.push(rusqlite::types::Value::Text(uid.to_owned()));
        args.push(rusqlite::types::Value::Text(uid.to_owned()));
    }
    if let Some(tool) = q.tool.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        parts.push("(tool_name = ? OR original_tool_name = ?)");
        args.push(rusqlite::types::Value::Text(tool.to_owned()));
        args.push(rusqlite::types::Value::Text(tool.to_owned()));
    }
    if include_status {
        if let Some(st) = q.status {
            parts.push("status = ?");
            args.push(rusqlite::types::Value::Text(call_status_str(st).to_owned()));
        }
    }
    if let Some(kw) = q
        .keyword
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
    {
        let pat = format!("%{kw}%");
        parts.push(
            "(LOWER(tool_name) LIKE ? OR LOWER(original_tool_name) LIKE ?
              OR LOWER(upstream_id) LIKE ? OR LOWER(service_id) LIKE ?
              OR LOWER(client_name) LIKE ? OR LOWER(client_kind) LIKE ?
              OR LOWER(project_id) LIKE ? OR LOWER(machine_name) LIKE ?
              OR LOWER(error_summary) LIKE ? OR LOWER(session_id) LIKE ?
              OR LOWER(agent_session_id) LIKE ?)",
        );
        for _ in 0..11 {
            args.push(rusqlite::types::Value::Text(pat.clone()));
        }
    }
    if parts.is_empty() {
        (String::new(), args)
    } else {
        (format!(" WHERE {}", parts.join(" AND ")), args)
    }
}

fn scan_mcp_call_summary(row: &rusqlite::Row<'_>) -> rusqlite::Result<McpCallSummary> {
    let mname: String = row.get(2)?;
    let sid: String = row.get(3)?;
    let asid: String = row.get(4)?;
    let cname: String = row.get(5)?;
    let ckind: String = row.get(6)?;
    let tname: String = row.get(7)?;
    let pid: String = row.get(8)?;
    let orig_tool: String = row.get(12)?;
    let st_str: String = row.get(13)?;
    let err_sum: String = row.get(15)?;
    let has_det: i64 = row.get(16)?;
    Ok(McpCallSummary {
        call_id: row.get(0)?,
        machine_id: row.get(1)?,
        machine_name: (!mname.is_empty()).then_some(mname),
        session_id: (!sid.is_empty()).then_some(sid),
        agent_session_id: (!asid.is_empty()).then_some(asid),
        client_name: (!cname.is_empty()).then_some(cname),
        client_kind: (!ckind.is_empty()).then_some(ckind),
        token_name: (!tname.is_empty()).then_some(tname),
        project_id: (!pid.is_empty()).then_some(pid),
        upstream_id: row.get(9)?,
        service_id: row.get(10)?,
        tool_name: row.get(11)?,
        original_tool_name: (!orig_tool.is_empty()).then_some(orig_tool),
        status: parse_call_status(&st_str),
        duration_ms: row.get(14)?,
        error_summary: (!err_sum.is_empty()).then_some(err_sum),
        has_detail: has_det != 0,
        request_bytes: row.get(17)?,
        response_bytes: row.get(18)?,
        occurred_at_ms: row.get(19)?,
    })
}

impl McpStore for SqliteStore {
    fn set_secret_master_key(&self, ikm: &str) -> Result<(), StoreError> {
        self.set_master_key_inner(ikm)
    }

    fn get_mcp_config_snapshot(&self) -> Result<McpConfigSnapshot, StoreError> {
        let conn = self.borrow_reader()?;
        let (version, settings, updated_at_ms) = read_mcp_settings_conn(&conn)?;
        let upstreams = read_mcp_upstreams_by_scope(&conn, MCP_SCOPE_GLOBAL)?;
        let projects = read_all_mcp_projects(&conn)?;
        let device_overrides = read_all_mcp_device_overrides(&conn)?;
        let entry_tokens = read_mcp_entry_tokens_masked(&conn)?;
        let tool_overrides = read_mcp_tool_overrides(&conn, None)?;
        let secrets = read_mcp_secrets_meta(&conn, None)?;
        Ok(McpConfigSnapshot {
            version,
            settings,
            upstreams,
            projects,
            device_overrides,
            entry_tokens,
            tool_overrides,
            secrets,
            updated_at_ms,
        })
    }

    fn get_mcp_config_version(&self) -> Result<i64, StoreError> {
        let conn = self.borrow_reader()?;
        let (ver, _, _) = read_mcp_settings_conn(&conn)?;
        Ok(ver)
    }

    fn update_mcp_settings(
        &self,
        settings: &McpGatewaySettings,
    ) -> Result<(McpGatewaySettings, i64), StoreError> {
        let mut norm = normalize_mcp_settings(settings.clone())?;
        let now_ms = now_timestamp_ms();
        norm.updated_at_ms = Some(now_ms);
        let raw = serde_json::to_string(&norm)?;
        let ver = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_settings(id, config_version, settings_json, updated_at_ms)
                 VALUES(1, 1, ?1, ?2)
                 ON CONFLICT(id) DO UPDATE SET
                   config_version = mcp_settings.config_version + 1,
                   settings_json = excluded.settings_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![raw, now_ms],
            )?;
            let v: i64 = tx.query_row(
                "SELECT config_version FROM mcp_settings WHERE id = 1",
                [],
                |r| r.get(0),
            )?;
            Ok(v)
        })?;
        Ok((norm, ver))
    }

    fn upsert_mcp_upstream(
        &self,
        upstream: &McpUpstreamTemplate,
    ) -> Result<(McpUpstreamTemplate, i64), StoreError> {
        let mut norm = normalize_mcp_upstream(upstream.clone(), None)?;
        let scope = norm
            .scope
            .clone()
            .unwrap_or_else(|| String::from(MCP_SCOPE_GLOBAL));
        norm.scope = Some(scope.clone());
        let now_ms = now_timestamp_ms();
        norm.updated_at_ms = Some(now_ms);
        let raw = serde_json::to_string(&norm)?;

        let ver = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at_ms)
                 VALUES(?1, ?2, ?3, ?4)
                 ON CONFLICT(scope, upstream_id) DO UPDATE SET
                   def_json = excluded.def_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![scope, norm.id, raw, now_ms],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })?;
        Ok((norm, ver))
    }

    fn delete_mcp_upstream(&self, scope: &str, upstream_id: &str) -> Result<i64, StoreError> {
        let sc = if scope.trim().is_empty() {
            String::from(MCP_SCOPE_GLOBAL)
        } else {
            scope.trim().to_ascii_lowercase()
        };
        let uid = upstream_id.trim().to_ascii_lowercase();
        if uid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "upstream_id is required",
            )));
        }
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "DELETE FROM mcp_upstreams WHERE scope = ?1 AND upstream_id = ?2",
                params![sc, uid],
            )?;
            if n == 0 {
                return Err(StoreError::McpNotFound(format!("upstream {sc}/{uid}")));
            }
            let svc_id = format_mcp_service_id(&sc, &uid);
            tx.execute(
                "DELETE FROM mcp_tool_overrides WHERE service_id = ?1",
                params![svc_id],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })
    }

    fn upsert_mcp_project(&self, project: &McpProject) -> Result<(McpProject, i64), StoreError> {
        let mut norm = normalize_mcp_project(project.clone())?;
        let now_ms = now_timestamp_ms();
        norm.updated_at_ms = Some(now_ms);

        let mut meta_only = norm.clone();
        meta_only.upstreams.clear();
        let meta_json = serde_json::to_string(&meta_only)?;

        let (saved, ver) = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_projects(project_id, project_json, updated_at_ms)
                 VALUES(?1, ?2, ?3)
                 ON CONFLICT(project_id) DO UPDATE SET
                   project_json = excluded.project_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![norm.id, meta_json, now_ms],
            )?;

            if !norm.upstreams.is_empty() {
                let mut keep = HashSet::with_capacity(norm.upstreams.len());
                for u in &mut norm.upstreams {
                    u.scope = Some(norm.id.clone());
                    u.updated_at_ms = Some(now_ms);
                    keep.insert(u.id.clone());
                    let ujson = serde_json::to_string(u)?;
                    tx.execute(
                        "INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at_ms)
                         VALUES(?1, ?2, ?3, ?4)
                         ON CONFLICT(scope, upstream_id) DO UPDATE SET
                           def_json = excluded.def_json,
                           updated_at_ms = excluded.updated_at_ms",
                        params![norm.id, u.id, ujson, now_ms],
                    )?;
                }
                let mut stmt =
                    tx.prepare("SELECT upstream_id FROM mcp_upstreams WHERE scope = ?1")?;
                let existing: Vec<String> = stmt
                    .query_map(params![norm.id], |r| r.get(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                drop(stmt);
                for uid in existing {
                    if !keep.contains(&uid) {
                        tx.execute(
                            "DELETE FROM mcp_upstreams WHERE scope = ?1 AND upstream_id = ?2",
                            params![norm.id, uid],
                        )?;
                        tx.execute(
                            "DELETE FROM mcp_tool_overrides WHERE service_id = ?1",
                            params![format_mcp_service_id(&norm.id, &uid)],
                        )?;
                    }
                }
            }

            norm.upstreams = read_mcp_upstreams_by_scope(tx, &norm.id)?;
            let ver = bump_mcp_version_conn(tx, now_ms)?;
            Ok((norm, ver))
        })?;
        Ok((saved, ver))
    }

    fn delete_mcp_project(&self, project_id: &str) -> Result<i64, StoreError> {
        let pid = project_id.trim().to_ascii_lowercase();
        if pid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "project_id is required",
            )));
        }
        let now_ms = now_timestamp_ms();
        let prefix = format!("{pid}/");
        self.with_immediate_tx(|tx| {
            let n = tx.execute("DELETE FROM mcp_projects WHERE project_id = ?1", params![pid])?;
            if n == 0 {
                return Err(StoreError::McpNotFound(format!("project {pid}")));
            }
            tx.execute("DELETE FROM mcp_upstreams WHERE scope = ?1", params![pid])?;
            tx.execute(
                "DELETE FROM mcp_tool_overrides WHERE substr(service_id, 1, ?1) = ?2",
                params![prefix.len() as i64, prefix],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })
    }

    fn get_mcp_device_override(&self, machine_id: &str) -> Result<McpDeviceOverride, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let conn = self.borrow_reader()?;
        let (ov, _) = read_mcp_device_override_conn(&conn, mid)?;
        Ok(ov)
    }

    fn upsert_mcp_device_override(
        &self,
        ov: &McpDeviceOverride,
    ) -> Result<(McpDeviceOverride, i64), StoreError> {
        let mut norm = normalize_mcp_device_override(ov.clone())?;
        let now_ms = now_timestamp_ms();
        norm.updated_at_ms = Some(now_ms);
        let raw = serde_json::to_string(&norm)?;
        let ver = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_device_overrides(machine_id, override_json, updated_at_ms)
                 VALUES(?1, ?2, ?3)
                 ON CONFLICT(machine_id) DO UPDATE SET
                   override_json = excluded.override_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![norm.machine_id, raw, now_ms],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })?;
        Ok((norm, ver))
    }

    fn batch_update_mcp_agent_visibility(
        &self,
        req: &McpAgentVisibilityBatchRequest,
    ) -> Result<McpAgentVisibilityBatchResponse, StoreError> {
        let client_id = req.client_id.trim().to_ascii_lowercase();
        if client_id.is_empty() || client_id == "unknown" {
            return Err(StoreError::InvalidInput(String::from(
                "client_id is required",
            )));
        }
        if req.items.is_empty() || req.items.len() > 500 {
            return Err(StoreError::InvalidInput(String::from(
                "items length must be in 1..=500",
            )));
        }
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let mut updated_upstreams = Vec::new();
            let mut updated_overrides = Vec::new();
            let mut local_by_machine: HashMap<String, Vec<(String, bool)>> = HashMap::new();
            let mut local_order = Vec::new();
            let mut agent_ov_by_machine: HashMap<String, Vec<(String, Option<bool>)>> =
                HashMap::new();
            let mut agent_ov_order = Vec::new();
            let mut clear_all_agent_ov_keys: Vec<String> = Vec::new();

            for item in &req.items {
                let uid = item.upstream_id.trim().to_ascii_lowercase();
                if uid.is_empty() {
                    continue;
                }
                let sc = item
                    .scope
                    .as_deref()
                    .unwrap_or(MCP_SCOPE_GLOBAL)
                    .trim()
                    .to_ascii_lowercase();
                let target_mid = item
                    .machine_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty() && *s != "*");
                if sc == "device_local" {
                    if let Some(mid) = target_mid {
                        if !local_by_machine.contains_key(mid) {
                            local_order.push(mid.to_owned());
                        }
                        local_by_machine
                            .entry(mid.to_owned())
                            .or_default()
                            .push((uid, item.enabled));
                    }
                    continue;
                }
                let eff_scope = if sc.is_empty() {
                    MCP_SCOPE_GLOBAL
                } else {
                    sc.as_str()
                };
                if let Some(mid) = target_mid {
                    // 单机作用域：写入或清除该设备的代理可见性覆写，不修改全局基线。
                    let sid = format_mcp_service_id(eff_scope, &uid);
                    let next_val = if item.clear_device_override {
                        None
                    } else {
                        Some(item.enabled)
                    };
                    if !agent_ov_by_machine.contains_key(mid) {
                        agent_ov_order.push(mid.to_owned());
                    }
                    agent_ov_by_machine
                        .entry(mid.to_owned())
                        .or_default()
                        .push((sid, next_val));
                    continue;
                }
                let existing: Option<String> = tx
                    .query_row(
                        "SELECT def_json FROM mcp_upstreams WHERE scope = ?1 AND upstream_id = ?2",
                        params![eff_scope, uid],
                        |r| r.get(0),
                    )
                    .optional()?;
                let Some(raw) = existing else {
                    continue;
                };
                let mut cur: McpUpstreamTemplate = serde_json::from_str(&raw)?;
                cur.agents = with_agent_visibility(&cur.agents, &client_id, item.enabled);
                cur.updated_at_ms = Some(now_ms);
                let encoded = serde_json::to_string(&cur)?;
                tx.execute(
                    "UPDATE mcp_upstreams SET def_json = ?1, updated_at_ms = ?2
                     WHERE scope = ?3 AND upstream_id = ?4",
                    params![encoded, now_ms, eff_scope, uid],
                )?;
                updated_upstreams.push(cur);
                if item.clear_device_override {
                    clear_all_agent_ov_keys.push(format_mcp_service_id(eff_scope, &uid));
                }
            }

            let mut modified_overrides: HashMap<String, McpDeviceOverride> = HashMap::new();
            let mut modified_order: Vec<String> = Vec::new();
            fn mark_modified(
                modified_overrides: &mut HashMap<String, McpDeviceOverride>,
                modified_order: &mut Vec<String>,
                mid: String,
                ov: McpDeviceOverride,
            ) {
                if !modified_overrides.contains_key(&mid) {
                    modified_order.push(mid.clone());
                }
                modified_overrides.insert(mid, ov);
            }

            for mid in local_order {
                let (mut ov, exists) = read_mcp_device_override_conn(tx, &mid)?;
                if !exists {
                    continue;
                }
                let mut targets = HashMap::new();
                if let Some(items) = local_by_machine.get(&mid) {
                    for (uid, en) in items {
                        targets.insert(uid.as_str(), *en);
                    }
                }
                let mut touched = false;
                for u in &mut ov.local_upstreams {
                    let uid = u.id.trim().to_ascii_lowercase();
                    if let Some(&en) = targets.get(uid.as_str()) {
                        u.agents = with_agent_visibility(&u.agents, &client_id, en);
                        u.updated_at_ms = Some(now_ms);
                        touched = true;
                    }
                }
                if touched {
                    mark_modified(&mut modified_overrides, &mut modified_order, mid, ov);
                }
            }

            for mid in agent_ov_order {
                let mut ov = match modified_overrides.remove(&mid) {
                    Some(existing) => existing,
                    None => {
                        let (loaded, _) = read_mcp_device_override_conn(tx, &mid)?;
                        loaded
                    }
                };
                if ov.machine_id.trim().is_empty() {
                    ov.machine_id = mid.clone();
                }
                let mut touched = false;
                if let Some(items) = agent_ov_by_machine.get(&mid) {
                    for (sid, next_val) in items {
                        match next_val {
                            Some(en) => {
                                let entry = ov.upstream_overrides.entry(sid.clone()).or_default();
                                if entry.agent_overrides.get(&client_id) != Some(en) {
                                    entry.agent_overrides.insert(client_id.clone(), *en);
                                    touched = true;
                                }
                            }
                            None => {
                                let mut remove_entry = false;
                                if let Some(entry) = ov.upstream_overrides.get_mut(sid) {
                                    if entry.agent_overrides.remove(&client_id).is_some() {
                                        touched = true;
                                    }
                                    remove_entry = entry.is_empty();
                                }
                                if remove_entry {
                                    ov.upstream_overrides.remove(sid);
                                }
                            }
                        }
                    }
                }
                if touched {
                    mark_modified(&mut modified_overrides, &mut modified_order, mid, ov);
                }
            }

            if !clear_all_agent_ov_keys.is_empty() {
                let mut stmt = tx.prepare(
                    "SELECT machine_id, override_json FROM mcp_device_overrides",
                )?;
                let rows = stmt
                    .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
                    .collect::<Result<Vec<_>, _>>()?;
                drop(stmt);
                for (mid, raw_ov) in rows {
                    let mut ov = match modified_overrides.remove(&mid) {
                        Some(existing) => existing,
                        None => serde_json::from_str(&raw_ov)?,
                    };
                    let mut touched = false;
                    for sid in &clear_all_agent_ov_keys {
                        let mut remove_entry = false;
                        if let Some(entry) = ov.upstream_overrides.get_mut(sid) {
                            if entry.agent_overrides.remove(&client_id).is_some() {
                                touched = true;
                            }
                            remove_entry = entry.is_empty();
                        }
                        if remove_entry {
                            ov.upstream_overrides.remove(sid);
                        }
                    }
                    if touched {
                        mark_modified(&mut modified_overrides, &mut modified_order, mid, ov);
                    }
                }
            }

            for mid in modified_order {
                let Some(mut ov) = modified_overrides.remove(&mid) else {
                    continue;
                };
                ov.updated_at_ms = Some(now_ms);
                let encoded = serde_json::to_string(&ov)?;
                tx.execute(
                    "INSERT INTO mcp_device_overrides(machine_id, override_json, updated_at_ms)
                     VALUES(?1, ?2, ?3)
                     ON CONFLICT(machine_id) DO UPDATE SET
                       override_json = excluded.override_json,
                       updated_at_ms = excluded.updated_at_ms",
                    params![ov.machine_id, encoded, now_ms],
                )?;
                updated_overrides.push(ov);
            }

            let version = if !updated_upstreams.is_empty() || !updated_overrides.is_empty() {
                bump_mcp_version_conn(tx, now_ms)?
            } else {
                let (v, _, _) = read_mcp_settings_conn(tx)?;
                v
            };

            Ok(McpAgentVisibilityBatchResponse {
                ok: true,
                version,
                updated_upstreams,
                updated_overrides,
            })
        })
    }

    fn list_mcp_secrets(&self, scope: Option<&str>) -> Result<Vec<McpSecretMeta>, StoreError> {
        let sc = match scope.map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => Some(validate_mcp_secret_scope(raw)?),
            None => None,
        };
        let conn = self.borrow_reader()?;
        read_mcp_secrets_meta(&conn, sc.as_deref())
    }

    fn upsert_mcp_secret(
        &self,
        scope: &str,
        name: &str,
        description: Option<&str>,
        plaintext: &str,
    ) -> Result<(McpSecretMeta, i64), StoreError> {
        let sc = validate_mcp_secret_scope(scope)?;
        let nm = validate_mcp_secret_name(name)?;
        if plaintext.trim().is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "secret plaintext must not be empty",
            )));
        }
        let key = self.get_master_key()?;
        let (nonce, ciphertext) = encrypt_secret(&key, &mcp_secret_aad(&sc, &nm), plaintext)?;
        let masked_hint = mask_secret(plaintext);
        let desc = description
            .map(|d| truncate_utf8_bytes(d.trim(), 256))
            .unwrap_or_default();
        let now_ms = now_timestamp_ms();

        let ver = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_secrets(
                   scope, name, description, masked_hint, enc_version, nonce, ciphertext, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(scope, name) DO UPDATE SET
                   description = excluded.description,
                   masked_hint = excluded.masked_hint,
                   enc_version = excluded.enc_version,
                   nonce = excluded.nonce,
                   ciphertext = excluded.ciphertext,
                   updated_at_ms = excluded.updated_at_ms",
                params![
                    sc,
                    nm,
                    desc,
                    masked_hint,
                    ENC_VERSION_V1,
                    nonce,
                    ciphertext,
                    now_ms
                ],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })?;

        Ok((
            McpSecretMeta {
                name: nm,
                scope: sc,
                description: (!desc.is_empty()).then_some(desc),
                masked_hint,
                has_value: true,
                updated_at_ms: now_ms,
            },
            ver,
        ))
    }

    fn delete_mcp_secret(&self, scope: &str, name: &str) -> Result<i64, StoreError> {
        let sc = validate_mcp_secret_scope(scope)?;
        let nm = validate_mcp_secret_name(name)?;
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "DELETE FROM mcp_secrets WHERE scope = ?1 AND name = ?2",
                params![sc, nm],
            )?;
            if n == 0 {
                return Err(StoreError::McpNotFound(format!("secret {sc}:{nm}")));
            }
            bump_mcp_version_conn(tx, now_ms)
        })
    }

    fn list_mcp_entry_tokens(&self) -> Result<Vec<McpEntryToken>, StoreError> {
        let conn = self.borrow_reader()?;
        read_mcp_entry_tokens_masked(&conn)
    }

    fn create_mcp_entry_token(
        &self,
        req: &McpEntryTokenUpsertRequest,
        is_default: bool,
    ) -> Result<(McpEntryToken, i64), StoreError> {
        let name = truncate_utf8_bytes(req.name.trim(), 64);
        if name.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "token name is required",
            )));
        }
        let key = self.get_master_key()?;
        let id = new_mcp_entry_token_id();
        let (raw_token, token_hash, token_suffix) = generate_mcp_entry_token();
        let (nonce, ct) = encrypt_secret(&key, &mcp_entry_token_aad(&id), &raw_token)?;
        let now_ms = now_timestamp_ms();

        let agent = req
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let client_kind = req
            .client_kind
            .as_deref()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        let color = req
            .color
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let machine_id = req
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);

        let ver = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_entry_tokens(
                   id, name, token_hash, token_suffix, enc_version, token_nonce, token_ciphertext,
                   agent, client_kind, color, machine_id, is_default, created_at_ms, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?13)",
                params![
                    id,
                    name,
                    token_hash,
                    token_suffix,
                    ENC_VERSION_V1,
                    nonce,
                    ct,
                    agent.as_deref().unwrap_or(""),
                    client_kind.as_deref().unwrap_or(""),
                    color.as_deref().unwrap_or(""),
                    machine_id.as_deref().unwrap_or(""),
                    i64::from(is_default),
                    now_ms,
                ],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })?;

        Ok((
            McpEntryToken {
                id,
                name,
                token_suffix,
                token: Some(raw_token),
                agent,
                client_kind,
                color,
                machine_id,
                is_default,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
            },
            ver,
        ))
    }

    fn ensure_default_mcp_entry_token(&self) -> Result<(McpEntryToken, i64, bool), StoreError> {
        let key = self.get_master_key()?;
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let existing: Option<McpEntryToken> = tx
                .query_row(
                    "SELECT id, name, token_suffix, agent, client_kind, color, machine_id,
                            is_default, created_at_ms, updated_at_ms
                     FROM mcp_entry_tokens
                     WHERE is_default = 1
                     ORDER BY created_at_ms ASC LIMIT 1",
                    [],
                    |row| {
                        let ag: String = row.get(3)?;
                        let ck: String = row.get(4)?;
                        let col: String = row.get(5)?;
                        let mid: String = row.get(6)?;
                        Ok(McpEntryToken {
                            id: row.get(0)?,
                            name: row.get(1)?,
                            token_suffix: row.get(2)?,
                            token: None,
                            agent: (!ag.is_empty()).then_some(ag),
                            client_kind: (!ck.is_empty()).then_some(ck),
                            color: (!col.is_empty()).then_some(col),
                            machine_id: (!mid.is_empty()).then_some(mid),
                            is_default: row.get::<_, i64>(7)? != 0,
                            created_at_ms: row.get(8)?,
                            updated_at_ms: row.get(9)?,
                        })
                    },
                )
                .optional()?;
            if let Some(tok) = existing {
                let (ver, _, _) = read_mcp_settings_conn(tx)?;
                return Ok((tok, ver, false));
            }

            let id = new_mcp_entry_token_id();
            let (raw_token, token_hash, token_suffix) = generate_mcp_entry_token();
            let (nonce, ct) = encrypt_secret(&key, &mcp_entry_token_aad(&id), &raw_token)?;
            let name = String::from("默认入口令牌");
            tx.execute(
                "INSERT INTO mcp_entry_tokens(
                   id, name, token_hash, token_suffix, enc_version, token_nonce, token_ciphertext,
                   agent, client_kind, color, machine_id, is_default, created_at_ms, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, '', '', '', '', 1, ?8, ?8)",
                params![id, name, token_hash, token_suffix, ENC_VERSION_V1, nonce, ct, now_ms],
            )?;
            let ver = bump_mcp_version_conn(tx, now_ms)?;
            Ok((
                McpEntryToken {
                    id,
                    name,
                    token_suffix,
                    token: Some(raw_token),
                    agent: None,
                    client_kind: None,
                    color: None,
                    machine_id: None,
                    is_default: true,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                },
                ver,
                true,
            ))
        })
    }

    fn update_mcp_entry_token(
        &self,
        id: &str,
        req: &McpEntryTokenUpsertRequest,
    ) -> Result<(McpEntryToken, i64), StoreError> {
        let tid = id.trim();
        let name = truncate_utf8_bytes(req.name.trim(), 64);
        if tid.is_empty() || name.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "token id and name are required",
            )));
        }
        let now_ms = now_timestamp_ms();
        let agent = req
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let client_kind = req
            .client_kind
            .as_deref()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        let color = req
            .color
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let machine_id = req
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);

        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "UPDATE mcp_entry_tokens
                 SET name = ?1, agent = ?2, client_kind = ?3, color = ?4, machine_id = ?5, updated_at_ms = ?6
                 WHERE id = ?7",
                params![
                    name,
                    agent.as_deref().unwrap_or(""),
                    client_kind.as_deref().unwrap_or(""),
                    color.as_deref().unwrap_or(""),
                    machine_id.as_deref().unwrap_or(""),
                    now_ms,
                    tid,
                ],
            )?;
            if n == 0 {
                return Err(StoreError::McpNotFound(format!("entry token {tid}")));
            }
            let (token_suffix, is_default, created_at_ms): (String, i64, i64) = tx.query_row(
                "SELECT token_suffix, is_default, created_at_ms FROM mcp_entry_tokens WHERE id = ?1",
                params![tid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )?;
            let ver = bump_mcp_version_conn(tx, now_ms)?;
            Ok((
                McpEntryToken {
                    id: tid.to_owned(),
                    name,
                    token_suffix,
                    token: None,
                    agent,
                    client_kind,
                    color,
                    machine_id,
                    is_default: is_default != 0,
                    created_at_ms,
                    updated_at_ms: now_ms,
                },
                ver,
            ))
        })
    }

    fn rotate_mcp_entry_token(&self, id: &str) -> Result<(McpEntryToken, i64), StoreError> {
        let tid = id.trim();
        if tid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "token id is required",
            )));
        }
        let key = self.get_master_key()?;
        let (raw_token, token_hash, token_suffix) = generate_mcp_entry_token();
        let (nonce, ct) = encrypt_secret(&key, &mcp_entry_token_aad(tid), &raw_token)?;
        let now_ms = now_timestamp_ms();

        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "UPDATE mcp_entry_tokens
                 SET token_hash = ?1, token_suffix = ?2, enc_version = ?3,
                     token_nonce = ?4, token_ciphertext = ?5, updated_at_ms = ?6
                 WHERE id = ?7",
                params![
                    token_hash,
                    token_suffix,
                    ENC_VERSION_V1,
                    nonce,
                    ct,
                    now_ms,
                    tid
                ],
            )?;
            if n == 0 {
                return Err(StoreError::McpNotFound(format!("entry token {tid}")));
            }
            let (name, ag, ck, col, mid, is_def, created_ms): (
                String,
                String,
                String,
                String,
                String,
                i64,
                i64,
            ) = tx.query_row(
                "SELECT name, agent, client_kind, color, machine_id, is_default, created_at_ms
                 FROM mcp_entry_tokens WHERE id = ?1",
                params![tid],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )?;
            let ver = bump_mcp_version_conn(tx, now_ms)?;
            Ok((
                McpEntryToken {
                    id: tid.to_owned(),
                    name,
                    token_suffix,
                    token: Some(raw_token),
                    agent: (!ag.is_empty()).then_some(ag),
                    client_kind: (!ck.is_empty()).then_some(ck),
                    color: (!col.is_empty()).then_some(col),
                    machine_id: (!mid.is_empty()).then_some(mid),
                    is_default: is_def != 0,
                    created_at_ms: created_ms,
                    updated_at_ms: now_ms,
                },
                ver,
            ))
        })
    }

    fn reveal_mcp_entry_token(&self, id: &str) -> Result<McpEntryToken, StoreError> {
        let tid = id.trim();
        if tid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "token id is required",
            )));
        }
        let key = self.get_master_key()?;
        let conn = self.borrow_reader()?;
        struct EntryTokenRow {
            name: String,
            suffix: String,
            nonce: String,
            ct: String,
            ag: String,
            ck: String,
            col: String,
            mid: String,
            is_def: i64,
            created_ms: i64,
            updated_ms: i64,
        }
        let row: Option<EntryTokenRow> = conn
            .query_row(
                "SELECT name, token_suffix, token_nonce, token_ciphertext,
                        agent, client_kind, color, machine_id, is_default, created_at_ms, updated_at_ms
                 FROM mcp_entry_tokens WHERE id = ?1",
                params![tid],
                |r| {
                    Ok(EntryTokenRow {
                        name: r.get(0)?,
                        suffix: r.get(1)?,
                        nonce: r.get(2)?,
                        ct: r.get(3)?,
                        ag: r.get(4)?,
                        ck: r.get(5)?,
                        col: r.get(6)?,
                        mid: r.get(7)?,
                        is_def: r.get(8)?,
                        created_ms: r.get(9)?,
                        updated_ms: r.get(10)?,
                    })
                },
            )
            .optional()?;
        let Some(EntryTokenRow {
            name,
            suffix,
            nonce,
            ct,
            ag,
            ck,
            col,
            mid,
            is_def,
            created_ms,
            updated_ms,
        }) = row
        else {
            return Err(StoreError::McpNotFound(format!("entry token {tid}")));
        };
        let plain = decrypt_secret(&key, &mcp_entry_token_aad(tid), &nonce, &ct)?;
        Ok(McpEntryToken {
            id: tid.to_owned(),
            name,
            token_suffix: suffix,
            token: Some(plain),
            agent: (!ag.is_empty()).then_some(ag),
            client_kind: (!ck.is_empty()).then_some(ck),
            color: (!col.is_empty()).then_some(col),
            machine_id: (!mid.is_empty()).then_some(mid),
            is_default: is_def != 0,
            created_at_ms: created_ms,
            updated_at_ms: updated_ms,
        })
    }

    fn delete_mcp_entry_token(&self, id: &str) -> Result<i64, StoreError> {
        let tid = id.trim();
        if tid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "token id is required",
            )));
        }
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let machine_id: Option<String> = tx
                .query_row(
                    "SELECT machine_id FROM mcp_entry_tokens WHERE id = ?1",
                    params![tid],
                    |r| r.get(0),
                )
                .optional()?;
            let Some(mid) = machine_id else {
                return Err(StoreError::McpNotFound(format!("entry token {tid}")));
            };
            if mid.is_empty() {
                let (_, settings, _) = read_mcp_settings_conn(tx)?;
                if settings.default_enabled {
                    let global_count: i64 = tx.query_row(
                        "SELECT COUNT(*) FROM mcp_entry_tokens WHERE machine_id = ''",
                        [],
                        |r| r.get(0),
                    )?;
                    if global_count <= 1 {
                        return Err(StoreError::Conflict(String::from(
                            "cannot delete the last remaining global entry token while gateway is enabled",
                        )));
                    }
                }
            }
            tx.execute("DELETE FROM mcp_entry_tokens WHERE id = ?1", params![tid])?;
            bump_mcp_version_conn(tx, now_ms)
        })
    }

    fn list_mcp_tool_overrides(
        &self,
        service_id: Option<&str>,
    ) -> Result<Vec<McpToolOverride>, StoreError> {
        let conn = self.borrow_reader()?;
        read_mcp_tool_overrides(&conn, service_id)
    }

    fn upsert_mcp_tool_override(
        &self,
        ov: &McpToolOverride,
    ) -> Result<(McpToolOverride, i64), StoreError> {
        let mut norm = normalize_mcp_tool_override(ov.clone())?;
        let now_ms = now_timestamp_ms();
        norm.updated_at_ms = now_ms;
        let ver = self.with_immediate_tx(|tx| {
            tx.execute(
                "INSERT INTO mcp_tool_overrides(
                   service_id, original_tool_name, scope_type, scope_id,
                   alias_suffix, description, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
                 ON CONFLICT(service_id, original_tool_name, scope_type, scope_id) DO UPDATE SET
                   alias_suffix = excluded.alias_suffix,
                   description = excluded.description,
                   updated_at_ms = excluded.updated_at_ms",
                params![
                    norm.service_id,
                    norm.original_tool_name,
                    override_scope_str(norm.scope_type),
                    norm.scope_id.as_deref().unwrap_or(""),
                    norm.alias_suffix.as_deref().unwrap_or(""),
                    norm.description.as_deref().unwrap_or(""),
                    now_ms,
                ],
            )?;
            bump_mcp_version_conn(tx, now_ms)
        })?;
        Ok((norm, ver))
    }

    fn delete_mcp_tool_override(
        &self,
        service_id: &str,
        original_tool_name: &str,
        scope_type: &str,
        scope_id: Option<&str>,
    ) -> Result<i64, StoreError> {
        let svc = service_id.trim().to_ascii_lowercase();
        let tool = original_tool_name.trim();
        let st = scope_type.trim().to_ascii_lowercase();
        let sid = scope_id.unwrap_or("").trim().to_ascii_lowercase();
        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let n = tx.execute(
                "DELETE FROM mcp_tool_overrides
                 WHERE service_id = ?1 AND original_tool_name = ?2
                   AND scope_type = ?3 AND scope_id = ?4",
                params![svc, tool, st, sid],
            )?;
            if n == 0 {
                return Err(StoreError::McpNotFound(format!(
                    "tool override {svc}/{tool}"
                )));
            }
            bump_mcp_version_conn(tx, now_ms)
        })
    }

    fn build_mcp_sync_envelope(
        &self,
        machine_id: &str,
    ) -> Result<McpConfigSyncEnvelope, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let default_enabled = {
            let r = self.borrow_reader()?;
            let (_, settings, _) = read_mcp_settings_conn(&r)?;
            settings.default_enabled
        };
        if default_enabled {
            let _ = self.ensure_default_mcp_entry_token()?;
        }

        let conn = self.borrow_reader()?;
        let (version, settings, _) = read_mcp_settings_conn(&conn)?;
        let upstreams = read_mcp_upstreams_by_scope(&conn, MCP_SCOPE_GLOBAL)?;
        let projects = read_all_mcp_projects(&conn)?;
        let (device_override, _) = read_mcp_device_override_conn(&conn, mid)?;
        let tool_overrides = read_mcp_tool_overrides(&conn, None)?;

        let mut cached_key: Option<[u8; 32]> = None;
        let mut ensure_key = || -> Result<[u8; 32], StoreError> {
            if let Some(k) = cached_key {
                return Ok(k);
            }
            let k = self.get_master_key()?;
            cached_key = Some(k);
            Ok(k)
        };

        // 解密适用于该设备的入口令牌（全局 + 本机绑定）
        let mut t_stmt = conn.prepare(
            "SELECT id, name, token_suffix, token_nonce, token_ciphertext,
                    agent, client_kind, color, machine_id, is_default, created_at_ms, updated_at_ms
             FROM mcp_entry_tokens
             WHERE machine_id = '' OR machine_id = ?1
             ORDER BY is_default DESC, created_at_ms ASC, id ASC",
        )?;
        let t_rows = t_stmt.query_map(params![mid], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, String>(5)?,
                r.get::<_, String>(6)?,
                r.get::<_, String>(7)?,
                r.get::<_, String>(8)?,
                r.get::<_, i64>(9)?,
                r.get::<_, i64>(10)?,
                r.get::<_, i64>(11)?,
            ))
        })?;
        let mut entry_tokens = Vec::new();
        for item in t_rows {
            let (id, name, suffix, nonce, ct, ag, ck, col, tmid, is_def, created_ms, upd_ms) =
                item?;
            let key = ensure_key()?;
            let plain = decrypt_secret(&key, &mcp_entry_token_aad(&id), &nonce, &ct)?;
            entry_tokens.push(McpEntryToken {
                id,
                name,
                token_suffix: suffix,
                token: Some(plain),
                agent: (!ag.is_empty()).then_some(ag),
                client_kind: (!ck.is_empty()).then_some(ck),
                color: (!col.is_empty()).then_some(col),
                machine_id: (!tmid.is_empty()).then_some(tmid),
                is_default: is_def != 0,
                created_at_ms: created_ms,
                updated_at_ms: upd_ms,
            });
        }
        drop(t_stmt);

        // 解密全局与机级密钥，按顺序写入使同名机级密钥自动覆盖全局密钥。
        let machine_scope = format!("machine:{mid}");
        let mut s_stmt = conn.prepare(
            "SELECT scope, name, nonce, ciphertext
             FROM mcp_secrets
             WHERE scope = ?1 OR scope = ?2
             ORDER BY CASE WHEN scope = ?1 THEN 0 ELSE 1 END, name ASC",
        )?;
        let s_rows = s_stmt.query_map(params![MCP_SCOPE_GLOBAL, machine_scope], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
            ))
        })?;
        let mut resolved_secrets = BTreeMap::new();
        for item in s_rows {
            let (sc, nm, nonce, ct) = item?;
            let key = ensure_key()?;
            let plain = decrypt_secret(&key, &mcp_secret_aad(&sc, &nm), &nonce, &ct)?;
            resolved_secrets.insert(nm, plain);
        }
        drop(s_stmt);

        let mut env = McpConfigSyncEnvelope {
            version,
            config_hash: String::new(),
            machine_id: mid.to_owned(),
            generated_at_ms: now_timestamp_ms(),
            settings,
            device_override,
            upstreams,
            projects,
            entry_tokens,
            tool_overrides,
            resolved_secrets,
        };
        env.config_hash = compute_mcp_config_hash(&env)?;
        Ok(env)
    }

    fn commit_mcp_import(
        &self,
        req: &McpImportCommitRequest,
    ) -> Result<McpClientImportResult, StoreError> {
        let mid = req.machine_id.trim();
        if !req.device_local_upstreams.is_empty() && mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required for device_local_upstreams",
            )));
        }

        let mut global_upstreams = Vec::with_capacity(req.global_upstreams.len());
        for raw in &req.global_upstreams {
            global_upstreams.push(normalize_mcp_upstream(raw.clone(), Some(MCP_SCOPE_GLOBAL))?);
        }
        let mut project_upstreams = Vec::with_capacity(req.project_upstreams.len());
        for raw in &req.project_upstreams {
            let sc = raw
                .scope
                .as_deref()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            if sc.is_empty() || sc == MCP_SCOPE_GLOBAL || !is_valid_mcp_slug(&sc) {
                return Err(StoreError::InvalidInput(String::from(
                    "project upstream requires valid project scope",
                )));
            }
            project_upstreams.push(normalize_mcp_upstream(raw.clone(), Some(&sc))?);
        }
        let mut local_upstreams = Vec::with_capacity(req.device_local_upstreams.len());
        for raw in &req.device_local_upstreams {
            local_upstreams.push(normalize_mcp_upstream(raw.clone(), Some(""))?);
        }

        struct PreparedSecret {
            scope: String,
            name: String,
            desc: String,
            masked: String,
            nonce: String,
            ct: String,
        }
        let mut prepared_secrets = Vec::with_capacity(req.secrets.len());
        if !req.secrets.is_empty() {
            let key = self.get_master_key()?;
            for sec in &req.secrets {
                let sc = validate_mcp_secret_scope(sec.scope.as_deref().unwrap_or(MCP_SCOPE_GLOBAL))?;
                let nm = validate_mcp_secret_name(&sec.name)?;
                if sec.value.trim().is_empty() {
                    return Err(StoreError::InvalidInput(format!(
                        "secret {nm:?} value must not be empty"
                    )));
                }
                let (nonce, ct) = encrypt_secret(&key, &mcp_secret_aad(&sc, &nm), &sec.value)?;
                prepared_secrets.push(PreparedSecret {
                    scope: sc,
                    name: nm,
                    desc: sec
                        .description
                        .as_deref()
                        .map(|d| truncate_utf8_bytes(d.trim(), 256))
                        .unwrap_or_default(),
                    masked: mask_secret(&sec.value),
                    nonce,
                    ct,
                });
            }
        }

        let now_ms = now_timestamp_ms();
        self.with_immediate_tx(|tx| {
            let mut created = 0_usize;
            let mut updated = 0_usize;
            let mut skipped = 0_usize;
            let mut secrets_created = 0_usize;
            let mut imported_ids = Vec::new();
            let mut warnings = Vec::new();

            for mut u in global_upstreams {
                let exists: Option<i64> = tx
                    .query_row(
                        "SELECT 1 FROM mcp_upstreams WHERE scope = ?1 AND upstream_id = ?2",
                        params![MCP_SCOPE_GLOBAL, u.id],
                        |r| r.get(0),
                    )
                    .optional()?;
                if exists.is_some() && !req.overwrite {
                    skipped += 1;
                    warnings.push(format!("已跳过冲突全局上游 {}", u.id));
                    continue;
                }
                u.updated_at_ms = Some(now_ms);
                let raw = serde_json::to_string(&u)?;
                tx.execute(
                    "INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at_ms)
                     VALUES(?1, ?2, ?3, ?4)
                     ON CONFLICT(scope, upstream_id) DO UPDATE SET
                       def_json = excluded.def_json, updated_at_ms = excluded.updated_at_ms",
                    params![MCP_SCOPE_GLOBAL, u.id, raw, now_ms],
                )?;
                if exists.is_some() {
                    updated += 1;
                } else {
                    created += 1;
                }
                imported_ids.push(format_mcp_service_id(MCP_SCOPE_GLOBAL, &u.id));
            }

            for mut u in project_upstreams {
                let sc = u.scope.clone().unwrap_or_default();
                let proj_exists: Option<i64> = tx
                    .query_row(
                        "SELECT 1 FROM mcp_projects WHERE project_id = ?1",
                        params![sc],
                        |r| r.get(0),
                    )
                    .optional()?;
                if proj_exists.is_none() {
                    let p_stub = McpProject {
                        id: sc.clone(),
                        name: sc.clone(),
                        description: None,
                        note: None,
                        color: None,
                        disabled_tools: Vec::new(),
                        upstreams: Vec::new(),
                        updated_at_ms: Some(now_ms),
                    };
                    let pjson = serde_json::to_string(&p_stub)?;
                    tx.execute(
                        "INSERT INTO mcp_projects(project_id, project_json, updated_at_ms)
                         VALUES(?1, ?2, ?3)",
                        params![sc, pjson, now_ms],
                    )?;
                }
                let exists: Option<i64> = tx
                    .query_row(
                        "SELECT 1 FROM mcp_upstreams WHERE scope = ?1 AND upstream_id = ?2",
                        params![sc, u.id],
                        |r| r.get(0),
                    )
                    .optional()?;
                if exists.is_some() && !req.overwrite {
                    skipped += 1;
                    warnings.push(format!("已跳过冲突项目上游 {sc}/{}", u.id));
                    continue;
                }
                u.updated_at_ms = Some(now_ms);
                let raw = serde_json::to_string(&u)?;
                tx.execute(
                    "INSERT INTO mcp_upstreams(scope, upstream_id, def_json, updated_at_ms)
                     VALUES(?1, ?2, ?3, ?4)
                     ON CONFLICT(scope, upstream_id) DO UPDATE SET
                       def_json = excluded.def_json, updated_at_ms = excluded.updated_at_ms",
                    params![sc, u.id, raw, now_ms],
                )?;
                if exists.is_some() {
                    updated += 1;
                } else {
                    created += 1;
                }
                imported_ids.push(format_mcp_service_id(&sc, &u.id));
            }

            if !local_upstreams.is_empty() {
                let (mut ov, _) = read_mcp_device_override_conn(tx, mid)?;
                let mut touched = false;
                for mut u in local_upstreams {
                    u.updated_at_ms = Some(now_ms);
                    if let Some(pos) = ov.local_upstreams.iter().position(|e| e.id == u.id) {
                        if !req.overwrite {
                            skipped += 1;
                            warnings.push(format!("已跳过冲突设备本地上游 {}", u.id));
                            continue;
                        }
                        if let Some(slot) = ov.local_upstreams.get_mut(pos) {
                            *slot = u.clone();
                        }
                        updated += 1;
                    } else {
                        ov.local_upstreams.push(u.clone());
                        created += 1;
                    }
                    imported_ids.push(format!("local/{}", u.id));
                    touched = true;
                }
                if touched {
                    ov.updated_at_ms = Some(now_ms);
                    let encoded = serde_json::to_string(&ov)?;
                    tx.execute(
                        "INSERT INTO mcp_device_overrides(machine_id, override_json, updated_at_ms)
                         VALUES(?1, ?2, ?3)
                         ON CONFLICT(machine_id) DO UPDATE SET
                           override_json = excluded.override_json,
                           updated_at_ms = excluded.updated_at_ms",
                        params![ov.machine_id, encoded, now_ms],
                    )?;
                }
            }

            for s in prepared_secrets {
                let exists: Option<i64> = tx
                    .query_row(
                        "SELECT 1 FROM mcp_secrets WHERE scope = ?1 AND name = ?2",
                        params![s.scope, s.name],
                        |r| r.get(0),
                    )
                    .optional()?;
                if exists.is_some() && !req.overwrite {
                    continue;
                }
                tx.execute(
                    "INSERT INTO mcp_secrets(
                       scope, name, description, masked_hint, enc_version, nonce, ciphertext, updated_at_ms
                     ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                     ON CONFLICT(scope, name) DO UPDATE SET
                       description = excluded.description,
                       masked_hint = excluded.masked_hint,
                       enc_version = excluded.enc_version,
                       nonce = excluded.nonce,
                       ciphertext = excluded.ciphertext,
                       updated_at_ms = excluded.updated_at_ms",
                    params![
                        s.scope,
                        s.name,
                        s.desc,
                        s.masked,
                        ENC_VERSION_V1,
                        s.nonce,
                        s.ct,
                        now_ms,
                    ],
                )?;
                if exists.is_none() {
                    secrets_created += 1;
                }
            }

            let mutated = created > 0 || updated > 0 || secrets_created > 0;
            let config_version = if mutated {
                bump_mcp_version_conn(tx, now_ms)?
            } else {
                let (v, _, _) = read_mcp_settings_conn(tx)?;
                v
            };

            Ok(McpClientImportResult {
                ok: true,
                imported: created + updated,
                created,
                updated,
                skipped,
                secrets_created,
                config_version,
                imported_ids,
                warnings,
            })
        })
    }

    fn apply_mcp_gateway_report(
        &self,
        req: &McpGatewayReportRequest,
    ) -> Result<(usize, i64), StoreError> {
        let mid = req.machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let now_ms = if req.reported_at_ms > 0 {
            req.reported_at_ms
        } else {
            now_timestamp_ms()
        };
        let req_mname = req.machine_name.as_deref().unwrap_or("").trim();
        let req_plat = req.platform.as_deref().unwrap_or("").trim();

        let upstreams_json = serde_json::to_string(&req.upstreams)?;
        let sessions_json = serde_json::to_string(&req.active_sessions)?;
        let clients_json = serde_json::to_string(&req.client_statuses)?;

        self.with_immediate_tx(|tx| {
            let mname_db: Option<String> = tx
                .query_row(
                    "SELECT machine_name FROM machines WHERE machine_id = ?1",
                    params![mid],
                    |r| r.get(0),
                )
                .optional()?;
            let effective_name = match mname_db {
                Some(existing) => {
                    tx.execute(
                        "UPDATE machines SET last_seen_at_ms = ?1, online = 1 WHERE machine_id = ?2",
                        params![now_ms, mid],
                    )?;
                    if !existing.is_empty() {
                        existing
                    } else if !req_mname.is_empty() {
                        req_mname.to_owned()
                    } else {
                        mid.to_owned()
                    }
                }
                None => {
                    let name = if req_mname.is_empty() { mid } else { req_mname };
                    tx.execute(
                        "INSERT INTO machines(
                           machine_id, machine_name, name_locked, platform, arch, version, binary_sha256, online, last_seen_at_ms
                         ) VALUES(?1, ?2, 0, ?3, '', '', '', 1, ?4)
                         ON CONFLICT(machine_id) DO UPDATE SET last_seen_at_ms = excluded.last_seen_at_ms, online = 1",
                        params![mid, name, req_plat, now_ms],
                    )?;
                    name.to_owned()
                }
            };

            upsert_mcp_machine_summary_tx(tx, mid, &req.summary, now_ms)?;
            tx.execute(
                "INSERT INTO mcp_machine_details(
                   machine_id, upstreams_json, sessions_json, clients_json, updated_at_ms
                 ) VALUES(?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(machine_id) DO UPDATE SET
                   upstreams_json = excluded.upstreams_json,
                   sessions_json = excluded.sessions_json,
                   clients_json = excluded.clients_json,
                   updated_at_ms = excluded.updated_at_ms",
                params![mid, upstreams_json, sessions_json, clients_json, now_ms],
            )?;

            let mut accepted = 0_usize;
            for c in &req.calls {
                let cid = c.call_id.trim();
                let uid = c.upstream_id.trim();
                let tname = c.tool_name.trim();
                if cid.is_empty() || uid.is_empty() || tname.is_empty() {
                    continue;
                }
                let call_mname = c
                    .machine_name
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&effective_name);
                let pid = c
                    .project_id
                    .as_deref()
                    .unwrap_or("")
                    .trim()
                    .to_ascii_lowercase();
                let svc_id = if c.service_id.trim().is_empty() {
                    let sc = if pid.is_empty() {
                        MCP_SCOPE_GLOBAL
                    } else {
                        pid.as_str()
                    };
                    format_mcp_service_id(sc, uid)
                } else {
                    c.service_id.trim().to_owned()
                };
                let occ_ms = if c.occurred_at_ms > 0 {
                    c.occurred_at_ms
                } else {
                    now_ms
                };
                let err_sum = c
                    .error_summary
                    .as_deref()
                    .map(|s| truncate_utf8_bytes(s.trim(), 500))
                    .unwrap_or_default();
                let n = tx.execute(
                    "INSERT OR IGNORE INTO mcp_call_summaries(
                       call_id, machine_id, machine_name, session_id, agent_session_id,
                       client_name, client_kind, token_name, project_id, upstream_id, service_id,
                       tool_name, original_tool_name, status, duration_ms, error_summary,
                       has_detail, request_bytes, response_bytes, occurred_at_ms
                     ) VALUES(
                       ?1, ?2, ?3, ?4, ?5,
                       ?6, ?7, ?8, ?9, ?10, ?11,
                       ?12, ?13, ?14, ?15, ?16,
                       ?17, ?18, ?19, ?20
                     )",
                    params![
                        cid,
                        mid,
                        call_mname,
                        c.session_id.as_deref().unwrap_or("").trim(),
                        c.agent_session_id.as_deref().unwrap_or("").trim(),
                        c.client_name.as_deref().unwrap_or("").trim(),
                        c.client_kind
                            .as_deref()
                            .unwrap_or("")
                            .trim()
                            .to_ascii_lowercase(),
                        c.token_name.as_deref().unwrap_or("").trim(),
                        pid,
                        uid,
                        svc_id,
                        tname,
                        c.original_tool_name.as_deref().unwrap_or("").trim(),
                        call_status_str(c.status),
                        c.duration_ms.max(0),
                        err_sum,
                        i64::from(c.has_detail),
                        c.request_bytes.max(0),
                        c.response_bytes.max(0),
                        occ_ms,
                    ],
                )?;
                if n > 0 {
                    accepted += 1;
                }
            }

            let (ver, settings, _) = read_mcp_settings_conn(tx)?;
            if settings.call_log_retention_days > 0 {
                let retain_ms = i64::from(settings.call_log_retention_days).saturating_mul(86_400_000);
                let cutoff_ms = now_ms.saturating_sub(retain_ms);
                tx.execute(
                    "DELETE FROM mcp_call_summaries WHERE occurred_at_ms < ?1",
                    params![cutoff_ms],
                )?;
            }
            Ok((accepted, ver))
        })
    }

    fn list_mcp_machines(&self) -> Result<McpMachinesOverviewResponse, StoreError> {
        let conn = self.borrow_reader()?;
        let (config_version, settings, _) = read_mcp_settings_conn(&conn)?;
        let mut stmt = conn.prepare(
            "SELECT m.machine_id, m.machine_name, m.platform, m.online,
                    COALESCE(ms.summary_json, ''), COALESCE(ov.override_json, '')
             FROM machines m
             LEFT JOIN mcp_machine_summaries ms ON ms.machine_id = m.machine_id
             LEFT JOIN mcp_device_overrides ov ON ov.machine_id = m.machine_id
             ORDER BY m.online DESC, LOWER(m.machine_name) ASC, m.machine_id ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            let mid: String = row.get(0)?;
            let mname: String = row.get(1)?;
            let plat: String = row.get(2)?;
            let online: i64 = row.get(3)?;
            let sum_json: String = row.get(4)?;
            let ov_json: String = row.get(5)?;
            let ov = if ov_json.trim().is_empty() {
                McpDeviceOverride {
                    machine_id: mid.clone(),
                    ..McpDeviceOverride::default()
                }
            } else {
                serde_json::from_str::<McpDeviceOverride>(&ov_json).unwrap_or_else(|_| {
                    McpDeviceOverride {
                        machine_id: mid.clone(),
                        ..McpDeviceOverride::default()
                    }
                })
            };
            let summary = if sum_json.trim().is_empty() {
                default_mcp_machine_summary(&settings, &ov)
            } else {
                serde_json::from_str::<McpMachineSummary>(&sum_json)
                    .unwrap_or_else(|_| default_mcp_machine_summary(&settings, &ov))
            };
            Ok(McpMachineOverviewItem {
                machine_id: mid.clone(),
                machine_name: if mname.is_empty() { mid } else { mname },
                platform: plat,
                online: online != 0,
                summary,
            })
        })?;
        let mut machines = Vec::new();
        for item in rows {
            machines.push(item?);
        }
        Ok(McpMachinesOverviewResponse {
            config_version,
            machines,
        })
    }

    fn get_mcp_machine_detail(
        &self,
        machine_id: &str,
    ) -> Result<McpMachineDetailResponse, StoreError> {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return Err(StoreError::InvalidInput(String::from(
                "machine_id is required",
            )));
        }
        let conn = self.borrow_reader()?;
        let (config_version, settings, _) = read_mcp_settings_conn(&conn)?;
        let mac: Option<(String, String, i64)> = conn
            .query_row(
                "SELECT machine_name, platform, online FROM machines WHERE machine_id = ?1",
                params![mid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((mname, plat, online)) = mac else {
            return Err(StoreError::MachineNotFound(mid.to_owned()));
        };

        let (device_override, _) = read_mcp_device_override_conn(&conn, mid)?;
        let sum_row: Option<(String, i64)> = conn
            .query_row(
                "SELECT summary_json, updated_at_ms FROM mcp_machine_summaries WHERE machine_id = ?1",
                params![mid],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let det_row: Option<(String, String, String, i64)> = conn
            .query_row(
                "SELECT upstreams_json, sessions_json, clients_json, updated_at_ms
                 FROM mcp_machine_details WHERE machine_id = ?1",
                params![mid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;

        let (summary, sum_upd) = match sum_row {
            Some((raw, upd)) => (
                serde_json::from_str::<McpMachineSummary>(&raw)
                    .unwrap_or_else(|_| default_mcp_machine_summary(&settings, &device_override)),
                upd,
            ),
            None => (default_mcp_machine_summary(&settings, &device_override), 0),
        };
        let (upstreams, active_sessions, client_statuses, det_upd) = match det_row {
            Some((u_raw, s_raw, c_raw, upd)) => (
                serde_json::from_str::<Vec<McpUpstreamRuntime>>(&u_raw).unwrap_or_default(),
                serde_json::from_str::<Vec<McpActiveSession>>(&s_raw).unwrap_or_default(),
                serde_json::from_str::<Vec<McpClientSetupStatus>>(&c_raw).unwrap_or_default(),
                upd,
            ),
            None => (Vec::new(), Vec::new(), Vec::new(), 0),
        };

        Ok(McpMachineDetailResponse {
            machine_id: mid.to_owned(),
            machine_name: Some(if mname.is_empty() {
                mid.to_owned()
            } else {
                mname
            }),
            platform: (!plat.is_empty()).then_some(plat),
            online: online != 0,
            config_version,
            summary,
            device_override,
            upstreams,
            active_sessions,
            client_statuses,
            updated_at_ms: sum_upd.max(det_upd),
        })
    }

    fn list_mcp_calls(&self, query: &McpCallsQuery) -> Result<McpCallsListResponse, StoreError> {
        let limit = query.limit.filter(|&l| l > 0).unwrap_or(50).min(200);
        let offset = query.offset.unwrap_or(0);
        let cursor = match query
            .cursor
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(decode_mcp_calls_cursor(raw)?),
            None => None,
        };

        let conn = self.borrow_reader()?;
        let (non_status_clause, non_status_args) = build_mcp_calls_where(query, false);
        let mut counts = McpCallStatusCounts::default();
        {
            let mut cstmt = conn.prepare(&format!(
                "SELECT status, COUNT(*) FROM mcp_call_summaries{non_status_clause} GROUP BY status"
            ))?;
            let crows = cstmt.query_map(rusqlite::params_from_iter(non_status_args.iter()), |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
            })?;
            for item in crows {
                let (st, cnt) = item?;
                counts.all = counts.all.saturating_add(cnt);
                match parse_call_status(&st) {
                    McpCallStatus::Ok => counts.ok = counts.ok.saturating_add(cnt),
                    McpCallStatus::ToolError => {
                        counts.tool_error = counts.tool_error.saturating_add(cnt)
                    }
                    McpCallStatus::Failed => counts.failed = counts.failed.saturating_add(cnt),
                    McpCallStatus::Blocked => counts.blocked = counts.blocked.saturating_add(cnt),
                    McpCallStatus::Cancelled => {
                        counts.cancelled = counts.cancelled.saturating_add(cnt)
                    }
                }
            }
        }

        let (full_clause, mut full_args) = build_mcp_calls_where(query, true);
        let total = if query.status.is_none() {
            counts.all
        } else {
            conn.query_row(
                &format!("SELECT COUNT(*) FROM mcp_call_summaries{full_clause}"),
                rusqlite::params_from_iter(full_args.iter()),
                |r| r.get::<_, i64>(0),
            )?
        };

        let sql = if let Some((cur_ms, cur_id)) = cursor {
            let cur_cond = "(occurred_at_ms < ? OR (occurred_at_ms = ? AND call_id < ?))";
            let combined = if full_clause.is_empty() {
                format!(" WHERE {cur_cond}")
            } else {
                format!("{full_clause} AND {cur_cond}")
            };
            full_args.push(rusqlite::types::Value::Integer(cur_ms));
            full_args.push(rusqlite::types::Value::Integer(cur_ms));
            full_args.push(rusqlite::types::Value::Text(cur_id));
            full_args.push(rusqlite::types::Value::Integer((limit + 1) as i64));
            format!(
                "SELECT call_id, machine_id, machine_name, session_id, agent_session_id,
                        client_name, client_kind, token_name, project_id, upstream_id, service_id,
                        tool_name, original_tool_name, status, duration_ms, error_summary,
                        has_detail, request_bytes, response_bytes, occurred_at_ms
                 FROM mcp_call_summaries{combined}
                 ORDER BY occurred_at_ms DESC, call_id DESC
                 LIMIT ?"
            )
        } else {
            full_args.push(rusqlite::types::Value::Integer((limit + 1) as i64));
            full_args.push(rusqlite::types::Value::Integer(offset as i64));
            format!(
                "SELECT call_id, machine_id, machine_name, session_id, agent_session_id,
                        client_name, client_kind, token_name, project_id, upstream_id, service_id,
                        tool_name, original_tool_name, status, duration_ms, error_summary,
                        has_detail, request_bytes, response_bytes, occurred_at_ms
                 FROM mcp_call_summaries{full_clause}
                 ORDER BY occurred_at_ms DESC, call_id DESC
                 LIMIT ? OFFSET ?"
            )
        };

        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(
            rusqlite::params_from_iter(full_args.iter()),
            scan_mcp_call_summary,
        )?;
        let mut items = Vec::with_capacity(limit + 1);
        for item in rows {
            items.push(item?);
        }
        let has_more = items.len() > limit;
        if has_more {
            items.truncate(limit);
        }
        let next_cursor = if has_more {
            items
                .last()
                .map(|last| encode_mcp_calls_cursor(last.occurred_at_ms, &last.call_id))
        } else {
            None
        };

        Ok(McpCallsListResponse {
            items,
            total,
            limit,
            offset,
            has_more,
            next_cursor,
            counts,
        })
    }

    fn delete_mcp_calls(
        &self,
        machine_id: Option<&str>,
        before_ms: Option<TimestampMs>,
    ) -> Result<u64, StoreError> {
        let mut parts: Vec<&str> = Vec::new();
        let mut args: Vec<rusqlite::types::Value> = Vec::new();
        if let Some(mid) = machine_id.map(str::trim).filter(|s| !s.is_empty()) {
            parts.push("machine_id = ?");
            args.push(rusqlite::types::Value::Text(mid.to_owned()));
        }
        if let Some(before) = before_ms.filter(|&v| v > 0) {
            parts.push("occurred_at_ms < ?");
            args.push(rusqlite::types::Value::Integer(before));
        }
        let clause = if parts.is_empty() {
            String::new()
        } else {
            format!(" WHERE {}", parts.join(" AND "))
        };
        let sql = format!("DELETE FROM mcp_call_summaries{clause}");
        self.with_immediate_tx(|tx| {
            let n = tx.execute(&sql, rusqlite::params_from_iter(args.iter()))?;
            Ok(n as u64)
        })
    }

    fn mcp_analytics(&self, query: &McpAnalyticsQuery) -> Result<McpAnalyticsResponse, StoreError> {
        let group_by = query
            .group_by
            .as_deref()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| String::from("tool"));
        if !matches!(
            group_by.as_str(),
            "tool" | "upstream" | "project" | "client" | "machine" | "day"
        ) {
            return Err(StoreError::InvalidInput(String::from(
                "group_by must be tool|upstream|project|client|machine|day",
            )));
        }
        let limit = query.limit.filter(|&l| l > 0).unwrap_or(50).min(200);
        let tz_off_ms = i64::from(clamp_tz_offset_min(query.tz_offset_min)) * 60_000;

        let call_q = McpCallsQuery {
            machine_id: query.machine_id.clone(),
            session_id: query.session_id.clone(),
            agent_session_id: query.agent_session_id.clone(),
            client: query.client.clone(),
            project_id: query.project_id.clone(),
            upstream_id: query.upstream_id.clone(),
            from_ms: (query.from_ms > 0).then_some(query.from_ms),
            to_ms: (query.to_ms > 0).then_some(query.to_ms),
            ..McpCallsQuery::default()
        };
        let (clause, args) = build_mcp_calls_where(&call_q, false);
        let conn = self.borrow_reader()?;
        let machine_names = load_machine_name_map(&conn)?;
        let project_names: HashMap<String, String> = read_all_mcp_projects(&conn)?
            .into_iter()
            .map(|p| (p.id, p.name))
            .collect();

        let sql = format!(
            "SELECT call_id, machine_id, machine_name, session_id, agent_session_id,
                    client_name, client_kind, token_name, project_id, upstream_id, service_id,
                    tool_name, original_tool_name, status, duration_ms, error_summary,
                    has_detail, request_bytes, response_bytes, occurred_at_ms
             FROM mcp_call_summaries{clause}"
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), scan_mcp_call_summary)?;

        struct GroupAgg {
            key: String,
            label: String,
            upstream_id: Option<String>,
            call_count: i64,
            ok_count: i64,
            error_count: i64,
            blocked_count: i64,
            total_ms: i64,
            durations: Vec<i64>,
        }

        let mut counts = McpCallStatusCounts::default();
        let mut overall_ms = 0_i64;
        let mut by_key: HashMap<String, GroupAgg> = HashMap::new();

        for item in rows {
            let c = item?;
            counts.all = counts.all.saturating_add(1);
            match c.status {
                McpCallStatus::Ok => counts.ok = counts.ok.saturating_add(1),
                McpCallStatus::ToolError => counts.tool_error = counts.tool_error.saturating_add(1),
                McpCallStatus::Failed => counts.failed = counts.failed.saturating_add(1),
                McpCallStatus::Blocked => counts.blocked = counts.blocked.saturating_add(1),
                McpCallStatus::Cancelled => counts.cancelled = counts.cancelled.saturating_add(1),
            }
            overall_ms = overall_ms.saturating_add(c.duration_ms);

            let (key, label, upstream_id) = match group_by.as_str() {
                "tool" => {
                    let k = if !c.tool_name.is_empty() {
                        c.tool_name.clone()
                    } else {
                        c.original_tool_name
                            .clone()
                            .unwrap_or_else(|| String::from("unknown"))
                    };
                    (k.clone(), k, Some(c.upstream_id.clone()))
                }
                "upstream" => {
                    let k = if !c.service_id.is_empty() {
                        c.service_id.clone()
                    } else if !c.upstream_id.is_empty() {
                        c.upstream_id.clone()
                    } else {
                        String::from("unknown")
                    };
                    let lbl = if !c.upstream_id.is_empty() {
                        c.upstream_id.clone()
                    } else {
                        k.clone()
                    };
                    (k, lbl, Some(c.upstream_id.clone()))
                }
                "project" => match c.project_id.as_deref().filter(|s| !s.is_empty()) {
                    Some(pid) => {
                        let lbl = project_names
                            .get(pid)
                            .cloned()
                            .unwrap_or_else(|| pid.to_owned());
                        (pid.to_owned(), lbl, None)
                    }
                    None => (String::from(MCP_SCOPE_GLOBAL), String::from("全局"), None),
                },
                "client" => {
                    let k = c
                        .client_kind
                        .clone()
                        .or_else(|| c.client_name.as_deref().map(str::to_ascii_lowercase))
                        .unwrap_or_else(|| String::from("unknown"));
                    let lbl = c
                        .client_name
                        .clone()
                        .or_else(|| c.client_kind.clone())
                        .unwrap_or_else(|| String::from("unknown"));
                    (k, lbl, None)
                }
                "machine" => {
                    let k = c.machine_id.clone();
                    let lbl = machine_names
                        .get(&c.machine_id)
                        .cloned()
                        .or_else(|| c.machine_name.clone())
                        .unwrap_or_else(|| c.machine_id.clone());
                    (k, lbl, None)
                }
                _ => {
                    let local_dt = Utc
                        .timestamp_millis_opt(c.occurred_at_ms.saturating_add(tz_off_ms))
                        .single()
                        .unwrap_or(chrono::DateTime::UNIX_EPOCH);
                    let day = local_dt.format("%Y-%m-%d").to_string();
                    (day.clone(), day, None)
                }
            };

            let agg = by_key.entry(key.clone()).or_insert_with(|| GroupAgg {
                key,
                label,
                upstream_id,
                call_count: 0,
                ok_count: 0,
                error_count: 0,
                blocked_count: 0,
                total_ms: 0,
                durations: Vec::new(),
            });
            agg.call_count = agg.call_count.saturating_add(1);
            if c.status == McpCallStatus::Ok {
                agg.ok_count = agg.ok_count.saturating_add(1);
            }
            if matches!(c.status, McpCallStatus::ToolError | McpCallStatus::Failed) {
                agg.error_count = agg.error_count.saturating_add(1);
            }
            if c.status == McpCallStatus::Blocked {
                agg.blocked_count = agg.blocked_count.saturating_add(1);
            }
            agg.total_ms = agg.total_ms.saturating_add(c.duration_ms);
            agg.durations.push(c.duration_ms);
        }

        let mut groups = Vec::with_capacity(by_key.len());
        for mut agg in by_key.into_values() {
            let avg_duration_ms = if agg.call_count > 0 {
                agg.total_ms / agg.call_count
            } else {
                0
            };
            let error_rate = if agg.call_count > 0 {
                agg.error_count as f64 / agg.call_count as f64
            } else {
                0.0
            };
            let p95_duration_ms = if agg.durations.is_empty() {
                0
            } else {
                agg.durations.sort_unstable();
                let idx = ((0.95 * agg.durations.len() as f64).ceil() as usize)
                    .saturating_sub(1)
                    .min(agg.durations.len() - 1);
                agg.durations.get(idx).copied().unwrap_or(0)
            };
            groups.push(McpAnalyticsGroup {
                key: agg.key,
                label: Some(agg.label),
                upstream_id: agg.upstream_id.filter(|s| !s.is_empty()),
                call_count: agg.call_count,
                ok_count: agg.ok_count,
                error_count: agg.error_count,
                blocked_count: agg.blocked_count,
                error_rate,
                avg_duration_ms,
                p95_duration_ms,
                total_duration_ms: agg.total_ms,
            });
        }

        groups.sort_by(|a, b| {
            if group_by == "day" {
                a.key.cmp(&b.key)
            } else {
                b.call_count
                    .cmp(&a.call_count)
                    .then_with(|| b.total_duration_ms.cmp(&a.total_duration_ms))
                    .then_with(|| a.key.cmp(&b.key))
            }
        });
        if groups.len() > limit {
            groups.truncate(limit);
        }

        let avg_duration_ms = if counts.all > 0 {
            overall_ms / counts.all
        } else {
            0
        };
        Ok(McpAnalyticsResponse {
            from_ms: query.from_ms,
            to_ms: query.to_ms,
            group_by,
            counts,
            avg_duration_ms,
            groups,
        })
    }
}
