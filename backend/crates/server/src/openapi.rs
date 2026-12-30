//! 轻芽 v2 `OpenAPI` 规范定义：基于后端结构体与路由契约自动导出完整规范文档。

use core_types::command::{
    AgentParadigm, AgentStatusMode, BatchUpgradeRequest, BatchUpgradeResponse, BatchUpgradeTarget,
    CommandListQuery, CommandListResponse, CommandPayload, CommandProgressRequest,
    CommandResultRequest, CommandStage, CommandStatus, CommandType, CommandsPullRequest,
    CommandsPullResponse, DoctorReport, EnqueueCommandRequest, EnqueueCommandResponse,
    MachineCommand, MonitorQuotaConfigSnapshot, MonitorStatusAgentInfo,
    MonitorStatusConfigSnapshot, MonitorStatusOpResult, MonitorUsageConfigSnapshot, ReleaseAsset,
    ReleaseHistoryItem,
    ReleaseHistoryResponse,
    ReleaseInfoResponse,
};
use core_types::common::{HealthResponse, HEADER_AUTH_KEY};
use core_types::error::{ApiErrorCode, ErrorBody, ErrorDetail};
use core_types::local::LocalServerReadyInfo;
use core_types::mcp::{
    McpActiveSession, McpAgentVisibilityBatchItem, McpAgentVisibilityBatchRequest,
    McpAgentVisibilityBatchResponse, McpAgentVisibilityRules, McpAnalyticsGroup, McpAnalyticsQuery,
    McpAnalyticsResponse, McpCallDetail, McpCallStatus, McpCallStatusCounts, McpCallSummary,
    McpCallsListResponse, McpCallsQuery, McpCatalogToolItem, McpClientApplyResult, McpClientFormat,
    McpClientImportResult, McpClientPathState, McpClientPreviewResult, McpClientScanResult,
    McpClientSetupStatus, McpClientSnapshot, McpCommandPayload, McpConfigSnapshot,
    McpConfigSyncEnvelope, McpDetectedProxyInfo, McpDeviceOverride, McpEntryToken,
    McpEntryTokenUpsertRequest, McpEntryTokensListResponse, McpGatewayReportRequest,
    McpGatewayReportResponse, McpGatewaySettings, McpGatewayState, McpImportCandidate,
    McpImportCommitRequest, McpImportCommitSecret, McpImportSelection, McpImportTarget,
    McpLifecycleState, McpLinkConfidence, McpLiveCallEvent, McpLiveCallPhase,
    McpMachineDetailResponse, McpMachineOverviewItem, McpMachineSummary,
    McpMachinesOverviewResponse, McpManagedProcessConfig, McpManagedRuntime,
    McpManagedServiceStatus, McpMutationResponse, McpOverrideScope, McpOverrideSource, McpProject,
    McpProjectsListResponse, McpProxyConfig, McpProxyMode, McpProxyTestResult, McpSecretMeta,
    McpSecretUpsertRequest, McpSecretsListResponse, McpShareScope, McpSleepPolicy, McpSnapshotKind,
    McpToolFilterRules, McpToolOverride, McpToolOverridesListResponse, McpTransport,
    McpUpstreamHealth, McpUpstreamInstanceInfo, McpUpstreamOverride, McpUpstreamRuntime,
    McpUpstreamStatus, McpUpstreamTemplate, McpUpstreamsListResponse,
};
use core_types::quota::{
    AgentQuotaSnapshot, QuotaBucket, QuotaDiagnostic, QuotaListResponse, QuotaQuery,
    QuotaReportRequest, QuotaReportResponse, QuotaStatus, QuotaWindowBucketUsage, QuotaWindowKind,
    QuotaWindowUsageBucketSpec, QuotaWindowUsageRequest, QuotaWindowUsageResponse,
    StatuslinePushPayload,
};
use core_types::session::{
    CanonicalHookEventKind, CreatePairingTokenRequest, DeleteMachineResponse,
    ExchangePairingTokenRequest, ExchangePairingTokenResponse, HistoryEntry, HistoryListResponse,
    HistoryQuery, Machine, MachineListResponse, MachineSessionsResponse, MarkerEntry,
    MonitorHeartbeatRequest, MonitorHeartbeatResponse, PairingTokenResponse, RenameMachineRequest,
    RenameMachineResponse, ReportRequest, ReportResponse, Session, SessionHistoryItem,
    SessionHistoryQuery, SessionHistoryResponse, SessionHistorySort, SessionState, SessionSyncMode,
    SessionSyncRequest, SessionSyncResponse, StateConfidence,
};
use core_types::skill::{
    SkillApplyAction, SkillApplyActionKind, SkillAssignment, SkillAssignmentsListResponse,
    SkillAuditCategory, SkillAuditFinding, SkillAuditSeverity, SkillAuditSummary,
    SkillBatchAssignmentsRequest, SkillBundleMeta, SkillBundleUploadResponse,
    SkillCheckUpdatesRequest, SkillCheckUpdatesResponse, SkillClientEnv, SkillClientStatus,
    SkillCommandPayload, SkillConfigSnapshot, SkillConfigSyncEnvelope, SkillConflict,
    SkillConflictAction, SkillConflictKind, SkillCustomClientConfig, SkillDeployMode,
    SkillDeployedItem, SkillFetchPreviewResponse, SkillFetchRequest, SkillFileEntry,
    SkillImportCommitItem, SkillImportCommitRequest, SkillImportCommitResponse,
    SkillImportConflictPolicy, SkillImportItemResult, SkillImportItemStatus, SkillImportSelection,
    SkillInstallRequest, SkillListSnapshotsResult, SkillMachineStatus,
    SkillMachinesOverviewResponse, SkillMutationResponse, SkillOrigin, SkillPreviewApplyResult,
    SkillReadFileResult, SkillRecord, SkillRecordsListResponse, SkillReportRequest,
    SkillReportResponse, SkillResolveConflictResult, SkillRestoreSnapshotResult,
    SkillScanCandidate, SkillScanDuplicateGroup, SkillScanResult, SkillScope, SkillSearchResponse,
    SkillSearchResult, SkillSettings, SkillSnapshotKind, SkillSnapshotMeta, SkillSource,
    SkillSourceAuthType, SkillSourceKind, SkillSourceUpsertRequest, SkillSourcesListResponse,
    SkillSyncState, SkillSyncTriggerRequest, SkillTargetState, SkillUpdateCheckItem,
};
use core_types::usage::{
    ContextBreakdownSource, CostSource, ModelPriceInfo, ModelPricingResponse,
    SessionContextBreakdown, SessionContextPoint, SessionSubagentUsage, SessionUsagePoint,
    SessionUsageQuery, SessionUsageResponse, TpsMode, UsageBreakdownGroup, UsageBreakdownResponse,
    UsageEvent, UsageEventItem, UsageEventsQuery, UsageEventsResponse, UsageGroupBy,
    UsageHeatmapCell, UsageHeatmapQuery, UsageHeatmapResponse, UsageInsightExtra, UsageInsightKind,
    UsageInsightQuery, UsageInsightResponse, UsageMetrics, UsageMoverFactors, UsagePeriod,
    UsagePromptTierStat, UsageQuery, UsageRankingDim, UsageRankingItem, UsageRankingsQuery,
    UsageRankingsResponse, UsageReportRequest, UsageReportResponse, UsageRhythmCell,
    UsageRhythmQuery, UsageRhythmResponse, UsageSessionMeta, UsageSummaryResponse,
    UsageTimingPatch, UsageTrendPoint, UsageTrendsQuery, UsageTrendsResponse,
};
use core_types::ws::{
    MachineDeletedPayload, MonitorCommandAckPayload, MonitorHelloPayload, NotificationPayload,
    QuotaAlertPayload, QuotaUpdatedPayload, SessionRemovedPayload, UsageUpdatedPayload,
    WsConfigUpdatedPayload, WsEnvelope, WsEvent, WsMcpCallsUpdatedPayload,
    WsMcpLiveSnapshotPayload, WsMcpLiveWatchPayload, WsMcpStatusUpdatedPayload,
    WsSkillStatusUpdatedPayload,
};
use utoipa::openapi::security::{ApiKey, ApiKeyValue, HttpAuthScheme, HttpBuilder, SecurityScheme};
use utoipa::{Modify, OpenApi};

