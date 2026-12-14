package apitypes

import "time"

// CreatePairingTokenRequest requests a short-lived single-use pairing token for adding a device.
type CreatePairingTokenRequest struct {
	Label      string `json:"label,omitempty"`
	TTLSeconds int    `json:"ttl_seconds,omitempty"`
}

// PairingTokenResponse returns the freshly generated pairing token and ready-to-copy install commands.
type PairingTokenResponse struct {
	Token      string    `json:"token"`
	Label      string    `json:"label,omitempty"`
	ExpiresAt  time.Time `json:"expires_at"`
	TTLSeconds int       `json:"ttl_seconds"`
	ServerURL  string    `json:"server_url"`
	LinuxCmd   string    `json:"linux_cmd"`
	WindowsCmd string    `json:"windows_cmd"`
}

// ExchangePairingTokenRequest exchanges a single-use pairing token for server credentials.
type ExchangePairingTokenRequest struct {
	Token       string `json:"token"`
	MachineID   string `json:"machine_id,omitempty"`
	MachineName string `json:"machine_name,omitempty"`
	Platform    string `json:"platform,omitempty"`
}

// ExchangePairingTokenResponse returns the server URL and pre-shared key to write into monitor.json.
type ExchangePairingTokenResponse struct {
	ServerURL   string `json:"server_url"`
	Key         string `json:"key"`
	MachineID   string `json:"machine_id,omitempty"`
	MachineName string `json:"machine_name,omitempty"`
}

// ReleaseAsset describes one platform binary advertised by the central server.
type ReleaseAsset struct {
	Name        string `json:"name"`
	OS          string `json:"os"`
	Arch        string `json:"arch"`
	Size        int64  `json:"size,omitempty"`
	SHA256      string `json:"sha256,omitempty"`
	ProxyPath   string `json:"proxy_path"`
	DownloadURL string `json:"download_url,omitempty"`
}

// ReleaseInfoResponse is returned by GET /api/v1/releases/latest.
type ReleaseInfoResponse struct {
	Version     string         `json:"version"`
	Tag         string         `json:"tag"`
	PublishedAt time.Time      `json:"published_at,omitempty"`
	Notes       string         `json:"notes,omitempty"`
	Assets      []ReleaseAsset `json:"assets"`
	AppAssets   []ReleaseAsset `json:"app_assets,omitempty"`
}

// MonitorUsageConfigSnapshot is serialized into MachineCommand.ResultJSON by get/update_usage_config.
type MonitorUsageConfigSnapshot struct {
	Version             string            `json:"version"`
	OS                  string            `json:"os"`
	Arch                string            `json:"arch"`
	ConfigPath          string            `json:"config_path,omitempty"`
	UsageEnabled        bool              `json:"usage_enabled"`
	UsageDisabledAgents []string          `json:"usage_disabled_agents"`
	UsageWSLMode        string            `json:"usage_wsl_mode"`
	UsageDirs           map[string]string `json:"usage_dirs,omitempty"`
}

// MonitorStatusAgentInfo describes local installation and hook/plugin wiring for one agent.
type MonitorStatusAgentInfo struct {
	Agent            string   `json:"agent"`
	Paradigm         string   `json:"paradigm"` // hook | special_hook | plugin | structured_log | passive
	Installed        bool     `json:"installed"`
	HookInstalled    bool     `json:"hook_installed"`
	SupportsHook     bool     `json:"supports_hook"`
	SupportsConfirm  bool     `json:"supports_confirm"`
	SupportsDone     bool     `json:"supports_done"`
	SupportsSubagent bool     `json:"supports_subagent"`
	Mode             string   `json:"mode"` // auto | hook | file | off
	Disabled         bool     `json:"disabled"`
	ConfigPath       string   `json:"config_path,omitempty"`
	Note             string   `json:"note,omitempty"`
	Capabilities     []string `json:"capabilities,omitempty"`
}

// MonitorStatusOpResult records the outcome of a single agent hook/plugin install or uninstall.
type MonitorStatusOpResult struct {
	Agent      string `json:"agent"`
	Action     string `json:"action"` // install | uninstall | skip
	OK         bool   `json:"ok"`
	ConfigPath string `json:"config_path,omitempty"`
	BackupPath string `json:"backup_path,omitempty"`
	Message    string `json:"message,omitempty"`
}

// MonitorStatusConfigSnapshot is serialized into MachineCommand.ResultJSON by get_status_config / setup_status_hooks.
type MonitorStatusConfigSnapshot struct {
	Version              string                   `json:"version"`
	OS                   string                   `json:"os"`
	Arch                 string                   `json:"arch"`
	ConfigPath           string                   `json:"config_path,omitempty"`
	MarkersDir           string                   `json:"markers_dir,omitempty"`
	StatusDisabledAgents []string                 `json:"status_disabled_agents"`
	StatusModes          map[string]string        `json:"status_modes,omitempty"`
	Agents               []MonitorStatusAgentInfo `json:"agents"`
	Results              []MonitorStatusOpResult  `json:"results,omitempty"`
}

// MonitorQuotaConfigSnapshot is serialized into MachineCommand.ResultJSON by get/update_quota_config.
type MonitorQuotaConfigSnapshot struct {
	Version             string            `json:"version"`
	OS                  string            `json:"os"`
	Arch                string            `json:"arch"`
	ConfigPath          string            `json:"config_path,omitempty"`
	QuotaEnabled        bool              `json:"quota_enabled"`
	QuotaIntervalSec    int               `json:"quota_interval_sec"`
	QuotaDisabledAgents []string          `json:"quota_disabled_agents"`
	SupportedAgents     []string          `json:"supported_agents"`
	Diagnostics         []QuotaDiagnostic `json:"diagnostics,omitempty"`
}
