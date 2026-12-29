use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::common::TimestampMs;

pub const MCP_DEFAULT_LISTEN_HOST: &str = "127.0.0.1";
pub const MCP_DEFAULT_LISTEN_PORT: u16 = 18790;
pub const MCP_DEFAULT_SERVER_KEY: &str = "qingya";
pub const MCP_DEFAULT_TOOL_NAME_BUDGET: usize = 52;
pub const MCP_DEFAULT_IDLE_STOP_MINUTES: u32 = 10;
pub const MCP_DEFAULT_SESSION_IDLE_MINUTES: u32 = 30;
pub const MCP_DEFAULT_CALL_IDLE_TIMEOUT_SEC: u32 = 300;
pub const MCP_DEFAULT_CALL_LOG_RETENTION_DAYS: u32 = 30;
pub const MCP_DEFAULT_IDLE_SLEEP_SEC: u32 = 600;
pub const MCP_DEFAULT_MANAGED_START_TIMEOUT_SEC: u32 = 30;
pub const MCP_DEFAULT_MANAGED_STOP_GRACE_SEC: u32 = 5;
pub const MCP_DEFAULT_MANAGED_MAX_RESTARTS: u32 = 3;
pub const MCP_DEFAULT_DRAIN_TIMEOUT_SEC: u32 = 15;
pub const MCP_META_TOOL_USE_PROJECT: &str = "qingya__use_project";
pub const MCP_META_TOOL_CALL_TOOL: &str = "qingya__call_tool";
pub const MCP_SCOPE_GLOBAL: &str = "global";

/// 校验 MCP 服务、项目或令牌标识是否合法（1..=64 字符，小写字母或数字开头，禁止 `global` 保留词）。
pub fn is_valid_mcp_slug(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty() || s.len() > 64 || s == MCP_SCOPE_GLOBAL || s == "__global__" {
        return false;
    }
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !first.is_ascii_lowercase() && !first.is_ascii_digit() {
        return false;
    }
    bytes.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-' || c == b'_')
}

pub fn format_mcp_service_id(scope: &str, upstream_id: &str) -> String {
    let clean_scope = scope.trim();
    let effective_scope = if clean_scope.is_empty() {
        MCP_SCOPE_GLOBAL
    } else {
        clean_scope
    };
    format!("{effective_scope}/{}", upstream_id.trim())
}

