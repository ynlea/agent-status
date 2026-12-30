use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::common::TimestampMs;
use crate::mcp::McpCommandPayload;
use crate::quota::QuotaDiagnostic;
use crate::skill::SkillCommandPayload;

pub const COMMAND_APP_MONITOR: &str = "monitor";

/// 远程运维命令类型全集（覆盖平滑自更新、渠道开关、用量重扫、额度刷新、MCP 与技能运维）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum CommandType {
    SelfUpdate,
    UpdateUsageConfig,
    RescanUsage,
    GetUsageConfig,
    GetStatusConfig,
    SetupStatusHooks,
    RefreshQuota,
    GetQuotaConfig,
    UpdateQuotaConfig,
    McpSyncConfig,
    McpGetStatus,
    McpScanClients,
    McpPreviewClient,
    McpApplyClient,
    McpUnapplyClient,
    McpListSnapshots,
    McpGetSnapshot,
    McpRestoreSnapshot,
    McpDeleteSnapshots,
    McpImportClients,
    McpTestUpstream,
    McpTestTool,
    McpReplayCall,
    McpGetCallDetail,
    McpGetServiceLogs,
    McpClearServiceLogs,
    McpWakeService,
    McpSleepService,
    McpSleepAllServices,
    McpFlushPrefixCache,
    McpDetectProxy,
    McpTestProxy,
    SkillScan,
    SkillImportCommit,
    SkillPreviewApply,
    SkillFetchSource,
    SkillReadFile,
    SkillResolveConflict,
    SkillCheckUpdates,
    SkillListSnapshots,
    SkillRestoreSnapshot,
    FsListDirs,
}

/// 远程命令执行状态枚举。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum CommandStatus {
    #[default]
    Queued,
    Running,
    Succeeded,
    Failed,
    RolledBack,
    TimedOut,
    Cancelled,
}

impl CommandStatus {
    pub const fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Succeeded | Self::Failed | Self::RolledBack | Self::TimedOut | Self::Cancelled
        )
    }
}

/// 自更新与技能长耗时命令的中间进度阶段枚举。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum CommandStage {
    Queued,
    Downloading,
    Verifying,
    Restarting,
    AwaitingOnline,
    Fetching,
    Auditing,
    Unpacking,
    Syncing,
    Completed,
    RolledBack,
    Failed,
}

/// 远程命令强类型参数载荷。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct CommandPayload {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub download_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_disabled_agents: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub report_interval_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_interval_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_discover_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_wsl_mode: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub usage_dirs: BTreeMap<String, String>,
    #[serde(default)]
    pub clear_usage_dirs: bool,
    #[serde(default)]
    pub reset_cursors: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rescan_from_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rescan_to_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub autostart_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_disabled_agents: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub status_modes: BTreeMap<String, String>,
    #[serde(default)]
    pub clear_status_modes: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub install_agents: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub uninstall_agents: Vec<String>,
    #[serde(default)]
    pub install_all: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_disabled_agents: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_interval_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp: Option<Box<McpCommandPayload>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skill: Option<Box<SkillCommandPayload>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fs_path: Option<String>,
    #[serde(default)]
    pub fs_show_hidden: bool,
}

/// 单台设备的远程运维命令记录。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct MachineCommand {
    pub id: String,
    pub machine_id: String,
    pub app: String,
    #[serde(rename = "type")]
    pub command_type: CommandType,
    #[serde(default)]
    pub payload: CommandPayload,
    pub status: CommandStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage: Option<CommandStage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage_message: Option<String>,
    #[serde(default)]
    pub progress: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_json: Option<String>,
    pub created_at_ms: TimestampMs,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lease_until_ms: Option<TimestampMs>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct EnqueueCommandRequest {
    #[serde(default = "default_monitor_app")]
    pub app: String,
    #[serde(rename = "type")]
    pub command_type: CommandType,
    #[serde(default)]
    pub payload: CommandPayload,
}

