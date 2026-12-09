package apitypes

import "time"

// SessionState is the shared session status enum.
type SessionState string

const (
	StateConfirm SessionState = "confirm"
	StateWorking SessionState = "working"
	StateDone    SessionState = "done"
	StateIdle    SessionState = "idle"
)

// Priority: confirm > working > done > idle
func (s SessionState) Priority() int {
	switch s {
	case StateConfirm:
		return 4
	case StateWorking:
		return 3
	case StateDone:
		return 2
	case StateIdle:
		return 1
	default:
		return 0
	}
}

func (s SessionState) Valid() bool {
	switch s {
	case StateConfirm, StateWorking, StateDone, StateIdle:
		return true
	default:
		return false
	}
}

// Color maps product colors: red / yellow / green / empty.
func (s SessionState) Color() string {
	switch s {
	case StateConfirm:
		return "red"
	case StateWorking:
		return "yellow"
	case StateDone:
		return "green"
	default:
		return "empty"
	}
}

// Confidence values indicate how a session state was determined.
const (
	ConfidenceExact    = "exact"
	ConfidenceInferred = "inferred"
)

type Session struct {
	MachineID   string       `json:"machine_id"`
	MachineName string       `json:"machine_name,omitempty"`
	Agent       string       `json:"agent"`
	SessionID   string       `json:"session_id"`
	DisplayName string       `json:"display_name"`
	State       SessionState `json:"state"`
	// Confidence is "exact" (hook/plugin/structured lifecycle) or "inferred" (passive file/WAL mtime).
	Confidence string `json:"confidence,omitempty"`
	// AttentionReason explains why a session is waiting in confirm state (e.g. 等待命令审批).
	AttentionReason string `json:"attention_reason,omitempty"`
	Message         string `json:"message,omitempty"`
	// Cwd is the full project path for the session (absolute when available).
	Cwd string `json:"cwd,omitempty"`
	// LastAssistantMessage is the latest agent-visible text (full, not truncated).
	LastAssistantMessage string `json:"last_assistant_message,omitempty"`
	// ParentSessionID links subagent rows to their root session_id.
	// Empty means this row is a root session (shown in the main list).
	ParentSessionID string `json:"parent_session_id,omitempty"`
	// Source is the monitor channel that produced this session
	// (e.g. claude-hook, codex-file-watch, opencode-plugin, cline-task-log, zed-passive).
	Source    string    `json:"source,omitempty"`
	UpdatedAt time.Time `json:"updated_at"`
	// StartedAt is set once when the session row is first inserted; not overwritten on upsert.
	StartedAt *time.Time `json:"started_at,omitempty"`
	// RealUsage is the session total tokens (input+output+reasoning+cache_write+cache_hit), filled on read.
	RealUsage int64 `json:"real_usage,omitempty"`
}

type ReportRequest struct {
	MachineID    string    `json:"machine_id"`
	MachineName  string    `json:"machine_name"`
	Platform     string    `json:"platform"`                // linux | windows
	Arch         string    `json:"arch,omitempty"`          // monitor GOARCH (e.g. amd64, arm64)
	Version      string    `json:"version,omitempty"`       // monitor binary version
	BinarySHA256 string    `json:"binary_sha256,omitempty"` // lowercase hex sha256 of monitor binary
	Sessions     []Session `json:"sessions"`
	ReportedAt   time.Time `json:"reported_at"`
	// FullSnapshot marks this report as the machine's complete session set:
	// sessions absent from it are pruned. Realtime/partial reporters (e.g. the
	// pi extension) send false so they upsert their session without deleting
	// others. Absent (nil) means true, keeping older monitors' behavior.
	FullSnapshot *bool `json:"full_snapshot,omitempty"`
	// MCPGateway carries optional local MCP gateway runtime summary (including active session count for upgrade safety).
	MCPGateway *MCPMachineSummary `json:"mcp_gateway,omitempty"`
}

type Machine struct {
	MachineID    string             `json:"machine_id"`
	MachineName  string             `json:"machine_name"`
	Platform     string             `json:"platform"`
	Arch         string             `json:"arch,omitempty"`          // last reported monitor GOARCH
	Version      string             `json:"version,omitempty"`       // last reported monitor version
	BinarySHA256 string             `json:"binary_sha256,omitempty"` // last reported monitor binary sha256
	Online       bool               `json:"online"`
	LastSeenAt   time.Time          `json:"last_seen_at"`
	MCPGateway   *MCPMachineSummary `json:"mcp_gateway,omitempty"`
}

