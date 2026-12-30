//! 轻芽 v2 存储层契约与 `SQLite` 实现：六大干净域表（设备与配对、会话与归档历史、幂等用量与按日预聚合、订阅额度快照、技能元数据与引用、MCP 网关与加密密钥库）。

use std::collections::HashSet;

use core_types::command::{
    CommandListQuery, CommandProgressRequest, CommandResultRequest, EnqueueCommandRequest,
    MachineCommand,
};
use core_types::common::TimestampMs;
use core_types::mcp::{
    McpAgentVisibilityBatchRequest, McpAgentVisibilityBatchResponse, McpAnalyticsQuery,
    McpAnalyticsResponse, McpCallsListResponse, McpCallsQuery, McpClientImportResult,
    McpConfigSnapshot, McpConfigSyncEnvelope, McpDeviceOverride, McpEntryToken,
    McpEntryTokenUpsertRequest, McpGatewayReportRequest, McpGatewaySettings,
    McpImportCommitRequest, McpMachineDetailResponse, McpMachinesOverviewResponse, McpProject,
    McpSecretMeta, McpToolOverride, McpUpstreamTemplate,
};
use core_types::quota::{
    QuotaListResponse, QuotaQuery, QuotaReportRequest, QuotaWindowUsageRequest,
    QuotaWindowUsageResponse,
};
use core_types::session::{
    HistoryEntry, HistoryListResponse, HistoryQuery, Machine, MonitorHeartbeatRequest,
    MonitorHeartbeatResponse, ReportRequest, Session, SessionHistoryQuery, SessionHistoryResponse,
    SessionSyncRequest, SessionSyncResponse,
};
use core_types::skill::{
    SkillAssignment, SkillConfigSnapshot, SkillConfigSyncEnvelope, SkillImportCommitRequest,
    SkillImportCommitResponse, SkillMachineStatus, SkillMachinesOverviewResponse, SkillRecord,
    SkillReportRequest, SkillSettings, SkillSource,
};
use core_types::usage::{
    ModelPriceInfo, SessionUsageQuery, SessionUsageResponse, UsageBreakdownResponse,
    UsageEventsQuery, UsageEventsResponse, UsageHeatmapQuery, UsageHeatmapResponse,
    UsageInsightQuery, UsageInsightResponse, UsageQuery, UsageRankingsQuery, UsageRankingsResponse,
    UsageReportRequest, UsageReportResponse, UsageRhythmQuery, UsageRhythmResponse,
    UsageSummaryResponse, UsageTrendsQuery, UsageTrendsResponse,
};
use thiserror::Error;

pub mod commands;
pub mod crypto;
pub mod devices;
pub mod insight;
pub mod mcp;
pub mod pricing;
pub mod quotas;
pub mod schema;
pub mod skills;
pub mod sqlite;
pub mod sync;
pub mod timing;
pub mod usage;

pub use sqlite::SqliteStore;