fn default_monitor_app() -> String {
    String::from(COMMAND_APP_MONITOR)
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct EnqueueCommandResponse {
    pub command_id: String,
    pub status: CommandStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<MachineCommand>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct CommandsPullRequest {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct CommandsPullResponse {
    pub commands: Vec<MachineCommand>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct CommandProgressRequest {
    pub machine_id: String,
    pub stage: CommandStage,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage_message: Option<String>,
    #[serde(default)]
    pub progress: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extend_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_json: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct CommandResultRequest {
    pub machine_id: String,
    pub status: CommandStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage: Option<CommandStage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_json: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct CommandListQuery {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, rename = "type", skip_serializing_if = "Option::is_none")]
    pub command_type: Option<CommandType>,
    #[serde(default)]
    pub active_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recent_sec: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct CommandListResponse {
    pub commands: Vec<MachineCommand>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct BatchUpgradeTarget {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub download_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct BatchUpgradeRequest {
    pub targets: Vec<BatchUpgradeTarget>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct BatchUpgradeResponse {
    pub commands: Vec<MachineCommand>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skipped: Vec<String>,
}

/// 中心服务端本地软件源缓存的单一平台发布资产描述。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ReleaseAsset {
    pub name: String,
    pub os: String,
    pub arch: String,
    #[serde(default)]
    pub size: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    pub proxy_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub download_url: Option<String>,
}

/// 本地软件源缓存元数据响应（`GET /api/v2/releases/latest`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ReleaseInfoResponse {
    pub version: String,
    pub tag: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
    pub assets: Vec<ReleaseAsset>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub app_assets: Vec<ReleaseAsset>,
}

/// 历史发布单条更新日志摘要（`GET /api/v2/releases`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ReleaseHistoryItem {
    pub version: String,
    pub tag: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at_ms: Option<TimestampMs>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
}

/// 历史发布版本与更新日志列表响应（`GET /api/v2/releases`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ReleaseHistoryResponse {
    pub items: Vec<ReleaseHistoryItem>,
}

/// 代理状态探测范式枚举。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum AgentParadigm {
    Hook,
    SpecialHook,
    Plugin,
    StructuredLog,
    Passive,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum AgentStatusMode {
    #[default]
    Auto,
    Hook,
    File,
    Off,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorUsageConfigSnapshot {
    pub version: String,
    pub os: String,
    pub arch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    pub usage_enabled: bool,
    pub report_interval_sec: u32,
    pub usage_interval_sec: u32,
    pub usage_discover_sec: u32,
    pub quota_enabled: bool,
    pub quota_interval_sec: u32,
    pub command_poll_sec: u32,
    pub autostart_enabled: bool,
    pub usage_disabled_agents: Vec<String>,
    pub usage_wsl_mode: String,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub usage_dirs: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorStatusAgentInfo {
    pub agent: String,
    pub paradigm: AgentParadigm,
    pub installed: bool,
    pub hook_installed: bool,
    pub supports_hook: bool,
    pub supports_confirm: bool,
    pub supports_done: bool,
    pub supports_subagent: bool,
    pub mode: AgentStatusMode,
    pub disabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorStatusOpResult {
    pub agent: String,
    pub action: String,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorStatusConfigSnapshot {
    pub version: String,
    pub os: String,
    pub arch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub markers_dir: Option<String>,
    pub status_disabled_agents: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub status_modes: BTreeMap<String, String>,
    pub agents: Vec<MonitorStatusAgentInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub results: Vec<MonitorStatusOpResult>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorQuotaConfigSnapshot {
    pub version: String,
    pub os: String,
    pub arch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    pub quota_enabled: bool,
    pub quota_interval_sec: u32,
    pub quota_disabled_agents: Vec<String>,
    pub supported_agents: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub diagnostics: Vec<QuotaDiagnostic>,
}

/// `qingya doctor --json` 本机权限、信号往返与钩子诊断报告。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct DoctorReport {
    pub ok: bool,
    pub version: String,
    pub binary_path: String,
    pub binary_exists: bool,
    pub markers_dir: String,
    pub markers_writable: bool,
    pub marker_round_trip: bool,
    pub installed_agents: usize,
    pub hooked_agents: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}
