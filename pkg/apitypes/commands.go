package apitypes

import "time"

// Command app / type / status enums for remote monitor management.

const (
	CommandAppMonitor = "monitor"

	// 监测端远程运维命令类型（app == "monitor"）
	CommandTypeSelfUpdate        = "self_update"
	CommandTypeUpdateUsageConfig = "update_usage_config"
	CommandTypeRescanUsage       = "rescan_usage"
	CommandTypeGetUsageConfig    = "get_usage_config"
	CommandTypeGetStatusConfig   = "get_status_config"
	CommandTypeSetupStatusHooks  = "setup_status_hooks"
	CommandTypeRefreshQuota      = "refresh_quota"
	CommandTypeGetQuotaConfig    = "get_quota_config"
	CommandTypeUpdateQuotaConfig = "update_quota_config"

	// MCP 网关远程控制与观测命令类型（app == "monitor"）
	CommandTypeMCPSyncConfig       = "mcp_sync_config"
	CommandTypeMCPGetStatus        = "mcp_get_status"
	CommandTypeMCPScanClients      = "mcp_scan_clients"
	CommandTypeMCPPreviewClient    = "mcp_preview_client"
	CommandTypeMCPApplyClient      = "mcp_apply_client"
	CommandTypeMCPUnapplyClient    = "mcp_unapply_client"
	CommandTypeMCPListSnapshots    = "mcp_list_snapshots"
	CommandTypeMCPGetSnapshot      = "mcp_get_snapshot"
	CommandTypeMCPRestoreSnapshot  = "mcp_restore_snapshot"
	CommandTypeMCPDeleteSnapshots  = "mcp_delete_snapshots"
	CommandTypeMCPImportClients    = "mcp_import_clients"
	CommandTypeMCPTestUpstream     = "mcp_test_upstream"
	CommandTypeMCPTestTool         = "mcp_test_tool"
	CommandTypeMCPReplayCall       = "mcp_replay_call"
	CommandTypeMCPGetCallDetail    = "mcp_get_call_detail"
	CommandTypeMCPGetServiceLogs   = "mcp_get_service_logs"
	CommandTypeMCPClearServiceLogs = "mcp_clear_service_logs"
	CommandTypeMCPWakeService      = "mcp_wake_service"
	CommandTypeMCPSleepService     = "mcp_sleep_service"
	CommandTypeMCPSleepAllServices = "mcp_sleep_all_services"
	CommandTypeMCPFlushPrefixCache = "mcp_flush_prefix_cache"
	CommandTypeMCPDetectProxy      = "mcp_detect_proxy"
	CommandTypeMCPTestProxy        = "mcp_test_proxy"

	// 技能管理远程交互命令类型（app == "monitor"）
	CommandTypeSkillScan            = "skill_scan"
	CommandTypeSkillImportCommit    = "skill_import_commit"
	CommandTypeSkillPreviewApply    = "skill_preview_apply"
	CommandTypeSkillFetchSource     = "skill_fetch_source"
	CommandTypeSkillReadFile        = "skill_read_file"
	CommandTypeSkillResolveConflict = "skill_resolve_conflict"
	CommandTypeSkillCheckUpdates    = "skill_check_updates"
	CommandTypeSkillListSnapshots   = "skill_list_snapshots"
	CommandTypeSkillRestoreSnapshot = "skill_restore_snapshot"

	CommandStatusQueued     = "queued"
	CommandStatusRunning    = "running"
	CommandStatusSucceeded  = "succeeded"
	CommandStatusFailed     = "failed"
	CommandStatusRolledBack = "rolled_back"
	CommandStatusTimedOut   = "timed_out"
	CommandStatusCancelled  = "cancelled"

	// 远程升级分步阶段（用于精确追踪升级流程）
	CommandStageQueued         = "queued"          // 步骤 1：排队等待设备拉取
	CommandStageDownloading    = "downloading"     // 步骤 2：下载新版本安装包
	CommandStageVerifying      = "verifying"       // 步骤 3：校验完整性并试跑自检
	CommandStageRestarting     = "restarting"      // 步骤 4：备份旧版、替换程序并触发重启
	CommandStageAwaitingOnline = "awaiting_online" // 步骤 5：等待新版本重新上线并校验版本
	CommandStageCompleted      = "completed"       // 升级完成
	CommandStageRolledBack     = "rolled_back"     // 新版异常，已自动回滚至旧版
	CommandStageFailed         = "failed"          // 升级失败

	// 技能管理长耗时远程命令进度阶段
	CommandStageFetching  = "fetching"  // 拉取远程仓库或内容寻址归档
	CommandStageAuditing  = "auditing"  // 执行静态安全审计与元数据解析
	CommandStageUnpacking = "unpacking" // 安全解包并写入本地中央库
	CommandStageSyncing   = "syncing"   // 向各编码代理目录同步分发
)

