use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

use crate::command::{CommandStage, CommandStatus, MachineCommand};
use crate::common::TimestampMs;
use crate::error::ErrorDetail;
use crate::mcp::{McpLiveCallEvent, McpMachineSummary};
use crate::quota::QuotaWindowKind;
use crate::session::{Machine, Session, SessionState, StateConfidence};
use crate::skill::SkillMachineStatus;

/// `/api/v2/ws` 统一双向实时推送事件信封（合并状态刷新、额度预警、命令下发与回执、MCP 与技能推流）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct WsEnvelope {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    pub at_ms: TimestampMs,
    #[serde(flatten)]
    pub event: WsEvent,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
#[serde(tag = "type", content = "payload", rename_all = "snake_case")]
pub enum WsEvent {
    SessionUpsert(Session),
    SessionRemove(SessionRemovedPayload),
    Notification(NotificationPayload),
    MachineOnline(Machine),
    MachineOffline(Machine),
    MachineDeleted(MachineDeletedPayload),
    UsageUpdated(UsageUpdatedPayload),
    QuotaUpdated(QuotaUpdatedPayload),
    QuotaAlert(QuotaAlertPayload),
    CommandUpdated(Box<MachineCommand>),
    MonitorCommand(Box<MachineCommand>),
    MonitorCommandAck(MonitorCommandAckPayload),
    MonitorHello(MonitorHelloPayload),
    McpConfigUpdated(WsConfigUpdatedPayload),
    McpStatusUpdated(WsMcpStatusUpdatedPayload),
    McpCallsUpdated(WsMcpCallsUpdatedPayload),
    McpLiveWatch(WsMcpLiveWatchPayload),
    McpLiveCall(McpLiveCallEvent),
    McpLiveSnapshot(WsMcpLiveSnapshotPayload),
    SkillConfigUpdated(WsConfigUpdatedPayload),
    SkillStatusUpdated(WsSkillStatusUpdatedPayload),
    Error(ErrorDetail),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct SessionRemovedPayload {
    pub machine_id: String,
    pub agent: String,
    pub session_id: String,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MachineDeletedPayload {
    pub machine_id: String,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct UsageUpdatedPayload {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agents: Vec<String>,
    pub accepted: usize,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct QuotaUpdatedPayload {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agents: Vec<String>,
    pub count: usize,
    pub at_ms: TimestampMs,
}

/// 订阅额度低水位预警推送载荷。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, ToSchema)]
pub struct QuotaAlertPayload {
    pub machine_id: String,
    pub agent: String,
    pub account_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_label: Option<String>,
    pub bucket_id: String,
    pub window: QuotaWindowKind,
    pub remaining_pct: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at_ms: Option<TimestampMs>,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct NotificationPayload {
    pub machine_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_name: Option<String>,
    pub agent: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    pub state: SessionState,
    #[serde(default)]
    pub confidence: StateConfidence,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attention_reason: Option<String>,
    pub color: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    pub at_ms: TimestampMs,
}

/// 采集端在统一双向通道上行汇报的远程命令进度或最终回执。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorCommandAckPayload {
    pub command_id: String,
    pub machine_id: String,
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
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct MonitorHelloPayload {
    pub machine_id: String,
    pub machine_name: String,
    pub platform: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct WsConfigUpdatedPayload {
    pub version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct WsMcpStatusUpdatedPayload {
    pub machine_id: String,
    pub summary: McpMachineSummary,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct WsMcpCallsUpdatedPayload {
    pub machine_id: String,
    pub accepted: usize,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct WsMcpLiveWatchPayload {
    pub machine_id: String,
    pub active: bool,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct WsMcpLiveSnapshotPayload {
    pub machine_id: String,
    pub in_flight: Vec<McpLiveCallEvent>,
    pub at_ms: TimestampMs,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct WsSkillStatusUpdatedPayload {
    pub machine_id: String,
    pub status: SkillMachineStatus,
    pub at_ms: TimestampMs,
}
