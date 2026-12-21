use serde::{Deserialize, Deserializer, Serialize, Serializer};
use utoipa::ToSchema;

use crate::common::{format_rfc3339_ms, parse_flex_timestamp_ms, TimestampMs};
use crate::mcp::McpMachineSummary;
use crate::usage::UsageMetrics;

/// 一次性设备配对令牌默认有效期：10 分钟（600 秒）。
pub const DEFAULT_PAIRING_TTL_SEC: u32 = 600;

/// 会话四态枚举，判序优先级严格满足 `Confirm > Working > Done > Idle`。
#[derive(
    Debug,
    Clone,
    Copy,
    Default,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    Hash,
    Serialize,
    Deserialize,
    ToSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum SessionState {
    #[default]
    Idle = 1,
    Done = 2,
    Working = 3,
    Confirm = 4,
}

impl SessionState {
    /// 返回显式数值优先级（4 > 3 > 2 > 1）。
    pub const fn priority(self) -> u8 {
        self as u8
    }

    /// 映射客户端指示灯颜色。
    pub const fn color(self) -> &'static str {
        match self {
            Self::Confirm => "red",
            Self::Working => "yellow",
            Self::Done => "green",
            Self::Idle => "empty",
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Confirm => "confirm",
            Self::Working => "working",
            Self::Done => "done",
            Self::Idle => "idle",
        }
    }
}

/// 会话状态判定可信度：钩子/插件直报为 `exact`，文件时间被动推断为 `inferred`。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum StateConfidence {
    #[default]
    Exact,
    Inferred,
}

/// 单个活跃或刚结束的编码代理会话快照。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct Session {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    pub agent: String,
    pub session_id: String,
    pub display_name: String,
    pub state: SessionState,
    #[serde(default)]
    pub confidence: StateConfidence,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attention_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_assistant_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    pub updated_at_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_ms: Option<TimestampMs>,
    #[serde(default)]
    pub real_usage: i64,
}

/// 采集端设备实体。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct Machine {
    pub machine_id: String,
    pub machine_name: String,
    #[serde(default)]
    pub name_locked: bool,
    pub platform: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_sha256: Option<String>,
    pub online: bool,
    pub last_seen_at_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_gateway: Option<McpMachineSummary>,
}

/// 采集端心跳与活跃会话上报请求（`POST /api/v2/report`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ReportRequest {
    pub machine_id: String,
    pub machine_name: String,
    pub platform: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_sha256: Option<String>,
    #[serde(default)]
    pub sessions: Vec<Session>,
    pub reported_at_ms: TimestampMs,
    #[serde(default = "default_true")]
    pub full_snapshot: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_gateway: Option<McpMachineSummary>,
}

/// 心跳上报响应，同时捎带配置版本与待执行命令数以减少轮询。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ReportResponse {
    pub ok: bool,
    pub changed: usize,
    pub server_time_ms: TimestampMs,
    #[serde(default)]
    pub pending_commands: usize,
    #[serde(default)]
    pub mcp_config_version: i64,
    #[serde(default)]
    pub skill_config_version: i64,
}

/// 新版监测流同步模式。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SessionSyncMode {
    Baseline,
    Delta,
}

/// 会话唯一键，用于增量删除，避免把完整会话对象放进删除列表。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionKey {
    pub agent: String,
    pub session_id: String,
}

/// 新版监测端基线或增量同步请求（`POST /api/v2/sessions/sync`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionSyncRequest {
    pub sync_protocol_version: u32,
    pub mode: SessionSyncMode,
    pub machine_id: String,
    #[serde(default)]
    pub machine_name: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_sha256: Option<String>,
    pub generation: String,
    pub sequence: u64,
    pub reported_at_ms: TimestampMs,
    #[serde(default)]
    pub sessions: Vec<Session>,
    #[serde(default)]
    pub removed: Vec<SessionKey>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_gateway: Option<McpMachineSummary>,
}

/// 新版监测流同步响应。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionSyncResponse {
    pub ok: bool,
    pub accepted_sequence: u64,
    pub server_generation: String,
    pub resync_required: bool,
    pub server_time_ms: TimestampMs,
    #[serde(default)]
    pub pending_commands: usize,
    #[serde(default)]
    pub mcp_config_version: i64,
    #[serde(default)]
    pub skill_config_version: i64,
}

/// 轻量设备心跳请求（不携带会话快照）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorHeartbeatRequest {
    pub sync_protocol_version: u32,
    pub machine_id: String,
    #[serde(default)]
    pub machine_name: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_sha256: Option<String>,
    pub generation: String,
    pub last_sequence: u64,
    #[serde(default)]
    pub session_count: usize,
    pub reported_at_ms: TimestampMs,
}