struct SecurityAddon;

impl Modify for SecurityAddon {
    fn modify(&self, openapi: &mut utoipa::openapi::OpenApi) {
        let components = openapi
            .components
            .get_or_insert_with(utoipa::openapi::Components::new);
        components.add_security_scheme(
            "bearer_auth",
            SecurityScheme::Http(
                HttpBuilder::new()
                    .scheme(HttpAuthScheme::Bearer)
                    .description(Some("Authorization: Bearer <pre-shared-key>"))
                    .build(),
            ),
        );
        components.add_security_scheme(
            "qingya_key",
            SecurityScheme::ApiKey(ApiKey::Header(ApiKeyValue::new(HEADER_AUTH_KEY))),
        );
    }
}

/// 路由契约占位函数集，供 `utoipa` 生成完整 v2 `OpenAPI` 路径表，Wave 2 服务端直接绑定真实处理器。
pub mod paths {
    use super::*;

    #[utoipa::path(
        get,
        path = "/healthz",
        tag = "system",
        responses((status = 200, description = "Liveness check", body = HealthResponse))
    )]
    pub fn healthz() {}

    #[utoipa::path(
        get,
        path = "/api/v2/openapi.json",
        tag = "system",
        responses((status = 200, description = "OpenAPI v2 JSON specification", body = String))
    )]
    pub fn openapi_json() {}

    #[utoipa::path(
        get,
        path = "/api/v2/install.sh",
        tag = "pairing",
        responses((status = 200, description = "Linux one-line installer and pairing script", body = String))
    )]
    pub fn install_sh() {}

    #[utoipa::path(
        get,
        path = "/api/v2/install.ps1",
        tag = "pairing",
        responses((status = 200, description = "Windows PowerShell installer script with UTF-8 BOM", body = String))
    )]
    pub fn install_ps1() {}

    #[utoipa::path(
        post,
        path = "/api/v2/pairing/tokens",
        tag = "pairing",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = CreatePairingTokenRequest,
        responses(
            (status = 200, description = "Created 10-minute one-time pairing token", body = PairingTokenResponse),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn create_pairing_token() {}

    #[utoipa::path(
        post,
        path = "/api/v2/pairing/exchange",
        tag = "pairing",
        request_body = ExchangePairingTokenRequest,
        responses(
            (status = 200, description = "Exchanged pairing token for server credentials", body = ExchangePairingTokenResponse),
            (status = 400, description = "Invalid or expired token", body = ErrorBody)
        )
    )]
    pub fn exchange_pairing_token() {}

    #[utoipa::path(
        post,
        path = "/api/v2/report",
        tag = "machines",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = ReportRequest,
        responses(
            (status = 200, description = "Heartbeat and active sessions accepted", body = ReportResponse),
            (status = 400, description = "Invalid report payload", body = ErrorBody),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn report_heartbeat() {}

    #[utoipa::path(
        post,
        path = "/api/v2/sessions/sync",
        tag = "sessions",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SessionSyncRequest,
        responses(
            (status = 200, description = "Accepted baseline or delta session sync", body = SessionSyncResponse),
            (status = 400, description = "Invalid sync payload", body = ErrorBody),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn sync_sessions() {}

    #[utoipa::path(
        post,
        path = "/api/v2/monitor/heartbeat",
        tag = "machines",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = MonitorHeartbeatRequest,
        responses(
            (status = 200, description = "Accepted lightweight monitor heartbeat", body = MonitorHeartbeatResponse),
            (status = 400, description = "Invalid heartbeat payload", body = ErrorBody),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn monitor_heartbeat() {}

    #[utoipa::path(
        get,
        path = "/api/v2/machines",
        tag = "machines",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses(
            (status = 200, description = "All registered machines", body = MachineListResponse),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn list_machines() {}

    #[utoipa::path(
        patch,
        path = "/api/v2/machines/{id}",
        tag = "machines",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        request_body = RenameMachineRequest,
        responses(
            (status = 200, description = "Renamed and locked machine display name", body = RenameMachineResponse),
            (status = 404, description = "Machine not found", body = ErrorBody)
        )
    )]
    pub fn rename_machine() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/machines/{id}",
        tag = "machines",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        responses(
            (status = 200, description = "Deleted machine and cascaded records", body = DeleteMachineResponse),
            (status = 404, description = "Machine not found", body = ErrorBody)
        )
    )]
    pub fn delete_machine() {}

    #[utoipa::path(
        get,
        path = "/api/v2/machines/{id}/sessions",
        tag = "sessions",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        responses((status = 200, description = "Active sessions for machine", body = MachineSessionsResponse))
    )]
    pub fn list_machine_sessions() {}

    #[utoipa::path(
        get,
        path = "/api/v2/history",
        tag = "sessions",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Cursor-paginated state transition history", body = HistoryListResponse))
    )]
    pub fn list_state_history() {}

    #[utoipa::path(
        get,
        path = "/api/v2/sessions/history",
        tag = "sessions",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Subagent-merged archived session history", body = SessionHistoryResponse))
    )]
    pub fn list_session_history() {}

    #[utoipa::path(
        post,
        path = "/api/v2/usage/report",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = UsageReportRequest,
        responses((status = 200, description = "Idempotent batch usage upsert result", body = UsageReportResponse))
    )]
    pub fn report_usage() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/summary",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Overview token & cost summary", body = UsageSummaryResponse))
    )]
    pub fn usage_summary() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/trends",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Multi-period usage trends", body = UsageTrendsResponse))
    )]
    pub fn usage_trends() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/heatmap",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "24-week daily activity heatmap", body = UsageHeatmapResponse))
    )]
    pub fn usage_heatmap() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/rhythm",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "7x24 weekday-hour coding rhythm", body = UsageRhythmResponse))
    )]
    pub fn usage_rhythm() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/rankings",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Cross-filtered multi-dimension rankings", body = UsageRankingsResponse))
    )]
    pub fn usage_rankings() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/breakdown",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "5-part token breakdown grouped by dimension", body = UsageBreakdownResponse))
    )]
    pub fn usage_breakdown() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/insight",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Entity drill-down insight analytics", body = UsageInsightResponse))
    )]
    pub fn usage_insight() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/session",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Single-session usage curve, subagents, and context breakdown", body = SessionUsageResponse))
    )]
    pub fn usage_session() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/events",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Cursor-paginated raw usage call events", body = UsageEventsResponse))
    )]
    pub fn usage_events() {}

    #[utoipa::path(
        get,
        path = "/api/v2/usage/pricing",
        tag = "usage",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Synced OpenRouter + LiteLLM model pricing table", body = ModelPricingResponse))
    )]
    pub fn usage_pricing() {}

    #[utoipa::path(
        post,
        path = "/api/v2/quotas/report",
        tag = "quotas",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = QuotaReportRequest,
        responses((status = 200, description = "15-channel subscription quota snapshots persisted", body = QuotaReportResponse))
    )]
    pub fn report_quotas() {}

    #[utoipa::path(
        get,
        path = "/api/v2/quotas",
        tag = "quotas",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Latest subscription quota snapshots & diagnostics", body = QuotaListResponse))
    )]
    pub fn list_quotas() {}

    #[utoipa::path(
        post,
        path = "/api/v2/quotas/window-usage",
        tag = "quotas",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = QuotaWindowUsageRequest,
        responses((status = 200, description = "Monitored token spend within active quota windows", body = QuotaWindowUsageResponse))
    )]
    pub fn quota_window_usage() {}

    #[utoipa::path(
        post,
        path = "/api/v2/machines/{id}/commands",
        tag = "commands",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        request_body = EnqueueCommandRequest,
        responses((status = 200, description = "Queued remote command", body = EnqueueCommandResponse))
    )]
    pub fn enqueue_command() {}

    #[utoipa::path(
        get,
        path = "/api/v2/commands",
        tag = "commands",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Active or recent remote commands", body = CommandListResponse))
    )]
    pub fn list_commands() {}

    #[utoipa::path(
        post,
        path = "/api/v2/commands/pull",
        tag = "commands",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = CommandsPullRequest,
        responses((status = 200, description = "Leased queued commands for machine", body = CommandsPullResponse))
    )]
    pub fn pull_commands() {}

    #[utoipa::path(
        get,
        path = "/api/v2/commands/{id}",
        tag = "commands",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Command ID")),
        responses((status = 200, description = "Command detail", body = MachineCommand))
    )]
    pub fn get_command() {}

    #[utoipa::path(
        post,
        path = "/api/v2/commands/{id}/progress",
        tag = "commands",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Command ID")),
        request_body = CommandProgressRequest,
        responses((status = 200, description = "Updated stage progress and renewed lease", body = MachineCommand))
    )]
    pub fn update_command_progress() {}

    #[utoipa::path(
        post,
        path = "/api/v2/commands/{id}/result",
        tag = "commands",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Command ID")),
        request_body = CommandResultRequest,
        responses((status = 200, description = "Completed command", body = MachineCommand))
    )]
    pub fn complete_command() {}

    #[utoipa::path(
        post,
        path = "/api/v2/upgrades/batch",
        tag = "releases",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = BatchUpgradeRequest,
        responses((status = 200, description = "Batch self_update commands created", body = BatchUpgradeResponse))
    )]
    pub fn batch_upgrade() {}

    #[utoipa::path(
        get,
        path = "/api/v2/releases",
        tag = "releases",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Historical release changelog list", body = ReleaseHistoryResponse))
    )]
    pub fn release_history() {}

    #[utoipa::path(
        get,
        path = "/api/v2/releases/latest",
        tag = "releases",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Cached release mirror metadata", body = ReleaseInfoResponse))
    )]
    pub fn release_latest() {}

    #[utoipa::path(
        get,
        path = "/api/v2/releases/download",
        tag = "releases",
        responses(
            (status = 200, description = "Streamed or locally cached release binary"),
            (status = 302, description = "Redirect to upstream GitHub release asset")
        )
    )]
    pub fn release_download() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/config",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Complete skill management config snapshot", body = SkillConfigSnapshot))
    )]
    pub fn get_skill_config() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/settings",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Global skill settings", body = SkillSettings))
    )]
    pub fn get_skill_settings() {}

    #[utoipa::path(
        put,
        path = "/api/v2/skills/settings",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillSettings,
        responses((status = 200, description = "Updated global skill settings", body = SkillMutationResponse))
    )]
    pub fn update_skill_settings() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Managed skill records", body = SkillRecordsListResponse))
    )]
    pub fn list_skills() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillRecord,
        responses((status = 200, description = "Created or upserted managed skill record", body = SkillMutationResponse))
    )]
    pub fn create_skill() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill record ID")),
        responses((status = 200, description = "Managed skill detail", body = SkillRecord))
    )]
    pub fn get_skill() {}

    #[utoipa::path(
        put,
        path = "/api/v2/skills/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill record ID")),
        request_body = SkillRecord,
        responses((status = 200, description = "Updated managed skill record", body = SkillMutationResponse))
    )]
    pub fn update_skill() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/skills/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill record ID")),
        responses((status = 200, description = "Deleted managed skill record", body = SkillMutationResponse))
    )]
    pub fn delete_skill() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/assignments",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Skill assignment rules", body = SkillAssignmentsListResponse))
    )]
    pub fn list_skill_assignments() {}

    #[utoipa::path(
        put,
        path = "/api/v2/skills/assignments",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillAssignment,
        responses((status = 200, description = "Upserted skill assignment rule", body = SkillMutationResponse))
    )]
    pub fn upsert_skill_assignment() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/skills/assignments",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Deleted skill assignment by key", body = SkillMutationResponse))
    )]
    pub fn delete_skill_assignment_by_key() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/assignments/batch",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillBatchAssignmentsRequest,
        responses((status = 200, description = "Batch updated skill assignments", body = SkillMutationResponse))
    )]
    pub fn batch_upsert_skill_assignments() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/skills/assignments/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill assignment ID")),
        responses((status = 200, description = "Deleted skill assignment by ID", body = SkillMutationResponse))
    )]
    pub fn delete_skill_assignment() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/sources",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Registered skill sources", body = SkillSourcesListResponse))
    )]
    pub fn list_skill_sources() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/sources",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillSourceUpsertRequest,
        responses((status = 200, description = "Created skill source", body = SkillMutationResponse))
    )]
    pub fn create_skill_source() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/sources/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill source ID")),
        responses((status = 200, description = "Skill source detail", body = SkillSource))
    )]
    pub fn get_skill_source() {}

    #[utoipa::path(
        put,
        path = "/api/v2/skills/sources/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill source ID")),
        request_body = SkillSourceUpsertRequest,
        responses((status = 200, description = "Updated skill source", body = SkillMutationResponse))
    )]
    pub fn update_skill_source() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/skills/sources/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Skill source ID")),
        responses((status = 200, description = "Deleted skill source", body = SkillMutationResponse))
    )]
    pub fn delete_skill_source() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/machines",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Multi-machine skill projection overview", body = SkillMachinesOverviewResponse))
    )]
    pub fn list_skill_machines() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/machines/{id}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        responses((status = 200, description = "Machine skill projection status", body = SkillMachineStatus))
    )]
    pub fn get_skill_machine_status() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/machines/{id}/sync",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        responses((status = 200, description = "Triggered single-machine skill resync", body = SkillMutationResponse))
    )]
    pub fn sync_skill_machine() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/sync/trigger",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillSyncTriggerRequest,
        responses((status = 200, description = "Triggered skill projection sync", body = SkillMutationResponse))
    )]
    pub fn trigger_skill_sync() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/check-updates",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillCheckUpdatesRequest,
        responses((status = 200, description = "Checked remote updates for managed skills", body = SkillCheckUpdatesResponse))
    )]
    pub fn check_skill_updates() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/bundles",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Uploaded, audited, and canonically packed .tar.gz/.zip skill bundle", body = SkillBundleUploadResponse))
    )]
    pub fn upload_skill_bundle_auto() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/install",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillInstallRequest,
        responses((status = 200, description = "Installed audited skill record", body = SkillMutationResponse))
    )]
    pub fn install_skill() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/fetch",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillFetchRequest,
        responses((status = 200, description = "Fetched and statically audited skill preview", body = SkillFetchPreviewResponse))
    )]
    pub fn fetch_skill_preview() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/discover",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Public skill marketplace search results", body = SkillSearchResponse))
    )]
    pub fn discover_skills() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/bundles/{sha256}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("sha256" = String, Path, description = "Lowercase hex SHA-256 of .tar.gz bundle")),
        responses((status = 200, description = "Downloaded immutable skill .tar.gz bundle"))
    )]
    pub fn download_skill_bundle() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/bundles/{sha256}",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("sha256" = String, Path, description = "Lowercase hex SHA-256 of .tar.gz bundle")),
        responses((status = 200, description = "Uploaded content-addressed skill bundle", body = SkillBundleUploadResponse))
    )]
    pub fn upload_skill_bundle() {}

    #[utoipa::path(
        get,
        path = "/api/v2/skills/sync",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Desired skill projection sync envelope", body = SkillConfigSyncEnvelope))
    )]
    pub fn sync_skills() {}

    #[utoipa::path(
        post,
        path = "/api/v2/skills/report",
        tag = "skills",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = SkillReportRequest,
        responses((status = 200, description = "Reported machine skill projection status", body = SkillReportResponse))
    )]
    pub fn report_skills() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/config",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Redacted MCP gateway configuration snapshot", body = McpConfigSnapshot))
    )]
    pub fn get_mcp_config() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/settings",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpGatewaySettings,
        responses((status = 200, description = "Updated MCP gateway settings", body = McpMutationResponse))
    )]
    pub fn update_mcp_settings() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/upstreams",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Global MCP upstream templates", body = McpUpstreamsListResponse))
    )]
    pub fn list_mcp_upstreams() {}

    #[utoipa::path(
        post,
        path = "/api/v2/mcp/upstreams",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpUpstreamTemplate,
        responses((status = 200, description = "Created MCP upstream template", body = McpMutationResponse))
    )]
    pub fn create_mcp_upstream() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/upstreams/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Upstream template ID")),
        request_body = McpUpstreamTemplate,
        responses((status = 200, description = "Updated MCP upstream template", body = McpMutationResponse))
    )]
    pub fn update_mcp_upstream() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/upstreams/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Upstream template ID")),
        responses((status = 200, description = "Deleted MCP upstream template", body = McpMutationResponse))
    )]
    pub fn delete_mcp_upstream() {}

    #[utoipa::path(
        post,
        path = "/api/v2/mcp/agents/visibility/batch",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpAgentVisibilityBatchRequest,
        responses((status = 200, description = "Batch updated MCP agent visibility rules", body = McpAgentVisibilityBatchResponse))
    )]
    pub fn batch_mcp_agent_visibility() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/projects",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "MCP project groups", body = McpProjectsListResponse))
    )]
    pub fn list_mcp_projects() {}

    #[utoipa::path(
        post,
        path = "/api/v2/mcp/projects",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpProject,
        responses((status = 200, description = "Created MCP project group", body = McpMutationResponse))
    )]
    pub fn create_mcp_project() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/projects/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Project ID")),
        request_body = McpProject,
        responses((status = 200, description = "Updated MCP project group", body = McpMutationResponse))
    )]
    pub fn update_mcp_project() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/projects/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Project ID")),
        responses((status = 200, description = "Deleted MCP project group", body = McpMutationResponse))
    )]
    pub fn delete_mcp_project() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/projects/{project_id}/upstreams/{upstream_id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(
            ("project_id" = String, Path, description = "Project ID"),
            ("upstream_id" = String, Path, description = "Upstream ID")
        ),
        request_body = McpUpstreamTemplate,
        responses((status = 200, description = "Upserted project-scoped MCP upstream", body = McpMutationResponse))
    )]
    pub fn upsert_mcp_project_upstream() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/projects/{project_id}/upstreams/{upstream_id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(
            ("project_id" = String, Path, description = "Project ID"),
            ("upstream_id" = String, Path, description = "Upstream ID")
        ),
        responses((status = 200, description = "Deleted project-scoped MCP upstream", body = McpMutationResponse))
    )]
    pub fn delete_mcp_project_upstream() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/machines/{id}/override",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        responses((status = 200, description = "Machine MCP device override", body = McpDeviceOverride))
    )]
    pub fn get_mcp_device_override() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/machines/{id}/override",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        request_body = McpDeviceOverride,
        responses((status = 200, description = "Updated machine MCP device override", body = McpMutationResponse))
    )]
    pub fn update_mcp_device_override() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/secrets",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Redacted MCP vault secret metadata", body = McpSecretsListResponse))
    )]
    pub fn list_mcp_secrets() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/secrets/{name}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("name" = String, Path, description = "Secret key name")),
        request_body = McpSecretUpsertRequest,
        responses((status = 200, description = "Stored encrypted MCP secret", body = McpMutationResponse))
    )]
    pub fn upsert_mcp_secret() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/secrets/{name}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("name" = String, Path, description = "Secret key name")),
        responses((status = 200, description = "Deleted MCP secret", body = McpMutationResponse))
    )]
    pub fn delete_mcp_secret() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/tokens",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Masked MCP entry tokens", body = McpEntryTokensListResponse))
    )]
    pub fn list_mcp_entry_tokens() {}

    #[utoipa::path(
        post,
        path = "/api/v2/mcp/tokens",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpEntryTokenUpsertRequest,
        responses((status = 200, description = "Created MCP entry token", body = McpMutationResponse))
    )]
    pub fn create_mcp_entry_token() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/tokens/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Entry token ID")),
        request_body = McpEntryTokenUpsertRequest,
        responses((status = 200, description = "Updated MCP entry token metadata", body = McpMutationResponse))
    )]
    pub fn update_mcp_entry_token() {}

    #[utoipa::path(
        patch,
        path = "/api/v2/mcp/tokens/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Entry token ID")),
        request_body = McpEntryTokenUpsertRequest,
        responses((status = 200, description = "Patched MCP entry token metadata", body = McpMutationResponse))
    )]
    pub fn patch_mcp_entry_token() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/tokens/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Entry token ID")),
        responses((status = 200, description = "Deleted MCP entry token", body = McpMutationResponse))
    )]
    pub fn delete_mcp_entry_token() {}

    #[utoipa::path(
        post,
        path = "/api/v2/mcp/tokens/{id}/rotate",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Entry token ID")),
        responses((status = 200, description = "Rotated MCP entry token secret", body = McpMutationResponse))
    )]
    pub fn rotate_mcp_entry_token() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/tokens/{id}/reveal",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Entry token ID")),
        responses((status = 200, description = "Revealed decrypted MCP entry token", body = McpMutationResponse))
    )]
    pub fn reveal_mcp_entry_token() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/tool-overrides",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "MCP tool alias and description overrides", body = McpToolOverridesListResponse))
    )]
    pub fn list_mcp_tool_overrides() {}

    #[utoipa::path(
        put,
        path = "/api/v2/mcp/tool-overrides",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpToolOverride,
        responses((status = 200, description = "Upserted MCP tool override", body = McpMutationResponse))
    )]
    pub fn upsert_mcp_tool_override() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/tool-overrides",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Deleted MCP tool override", body = McpMutationResponse))
    )]
    pub fn delete_mcp_tool_override() {}

    #[utoipa::path(
        delete,
        path = "/api/v2/mcp/calls",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Deleted historical MCP tool call summaries"))
    )]
    pub fn delete_mcp_calls() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/machines",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Multi-device MCP gateway runtime overview", body = McpMachinesOverviewResponse))
    )]
    pub fn list_mcp_machines() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/machines/{id}",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        params(("id" = String, Path, description = "Machine ID")),
        responses((status = 200, description = "Machine MCP gateway runtime detail", body = McpMachineDetailResponse))
    )]
    pub fn get_mcp_machine_detail() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/sync",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Versioned MCP gateway sync envelope with resolved secrets", body = McpConfigSyncEnvelope))
    )]
    pub fn sync_mcp() {}

    #[utoipa::path(
        post,
        path = "/api/v2/mcp/report",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        request_body = McpGatewayReportRequest,
        responses((status = 200, description = "Accepted MCP runtime status & compact call summaries", body = McpGatewayReportResponse))
    )]
    pub fn report_mcp() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/calls",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Paginated redacted MCP tool call summaries", body = McpCallsListResponse))
    )]
    pub fn list_mcp_calls() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/analytics",
        tag = "mcp",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses((status = 200, description = "Grouped MCP call latency and error analytics", body = McpAnalyticsResponse))
    )]
    pub fn mcp_analytics() {}

    #[utoipa::path(
        get,
        path = "/api/v2/ws",
        tag = "ws",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses(
            (status = 101, description = "Unified bidirectional WebSocket stream carrying WsEnvelope frames", body = WsEnvelope),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn unified_websocket() {}

    #[utoipa::path(
        get,
        path = "/api/v2/mcp/live/ws",
        tag = "ws",
        security(("bearer_auth" = []), ("qingya_key" = [])),
        responses(
            (status = 101, description = "Live MCP tool call watcher stream", body = WsEnvelope),
            (status = 401, description = "Unauthorized", body = ErrorBody)
        )
    )]
    pub fn mcp_live_websocket() {}
}

