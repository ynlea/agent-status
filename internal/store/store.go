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
	// Cleanup removes history older than maxAge and trims to maxCount; marks stale machines offline.
	Cleanup(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) (historyDeleted int, machinesOffline int)

	// ApplyUsageReport upserts usage events by global dedupe key. Touches machine last_seen when possible.
	ApplyUsageReport(req apitypes.UsageReportRequest) (accepted, duplicates int)
	// UsageSummary aggregates metrics for the query window.
	UsageSummary(q apitypes.UsageQuery) apitypes.UsageSummaryResponse
	// UsageBreakdown aggregates metrics grouped by agent|model|machine|day|hour|project|day_agent|hour_agent.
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
	// DrawTodaySprout performs today's flower lottery draw once daily growth score reaches 260, enforcing 10-draw legendary pity.
	DrawTodaySprout(tzOffsetMin int) (apitypes.SproutDrawResult, error)
	// ResetSproutGarden clears greenhouse notes/draws/cosmetics and restarts greenhouse accumulation from local today (leaving usage history intact).
	ResetSproutGarden(tzOffsetMin int) (apitypes.SproutGardenResponse, error)
	// UpdateSproutProfile validates and persists synced pot / featured badge preferences.
	UpdateSproutProfile(req apitypes.SproutProfileUpdateRequest, tzOffsetMin int) (apitypes.SproutProfile, error)
	// UpsertSproutDayNote saves a short daily journal note or harvest timestamp for one local day.
	UpsertSproutDayNote(day string, req apitypes.SproutDayNoteUpdateRequest) (apitypes.SproutDayNote, error)

	Close() error
}