pub const SCHEMA_VERSION: u32 = 4;

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("设备不存在: {0}")]
    MachineNotFound(String),

    #[error("远程命令不存在: {0}")]
    CommandNotFound(String),

    #[error("技能记录不存在: {0}")]
    SkillNotFound(String),

    #[error("MCP 资源不存在: {0}")]
    McpNotFound(String),

    #[error("该设备已有正在执行的平滑自更新任务")]
    UpgradeInProgress(Box<MachineCommand>),

    #[error("资源版本或唯一键冲突: {0}")]
    Conflict(String),

    #[error("非法存储请求参数: {0}")]
    InvalidInput(String),

    #[error("中心密钥库主密钥未配置")]
    SecretKeyMissing,

    #[error("凭据加解密失败: {0}")]
    Crypto(String),

    #[error("SQLite 数据库操作错误: {0}")]
    Database(#[from] rusqlite::Error),

    #[error("JSON 序列化失败: {0}")]
    Json(#[from] serde_json::Error),

    #[error("文件系统操作错误: {0}")]
    Io(#[from] std::io::Error),
}

/// 定时巡检清理离线设备与过期历史的结果，用于实时广播设备下线与会话重置。
#[derive(Debug, Clone, Default)]
pub struct CleanupResult {
    pub history_deleted: usize,
    pub offline_machines: Vec<Machine>,
    pub reset_sessions: Vec<Session>,
}

/// 心跳上报持久化结果（含更新/新增会话、全量快照裁剪移除的 `(agent, session_id)` 及此前是否在线）。
#[derive(Debug, Clone, Default)]
pub struct ApplyReportOutcome {
    pub changed: Vec<Session>,
    pub removed_sessions: Vec<(String, String)>,
    pub was_online: bool,
}

#[derive(Debug, Clone, Default)]
pub struct ApplySessionSyncOutcome {
    pub response: Option<SessionSyncResponse>,
    pub changed: Vec<Session>,
    pub removed_sessions: Vec<(String, String)>,
    pub was_online: bool,
}

/// 设备、心跳与 10 分钟一次性配对存储边界。
pub trait DeviceStore: Send + Sync {
    fn apply_report(&self, req: &ReportRequest) -> Result<(Vec<Session>, bool), StoreError> {
        let out = self.apply_report_detailed(req)?;
        Ok((out.changed, out.was_online))
    }
    fn apply_report_detailed(&self, req: &ReportRequest) -> Result<ApplyReportOutcome, StoreError>;
    fn apply_report_tx(
        &self,
        tx: &rusqlite::Transaction<'_>,
        req: &ReportRequest,
    ) -> Result<ApplyReportOutcome, StoreError>;
    fn apply_session_sync(
        &self,
        req: &SessionSyncRequest,
    ) -> Result<ApplySessionSyncOutcome, StoreError>;
    fn apply_monitor_heartbeat(
        &self,
        req: &MonitorHeartbeatRequest,
    ) -> Result<MonitorHeartbeatResponse, StoreError>;
    fn get_machine(&self, machine_id: &str) -> Result<Option<Machine>, StoreError>;
    fn list_machines(&self) -> Result<Vec<Machine>, StoreError>;
    fn rename_machine(&self, machine_id: &str, name: &str) -> Result<Machine, StoreError>;
    fn delete_machine(&self, machine_id: &str) -> Result<(), StoreError>;
    fn create_pairing_token(
        &self,
        ttl_sec: u32,
        label: Option<&str>,
    ) -> Result<(String, TimestampMs), StoreError>;
    fn consume_pairing_token(&self, raw_token: &str, machine_id: &str) -> Result<bool, StoreError>;
    fn exchange_pairing_token(
        &self,
        raw_token: &str,
        machine_id: Option<&str>,
        machine_name: Option<&str>,
        platform: Option<&str>,
        arch: Option<&str>,
    ) -> Result<Option<(String, String)>, StoreError>;
    fn cleanup_stale(
        &self,
        history_ttl_sec: i64,
        history_max: usize,
        machine_offline_after_sec: i64,
        now_ms: TimestampMs,
    ) -> Result<CleanupResult, StoreError>;
}

/// 活跃会话、状态流转历史与合并子代理归档会话存储边界。
pub trait SessionStore: Send + Sync {
    fn list_sessions(&self, machine_id: &str) -> Result<Vec<Session>, StoreError>;
    fn list_history(&self, query: &HistoryQuery) -> Result<HistoryListResponse, StoreError>;
    fn list_history_entries(&self, limit: usize) -> Result<Vec<HistoryEntry>, StoreError>;
    fn list_session_history(
        &self,
        query: &SessionHistoryQuery,
    ) -> Result<SessionHistoryResponse, StoreError>;
    fn rebuild_session_rollups(&self) -> Result<(), StoreError>;
}

/// 幂等用量落库、按日/小时预聚合、热力图、节律、多维排行榜与公开价表存储边界。
pub trait UsageStore: Send + Sync {
    fn apply_usage_report(
        &self,
        req: &UsageReportRequest,
    ) -> Result<UsageReportResponse, StoreError>;
    fn usage_summary(&self, query: &UsageQuery) -> Result<UsageSummaryResponse, StoreError>;
    fn usage_trends(&self, query: &UsageTrendsQuery) -> Result<UsageTrendsResponse, StoreError>;
    fn usage_heatmap(&self, query: &UsageHeatmapQuery) -> Result<UsageHeatmapResponse, StoreError>;
    fn usage_rhythm(&self, query: &UsageRhythmQuery) -> Result<UsageRhythmResponse, StoreError>;
    fn usage_rankings(
        &self,
        query: &UsageRankingsQuery,
    ) -> Result<UsageRankingsResponse, StoreError>;
    fn usage_breakdown(&self, query: &UsageQuery) -> Result<UsageBreakdownResponse, StoreError>;
    fn usage_insight(&self, query: &UsageInsightQuery) -> Result<UsageInsightResponse, StoreError>;
    fn session_usage(&self, query: &SessionUsageQuery) -> Result<SessionUsageResponse, StoreError>;
    fn list_usage_events(
        &self,
        query: &UsageEventsQuery,
    ) -> Result<UsageEventsResponse, StoreError>;
    fn lookup_model_price(&self, model_id: &str) -> Result<Option<ModelPriceInfo>, StoreError>;
    fn upsert_model_price(&self, price: &ModelPriceInfo, source: &str) -> Result<(), StoreError>;
    fn upsert_model_prices_batch(
        &self,
        prices: &[ModelPriceInfo],
        source: &str,
    ) -> Result<usize, StoreError>;
    /// 批量写入公开价表但不立即触发全量汇总重算；返回 `(写入条数, 是否发生费率变化)`。
    fn upsert_model_prices_batch_no_rebuild(
        &self,
        prices: &[ModelPriceInfo],
        source: &str,
    ) -> Result<(usize, bool), StoreError> {
        let count = self.upsert_model_prices_batch(prices, source)?;
        Ok((count, count > 0))
    }
    fn list_model_prices(&self) -> Result<Vec<ModelPriceInfo>, StoreError>;
}

/// 15 渠道订阅额度快照与限额窗口本地用量核对存储边界。
pub trait QuotaStore: Send + Sync {
    fn apply_quota_report(&self, req: &QuotaReportRequest) -> Result<usize, StoreError>;
    fn list_quotas(&self, query: &QuotaQuery) -> Result<QuotaListResponse, StoreError>;
    fn quota_window_usage(
        &self,
        req: &QuotaWindowUsageRequest,
    ) -> Result<QuotaWindowUsageResponse, StoreError>;
}

/// 远程运维命令队列、单机串行租约与升级上线确认存储边界。
pub trait CommandStore: Send + Sync {
    fn enqueue_command(
        &self,
        machine_id: &str,
        req: &EnqueueCommandRequest,
    ) -> Result<MachineCommand, StoreError>;
    fn pull_commands(
        &self,
        machine_id: &str,
        limit: usize,
    ) -> Result<Vec<MachineCommand>, StoreError>;
    fn count_pending_commands(&self, machine_id: &str) -> Result<usize, StoreError>;
    fn update_command_progress(
        &self,
        command_id: &str,
        req: &CommandProgressRequest,
    ) -> Result<MachineCommand, StoreError>;
    fn complete_command(
        &self,
        command_id: &str,
        req: &CommandResultRequest,
    ) -> Result<MachineCommand, StoreError>;
    fn confirm_self_update_online(
        &self,
        machine_id: &str,
        version: Option<&str>,
        binary_sha256: Option<&str>,
        now_ms: TimestampMs,
    ) -> Result<Option<MachineCommand>, StoreError>;
    fn get_command(&self, command_id: &str) -> Result<MachineCommand, StoreError>;
    fn list_commands(&self, query: &CommandListQuery) -> Result<Vec<MachineCommand>, StoreError>;
    fn expire_commands(&self, now_ms: TimestampMs) -> Result<Vec<MachineCommand>, StoreError>;
}

/// 技能中心库元数据、内容寻址归档包、分配矩阵、私有源与同步信封存储边界。
pub trait SkillStore: Send + Sync {
    fn get_skill_config_snapshot(&self) -> Result<SkillConfigSnapshot, StoreError>;
    fn get_skill_config_version(&self) -> Result<i64, StoreError>;
    fn get_skill_settings(&self) -> Result<SkillSettings, StoreError>;
    fn update_skill_settings(
        &self,
        settings: &SkillSettings,
    ) -> Result<(SkillSettings, i64), StoreError>;
    fn list_skill_records(&self) -> Result<Vec<SkillRecord>, StoreError>;
    fn get_skill_record(&self, id: &str) -> Result<SkillRecord, StoreError>;
    fn upsert_skill_record(&self, rec: &SkillRecord) -> Result<(SkillRecord, i64), StoreError>;
    fn delete_skill_record(&self, id: &str) -> Result<i64, StoreError>;
    fn list_skill_assignments(&self) -> Result<Vec<SkillAssignment>, StoreError>;
    fn upsert_skill_assignment(
        &self,
        assignment: &SkillAssignment,
    ) -> Result<(SkillAssignment, i64), StoreError>;
    fn batch_upsert_skill_assignments(
        &self,
        items: &[SkillAssignment],
        clear_machine_overrides: bool,
    ) -> Result<i64, StoreError>;
    fn delete_skill_assignment(&self, id: &str) -> Result<i64, StoreError>;
    fn delete_skill_assignment_by_key(
        &self,
        skill_id: &str,
        machine_id: Option<&str>,
        client_id: &str,
        target_key: Option<&str>,
        scope: &str,
        project_id: Option<&str>,
    ) -> Result<i64, StoreError>;
    fn list_skill_sources(&self) -> Result<Vec<SkillSource>, StoreError>;
    fn get_skill_source(&self, id: &str) -> Result<SkillSource, StoreError>;
    fn upsert_skill_source(
        &self,
        source: &SkillSource,
        secret_token: Option<&str>,
    ) -> Result<(SkillSource, i64), StoreError>;
    fn delete_skill_source(&self, id: &str) -> Result<i64, StoreError>;
    fn resolve_skill_source_token(
        &self,
        source_id: &str,
        machine_id: Option<&str>,
    ) -> Result<Option<String>, StoreError>;
    fn build_skill_sync_envelope(
        &self,
        machine_id: &str,
    ) -> Result<SkillConfigSyncEnvelope, StoreError>;
    fn commit_skill_import(
        &self,
        req: &SkillImportCommitRequest,
    ) -> Result<SkillImportCommitResponse, StoreError>;
    fn apply_skill_report(&self, req: &SkillReportRequest) -> Result<i64, StoreError>;
    fn list_skill_machines(&self) -> Result<SkillMachinesOverviewResponse, StoreError>;
    fn get_skill_machine_status(&self, machine_id: &str) -> Result<SkillMachineStatus, StoreError>;
    fn list_referenced_skill_bundle_shas(&self) -> Result<HashSet<String>, StoreError>;
    fn put_skill_bundle(
        &self,
        expected_sha256: Option<&str>,
        tar_gz_bytes: &[u8],
    ) -> Result<(String, bool), StoreError>;
    fn get_skill_bundle(&self, sha256: &str) -> Result<Vec<u8>, StoreError>;
    fn has_skill_bundle(&self, sha256: &str) -> bool;
}

/// MCP 网关配置、HKDF + AES-256-GCM 密钥库、入口令牌与调用可观测性存储边界。
pub trait McpStore: Send + Sync {
    fn set_secret_master_key(&self, ikm: &str) -> Result<(), StoreError>;
    fn get_mcp_config_snapshot(&self) -> Result<McpConfigSnapshot, StoreError>;
    fn get_mcp_config_version(&self) -> Result<i64, StoreError>;
    fn update_mcp_settings(
        &self,
        settings: &McpGatewaySettings,
    ) -> Result<(McpGatewaySettings, i64), StoreError>;
    fn upsert_mcp_upstream(
        &self,
        upstream: &McpUpstreamTemplate,
    ) -> Result<(McpUpstreamTemplate, i64), StoreError>;
    fn delete_mcp_upstream(&self, scope: &str, upstream_id: &str) -> Result<i64, StoreError>;
    fn upsert_mcp_project(&self, project: &McpProject) -> Result<(McpProject, i64), StoreError>;
    fn delete_mcp_project(&self, project_id: &str) -> Result<i64, StoreError>;
    fn get_mcp_device_override(&self, machine_id: &str) -> Result<McpDeviceOverride, StoreError>;
    fn upsert_mcp_device_override(
        &self,
        ov: &McpDeviceOverride,
    ) -> Result<(McpDeviceOverride, i64), StoreError>;
    fn batch_update_mcp_agent_visibility(
        &self,
        req: &McpAgentVisibilityBatchRequest,
    ) -> Result<McpAgentVisibilityBatchResponse, StoreError>;
    fn list_mcp_secrets(&self, scope: Option<&str>) -> Result<Vec<McpSecretMeta>, StoreError>;
    fn upsert_mcp_secret(
        &self,
        scope: &str,
        name: &str,
        description: Option<&str>,
        plaintext: &str,
    ) -> Result<(McpSecretMeta, i64), StoreError>;
    fn delete_mcp_secret(&self, scope: &str, name: &str) -> Result<i64, StoreError>;
    fn list_mcp_entry_tokens(&self) -> Result<Vec<McpEntryToken>, StoreError>;
    fn create_mcp_entry_token(
        &self,
        req: &McpEntryTokenUpsertRequest,
        is_default: bool,
    ) -> Result<(McpEntryToken, i64), StoreError>;
    fn ensure_default_mcp_entry_token(&self) -> Result<(McpEntryToken, i64, bool), StoreError>;
    fn update_mcp_entry_token(
        &self,
        id: &str,
        req: &McpEntryTokenUpsertRequest,
    ) -> Result<(McpEntryToken, i64), StoreError>;
    fn rotate_mcp_entry_token(&self, id: &str) -> Result<(McpEntryToken, i64), StoreError>;
    fn reveal_mcp_entry_token(&self, id: &str) -> Result<McpEntryToken, StoreError>;
    fn delete_mcp_entry_token(&self, id: &str) -> Result<i64, StoreError>;
    fn list_mcp_tool_overrides(
        &self,
        service_id: Option<&str>,
    ) -> Result<Vec<McpToolOverride>, StoreError>;
    fn upsert_mcp_tool_override(
        &self,
        ov: &McpToolOverride,
    ) -> Result<(McpToolOverride, i64), StoreError>;
    fn delete_mcp_tool_override(
        &self,
        service_id: &str,
        original_tool_name: &str,
        scope_type: &str,
        scope_id: Option<&str>,
    ) -> Result<i64, StoreError>;
    fn build_mcp_sync_envelope(
        &self,
        machine_id: &str,
    ) -> Result<McpConfigSyncEnvelope, StoreError>;
    fn commit_mcp_import(
        &self,
        req: &McpImportCommitRequest,
    ) -> Result<McpClientImportResult, StoreError>;
    fn apply_mcp_gateway_report(
        &self,
        req: &McpGatewayReportRequest,
    ) -> Result<(usize, i64), StoreError>;
    fn list_mcp_machines(&self) -> Result<McpMachinesOverviewResponse, StoreError>;
    fn get_mcp_machine_detail(
        &self,
        machine_id: &str,
    ) -> Result<McpMachineDetailResponse, StoreError>;
    fn list_mcp_calls(&self, query: &McpCallsQuery) -> Result<McpCallsListResponse, StoreError>;
    fn delete_mcp_calls(
        &self,
        machine_id: Option<&str>,
        before_ms: Option<TimestampMs>,
    ) -> Result<u64, StoreError>;
    fn mcp_analytics(&self, query: &McpAnalyticsQuery) -> Result<McpAnalyticsResponse, StoreError>;
}

/// 中心服务端与桌面内嵌本地服务统一依赖的聚合持久化接口。
pub trait QingyaStore:
    DeviceStore
    + SessionStore
    + UsageStore
    + QuotaStore
    + CommandStore
    + SkillStore
    + McpStore
    + Send
    + Sync
    + 'static
{
}

impl<T> QingyaStore for T where
    T: DeviceStore
        + SessionStore
        + UsageStore
        + QuotaStore
        + CommandStore
        + SkillStore
        + McpStore
        + Send
        + Sync
        + 'static
{
}
