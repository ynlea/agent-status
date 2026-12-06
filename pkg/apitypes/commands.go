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

	CommandStatusQueued    = "queued"
	CommandStatusRunning   = "running"
	CommandStatusSucceeded = "succeeded"
	CommandStatusFailed    = "failed"
	CommandStatusTimedOut  = "timed_out"
	CommandStatusCancelled = "cancelled"
)

// ValidMonitorCommandType returns true for monitor self-management commands.
func ValidMonitorCommandType(t string) bool {
	switch t {
	case CommandTypeSelfUpdate, CommandTypeUpdateUsageConfig,
		CommandTypeRescanUsage, CommandTypeGetUsageConfig,
		CommandTypeGetStatusConfig, CommandTypeSetupStatusHooks,
		CommandTypeRefreshQuota, CommandTypeGetQuotaConfig,
		CommandTypeUpdateQuotaConfig:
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
	case CommandStatusSucceeded, CommandStatusFailed, CommandStatusTimedOut, CommandStatusCancelled:
		return true
	default:
		return false
	}
}

// CommandPayload carries monitor remote-ops parameters.
type CommandPayload struct {
	TargetVersion        string            `json:"target_version,omitempty"`
	DownloadURL          string            `json:"download_url,omitempty"`
	SHA256               string            `json:"sha256,omitempty"`
	UsageDisabledAgents  *[]string         `json:"usage_disabled_agents,omitempty"`
	UsageWSLMode         *string           `json:"usage_wsl_mode,omitempty"`
	UsageDirs            map[string]string `json:"usage_dirs,omitempty"`
	ClearUsageDirs       bool              `json:"clear_usage_dirs,omitempty"`
	ResetCursors         bool              `json:"reset_cursors,omitempty"`
	StatusDisabledAgents *[]string         `json:"status_disabled_agents,omitempty"`
	StatusModes          map[string]string `json:"status_modes,omitempty"`
	ClearStatusModes     bool              `json:"clear_status_modes,omitempty"`
	InstallAgents        []string          `json:"install_agents,omitempty"`
	UninstallAgents      []string          `json:"uninstall_agents,omitempty"`
	InstallAll           bool              `json:"install_all,omitempty"`
	QuotaAgent           string            `json:"quota_agent,omitempty"`
	QuotaDisabledAgents  *[]string         `json:"quota_disabled_agents,omitempty"`
	QuotaIntervalSec     *int              `json:"quota_interval_sec,omitempty"`
}

// MachineCommand is a queued remote action for one machine.
type MachineCommand struct {
	ID           string         `json:"id"`
	MachineID    string         `json:"machine_id"`
	App          string         `json:"app"`
	Type         string         `json:"type"`
	Payload      CommandPayload `json:"payload"`
	Status       string         `json:"status"`
	ErrorMessage string         `json:"error_message,omitempty"`
	ResultJSON   string         `json:"result_json,omitempty"`
	CreatedAt    time.Time      `json:"created_at"`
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
	CommandID string `json:"command_id"`
	Status    string `json:"status"`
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

// CommandResultRequest is Monitor → Server result callback.
type CommandResultRequest struct {
	MachineID    string `json:"machine_id"`
	Status       string `json:"status"`
	ErrorMessage string `json:"error_message,omitempty"`
	ResultJSON   string `json:"result_json,omitempty"`
}