// ValidMonitorCommandType returns true for monitor self-management commands.
func ValidMonitorCommandType(t string) bool {
	switch t {
	case CommandTypeSelfUpdate, CommandTypeUpdateUsageConfig,
		CommandTypeRescanUsage, CommandTypeGetUsageConfig,
		CommandTypeGetStatusConfig, CommandTypeSetupStatusHooks,
		CommandTypeRefreshQuota, CommandTypeGetQuotaConfig,
		CommandTypeUpdateQuotaConfig,
		CommandTypeMCPSyncConfig, CommandTypeMCPGetStatus,
		CommandTypeMCPScanClients, CommandTypeMCPPreviewClient,
		CommandTypeMCPApplyClient, CommandTypeMCPUnapplyClient,
		CommandTypeMCPListSnapshots,
		CommandTypeMCPGetSnapshot, CommandTypeMCPRestoreSnapshot,
		CommandTypeMCPDeleteSnapshots, CommandTypeMCPImportClients,
		CommandTypeMCPTestUpstream, CommandTypeMCPTestTool,
		CommandTypeMCPReplayCall, CommandTypeMCPGetCallDetail,
		CommandTypeMCPGetServiceLogs, CommandTypeMCPClearServiceLogs,
		CommandTypeMCPWakeService, CommandTypeMCPSleepService,
		CommandTypeMCPSleepAllServices, CommandTypeMCPFlushPrefixCache,
		CommandTypeMCPDetectProxy, CommandTypeMCPTestProxy,
		CommandTypeSkillScan, CommandTypeSkillImportCommit,
		CommandTypeSkillPreviewApply, CommandTypeSkillFetchSource,
		CommandTypeSkillReadFile, CommandTypeSkillResolveConflict,
		CommandTypeSkillCheckUpdates, CommandTypeSkillListSnapshots,
		CommandTypeSkillRestoreSnapshot:
		return true
	default:
		return false
	}
}

// ValidCommandType returns true for supported command types.
func ValidCommandType(t string) bool {
	return ValidMonitorCommandType(t)
}

// CommandTerminal reports whether status is a terminal state.
func CommandTerminal(status string) bool {
	switch status {
	case CommandStatusSucceeded, CommandStatusFailed, CommandStatusRolledBack, CommandStatusTimedOut, CommandStatusCancelled:
		return true
	default:
		return false
	}
}

// ValidCommandProgressStage reports whether stage is a valid in-flight progress stage.
func ValidCommandProgressStage(stage string) bool {
	switch stage {
	case CommandStageQueued, CommandStageDownloading, CommandStageVerifying,
		CommandStageRestarting, CommandStageAwaitingOnline,
		CommandStageFetching, CommandStageAuditing,
		CommandStageUnpacking, CommandStageSyncing:
		return true
	default:
		return false
	}
}

// CommandPayload carries monitor remote-ops parameters.
type CommandPayload struct {
	TargetVersion        string               `json:"target_version,omitempty"`
	DownloadURL          string               `json:"download_url,omitempty"`
	SHA256               string               `json:"sha256,omitempty"`
	UsageDisabledAgents  *[]string            `json:"usage_disabled_agents,omitempty"`
	UsageWSLMode         *string              `json:"usage_wsl_mode,omitempty"`
	UsageDirs            map[string]string    `json:"usage_dirs,omitempty"`
	ClearUsageDirs       bool                 `json:"clear_usage_dirs,omitempty"`
	ResetCursors         bool                 `json:"reset_cursors,omitempty"`
	StatusDisabledAgents *[]string            `json:"status_disabled_agents,omitempty"`
	StatusModes          map[string]string    `json:"status_modes,omitempty"`
	ClearStatusModes     bool                 `json:"clear_status_modes,omitempty"`
	InstallAgents        []string             `json:"install_agents,omitempty"`
	UninstallAgents      []string             `json:"uninstall_agents,omitempty"`
	InstallAll           bool                 `json:"install_all,omitempty"`
	QuotaAgent           string               `json:"quota_agent,omitempty"`
	QuotaDisabledAgents  *[]string            `json:"quota_disabled_agents,omitempty"`
	QuotaIntervalSec     *int                 `json:"quota_interval_sec,omitempty"`
	MCP                  *MCPCommandPayload   `json:"mcp,omitempty"`
	Skill                *SkillCommandPayload `json:"skill,omitempty"`
}

