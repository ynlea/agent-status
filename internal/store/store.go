package store

import (
	"errors"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ErrMachineNotFound indicates the target machine_id does not exist in the store.
var ErrMachineNotFound = errors.New("machine not found")

// ErrUpgradeInProgress indicates a self_update command is already active for the machine.
var ErrUpgradeInProgress = errors.New("self_update already in progress")

// CleanupResult 记录一次定时清理巡检中的变更，便于服务端推送离线与会话更新事件。
type CleanupResult struct {
	HistoryDeleted  int
	OfflineMachines []apitypes.Machine
	ResetSessions   []apitypes.Session
}

// Store is the persistence boundary for server and mock.
type Store interface {
	ApplyReport(req apitypes.ReportRequest) (changed []apitypes.Session, wasOnline bool)
	ListMachines() []apitypes.Machine
	// RenameMachine sets a user-facing machine name and locks it against monitor overwrites.
	RenameMachine(machineID, name string) (apitypes.Machine, error)
	// DeleteMachine permanently deletes a machine and all associated records.
	DeleteMachine(machineID string) error
	ListSessions(machineID string) []apitypes.Session
	ListHistory(limit int) []apitypes.HistoryEntry
	// ListHistoryFiltered returns newest-first history filtered by machine/agent/session.
	ListHistoryFiltered(q apitypes.HistoryQuery) []apitypes.HistoryEntry
	// Cleanup removes history older than maxAge and trims to maxCount; marks stale machines offline and resets their active sessions.
	Cleanup(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) (historyDeleted int, machinesOffline int)
	// CleanupReturning performs Cleanup and returns newly-offline machines and reset sessions for realtime broadcast.
	CleanupReturning(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) CleanupResult

	// ApplyUsageReport upserts usage events by global dedupe key. Touches machine last_seen when possible.
	ApplyUsageReport(req apitypes.UsageReportRequest) (accepted, duplicates int)
	// UsageSummary aggregates metrics for the query window.
	UsageSummary(q apitypes.UsageQuery) apitypes.UsageSummaryResponse
	// UsageBreakdown aggregates metrics grouped by agent|model|machine|day|hour|project|session|day_agent|hour_agent|day_model|hour_model|day_project|hour_project|day_machine|hour_machine.
	UsageBreakdown(q apitypes.UsageQuery) apitypes.UsageBreakdownResponse
	// UsageInsight returns rich single-entity/slice analytics (charts, metadata, top sessions, attribution) for drill-down drawers.
	UsageInsight(q apitypes.UsageInsightQuery) apitypes.UsageInsightResponse
	// SessionUsage returns aggregated metrics, model breakdown, subagents, and bucketed timeline for a single session.
	SessionUsage(q apitypes.SessionUsageQuery) apitypes.SessionUsageResponse
	// ListSessionHistory returns paginated, searchable historical sessions across all agents.
	ListSessionHistory(q apitypes.SessionHistoryQuery) apitypes.SessionHistoryResponse
	// ListUsageEvents returns cursor-paginated per-call usage records across devices and channels.
	ListUsageEvents(q apitypes.UsageEventsQuery) (apitypes.UsageEventsResponse, error)
	// RebuildSessionRollups recomputes materialized session rollups from raw usage events.
	RebuildSessionRollups() error

	// ApplyQuotaReport upserts subscription quota snapshots & diagnostics reported by one machine.
	ApplyQuotaReport(req apitypes.QuotaReportRequest) (updated int)
	// ListQuotas returns latest subscription quota snapshots & diagnostics filtered by machine/agent.
	ListQuotas(q apitypes.QuotaQuery) apitypes.QuotaListResponse
	// QuotaWindowUsage aggregates monitored token usage and estimated cost for each quota bucket's active window.
	QuotaWindowUsage(req apitypes.QuotaWindowUsageRequest) apitypes.QuotaWindowUsageResponse

	// LookupModelPrice resolves unit prices for cost estimation.
	LookupModelPrice(model string) (ModelPrice, bool)
	// UpsertModelPrice inserts/updates a price row subject to source priority (override wins).
	UpsertModelPrice(p ModelPrice, source string) error
	// ListModelPrices returns a snapshot of known prices.
	ListModelPrices() []ModelPrice

	// EnqueueCommand queues a remote command for a machine (FIFO).
	EnqueueCommand(machineID string, req apitypes.EnqueueCommandRequest) (apitypes.MachineCommand, error)
	// PullCommands leases up to limit queued commands (serial: at most one running per machine).
	PullCommands(machineID string, limit int) ([]apitypes.MachineCommand, error)
	// UpdateCommandProgress records intermediate stage/progress and renews the lease.
	UpdateCommandProgress(id string, req apitypes.CommandProgressRequest) (apitypes.MachineCommand, error)
	// CompleteCommand records monitor command result.
	CompleteCommand(id string, req apitypes.CommandResultRequest) (apitypes.MachineCommand, error)
	// ConfirmSelfUpdateOnline marks an awaiting_online self_update succeeded once the new binary reports.
	ConfirmSelfUpdateOnline(machineID, version, binarySHA string, now time.Time) (*apitypes.MachineCommand, bool)
	// GetCommand returns a command by id.
	GetCommand(id string) (apitypes.MachineCommand, error)
	// ListCommands returns active/recent commands matching the query, newest-first.
	ListCommands(q apitypes.CommandListQuery) []apitypes.MachineCommand
	// ExpireCommands marks timed-out queued/running commands; returns how many flipped.
	ExpireCommands(now time.Time) int
	// ExpireCommandsReturning marks timed-out queued/running commands and returns each updated command.
	ExpireCommandsReturning(now time.Time) []apitypes.MachineCommand

	// CreatePairingToken generates a short-lived single-use pairing token (only hash stored).
	CreatePairingToken(ttl time.Duration, label string) (rawToken string, expiresAt time.Time, err error)
	// ConsumePairingToken atomically validates and marks a pairing token as used.
	ConsumePairingToken(rawToken, machineID string) (ok bool, err error)

	// SproutGarden returns long-term greenhouse history, variety almanac, pot cosmetics, and milestone badges.
	SproutGarden(q apitypes.SproutGardenQuery) apitypes.SproutGardenResponse
	// DrawTodaySprout performs today's single flower lottery draw (compat wrapper over DrawSproutBatch).
	DrawTodaySprout(tzOffsetMin int) (apitypes.SproutDrawResult, error)
	// DrawSproutBatch performs 1-pull or multi-pull (e.g. 5-pull) lottery draws consuming daily free unlocks + saved tickets.
	DrawSproutBatch(tzOffsetMin int, count int, pool string) (apitypes.SproutDrawResult, error)
	// ClaimSproutQuest claims one completed daily quest reward into the persistent ticket balance.
	ClaimSproutQuest(questID string, tzOffsetMin int) (apitypes.SproutClaimQuestResult, error)
	// ResetSproutGarden clears greenhouse notes/draws/cosmetics and restarts greenhouse accumulation from local today (leaving usage history intact).
	ResetSproutGarden(tzOffsetMin int) (apitypes.SproutGardenResponse, error)
	// UpdateSproutProfile validates and persists synced pot / featured badge preferences.
	UpdateSproutProfile(req apitypes.SproutProfileUpdateRequest, tzOffsetMin int) (apitypes.SproutProfile, error)
	// UpsertSproutDayNote saves a short daily journal note or harvest timestamp for one local day.
	UpsertSproutDayNote(day string, req apitypes.SproutDayNoteUpdateRequest) (apitypes.SproutDayNote, error)

	// MCP 网关控制面配置、AES-256-GCM 密钥库、多设备运行态与调用可观测性接口。
	SetMCPSecretKey(ikm string)
	GetMCPConfigSnapshot() (apitypes.MCPConfigSnapshot, error)
	GetMCPConfigVersion() int64
	UpdateMCPSettings(s apitypes.MCPGatewaySettings) (apitypes.MCPGatewaySettings, int64, error)
	UpsertMCPUpstream(u apitypes.MCPUpstreamTemplate) (apitypes.MCPUpstreamTemplate, int64, error)
	DeleteMCPUpstream(scope, upstreamID string) (int64, error)
	UpsertMCPProject(p apitypes.MCPProject) (apitypes.MCPProject, int64, error)
	DeleteMCPProject(projectID string) (int64, error)
	GetMCPDeviceOverride(machineID string) (apitypes.MCPDeviceOverride, error)
	UpsertMCPDeviceOverride(o apitypes.MCPDeviceOverride) (apitypes.MCPDeviceOverride, int64, error)
	BatchUpdateMCPAgentVisibility(req apitypes.MCPAgentVisibilityBatchRequest) (apitypes.MCPAgentVisibilityBatchResponse, error)
	ListMCPSecrets(scope string) ([]apitypes.MCPSecretMeta, error)
	UpsertMCPSecret(scope, name, description, plaintext string) (apitypes.MCPSecretMeta, int64, error)
	DeleteMCPSecret(scope, name string) (int64, error)
	ListMCPEntryTokens() ([]apitypes.MCPEntryToken, error)
	CreateMCPEntryToken(req apitypes.MCPEntryTokenUpsertRequest, isDefault bool) (apitypes.MCPEntryToken, int64, error)
	UpdateMCPEntryToken(id string, req apitypes.MCPEntryTokenUpsertRequest) (apitypes.MCPEntryToken, int64, error)
	RotateMCPEntryToken(id string) (apitypes.MCPEntryToken, int64, error)
	RevealMCPEntryToken(id string) (apitypes.MCPEntryToken, error)
	DeleteMCPEntryToken(id string) (int64, error)
	EnsureDefaultMCPEntryToken() (apitypes.MCPEntryToken, int64, bool, error)
	ListMCPToolOverrides(serviceID string) ([]apitypes.MCPToolOverride, error)
	UpsertMCPToolOverride(o apitypes.MCPToolOverride) (apitypes.MCPToolOverride, int64, error)
	DeleteMCPToolOverride(serviceID, originalToolName, scopeType, scopeID string) (int64, error)
	BuildMCPSyncEnvelope(machineID string) (apitypes.MCPConfigSyncEnvelope, error)
	CommitMCPImport(req apitypes.MCPImportCommitRequest) (apitypes.MCPClientImportResult, error)
	ApplyMCPGatewayReport(req apitypes.MCPGatewayReportRequest) (callsAccepted int, configVersion int64, err error)
	ListMCPMachines() (apitypes.MCPMachinesOverviewResponse, error)
	GetMCPMachineDetail(machineID string) (apitypes.MCPMachineDetailResponse, error)
	ListMCPCalls(q apitypes.MCPCallsQuery) (apitypes.MCPCallsListResponse, error)
	DeleteMCPCalls(machineID string, before *time.Time) (int64, error)
	MCPAnalytics(q apitypes.MCPAnalyticsQuery) (apitypes.MCPAnalyticsResponse, error)

	// 技能管理控制面持久化、同步信封构建与多设备状态上报接口。
	GetSkillConfigSnapshot() (apitypes.SkillConfigSnapshot, error)
	GetSkillConfigVersion() int64
	GetSkillSettings() (apitypes.SkillSettings, error)
	UpdateSkillSettings(s apitypes.SkillSettings) (apitypes.SkillSettings, int64, error)
	ListSkillRecords() ([]apitypes.SkillRecord, error)
	GetSkillRecord(id string) (apitypes.SkillRecord, error)
	UpsertSkillRecord(rec apitypes.SkillRecord) (apitypes.SkillRecord, int64, error)
	DeleteSkillRecord(id string) (int64, error)
	ListSkillAssignments() ([]apitypes.SkillAssignment, error)
	UpsertSkillAssignment(a apitypes.SkillAssignment) (apitypes.SkillAssignment, int64, error)
	BatchUpsertSkillAssignments(items []apitypes.SkillAssignment) (int64, error)
	DeleteSkillAssignment(id string) (int64, error)
	DeleteSkillAssignmentByKey(skillID, machineID, clientID, targetKey, scope, projectID string) (int64, error)
	ListSkillSources() ([]apitypes.SkillSource, error)
	GetSkillSource(id string) (apitypes.SkillSource, error)
	UpsertSkillSource(src apitypes.SkillSource, secretToken *string) (apitypes.SkillSource, int64, error)
	DeleteSkillSource(id string) (int64, error)
	ResolveSkillSourceToken(sourceID, machineID string) (string, error)
	BuildSkillSyncEnvelope(machineID string) (apitypes.SkillConfigSyncEnvelope, error)
	CommitSkillImport(req apitypes.SkillImportCommitRequest) (apitypes.SkillImportCommitResponse, error)
	ApplySkillReport(req apitypes.SkillReportRequest) (int64, error)
	ListSkillMachines() (apitypes.SkillMachinesOverviewResponse, error)
	GetSkillMachineStatus(machineID string) (apitypes.SkillMachineStatus, error)
	ListReferencedSkillBundleSHAs() (map[string]struct{}, error)

	Close() error
}