/// 轻量设备心跳响应。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorHeartbeatResponse {
    pub ok: bool,
    pub server_generation: String,
    pub accepted_sequence: u64,
    pub resync_required: bool,
    pub server_time_ms: TimestampMs,
    #[serde(default)]
    pub pending_commands: usize,
    #[serde(default)]
    pub mcp_config_version: i64,
    #[serde(default)]
    pub skill_config_version: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MachineListResponse {
    pub machines: Vec<Machine>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct RenameMachineRequest {
    pub machine_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct RenameMachineResponse {
    pub machine: Machine,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct DeleteMachineResponse {
    pub ok: bool,
    pub machine_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MachineSessionsResponse {
    pub machine_id: String,
    pub sessions: Vec<Session>,
}

/// 会话状态流转历史记录。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct HistoryEntry {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    pub agent: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_state: Option<SessionState>,
    pub to_state: SessionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default)]
    pub duration_sec: i64,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct HistoryQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct HistoryListResponse {
    pub items: Vec<HistoryEntry>,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

/// 申请 10 分钟一次性配对令牌请求（`POST /api/v2/pairing/tokens`）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct CreatePairingTokenRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ttl_seconds: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct PairingTokenResponse {
    pub token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub expires_at_ms: TimestampMs,
    pub ttl_seconds: u32,
    pub server_url: String,
    pub linux_cmd: String,
    pub windows_cmd: String,
}

/// 采集端兑换一次性配对令牌请求（`POST /api/v2/pairing/exchange`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ExchangePairingTokenRequest {
    pub token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ExchangePairingTokenResponse {
    pub server_url: String,
    pub key: String,
    pub machine_id: String,
    pub machine_name: String,
}

/// 归档会话历史排序维度。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum SessionHistorySort {
    #[default]
    LastAt,
    RealUsage,
    Cost,
    Duration,
    Tps,
}

/// 支持子代理合并（`rollup_subagents`）与游标分页的归档会话历史查询。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionHistoryQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_ms: Option<TimestampMs>,
    #[serde(default)]
    pub sort: SessionHistorySort,
    #[serde(default = "default_true")]
    pub rollup_subagents: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offset: Option<usize>,
}

/// 单条归档会话（含子代理折叠后的累计词元与耗时）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SessionHistoryItem {
    pub machine_id: String,
    pub machine_name: String,
    pub agent: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<String>,
    pub first_at_ms: TimestampMs,
    pub last_at_ms: TimestampMs,
    pub duration_sec: i64,
    pub turn_count: i64,
    pub subagent_count: i64,
    #[serde(flatten)]
    pub metrics: UsageMetrics,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct SessionHistoryResponse {
    pub items: Vec<SessionHistoryItem>,
    pub total: usize,
    pub limit: usize,
    #[serde(default)]
    pub offset: usize,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

/// 9 类统一钩子生命周期事件词表。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum CanonicalHookEventKind {
    SessionStart,
    TurnStart,
    ToolStart,
    ToolEnd,
    ToolFail,
    ConfirmNeeded,
    ConfirmResolved,
    TurnDone,
    SessionEnd,
    Noop,
}

/// `~/.agent-status/markers/<agent>/<session_hash>.json` 本地原子信号文件结构。
/// 落盘时以 RFC3339 写出 `updated_at`，读取时同时兼容 JS 插件写出的 ISO 字符串与毫秒整数。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MarkerEntry {
    pub agent: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    pub state: SessionState,
    #[serde(default)]
    pub confidence: StateConfidence,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attention_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_assistant_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(with = "rfc3339_or_epoch_ms")]
    pub updated_at: TimestampMs,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub pending_approvals: u32,
    #[serde(default, skip_serializing_if = "is_false")]
    pub stop_fully_idle: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub waiting_background: bool,
}

const fn default_true() -> bool {
    true
}

const fn is_false(v: &bool) -> bool {
    !*v
}

const fn is_zero_u32(v: &u32) -> bool {
    *v == 0
}

pub(crate) mod rfc3339_or_epoch_ms {
    use super::{
        format_rfc3339_ms, parse_flex_timestamp_ms, Deserialize, Deserializer, Serializer,
        TimestampMs,
    };

    pub fn serialize<S>(ts_ms: &TimestampMs, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&format_rfc3339_ms(*ts_ms))
    }

    pub fn deserialize<'de, D>(deserializer: D) -> Result<TimestampMs, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = serde_json::Value::deserialize(deserializer)?;
        parse_flex_timestamp_ms(&value)
            .ok_or_else(|| serde::de::Error::custom("invalid RFC3339 or epoch timestamp"))
    }
}