// MachineCommand is a queued remote action for one machine.
type MachineCommand struct {
	ID           string         `json:"id"`
	MachineID    string         `json:"machine_id"`
	App          string         `json:"app"`
	Type         string         `json:"type"`
	Payload      CommandPayload `json:"payload"`
	Status       string         `json:"status"`
	Stage        string         `json:"stage,omitempty"`
	StageMessage string         `json:"stage_message,omitempty"`
	Progress     int            `json:"progress,omitempty"`
	ErrorMessage string         `json:"error_message,omitempty"`
	ResultJSON   string         `json:"result_json,omitempty"`
	CreatedAt    time.Time      `json:"created_at"`
	UpdatedAt    *time.Time     `json:"updated_at,omitempty"`
	StartedAt    *time.Time     `json:"started_at,omitempty"`
	FinishedAt   *time.Time     `json:"finished_at,omitempty"`
	LeaseUntil   *time.Time     `json:"lease_until,omitempty"`
}

// EnqueueCommandRequest is App → Server create command.
type EnqueueCommandRequest struct {
	App     string         `json:"app"`
	Type    string         `json:"type"`
	Payload CommandPayload `json:"payload"`
}

// EnqueueCommandResponse is the create command reply.
type EnqueueCommandResponse struct {
	CommandID string          `json:"command_id"`
	Status    string          `json:"status"`
	Command   *MachineCommand `json:"command,omitempty"`
}

// CommandsPullRequest is Monitor → Server pull.
type CommandsPullRequest struct {
	MachineID string `json:"machine_id"`
	Limit     int    `json:"limit,omitempty"`
}

// CommandsPullResponse returns leased commands.
type CommandsPullResponse struct {
	Commands []MachineCommand `json:"commands"`
}

// CommandProgressRequest is Monitor → Server intermediate stage/progress update.
type CommandProgressRequest struct {
	MachineID    string `json:"machine_id"`
	Stage        string `json:"stage"`
	StageMessage string `json:"stage_message,omitempty"`
	Progress     int    `json:"progress,omitempty"`
	ExtendSec    int    `json:"extend_sec,omitempty"`
	ResultJSON   string `json:"result_json,omitempty"`
}

// CommandResultRequest is Monitor → Server result callback.
type CommandResultRequest struct {
	MachineID    string `json:"machine_id"`
	Status       string `json:"status"`
	Stage        string `json:"stage,omitempty"`
	StageMessage string `json:"stage_message,omitempty"`
	ErrorMessage string `json:"error_message,omitempty"`
	ResultJSON   string `json:"result_json,omitempty"`
}

// CommandListQuery filters persisted remote commands for frontend recovery.
type CommandListQuery struct {
	MachineID  string
	Type       string
	ActiveOnly bool
	RecentSec  int
	Limit      int
}

// CommandListResponse returns matching commands ordered newest-first.
type CommandListResponse struct {
	Commands []MachineCommand `json:"commands"`
}

// BatchUpgradeTarget specifies one machine in a server-hosted batch upgrade request.
type BatchUpgradeTarget struct {
	MachineID     string `json:"machine_id"`
	TargetVersion string `json:"target_version,omitempty"`
	DownloadURL   string `json:"download_url,omitempty"`
	SHA256        string `json:"sha256,omitempty"`
}

// BatchUpgradeRequest creates server-tracked self_update commands for multiple machines.
type BatchUpgradeRequest struct {
	Targets       []BatchUpgradeTarget `json:"targets"`
	TargetVersion string               `json:"target_version,omitempty"`
}

// BatchUpgradeResponse returns created/active upgrade commands and skipped machine IDs.
type BatchUpgradeResponse struct {
	Commands []MachineCommand `json:"commands"`
	Skipped  []string         `json:"skipped,omitempty"`
}