type HistoryEntry struct {
	MachineID   string       `json:"machine_id"`
	MachineName string       `json:"machine_name,omitempty"`
	Agent       string       `json:"agent"`
	SessionID   string       `json:"session_id"`
	DisplayName string       `json:"display_name,omitempty"`
	FromState   SessionState `json:"from_state,omitempty"`
	ToState     SessionState `json:"to_state"`
	Message     string       `json:"message,omitempty"`
	// Detail carries actionable transition context (e.g. confirm attention reason or concise completion summary).
	Detail string `json:"detail,omitempty"`
	// DurationSec records how long the preceding working streak lasted when transitioning to done/confirm.
	DurationSec int64     `json:"duration_sec,omitempty"`
	At          time.Time `json:"at"`
}

// HistoryQuery filters GET /api/v1/history.
type HistoryQuery struct {
	Limit     int
	MachineID string
	Agent     string
	SessionID string
}

type ErrorBody struct {
	Error ErrorDetail `json:"error"`
}

type ErrorDetail struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// WSEvent is pushed over /api/v1/ws.
type WSEvent struct {
	Type    string      `json:"type"`
	Payload interface{} `json:"payload"`
}

const (
	WSSessionUpsert      = "session_upsert"
	WSSessionRemove      = "session_remove"
	WSNotification       = "notification"
	WSMachineOnline      = "machine_online"
	WSMachineOffline     = "machine_offline"
	WSMachineDeleted     = "machine_deleted"
	WSError              = "error"
	WSMonitorCommand     = "monitor_command"      // server → monitor: leased command payload
	WSMonitorHello       = "monitor_hello"        // monitor → server (optional)
	WSCommandAvailable   = "command_available"    // optional notify
	WSUsageUpdated       = "usage_updated"        // server → app: new usage events persisted
	WSQuotaUpdated       = "quota_updated"        // server → app: subscription quota snapshots updated
	WSCommandUpdated     = "command_updated"      // server → app: remote command / upgrade stage updated
	WSMCPConfigUpdated   = "mcp_config_updated"   // server → app & monitor: MCP gateway config version changed
	WSMCPStatusUpdated   = "mcp_status_updated"   // server → app: machine MCP gateway runtime status updated
	WSMCPCallsUpdated    = "mcp_calls_updated"    // server → app: new MCP compact call summaries persisted
	WSMCPLiveWatch       = "mcp_live_watch"       // server → monitor: toggle on-demand live routing event streaming
	WSMCPLiveCall        = "mcp_live_call"        // monitor → server → live-page app: real-time tool call start/finish event
	WSMCPLiveSnapshot    = "mcp_live_snapshot"    // monitor → server → live-page app: current in-flight calls snapshot
	WSSkillConfigUpdated = "skill_config_updated" // server → app & monitor: skill library/assignment config version changed
	WSSkillStatusUpdated = "skill_status_updated" // server → app: machine skill sync/scan status updated
)

// MachineDeletedPayload is pushed over /api/v1/ws when a machine and its associated data are deleted.
type MachineDeletedPayload struct {
	MachineID string    `json:"machine_id"`
	At        time.Time `json:"at"`
}

// UsageUpdatedPayload is pushed over /api/v1/ws whenever new usage events are accepted.
type UsageUpdatedPayload struct {
	MachineID string    `json:"machine_id"`
	Agents    []string  `json:"agents,omitempty"`
	Accepted  int       `json:"accepted"`
	At        time.Time `json:"at"`
}

type NotificationPayload struct {
	MachineID   string `json:"machine_id"`
	MachineName string `json:"machine_name,omitempty"`
	Agent       string `json:"agent"`
	SessionID   string `json:"session_id"`
	DisplayName string `json:"display_name,omitempty"`
	// ParentSessionID mirrors Session so clients keep subagent hierarchy on notify path.
	ParentSessionID string       `json:"parent_session_id,omitempty"`
	State           SessionState `json:"state"`
	Confidence      string       `json:"confidence,omitempty"`
	AttentionReason string       `json:"attention_reason,omitempty"`
	Color           string       `json:"color"`
	Message         string       `json:"message,omitempty"`
	At              time.Time    `json:"at"`
}
