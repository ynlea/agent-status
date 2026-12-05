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

// ReleaseAsset describes one platform binary cached/proxied by the central server.
type ReleaseAsset struct {
	Name      string `json:"name"`
	OS        string `json:"os"`
	Arch      string `json:"arch"`
	Size      int64  `json:"size,omitempty"`
	SHA256    string `json:"sha256,omitempty"`
	ProxyPath string `json:"proxy_path"`
}

// ReleaseInfoResponse is returned by GET /api/v1/releases/latest.
type ReleaseInfoResponse struct {
	Version     string         `json:"version"`
	Tag         string         `json:"tag"`
	PublishedAt time.Time      `json:"published_at,omitempty"`
	Assets      []ReleaseAsset `json:"assets"`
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