pub fn parse_mcp_service_id(service_id: &str) -> Option<(&str, &str)> {
    let (scope, name) = service_id.trim().split_once('/')?;
    let sc = scope.trim();
    let nm = name.trim();
    if sc.is_empty() || nm.is_empty() {
        None
    } else {
        Some((sc, nm))
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpTransport {
    #[default]
    Stdio,
    #[serde(alias = "http", alias = "streamable-http")]
    StreamableHttp,
    Sse,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpShareScope {
    #[default]
    Global,
    Project,
    Session,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpSleepPolicy {
    #[default]
    OnDemand,
    AlwaysOn,
    Manual,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpManagedRuntime {
    #[default]
    Binary,
    Python,
    Node,
    Script,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpLifecycleState {
    #[default]
    Stopped,
    Starting,
    Running,
    Sleeping,
    Stopping,
    Failed,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpUpstreamStatus {
    Running,
    Ready,
    Standby,
    #[default]
    Unprobed,
    Failed,
    Exited,
    Disabled,
    Starting,
    Sleeping,
    Stopping,
    Stopped,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpUpstreamHealth {
    Running,
    Ready,
    #[default]
    Unprobed,
    Offline,
    Disabled,
}

impl From<McpUpstreamStatus> for McpUpstreamHealth {
    fn from(status: McpUpstreamStatus) -> Self {
        match status {
            McpUpstreamStatus::Disabled => Self::Disabled,
            McpUpstreamStatus::Running => Self::Running,
            McpUpstreamStatus::Failed | McpUpstreamStatus::Exited => Self::Offline,
            McpUpstreamStatus::Unprobed => Self::Unprobed,
            _ => Self::Ready,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpGatewayState {
    Running,
    #[default]
    Disabled,
    PortConflict,
    Error,
    Draining,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpOverrideScope {
    #[default]
    Default,
    Client,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpOverrideSource {
    #[default]
    Upstream,
    Default,
    Client,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpCallStatus {
    #[default]
    Ok,
    ToolError,
    Failed,
    Blocked,
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpSnapshotKind {
    Apply,
    Remove,
    PreRestore,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpImportTarget {
    #[default]
    Global,
    DeviceOverride,
    Project,
}

/// 客户端配置文件方言格式。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpClientFormat {
    #[default]
    Json,
    Jsonc,
    Toml,
    Yaml,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpProxyMode {
    #[default]
    System,
    Custom,
    Direct,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpLinkConfidence {
    #[default]
    Exact,
    Inferred,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum McpLiveCallPhase {
    Started,
    Finished,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpGatewaySettings {
    pub default_server_key: String,
    pub default_listen_port: u16,
    pub default_enabled: bool,
    pub tool_name_budget: usize,
    pub idle_stop_minutes: u32,
    pub session_idle_minutes: u32,
    pub call_idle_timeout_sec: u32,
    pub call_log_retention_days: u32,
    pub record_call_payloads: bool,
    pub freeze_session_tools: bool,
    pub drain_timeout_sec: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

impl Default for McpGatewaySettings {
    fn default() -> Self {
        Self {
            default_server_key: String::from(MCP_DEFAULT_SERVER_KEY),
            default_listen_port: MCP_DEFAULT_LISTEN_PORT,
            default_enabled: true,
            tool_name_budget: MCP_DEFAULT_TOOL_NAME_BUDGET,
            idle_stop_minutes: MCP_DEFAULT_IDLE_STOP_MINUTES,
            session_idle_minutes: MCP_DEFAULT_SESSION_IDLE_MINUTES,
            call_idle_timeout_sec: MCP_DEFAULT_CALL_IDLE_TIMEOUT_SEC,
            call_log_retention_days: MCP_DEFAULT_CALL_LOG_RETENTION_DAYS,
            record_call_payloads: true,
            freeze_session_tools: true,
            drain_timeout_sec: MCP_DEFAULT_DRAIN_TIMEOUT_SEC,
            updated_at_ms: None,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpToolFilterRules {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allow: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub deny: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpAgentVisibilityRules {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub only: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub deny: Vec<String>,
}

/// 生成针对单个代理开启或关闭可见性后的新规则，保持白名单与黑名单组合语义一致。
pub fn with_agent_visibility(
    rules: &McpAgentVisibilityRules,
    client_id: &str,
    enabled: bool,
) -> McpAgentVisibilityRules {
    let target = client_id.trim().to_ascii_lowercase();
    if target.is_empty() || target == "unknown" {
        return rules.clone();
    }
    let mut next_only = rules.only.clone();
    let mut next_deny = rules.deny.clone();
    let has_target = |list: &[String]| list.iter().any(|e| e.trim().eq_ignore_ascii_case(&target));
    let remove_target = |list: Vec<String>| -> Vec<String> {
        list.into_iter()
            .filter(|e| !e.trim().eq_ignore_ascii_case(&target))
            .collect()
    };

    if enabled {
        next_deny = remove_target(next_deny);
        if !next_only.is_empty() && !has_target(&next_only) {
            next_only.push(target);
        }
    } else if !next_only.is_empty() {
        let remaining = remove_target(next_only.clone());
        if !remaining.is_empty() {
            next_only = remaining;
            next_deny = remove_target(next_deny);
        } else if !has_target(&next_deny) {
            // 若 only 列表仅剩当前客户端，不可清空 only（空列表表示全放行），需写入 deny 拒绝。
            next_deny.push(target);
        }
    } else if !has_target(&next_deny) {
        next_deny.push(target);
    }
    McpAgentVisibilityRules {
        only: next_only,
        deny: next_deny,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpManagedProcessConfig {
    pub enabled: bool,
    #[serde(default)]
    pub runtime: McpManagedRuntime,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ready_url: Option<String>,
    #[serde(default)]
    pub start_timeout_sec: u32,
    #[serde(default)]
    pub stop_grace_sec: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_restart: Option<bool>,
    #[serde(default)]
    pub max_restarts: u32,
}

/// MCP 上游服务模板定义（支持 `stdio`、`streamable_http` 与 `sse` 三种协议）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpUpstreamTemplate {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    pub transport: McpTransport,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share_scope: Option<McpShareScope>,
    #[serde(default)]
    pub tools: McpToolFilterRules,
    #[serde(default)]
    pub agents: McpAgentVisibilityRules,
    #[serde(default)]
    pub startup_timeout_sec: u32,
    pub enabled: bool,
    #[serde(default)]
    pub sleep_policy: McpSleepPolicy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_sleep_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub managed: Option<McpManagedProcessConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

impl McpUpstreamTemplate {
    pub fn effective_share_scope(&self) -> McpShareScope {
        if let Some(scope) = self.share_scope {
            return scope;
        }
        if self.transport == McpTransport::Stdio {
            McpShareScope::Session
        } else {
            McpShareScope::Global
        }
    }

    pub fn effective_idle_sleep_sec(&self) -> u32 {
        self.idle_sleep_sec.unwrap_or(MCP_DEFAULT_IDLE_SLEEP_SEC)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpProject {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub disabled_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub upstreams: Vec<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpUpstreamOverride {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unset_env: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unset_headers: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub managed_command: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub managed_args: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub managed_cwd: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub managed_env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub managed_ready_url: Option<String>,
    /// 按代理 ID 覆盖全局可见性（键为归一化小写 client_id，值覆盖全局 `agents` 规则）。
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub agent_overrides: BTreeMap<String, bool>,
}

impl McpUpstreamOverride {
    pub fn is_empty(&self) -> bool {
        self.enabled.is_none()
            && self.command.is_none()
            && self.args.is_none()
            && self.cwd.is_none()
            && self.url.is_none()
            && self.env.is_empty()
            && self.unset_env.is_empty()
            && self.headers.is_empty()
            && self.unset_headers.is_empty()
            && self.managed_command.is_none()
            && self.managed_args.is_none()
            && self.managed_cwd.is_none()
            && self.managed_env.is_empty()
            && self.managed_ready_url.is_none()
            && self.agent_overrides.is_empty()
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpProxyConfig {
    #[serde(default)]
    pub mode: McpProxyMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub no_proxy: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpDetectedProxyInfo {
    pub detected: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub http_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub https_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub socks_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub no_proxy: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpProxyTestResult {
    pub ok: bool,
    pub mode: McpProxyMode,
    pub target_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_proxy: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub proxy_source: Option<String>,
    #[serde(default)]
    pub status_code: u16,
    pub latency_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub system_proxy: McpDetectedProxyInfo,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpDeviceOverride {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub proxy: Option<McpProxyConfig>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub project_roots: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub upstream_overrides: BTreeMap<String, McpUpstreamOverride>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub local_upstreams: Vec<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpSecretMeta {
    pub name: String,
    pub scope: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub masked_hint: String,
    pub has_value: bool,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpSecretUpsertRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpEntryToken {
    pub id: String,
    pub name: String,
    pub token_suffix: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub is_default: bool,
    pub created_at_ms: TimestampMs,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpEntryTokenUpsertRequest {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpToolOverride {
    pub service_id: String,
    pub original_tool_name: String,
    #[serde(default)]
    pub scope_type: McpOverrideScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub alias_suffix: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default)]
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpConfigSnapshot {
    pub version: i64,
    pub settings: McpGatewaySettings,
    pub upstreams: Vec<McpUpstreamTemplate>,
    pub projects: Vec<McpProject>,
    pub device_overrides: Vec<McpDeviceOverride>,
    pub entry_tokens: Vec<McpEntryToken>,
    pub tool_overrides: Vec<McpToolOverride>,
    pub secrets: Vec<McpSecretMeta>,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpConfigSyncEnvelope {
    pub version: i64,
    pub config_hash: String,
    pub machine_id: String,
    pub generated_at_ms: TimestampMs,
    pub settings: McpGatewaySettings,
    pub device_override: McpDeviceOverride,
    pub upstreams: Vec<McpUpstreamTemplate>,
    pub projects: Vec<McpProject>,
    pub entry_tokens: Vec<McpEntryToken>,
    pub tool_overrides: Vec<McpToolOverride>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub resolved_secrets: BTreeMap<String, String>,
}

/// 挂载在设备与心跳上报上的本地 MCP 网关运行摘要。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpMachineSummary {
    pub enabled: bool,
    pub state: McpGatewayState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_addr: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_key: Option<String>,
    #[serde(default)]
    pub config_version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_hash: Option<String>,
    #[serde(default)]
    pub pending_sync_sessions: usize,
    #[serde(default)]
    pub active_sessions: usize,
    #[serde(default)]
    pub in_flight_calls: usize,
    #[serde(default)]
    pub upstream_count: usize,
    #[serde(default)]
    pub running_upstreams: usize,
    #[serde(default)]
    pub sleeping_upstreams: usize,
    #[serde(default)]
    pub failed_upstreams: usize,
    #[serde(default)]
    pub total_tools: usize,
    #[serde(default)]
    pub exposed_tools: usize,
    #[serde(default)]
    pub estimated_tokens: usize,
    #[serde(default)]
    pub total_memory_bytes: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpManagedServiceStatus {
    pub state: McpLifecycleState,
    pub managed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime: Option<McpManagedRuntime>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sleep_policy: Option<McpSleepPolicy>,
    #[serde(default)]
    pub idle_sleep_sec: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default)]
    pub memory_bytes: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_active_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_ms: Option<TimestampMs>,
    #[serde(default)]
    pub restart_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpUpstreamInstanceInfo {
    pub key: String,
    pub share_scope: McpShareScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub transport: McpTransport,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default)]
    pub memory_bytes: i64,
    #[serde(default)]
    pub in_flight_calls: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_active_at_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpCatalogToolItem {
    pub original_name: String,
    pub exposed_name: String,
    pub effective_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub alias_suffix: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_description: Option<String>,
    #[serde(default)]
    pub override_source: McpOverrideSource,
    #[serde(default)]
    pub alias_source: McpOverrideSource,
    #[serde(default)]
    pub description_source: McpOverrideSource,
    pub estimated_tokens: usize,
    pub original_estimated_tokens: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schema(value_type = Option<Object>)]
    pub input_schema: Option<serde_json::Value>,
    pub allowed: bool,
    #[serde(default)]
    pub project_disabled: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpUpstreamRuntime {
    pub service_id: String,
    pub scope: String,
    pub upstream_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub transport: McpTransport,
    pub share_scope: McpShareScope,
    pub enabled: bool,
    pub managed: bool,
    #[serde(default)]
    pub local_only: bool,
    pub status: McpUpstreamStatus,
    pub health: McpUpstreamHealth,
    pub lifecycle: McpManagedServiceStatus,
    pub exposed_tools: usize,
    pub total_tools: usize,
    pub estimated_tokens: usize,
    pub original_estimated_tokens: usize,
    pub running_instances: usize,
    #[serde(default)]
    pub memory_bytes: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub catalog_fetched_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instructions: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub instances: Vec<McpUpstreamInstanceInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tools: Vec<McpCatalogToolItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpActiveSession {
    pub session_id: String,
    pub client_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_suffix: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    pub auto_mode: bool,
    pub pending_sync: bool,
    #[serde(default)]
    pub config_version: i64,
    #[serde(default)]
    pub in_flight_calls: usize,
    #[serde(default)]
    pub tool_count: usize,
    pub connected_at_ms: TimestampMs,
    pub last_active_at_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_confidence: Option<McpLinkConfidence>,
}

/// 同步到中心服务端存储的脱敏紧凑调用摘要（不含敏感请求/响应正文）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpCallSummary {
    pub call_id: String,
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    pub upstream_id: String,
    pub service_id: String,
    pub tool_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_tool_name: Option<String>,
    pub status: McpCallStatus,
    pub duration_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_summary: Option<String>,
    #[serde(default)]
    pub has_detail: bool,
    #[serde(default)]
    pub request_bytes: i64,
    #[serde(default)]
    pub response_bytes: i64,
    pub occurred_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpCallDetail {
    #[serde(flatten)]
    pub summary: McpCallSummary,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_json: Option<String>,
    #[serde(default)]
    pub request_truncated: bool,
    #[serde(default)]
    pub response_truncated: bool,
    pub redacted: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpCallStatusCounts {
    pub all: i64,
    pub ok: i64,
    pub tool_error: i64,
    pub failed: i64,
    pub blocked: i64,
    pub cancelled: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpCallsQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<McpCallStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keyword: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offset: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpCallsListResponse {
    pub items: Vec<McpCallSummary>,
    pub total: i64,
    pub limit: usize,
    #[serde(default)]
    pub offset: usize,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
    pub counts: McpCallStatusCounts,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpAnalyticsQuery {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_by: Option<String>,
    #[serde(default)]
    pub tz_offset_min: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpAnalyticsGroup {
    pub key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream_id: Option<String>,
    pub call_count: i64,
    pub ok_count: i64,
    pub error_count: i64,
    #[serde(default)]
    pub blocked_count: i64,
    pub error_rate: f64,
    pub avg_duration_ms: i64,
    #[serde(default)]
    pub p95_duration_ms: i64,
    pub total_duration_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpAnalyticsResponse {
    pub from_ms: TimestampMs,
    pub to_ms: TimestampMs,
    pub group_by: String,
    pub counts: McpCallStatusCounts,
    pub avg_duration_ms: i64,
    pub groups: Vec<McpAnalyticsGroup>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientPathState {
    pub path: String,
    pub file_exists: bool,
    pub configured: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reusable_old_mcps: Vec<String>,
}

/// 16 个预设客户端配置文件方言（JSON / JSONC / TOML）探测与接入状态。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientSetupStatus {
    pub client: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    pub format: McpClientFormat,
    pub supported: bool,
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_path: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub candidate_paths: Vec<String>,
    pub file_exists: bool,
    pub configured: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_key: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reusable_old_mcps: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub path_states: Vec<McpClientPathState>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientSnapshot {
    pub id: String,
    pub client: String,
    pub target_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup_file: Option<String>,
    pub existed_before: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256_before: Option<String>,
    pub created_at_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub archived_upstreams: Vec<String>,
    pub server_key: String,
    pub kind: McpSnapshotKind,
    #[serde(default)]
    pub matches_current: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientPreviewResult {
    pub ok: bool,
    pub client: String,
    pub target_path: String,
    pub server_key: String,
    pub file_exists: bool,
    pub configured: bool,
    pub up_to_date: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reusable_old_mcps: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_content: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub proposed_content: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diff_text: Option<String>,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientApplyResult {
    pub ok: bool,
    pub client: String,
    pub target_path: String,
    pub server_key: String,
    pub configured: bool,
    pub unchanged: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub archived_upstreams: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<McpClientSnapshot>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpImportCandidate {
    pub id: String,
    pub source_client: String,
    pub source_path: String,
    pub raw_name: String,
    pub suggested_id: String,
    pub transport: McpTransport,
    pub is_remote: bool,
    pub default_target: McpImportTarget,
    pub redacted_definition: McpUpstreamTemplate,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub detected_secrets: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conflict: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientScanResult {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_base_url: Option<String>,
    pub clients: Vec<McpClientSetupStatus>,
    pub candidates: Vec<McpImportCandidate>,
    pub scanned_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpImportSelection {
    pub candidate_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_client: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_name: Option<String>,
    pub target: McpImportTarget,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream_id: Option<String>,
    #[serde(default)]
    pub overwrite: bool,
    #[serde(default)]
    pub extract_secrets: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientImportResult {
    pub ok: bool,
    pub imported: usize,
    pub created: usize,
    pub updated: usize,
    pub skipped: usize,
    #[serde(default)]
    pub secrets_created: usize,
    #[serde(default)]
    pub config_version: i64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub imported_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpImportCommitSecret {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpImportCommitRequest {
    pub machine_id: String,
    #[serde(default)]
    pub overwrite: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub global_upstreams: Vec<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub device_local_upstreams: Vec<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub project_upstreams: Vec<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub secrets: Vec<McpImportCommitSecret>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpGatewayReportRequest {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    pub reported_at_ms: TimestampMs,
    pub summary: McpMachineSummary,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub upstreams: Vec<McpUpstreamRuntime>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub active_sessions: Vec<McpActiveSession>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub calls: Vec<McpCallSummary>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub client_statuses: Vec<McpClientSetupStatus>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpGatewayReportResponse {
    pub ok: bool,
    pub calls_accepted: usize,
    pub config_version: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpMachineDetailResponse {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    pub online: bool,
    pub config_version: i64,
    pub summary: McpMachineSummary,
    pub device_override: McpDeviceOverride,
    pub upstreams: Vec<McpUpstreamRuntime>,
    pub active_sessions: Vec<McpActiveSession>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub client_statuses: Vec<McpClientSetupStatus>,
    pub updated_at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpMachineOverviewItem {
    pub machine_id: String,
    pub machine_name: String,
    pub platform: String,
    pub online: bool,
    pub summary: McpMachineSummary,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpMachinesOverviewResponse {
    pub config_version: i64,
    pub machines: Vec<McpMachineOverviewItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpMutationResponse {
    pub ok: bool,
    pub version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings: Option<McpGatewaySettings>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream: Option<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<McpProject>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_override: Option<McpDeviceOverride>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<McpSecretMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<McpEntryToken>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_override: Option<McpToolOverride>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpAgentVisibilityBatchItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    pub upstream_id: String,
    pub enabled: bool,
    /// 为 `true` 且指定 `machine_id` 时移除该设备对应代理覆写；`machine_id` 为空时一并清理全设备该代理覆写。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub clear_device_override: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpAgentVisibilityBatchRequest {
    pub client_id: String,
    pub items: Vec<McpAgentVisibilityBatchItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpAgentVisibilityBatchResponse {
    pub ok: bool,
    pub version: i64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub updated_upstreams: Vec<McpUpstreamTemplate>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub updated_overrides: Vec<McpDeviceOverride>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpUpstreamsListResponse {
    pub version: i64,
    pub items: Vec<McpUpstreamTemplate>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpProjectsListResponse {
    pub version: i64,
    pub items: Vec<McpProject>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpSecretsListResponse {
    pub version: i64,
    pub items: Vec<McpSecretMeta>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpEntryTokensListResponse {
    pub version: i64,
    pub items: Vec<McpEntryToken>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpToolOverridesListResponse {
    pub version: i64,
    pub items: Vec<McpToolOverride>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpCommandPayload {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub service_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_id: Option<String>,
    #[serde(default)]
    pub archive_old_mcps: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub archive_keys: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_latest: Option<usize>,
    #[serde(default)]
    pub include_candidates: bool,
    #[serde(default)]
    pub force: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub imports: Vec<McpImportSelection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schema(value_type = Option<Object>)]
    pub arguments: Option<serde_json::Value>,
    #[serde(default)]
    pub dry_run: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_lines: Option<usize>,
    #[serde(default)]
    pub include_always_on: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub session_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub proxy: Option<McpProxyConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub test_url: Option<String>,
}

/// 实时路由订阅流中的单次工具调用事件（开始执行 / 执行完成）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpLiveCallEvent {
    pub call_id: String,
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    pub upstream_id: String,
    pub service_id: String,
    pub tool_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_tool_name: Option<String>,
    pub phase: McpLiveCallPhase,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<McpCallStatus>,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_summary: Option<String>,
    pub started_at_ms: TimestampMs,
    pub at_ms: TimestampMs,
}

/// 远程 MCP 工具调用结果内容块（与 Flutter `MCPToolContentBlock` 契约对齐）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpToolContentBlock {
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// 远程 `mcp_test_tool` / `mcp_replay_call` 执行结果（与 Flutter `MCPToolTestResult` 契约对齐）。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpToolTestResult {
    pub ok: bool,
    #[serde(default)]
    pub dry_run: bool,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default)]
    pub service_id: String,
    #[serde(default)]
    pub resolved_upstream: String,
    #[serde(default)]
    pub resolved_tool: String,
    #[serde(default)]
    pub effective_name: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub content: Vec<McpToolContentBlock>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schema(value_type = Option<Object>)]
    pub structured_content: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub redacted_request: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub redacted_response: Option<String>,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 远程 `mcp_test_upstream` 探测结果（与 Flutter `MCPUpstreamTestResult` 契约对齐）。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct McpUpstreamTestResult {
    pub ok: bool,
    pub service_id: String,
    pub transport: String,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instructions: Option<String>,
    #[serde(default)]
    pub tool_count: usize,
    #[serde(default)]
    pub estimated_tokens: usize,
    #[serde(default)]
    pub tools: Vec<McpCatalogToolItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 远程 `mcp_get_service_logs` 单条日志记录。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpServiceLogEntryDto {
    pub timestamp_ms: TimestampMs,
    pub stream: String,
    pub line: String,
}

/// 远程 `mcp_get_service_logs` 返回载荷。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpServiceLogsResult {
    pub service_id: String,
    #[serde(default)]
    pub entries: Vec<McpServiceLogEntryDto>,
    #[serde(default)]
    pub total: usize,
    #[serde(default)]
    pub capacity: usize,
    #[serde(default)]
    pub truncated: bool,
}

/// 远程 `mcp_wake_service` / `mcp_sleep_service` / `mcp_sleep_all_services` 返回载荷。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpLifecycleActionResult {
    pub ok: bool,
    pub action: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub service_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub health: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lifecycle: Option<McpManagedServiceStatus>,
    #[serde(default)]
    pub slept_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 远程 `mcp_flush_prefix_cache` 返回载荷。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpFlushPrefixCacheResult {
    pub ok: bool,
    pub synced_sessions: usize,
    pub active_sessions: usize,
    pub config_version: i64,
}

/// 远程 `mcp_list_snapshots` 返回载荷。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientSnapshotsResult {
    #[serde(default)]
    pub items: Vec<McpClientSnapshot>,
}

/// 远程 `mcp_get_snapshot` 返回载荷。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientSnapshotContent {
    pub snapshot: McpClientSnapshot,
    #[serde(default)]
    pub snapshot_content: String,
    #[serde(default)]
    pub current_content: String,
    #[serde(default)]
    pub restored_preview_content: String,
    #[serde(default)]
    pub snapshot_bytes: usize,
    #[serde(default)]
    pub current_bytes: usize,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default)]
    pub binary: bool,
}

/// 远程 `mcp_restore_snapshot` 返回载荷。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientRestoreResult {
    pub ok: bool,
    pub restored_id: String,
    pub client: String,
    pub target_path: String,
    #[serde(default)]
    pub removed_file: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pre_restore_snapshot_id: Option<String>,
    #[serde(default)]
    pub already_matched: bool,
    #[serde(default)]
    pub reused_existing_backup: bool,
    #[serde(default)]
    pub backup_created: bool,
}

/// 远程 `mcp_delete_snapshots` 返回载荷。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct McpClientDeleteSnapshotsResult {
    pub ok: bool,
    pub deleted_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
}