#[derive(OpenApi)]
#[openapi(
    info(
        title = "Qingya (轻芽) Backend API",
        version = "2.0.0",
        description = "Code-first OpenAPI v2 contract for Qingya single-binary Rust backend (status, usage insights, 15-channel subscription quotas, skills security & projection, MCP gateway, and unified /api/v2/ws stream)."
    ),
    modifiers(&SecurityAddon),
    paths(
        paths::healthz,
        paths::openapi_json,
        paths::install_sh,
        paths::install_ps1,
        paths::create_pairing_token,
        paths::exchange_pairing_token,
        paths::report_heartbeat,
        paths::sync_sessions,
        paths::monitor_heartbeat,
        paths::list_machines,
        paths::rename_machine,
        paths::delete_machine,
        paths::list_machine_sessions,
        paths::list_state_history,
        paths::list_session_history,
        paths::report_usage,
        paths::usage_summary,
        paths::usage_trends,
        paths::usage_heatmap,
        paths::usage_rhythm,
        paths::usage_rankings,
        paths::usage_breakdown,
        paths::usage_insight,
        paths::usage_session,
        paths::usage_events,
        paths::usage_pricing,
        paths::report_quotas,
        paths::list_quotas,
        paths::quota_window_usage,
        paths::enqueue_command,
        paths::list_commands,
        paths::pull_commands,
        paths::get_command,
        paths::update_command_progress,
        paths::complete_command,
        paths::batch_upgrade,
        paths::release_history,
        paths::release_latest,
        paths::release_download,
        paths::get_skill_config,
        paths::get_skill_settings,
        paths::update_skill_settings,
        paths::list_skills,
        paths::create_skill,
        paths::get_skill,
        paths::update_skill,
        paths::delete_skill,
        paths::list_skill_assignments,
        paths::upsert_skill_assignment,
        paths::delete_skill_assignment_by_key,
        paths::batch_upsert_skill_assignments,
        paths::delete_skill_assignment,
        paths::list_skill_sources,
        paths::create_skill_source,
        paths::get_skill_source,
        paths::update_skill_source,
        paths::delete_skill_source,
        paths::list_skill_machines,
        paths::get_skill_machine_status,
        paths::sync_skill_machine,
        paths::trigger_skill_sync,
        paths::check_skill_updates,
        paths::install_skill,
        paths::fetch_skill_preview,
        paths::discover_skills,
        paths::upload_skill_bundle_auto,
        paths::download_skill_bundle,
        paths::upload_skill_bundle,
        paths::sync_skills,
        paths::report_skills,
        paths::get_mcp_config,
        paths::update_mcp_settings,
        paths::list_mcp_upstreams,
        paths::create_mcp_upstream,
        paths::update_mcp_upstream,
        paths::delete_mcp_upstream,
        paths::batch_mcp_agent_visibility,
        paths::list_mcp_projects,
        paths::create_mcp_project,
        paths::update_mcp_project,
        paths::delete_mcp_project,
        paths::upsert_mcp_project_upstream,
        paths::delete_mcp_project_upstream,
        paths::list_mcp_machines,
        paths::get_mcp_machine_detail,
        paths::get_mcp_device_override,
        paths::update_mcp_device_override,
        paths::list_mcp_secrets,
        paths::upsert_mcp_secret,
        paths::delete_mcp_secret,
        paths::list_mcp_entry_tokens,
        paths::create_mcp_entry_token,
        paths::update_mcp_entry_token,
        paths::patch_mcp_entry_token,
        paths::delete_mcp_entry_token,
        paths::rotate_mcp_entry_token,
        paths::reveal_mcp_entry_token,
        paths::list_mcp_tool_overrides,
        paths::upsert_mcp_tool_override,
        paths::delete_mcp_tool_override,
        paths::sync_mcp,
        paths::report_mcp,
        paths::list_mcp_calls,
        paths::delete_mcp_calls,
        paths::mcp_analytics,
        paths::unified_websocket,
        paths::mcp_live_websocket,
    ),
    components(
        schemas(
            HealthResponse,
            ApiErrorCode,
            ErrorDetail,
            ErrorBody,
            LocalServerReadyInfo,
            SessionState,
            StateConfidence,
            Session,
            Machine,
            ReportRequest,
            ReportResponse,
            SessionSyncMode,
            SessionSyncRequest,
            SessionSyncResponse,
            MonitorHeartbeatRequest,
            MonitorHeartbeatResponse,
            MachineListResponse,
            RenameMachineRequest,
            RenameMachineResponse,
            DeleteMachineResponse,
            MachineSessionsResponse,
            HistoryEntry,
            HistoryQuery,
            HistoryListResponse,
            CreatePairingTokenRequest,
            PairingTokenResponse,
            ExchangePairingTokenRequest,
            ExchangePairingTokenResponse,
            SessionHistorySort,
            SessionHistoryQuery,
            SessionHistoryItem,
            SessionHistoryResponse,
            CanonicalHookEventKind,
            MarkerEntry,
            TpsMode,
            CostSource,
            ContextBreakdownSource,
            UsageMetrics,
            UsageEvent,
            UsageTimingPatch,
            SessionContextBreakdown,
            UsageReportRequest,
            UsageReportResponse,
            UsagePeriod,
            UsageGroupBy,
            UsageQuery,
            UsageSummaryResponse,
            UsageTrendPoint,
            UsageTrendsQuery,
            UsageTrendsResponse,
            UsageHeatmapCell,
            UsageHeatmapQuery,
            UsageHeatmapResponse,
            UsageRhythmCell,
            UsageRhythmQuery,
            UsageRhythmResponse,
            UsageRankingDim,
            UsageRankingsQuery,
            UsageRankingItem,
            UsageRankingsResponse,
            UsageSessionMeta,
            UsageBreakdownGroup,
            UsageBreakdownResponse,
            SessionSubagentUsage,
            SessionUsageQuery,
            SessionUsagePoint,
            SessionContextPoint,
            SessionUsageResponse,
            UsageEventsQuery,
            UsageEventItem,
            UsageEventsResponse,
            ModelPriceInfo,
            ModelPricingResponse,
            UsageInsightKind,
            UsagePromptTierStat,
            UsageMoverFactors,
            UsageInsightExtra,
            UsageInsightQuery,
            UsageInsightResponse,
            QuotaStatus,
            QuotaWindowKind,
            QuotaBucket,
            AgentQuotaSnapshot,
            QuotaDiagnostic,
            QuotaReportRequest,
            QuotaReportResponse,
            QuotaQuery,
            QuotaListResponse,
            QuotaWindowUsageBucketSpec,
            QuotaWindowUsageRequest,
            QuotaWindowBucketUsage,
            QuotaWindowUsageResponse,
            StatuslinePushPayload,
            CommandType,
            CommandStatus,
            CommandStage,
            CommandPayload,
            MachineCommand,
            EnqueueCommandRequest,
            EnqueueCommandResponse,
            CommandsPullRequest,
            CommandsPullResponse,
            CommandProgressRequest,
            CommandResultRequest,
            CommandListQuery,
            CommandListResponse,
            BatchUpgradeTarget,
            BatchUpgradeRequest,
            BatchUpgradeResponse,
            ReleaseAsset,
            ReleaseHistoryItem,
            ReleaseHistoryResponse,
            ReleaseInfoResponse,
            AgentParadigm,
            AgentStatusMode,
            MonitorUsageConfigSnapshot,
            MonitorStatusAgentInfo,
            MonitorStatusOpResult,
            MonitorStatusConfigSnapshot,
            MonitorQuotaConfigSnapshot,
            DoctorReport,
            SkillScope,
            SkillDeployMode,
            SkillTargetState,
            SkillSourceKind,
            SkillSourceAuthType,
            SkillAuditSeverity,
            SkillAuditCategory,
            SkillConflictKind,
            SkillConflictAction,
            SkillSyncState,
            SkillSnapshotKind,
            SkillClientEnv,
            SkillApplyActionKind,
            SkillImportItemStatus,
            SkillImportConflictPolicy,
            SkillCustomClientConfig,
            SkillSettings,
            SkillAuditFinding,
            SkillAuditSummary,
            SkillFileEntry,
            SkillBundleMeta,
            SkillOrigin,
            SkillRecord,
            SkillSource,
            SkillSourceUpsertRequest,
            SkillAssignment,
            SkillConflict,
            SkillDeployedItem,
            SkillClientStatus,
            SkillMachineStatus,
            SkillConfigSyncEnvelope,
            SkillReportRequest,
            SkillReportResponse,
            SkillSearchResult,
            SkillSearchResponse,
            SkillConfigSnapshot,
            SkillRecordsListResponse,
            SkillAssignmentsListResponse,
            SkillSourcesListResponse,
            SkillMachinesOverviewResponse,
            SkillBundleUploadResponse,
            SkillBatchAssignmentsRequest,
            SkillSyncTriggerRequest,
            SkillMutationResponse,
            SkillFetchRequest,
            SkillFetchPreviewResponse,
            SkillInstallRequest,
            SkillImportSelection,
            SkillCommandPayload,
            SkillScanCandidate,
            SkillScanDuplicateGroup,
            SkillScanResult,
            SkillImportItemResult,
            SkillImportCommitItem,
            SkillImportCommitRequest,
            SkillImportCommitResponse,
            SkillApplyAction,
            SkillPreviewApplyResult,
            SkillReadFileResult,
            SkillResolveConflictResult,
            SkillUpdateCheckItem,
            SkillCheckUpdatesRequest,
            SkillCheckUpdatesResponse,
            SkillSnapshotMeta,
            SkillListSnapshotsResult,
            SkillRestoreSnapshotResult,
            McpTransport,
            McpShareScope,
            McpSleepPolicy,
            McpManagedRuntime,
            McpLifecycleState,
            McpUpstreamStatus,
            McpUpstreamHealth,
            McpGatewayState,
            McpOverrideScope,
            McpOverrideSource,
            McpCallStatus,
            McpSnapshotKind,
            McpImportTarget,
            McpClientFormat,
            McpProxyMode,
            McpLinkConfidence,
            McpLiveCallPhase,
            McpGatewaySettings,
            McpToolFilterRules,
            McpAgentVisibilityRules,
            McpManagedProcessConfig,
            McpUpstreamTemplate,
            McpProject,
            McpUpstreamOverride,
            McpProxyConfig,
            McpDetectedProxyInfo,
            McpProxyTestResult,
            McpDeviceOverride,
            McpSecretMeta,
            McpSecretUpsertRequest,
            McpEntryToken,
            McpEntryTokenUpsertRequest,
            McpToolOverride,
            McpConfigSnapshot,
            McpConfigSyncEnvelope,
            McpMachineSummary,
            McpManagedServiceStatus,
            McpUpstreamInstanceInfo,
            McpCatalogToolItem,
            McpUpstreamRuntime,
            McpActiveSession,
            McpCallSummary,
            McpCallDetail,
            McpCallStatusCounts,
            McpCallsQuery,
            McpCallsListResponse,
            McpAnalyticsQuery,
            McpAnalyticsGroup,
            McpAnalyticsResponse,
            McpClientPathState,
            McpClientSetupStatus,
            McpClientSnapshot,
            McpClientPreviewResult,
            McpClientApplyResult,
            McpImportCandidate,
            McpClientScanResult,
            McpImportSelection,
            McpClientImportResult,
            McpImportCommitSecret,
            McpImportCommitRequest,
            McpGatewayReportRequest,
            McpGatewayReportResponse,
            McpMachineDetailResponse,
            McpMachineOverviewItem,
            McpMachinesOverviewResponse,
            McpMutationResponse,
            McpAgentVisibilityBatchItem,
            McpAgentVisibilityBatchRequest,
            McpAgentVisibilityBatchResponse,
            McpUpstreamsListResponse,
            McpProjectsListResponse,
            McpSecretsListResponse,
            McpEntryTokensListResponse,
            McpToolOverridesListResponse,
            McpCommandPayload,
            McpLiveCallEvent,
            WsEnvelope,
            WsEvent,
            SessionRemovedPayload,
            MachineDeletedPayload,
            UsageUpdatedPayload,
            QuotaUpdatedPayload,
            QuotaAlertPayload,
            NotificationPayload,
            MonitorCommandAckPayload,
            MonitorHelloPayload,
            WsConfigUpdatedPayload,
            WsMcpStatusUpdatedPayload,
            WsMcpCallsUpdatedPayload,
            WsMcpLiveWatchPayload,
            WsMcpLiveSnapshotPayload,
            WsSkillStatusUpdatedPayload,
        )
    ),
    tags(
        (name = "system", description = "Health and service diagnostics"),
        (name = "pairing", description = "10-minute one-time device pairing"),
        (name = "machines", description = "Device registration, heartbeat, and lifecycle"),
        (name = "sessions", description = "Active sessions, transitions, and merged subagent history"),
        (name = "usage", description = "5-part token usage, trends, 24-week heatmap, 7x24 rhythm, rankings, and pricing"),
        (name = "quotas", description = "15-channel subscription quota snapshots and window usage"),
        (name = "commands", description = "Remote operations command queue and serial machine leases"),
        (name = "releases", description = "Local software mirror and batch self-update"),
        (name = "skills", description = "Skills static security audit, content-addressed bundles, and projection"),
        (name = "mcp", description = "Multi-transport MCP gateway control plane and call observability"),
        (name = "ws", description = "Unified /api/v2/ws bidirectional event stream")
    )
)]
pub struct ApiDoc;

/// 渲染新版 v2 `OpenAPI` 3.1 JSON 规范文本。
pub fn render_openapi_json(pretty: bool) -> Result<String, serde_json::Error> {
    let spec = ApiDoc::openapi();
    if pretty {
        spec.to_pretty_json()
    } else {
        spec.to_json()
    }
}
