package monitor

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"

	"github.com/ynlea/agent-status/internal/skillclients"
	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

type Config struct {
	ServerURL   string `json:"server_url"`
	Key         string `json:"key"`
	MachineID   string `json:"machine_id"`
	MachineName string `json:"machine_name"`
	Platform    string `json:"platform"` // linux|windows; auto if empty
	// CodexSessionsDir overrides default ~/.codex/sessions
	CodexSessionsDir string `json:"codex_sessions_dir,omitempty"`
	// PiSessionsDir overrides default ~/.pi/agent/sessions
	PiSessionsDir string `json:"pi_sessions_dir,omitempty"`
	// MarkersDir stores local per-session atomic marker files (default ~/.agent-status/markers).
	MarkersDir string `json:"markers_dir,omitempty"`
	// StatusDisabledAgents disables status monitoring for listed agent slugs (decoupled from usage_disabled_agents).
	StatusDisabledAgents []string `json:"status_disabled_agents,omitempty"`
	// StatusModes overrides status monitoring mode per agent: auto (default) | hook | file | off.
	StatusModes map[string]string `json:"status_modes,omitempty"`
	// ReportIntervalSec heartbeat when no changes
	ReportIntervalSec int `json:"report_interval_sec,omitempty"`
	// CodexFileWatch enables real-time watching of ordinary Codex rollout files (default true).
	// A periodic full scan remains enabled to recover from missed filesystem events.
	CodexFileWatch *bool `json:"codex_file_watch,omitempty"`

	// UsageEnabled turns on local token usage scan/report (default true).
	UsageEnabled *bool `json:"usage_enabled,omitempty"`
	// ClaudeProjectsDir overrides default ~/.claude/projects
	ClaudeProjectsDir string `json:"claude_projects_dir,omitempty"`
	// UsageStateFile stores usage file cursors (default ~/.agent-status/usage-cursors.json)
	UsageStateFile string `json:"usage_state_file,omitempty"`
	// UsageIntervalSec is how often to tick usage reconciliation (default 60).
	// Unchanged files only get Stat; open/parse happens only when size grows.
	UsageIntervalSec int `json:"usage_interval_sec,omitempty"`
	// UsageDiscoverSec is how often to walk trees for new usage files (default 600).
	// Keep this slower than UsageIntervalSec so 1-minute ticks stay cheap.
	UsageDiscoverSec int `json:"usage_discover_sec,omitempty"`
	// UsageDirs overrides default root directories or DB paths per agent slug
	// (e.g. "opencode", "gemini", "dsh", "antigravity", "copilot", "kimi", "qwen", "openclaw", "hermes", "omp", "omo",
	// "cline", "roo", "kilo", "amp", "droid", "goose", "zed", "kiro", "grok", "zcode", "codebuddy", "workbuddy").
	UsageDirs map[string]string `json:"usage_dirs,omitempty"`
	// OtelFiles overrides or declares optional local OTel JSONL export file/dir per agent slug
	// (e.g. "qwen", "gemini", "codex", "copilot", "claude") for timing-only TTFT/TPS enrichment.
	OtelFiles map[string]string `json:"otel_files,omitempty"`
	// UsageDisabledAgents disables token usage collection for listed agent slugs.
	UsageDisabledAgents []string `json:"usage_disabled_agents,omitempty"`
	// UsageWSLMode controls Windows WSL home discovery: both (default) | native-only | wsl-only | wsl-first | native-first.
	UsageWSLMode string `json:"usage_wsl_mode,omitempty"`

	// QuotaEnabled turns on subscription quota polling & reporting (default true).
	QuotaEnabled *bool `json:"quota_enabled,omitempty"`
	// QuotaIntervalSec is how often to refresh subscription quotas (default 300s).
	QuotaIntervalSec int `json:"quota_interval_sec,omitempty"`
	// QuotaDisabledAgents disables subscription quota collection for listed agent slugs.
	QuotaDisabledAgents []string `json:"quota_disabled_agents,omitempty"`
	// QuotaStateFile stores cached quota snapshots & backoff metadata (default ~/.agent-status/quota-cache.json).
	QuotaStateFile string `json:"quota_state_file,omitempty"`
	// QuotaPushDir stores local statusline push snapshots (default ~/.agent-status/quota-push).
	QuotaPushDir string `json:"quota_push_dir,omitempty"`

	// CommandPollSec is how often to pull remote commands (default 5). 0 disables polling fallback.
	CommandPollSec int `json:"command_poll_sec,omitempty"`

	// MCPGatewayEnabled turns on the embedded local MCP gateway (default true; json: mcp_enabled).
	MCPGatewayEnabled *bool `json:"mcp_enabled,omitempty"`
	// MCPListenHost overrides local loopback listen host (default 127.0.0.1; non-loopback ignored).
	MCPListenHost string `json:"mcp_listen_host,omitempty"`
	// MCPPort overrides local loopback listen port (default 18790).
	MCPPort int `json:"mcp_port,omitempty"`
	// MCPDataDir stores local MCP gateway cache, snapshots, fallback token, and call detail logs (default ~/.agent-status/mcp).
	MCPDataDir string `json:"mcp_data_dir,omitempty"`
	// MCPServerKey overrides default gateway server key in client configs (default qingya).
	MCPServerKey string `json:"mcp_server_key,omitempty"`
	// SkillsDataDir stores local managed skill store, offline sync cache, ownership ledger, and snapshots (default ~/.qingya/skills).
	SkillsDataDir string `json:"skills_data_dir,omitempty"`

	// ConfigPath is the absolute path of this monitor.json (not serialized).
	ConfigPath string `json:"-"`
	// usageAutoDiscover is enabled by LoadConfig so production monitors scan
	// default local directories for newly added agents while unit tests using
	// &Config{} directly stay isolated to configured directories.
	usageAutoDiscover bool
	// wslHomesOverride injects synthetic WSL home directories in unit tests.
	wslHomesOverride []string
	// mu 保护远程热更新的用量配置字段（并发读取与 update_usage_config 写入）。
	mu sync.RWMutex
}

func (c *Config) UsageScanEnabled() bool {
	if c.UsageEnabled == nil {
		return true
	}
	return *c.UsageEnabled
}

func (c *Config) FileWatchEnabled() bool {
	if c.CodexFileWatch == nil {
		return true
	}
	return *c.CodexFileWatch
}

func (c *Config) QuotaSyncEnabled() bool {
	if c == nil || c.QuotaEnabled == nil {
		return true
	}
	return *c.QuotaEnabled
}

func (c *Config) EffectiveQuotaIntervalSec() int {
	if c == nil || c.QuotaIntervalSec <= 0 {
		return 300
	}
	if c.QuotaIntervalSec < 60 {
		return 60
	}
	return c.QuotaIntervalSec
}

func (c *Config) EffectiveQuotaStateFile() string {
	if c != nil && strings.TrimSpace(c.QuotaStateFile) != "" {
		return c.QuotaStateFile
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".agent-status", "quota-cache.json")
}

func (c *Config) EffectiveQuotaPushDir() string {
	if c != nil && strings.TrimSpace(c.QuotaPushDir) != "" {
		return c.QuotaPushDir
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".agent-status", "quota-push")
}

// MCPEnabled 返回是否默认启用内嵌本地 MCP 网关（未显式配置时默认 true）。
func (c *Config) MCPEnabled() bool {
	if c == nil || c.MCPGatewayEnabled == nil {
		return true
	}
	return *c.MCPGatewayEnabled
}

// EffectiveMCPListenHost 返回合法的回环监听地址（仅允许 127.0.0.1 / ::1，非法值自动回落 127.0.0.1）。
func (c *Config) EffectiveMCPListenHost() string {
	if c == nil {
		return apitypes.MCPDefaultListenHost
	}
	h := strings.TrimSpace(c.MCPListenHost)
	if h == "" {
		return apitypes.MCPDefaultListenHost
	}
	h = strings.Trim(h, "[]")
	if strings.EqualFold(h, "localhost") {
		return apitypes.MCPDefaultListenHost
	}
	ip, err := netip.ParseAddr(h)
	if err != nil || !ip.IsLoopback() {
		return apitypes.MCPDefaultListenHost
	}
	return ip.String()
}

// EffectiveMCPPort 返回本地 MCP 网关默认监听端口（合法范围 1024..65535，默认 18790）。
func (c *Config) EffectiveMCPPort() int {
	if c != nil && c.MCPPort >= 1024 && c.MCPPort <= 65535 {
		return c.MCPPort
	}
	return apitypes.MCPDefaultListenPort
}

// EffectiveMCPDataDir 返回本地 MCP 网关数据目录（默认 ~/.agent-status/mcp）。
func (c *Config) EffectiveMCPDataDir() string {
	if c != nil && strings.TrimSpace(c.MCPDataDir) != "" {
		p := strings.TrimSpace(c.MCPDataDir)
		if p == "~" {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				return home
			}
		} else if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				return filepath.Join(home, p[2:])
			}
		}
		return p
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".agent-status", "mcp")
}

// EffectiveMCPServerKey 返回写入客户端配置时的默认网关服务键名（默认 qingya）。
func (c *Config) EffectiveMCPServerKey() string {
	if c != nil && strings.TrimSpace(c.MCPServerKey) != "" {
		return strings.TrimSpace(c.MCPServerKey)
	}
	return apitypes.MCPDefaultServerKey
}

// EffectiveSkillsDataDir 返回本地技能中央库根目录（默认 ~/.qingya/skills，支持 monitor.json 与 QINGYA_SKILLS_DIR 覆写）。
func (c *Config) EffectiveSkillsDataDir() string {
	override := ""
	if c != nil {
		override = strings.TrimSpace(c.SkillsDataDir)
	}
	return skillclients.ResolveCentralSkillsDir(skillclients.DetectEnv(), override)
}

func (c *Config) QuotaAgentDisabled(agent string) bool {
	if c == nil {
		return true
	}
	want := strings.ToLower(strings.TrimSpace(agent))
	c.mu.RLock()
	defer c.mu.RUnlock()
	for _, item := range c.QuotaDisabledAgents {
		if strings.ToLower(strings.TrimSpace(item)) == want {
			return true
		}
	}
	return false
}

func (c *Config) QuotaConfigSnapshot(diags []apitypes.QuotaDiagnostic) apitypes.MonitorQuotaConfigSnapshot {
	c.mu.RLock()
	disabled := append([]string{}, c.QuotaDisabledAgents...)
	interval := c.QuotaIntervalSec
	cfgPath := c.ConfigPath
	enabled := c.QuotaSyncEnabled()
	c.mu.RUnlock()
	if interval <= 0 {
		interval = 300
	}
	sort.Strings(disabled)
	return apitypes.MonitorQuotaConfigSnapshot{
		Version:             buildinfo.Version,
		OS:                  runtime.GOOS,
		Arch:                runtime.GOARCH,
		ConfigPath:          cfgPath,
		QuotaEnabled:        enabled,
		QuotaIntervalSec:    interval,
		QuotaDisabledAgents: disabled,
		SupportedAgents:     SupportedQuotaAgents(),
		Diagnostics:         diags,
	}
}

func (c *Config) ApplyQuotaUpdate(disabled *[]string, intervalSec *int) apitypes.MonitorQuotaConfigSnapshot {
	c.mu.Lock()
	if disabled != nil {
		seen := map[string]struct{}{}
		clean := make([]string, 0, len(*disabled))
		for _, item := range *disabled {
			s := strings.ToLower(strings.TrimSpace(item))
			if s == "" {
				continue
			}
			if _, dup := seen[s]; dup {
				continue
			}
			seen[s] = struct{}{}
			clean = append(clean, s)
		}
		sort.Strings(clean)
		c.QuotaDisabledAgents = clean
	}
	if intervalSec != nil && *intervalSec > 0 {
		v := *intervalSec
		if v < 60 {
			v = 60
		}
		c.QuotaIntervalSec = v
	}
	c.mu.Unlock()
	return c.QuotaConfigSnapshot(nil)
}

// LoadConfigOptions 控制加载监控配置时的校验策略。
type LoadConfigOptions struct {
	// AllowEmptyServerURL 允许配置省略 server_url（仅用于 -local-server 内嵌本地服务模式）。
	AllowEmptyServerURL bool
}

// LoadConfig 加载独立监控端配置，要求 server_url 与 key 均非空。
func LoadConfig(path string) (*Config, error) {
	return LoadConfigWithOptions(path, LoadConfigOptions{})
}

// LoadConfigForLocalServer 加载内嵌本地服务模式配置：允许省略 server_url，但仍要求非空 key。
func LoadConfigForLocalServer(path string) (*Config, error) {
	return LoadConfigWithOptions(path, LoadConfigOptions{AllowEmptyServerURL: true})
}

// LoadConfigWithOptions 按指定校验策略加载监控配置文件并填充默认值。
func LoadConfigWithOptions(path string, opts LoadConfigOptions) (*Config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	// Strip UTF-8 BOM written by some Windows editors / PowerShell 5.1 UTF8.
	data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
	var c Config
	if err := json.Unmarshal(data, &c); err != nil {
		return nil, fmt.Errorf("parse config: %w", err)
	}
	c.ServerURL = strings.TrimSpace(c.ServerURL)
	c.Key = strings.TrimSpace(c.Key)
	if opts.AllowEmptyServerURL {
		if c.Key == "" {
			return nil, fmt.Errorf("key is required")
		}
	} else {
		if c.ServerURL == "" || c.Key == "" {
			return nil, fmt.Errorf("server_url and key are required")
		}
	}
	if c.MachineName == "" {
		host, _ := os.Hostname()
		c.MachineName = host
	}
	if c.MachineID == "" {
		c.MachineID = c.MachineName
	}
	if c.ReportIntervalSec <= 0 {
		c.ReportIntervalSec = 60
	}
	if c.MarkersDir == "" {
		home, _ := os.UserHomeDir()
		c.MarkersDir = filepath.Join(home, ".agent-status", "markers")
	}
	if c.CodexSessionsDir == "" {
		home, _ := os.UserHomeDir()
		c.CodexSessionsDir = filepath.Join(home, ".codex", "sessions")
	}
	if c.PiSessionsDir == "" {
		home, _ := os.UserHomeDir()
		c.PiSessionsDir = filepath.Join(home, ".pi", "agent", "sessions")
	}
	if c.ClaudeProjectsDir == "" {
		home, _ := os.UserHomeDir()
		c.ClaudeProjectsDir = filepath.Join(home, ".claude", "projects")
	}
	if c.UsageStateFile == "" {
		home, _ := os.UserHomeDir()
		c.UsageStateFile = filepath.Join(home, ".agent-status", "usage-cursors.json")
	}
	if c.UsageIntervalSec <= 0 {
		c.UsageIntervalSec = 60
	}
	if c.UsageDiscoverSec <= 0 {
		c.UsageDiscoverSec = 600
	}
	if c.QuotaIntervalSec <= 0 {
		c.QuotaIntervalSec = 300
	}
	if c.QuotaStateFile == "" {
		home, _ := os.UserHomeDir()
		c.QuotaStateFile = filepath.Join(home, ".agent-status", "quota-cache.json")
	}
	if c.QuotaPushDir == "" {
		home, _ := os.UserHomeDir()
		c.QuotaPushDir = filepath.Join(home, ".agent-status", "quota-push")
	}
	if strings.TrimSpace(c.MCPDataDir) == "" {
		home, _ := os.UserHomeDir()
		c.MCPDataDir = filepath.Join(home, ".agent-status", "mcp")
	}
	if strings.TrimSpace(c.SkillsDataDir) == "" {
		c.SkillsDataDir = c.EffectiveSkillsDataDir()
	}
	// CommandPollSec default 5; explicit 0 disables command polling fallback.
	if c.CommandPollSec < 0 {
		c.CommandPollSec = 5
	} else if c.CommandPollSec == 0 && !commandPollExplicitlyZero(data) {
		c.CommandPollSec = 5
	}
	c.usageAutoDiscover = true
	return &c, nil
}

// UsageAgentDisabled reports whether token collection is disabled for agent.
func (c *Config) UsageAgentDisabled(agent string) bool {
	if c == nil {
		return true
	}
	want := strings.ToLower(strings.TrimSpace(agent))
	c.mu.RLock()
	defer c.mu.RUnlock()
	for _, item := range c.UsageDisabledAgents {
		if strings.ToLower(strings.TrimSpace(item)) == want {
			return true
		}
	}
	return false
}

// UsageDirOverride returns comma-split expanded paths configured for agent.
func (c *Config) UsageDirOverride(agent string) []string {
	if c == nil {
		return nil
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	if len(c.UsageDirs) == 0 {
		return nil
	}
	want := strings.ToLower(strings.TrimSpace(agent))
	for k, v := range c.UsageDirs {
		if strings.ToLower(strings.TrimSpace(k)) != want {
			continue
		}
		return splitExpandedPaths(v)
	}
	return nil
}

// EffectiveWSLMode resolves usage_wsl_mode with AGENT_STATUS_WSL_MODE env fallback.
func (c *Config) EffectiveWSLMode() string {
	if c != nil {
		c.mu.RLock()
		raw := strings.TrimSpace(c.UsageWSLMode)
		c.mu.RUnlock()
		if raw != "" {
			return normalizeWSLMode(raw)
		}
	}
	if env := strings.TrimSpace(os.Getenv("AGENT_STATUS_WSL_MODE")); env != "" {
		return normalizeWSLMode(env)
	}
	return WSLModeBoth
}

// UsageConfigSnapshot returns a thread-safe snapshot of current usage collection settings.
func (c *Config) UsageConfigSnapshot() apitypes.MonitorUsageConfigSnapshot {
	if c == nil {
		return apitypes.MonitorUsageConfigSnapshot{
			Version:             buildinfo.Version,
			OS:                  runtime.GOOS,
			Arch:                runtime.GOARCH,
			UsageDisabledAgents: []string{},
			UsageWSLMode:        WSLModeBoth,
		}
	}
	c.mu.RLock()
	disabled := make([]string, 0, len(c.UsageDisabledAgents))
	for _, a := range c.UsageDisabledAgents {
		if v := strings.ToLower(strings.TrimSpace(a)); v != "" {
			disabled = append(disabled, v)
		}
	}
	sort.Strings(disabled)
	dirs := make(map[string]string, len(c.UsageDirs))
	for k, v := range c.UsageDirs {
		dirs[k] = v
	}
	rawWSL := strings.TrimSpace(c.UsageWSLMode)
	cfgPath := c.ConfigPath
	c.mu.RUnlock()

	mode := WSLModeBoth
	if rawWSL != "" {
		mode = normalizeWSLMode(rawWSL)
	} else if env := strings.TrimSpace(os.Getenv("AGENT_STATUS_WSL_MODE")); env != "" {
		mode = normalizeWSLMode(env)
	}
	return apitypes.MonitorUsageConfigSnapshot{
		Version:             buildinfo.Version,
		OS:                  runtime.GOOS,
		Arch:                runtime.GOARCH,
		ConfigPath:          cfgPath,
		UsageEnabled:        c.UsageScanEnabled(),
		UsageDisabledAgents: disabled,
		UsageWSLMode:        mode,
		UsageDirs:           dirs,
	}
}

// ApplyUsageUpdate atomically applies remote usage config changes to Config in memory.
func (c *Config) ApplyUsageUpdate(disabled *[]string, wslMode *string, dirs map[string]string, clearDirs bool) apitypes.MonitorUsageConfigSnapshot {
	if c == nil {
		return apitypes.MonitorUsageConfigSnapshot{}
	}
	c.mu.Lock()
	if disabled != nil {
		seen := make(map[string]struct{}, len(*disabled))
		next := make([]string, 0, len(*disabled))
		for _, item := range *disabled {
			v := strings.ToLower(strings.TrimSpace(item))
			if v == "" {
				continue
			}
			if _, dup := seen[v]; dup {
				continue
			}
			seen[v] = struct{}{}
			next = append(next, v)
		}
		sort.Strings(next)
		c.UsageDisabledAgents = next
	}
	if wslMode != nil {
		raw := strings.ToLower(strings.TrimSpace(*wslMode))
		switch raw {
		case "", "auto":
			c.UsageWSLMode = WSLModeBoth
		default:
			c.UsageWSLMode = normalizeWSLMode(raw)
		}
	}
	if clearDirs {
		c.UsageDirs = nil
	}
	if len(dirs) > 0 {
		if c.UsageDirs == nil {
			c.UsageDirs = make(map[string]string, len(dirs))
		}
		for k, v := range dirs {
			key := strings.ToLower(strings.TrimSpace(k))
			val := strings.TrimSpace(v)
			if key == "" {
				continue
			}
			if val == "" {
				delete(c.UsageDirs, key)
			} else {
				c.UsageDirs[key] = val
			}
		}
	}
	c.mu.Unlock()
	return c.UsageConfigSnapshot()
}

// Status mode constants for per-agent status monitoring.
const (
	StatusModeAuto = "auto"
	StatusModeHook = "hook"
	StatusModeFile = "file"
	StatusModeOff  = "off"
)

// NormalizeStatusMode normalizes a status mode string to auto|hook|file|off.
func NormalizeStatusMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case StatusModeHook, "plugin":
		return StatusModeHook
	case StatusModeFile, "passive":
		return StatusModeFile
	case StatusModeOff, "disabled", "none":
		return StatusModeOff
	default:
		return StatusModeAuto
	}
}

// EffectiveMarkersDir returns the native local markers directory.
func (c *Config) EffectiveMarkersDir() string {
	if c != nil {
		c.mu.RLock()
		dir := strings.TrimSpace(c.MarkersDir)
		c.mu.RUnlock()
		if dir != "" {
			if paths := splitExpandedPaths(dir); len(paths) > 0 {
				return paths[0]
			}
			return filepath.Clean(dir)
		}
	}
	home, _ := os.UserHomeDir()
	if home == "" {
		return filepath.Join(".agent-status", "markers")
	}
	return filepath.Join(home, ".agent-status", "markers")
}

// MarkerRoot describes one marker directory scanned by StateEngine.
type MarkerRoot struct {
	Dir           string
	CrossBoundary bool // true for Windows reading WSL Linux ~/.agent-status/markers
}

// MarkersDirs returns native and (on Windows / WSL) cross-boundary marker roots.
func (c *Config) MarkersDirs() []MarkerRoot {
	nativeDir := c.EffectiveMarkersDir()
	var wslHomes []string
	if c != nil {
		if len(c.wslHomesOverride) > 0 {
			wslHomes = c.wslHomesOverride
		} else if c.usageAutoDiscover {
			wslHomes = discoverWSLHomes()
		}
	}
	mode := c.EffectiveWSLMode()
	if len(wslHomes) == 0 || mode == WSLModeNativeOnly {
		return []MarkerRoot{{Dir: nativeDir, CrossBoundary: false}}
	}
	var wslRoots []MarkerRoot
	seen := map[string]struct{}{}
	for _, wh := range wslHomes {
		d := filepath.Clean(filepath.Join(wh, ".agent-status", "markers"))
		if _, dup := seen[d]; dup {
			continue
		}
		seen[d] = struct{}{}
		wslRoots = append(wslRoots, MarkerRoot{Dir: d, CrossBoundary: true})
	}
	if mode == WSLModeWSLOnly {
		return wslRoots
	}
	out := make([]MarkerRoot, 0, 1+len(wslRoots))
	if mode == WSLModeWSLFirst {
		out = append(out, wslRoots...)
		out = append(out, MarkerRoot{Dir: nativeDir, CrossBoundary: false})
	} else {
		out = append(out, MarkerRoot{Dir: nativeDir, CrossBoundary: false})
		out = append(out, wslRoots...)
	}
	return out
}

// StatusAgentDisabled reports whether status monitoring is disabled for agent (decoupled from usage_disabled_agents).
func (c *Config) StatusAgentDisabled(agent string) bool {
	if c == nil {
		return false
	}
	want := strings.ToLower(strings.TrimSpace(agent))
	c.mu.RLock()
	defer c.mu.RUnlock()
	for _, item := range c.StatusDisabledAgents {
		if strings.ToLower(strings.TrimSpace(item)) == want {
			return true
		}
	}
	for k, v := range c.StatusModes {
		if strings.ToLower(strings.TrimSpace(k)) == want && NormalizeStatusMode(v) == StatusModeOff {
			return true
		}
	}
	return false
}

// StatusAgentMode returns effective status mode for agent: auto|hook|file|off.
func (c *Config) StatusAgentMode(agent string) string {
	if c == nil {
		return StatusModeAuto
	}
	want := strings.ToLower(strings.TrimSpace(agent))
	c.mu.RLock()
	defer c.mu.RUnlock()
	for _, item := range c.StatusDisabledAgents {
		if strings.ToLower(strings.TrimSpace(item)) == want {
			return StatusModeOff
		}
	}
	for k, v := range c.StatusModes {
		if strings.ToLower(strings.TrimSpace(k)) == want {
			return NormalizeStatusMode(v)
		}
	}
	return StatusModeAuto
}

// ApplyStatusUpdate atomically applies remote status config changes in memory.
func (c *Config) ApplyStatusUpdate(disabled *[]string, modes map[string]string, clearModes bool) ([]string, map[string]string) {
	if c == nil {
		return []string{}, map[string]string{}
	}
	c.mu.Lock()
	if disabled != nil {
		seen := make(map[string]struct{}, len(*disabled))
		next := make([]string, 0, len(*disabled))
		for _, item := range *disabled {
			v := strings.ToLower(strings.TrimSpace(item))
			if v == "" {
				continue
			}
			if _, dup := seen[v]; dup {
				continue
			}
			seen[v] = struct{}{}
			next = append(next, v)
		}
		sort.Strings(next)
		c.StatusDisabledAgents = next
	}
	if clearModes {
		c.StatusModes = nil
	}
	if len(modes) > 0 {
		if c.StatusModes == nil {
			c.StatusModes = make(map[string]string, len(modes))
		}
		for k, v := range modes {
			key := strings.ToLower(strings.TrimSpace(k))
			if key == "" {
				continue
			}
			norm := NormalizeStatusMode(v)
			if norm == StatusModeAuto {
				delete(c.StatusModes, key)
			} else {
				c.StatusModes[key] = norm
			}
		}
	}
	outDisabled := append([]string{}, c.StatusDisabledAgents...)
	outModes := make(map[string]string, len(c.StatusModes))
	for k, v := range c.StatusModes {
		outModes[k] = v
	}
	c.mu.Unlock()
	return outDisabled, outModes
}

// StatusDataRoots resolves local data/session roots for status monitoring, completely independent of usage_disabled_agents.
func (c *Config) StatusDataRoots(agent string) []string {
	if c == nil || c.StatusAgentDisabled(agent) {
		return nil
	}
	return c.resolveAgentRoots(agent)
}

// UsageRoots resolves candidate scan roots for agent.
// Explicit UsageDirs overrides win; legacy Claude/Codex/Pi fields keep compatibility;
// default OS/env roots are auto-discovered when loaded via LoadConfig.
// On Windows, discovered WSL Linux homes are merged according to usage_wsl_mode.
func (c *Config) UsageRoots(agent string) []string {
	if c == nil || c.UsageAgentDisabled(agent) {
		return nil
	}
	return c.resolveAgentRoots(agent)
}

func (c *Config) resolveAgentRoots(agent string) []string {
	want := strings.ToLower(strings.TrimSpace(agent))
	if override := c.UsageDirOverride(want); len(override) > 0 {
		if want == "antigravity" {
			return expandAntigravityOverrideRoots(override)
		}
		return override
	}
	var nativeRoots []string
	switch want {
	case "claude":
		nativeRoots = splitExpandedPaths(c.ClaudeProjectsDir)
		if c.usageAutoDiscover {
			nativeRoots = appendOrcaNativeRoots("claude", nativeRoots)
		}
	case "codex":
		nativeRoots = splitExpandedPaths(c.CodexSessionsDir)
		if c.usageAutoDiscover {
			nativeRoots = appendOrcaNativeRoots("codex", nativeRoots)
		}
	case "pi":
		nativeRoots = splitExpandedPaths(c.PiSessionsDir)
	default:
		if !c.usageAutoDiscover && len(c.wslHomesOverride) == 0 {
			return nil
		}
		if c.usageAutoDiscover {
			nativeRoots = defaultUsageRoots(want)
		}
	}

	var wslHomes []string
	if len(c.wslHomesOverride) > 0 {
		wslHomes = c.wslHomesOverride
	} else if c.usageAutoDiscover {
		wslHomes = discoverWSLHomes()
	}
	if len(wslHomes) == 0 {
		return nativeRoots
	}
	var wslRoots []string
	seen := map[string]struct{}{}
	for _, wh := range wslHomes {
		for _, r := range linuxDefaultUsageRootsForHome(wh, want) {
			wslRoots = appendUniquePath(wslRoots, seen, r)
		}
	}
	return mergeNativeAndWSLRoots(nativeRoots, wslRoots, c.EffectiveWSLMode(), nil)
}

func splitExpandedPaths(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	home, _ := os.UserHomeDir()
	var out []string
	seen := map[string]struct{}{}
	for _, part := range strings.Split(raw, ",") {
		p := strings.TrimSpace(part)
		if p == "" {
			continue
		}
		if home != "" {
			if p == "~" {
				p = home
			} else if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, "~\\") {
				p = filepath.Join(home, p[2:])
			}
		}
		p = filepath.Clean(p)
		if _, dup := seen[p]; dup {
			continue
		}
		seen[p] = struct{}{}
		out = append(out, p)
	}
	return out
}

func appendUniquePath(dst []string, seen map[string]struct{}, p string) []string {
	p = strings.TrimSpace(p)
	if p == "" {
		return dst
	}
	p = filepath.Clean(p)
	if _, ok := seen[p]; ok {
		return dst
	}
	seen[p] = struct{}{}
	return append(dst, p)
}

func defaultUsageRoots(agent string) []string {
	home, _ := os.UserHomeDir()
	if home == "" {
		return nil
	}
	var out []string
	seen := map[string]struct{}{}
	add := func(p string) {
		out = appendUniquePath(out, seen, p)
	}
	switch agent {
	case "omp":
		// 固定家目录路径，不读 PI_CODING_AGENT_DIR，避免与 pi 双重扫描。
		add(filepath.Join(home, ".omp", "agent", "sessions"))
	case "omo":
		if v := strings.TrimSpace(os.Getenv("OMO_HOME")); v != "" {
			add(filepath.Join(v, "agent", "sessions"))
		}
		if v := strings.TrimSpace(os.Getenv("SENPI_CODING_AGENT_DIR")); v != "" {
			add(filepath.Join(v, "sessions"))
		}
		add(filepath.Join(home, ".omo", "agent", "sessions"))
		add(filepath.Join(home, ".senpi", "agent", "sessions"))
	case "opencode":
		if v := strings.TrimSpace(os.Getenv("OPENCODE_DATA_DIR")); v != "" {
			add(v)
		} else {
			if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
				add(filepath.Join(xdg, "opencode"))
			}
			add(filepath.Join(home, ".local", "share", "opencode"))
			if runtime.GOOS == "windows" {
				if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
					add(filepath.Join(appData, "opencode"))
				}
			}
		}
		for _, p := range orcaOpenCodeDataRoots(
			runtime.GOOS,
			home,
			os.Getenv("APPDATA"),
			os.Getenv("XDG_CONFIG_HOME"),
			os.Getenv("ORCA_USER_DATA_PATH"),
			out,
		) {
			add(p)
		}
	case "gemini":
		if v := strings.TrimSpace(os.Getenv("GEMINI_CLI_HOME")); v != "" {
			add(filepath.Join(v, "tmp"))
		}
		if v := strings.TrimSpace(os.Getenv("GEMINI_HOME")); v != "" {
			add(filepath.Join(v, "tmp"))
		}
		add(filepath.Join(home, ".gemini", "tmp"))
	case "dsh":
		if v := strings.TrimSpace(os.Getenv("DSH_HOME")); v != "" {
			add(filepath.Join(v, "sessions"))
		} else {
			add(filepath.Join(home, ".dsh", "sessions"))
		}
	case "antigravity":
		for _, p := range defaultAntigravityRoots(
			runtime.GOOS,
			home,
			os.Getenv("GEMINI_CLI_HOME"),
			os.Getenv("APPDATA"),
			os.Getenv("XDG_CONFIG_HOME"),
			os.Getenv("ORCA_USER_DATA_PATH"),
		) {
			add(p)
		}
	case "copilot":
		if v := strings.TrimSpace(os.Getenv("COPILOT_HOME")); v != "" {
			add(v)
		} else {
			add(filepath.Join(home, ".copilot"))
		}
	case "kimi":
		add(filepath.Join(home, ".kimi", "sessions"))
		if v := strings.TrimSpace(os.Getenv("KIMI_CODE_HOME")); v != "" {
			add(filepath.Join(v, "sessions"))
		}
		add(filepath.Join(home, ".kimi-code", "sessions"))
	case "qwen":
		if v := strings.TrimSpace(os.Getenv("QWEN_DATA_DIR")); v != "" {
			add(filepath.Join(v, "projects"))
		} else {
			add(filepath.Join(home, ".qwen", "projects"))
		}
	case "openclaw":
		if v := strings.TrimSpace(os.Getenv("OPENCLAW_STATE_DIR")); v != "" {
			add(filepath.Join(v, "agents"))
		} else {
			for _, dir := range []string{".openclaw", ".clawdbot", ".moltbot", ".moldbot"} {
				add(filepath.Join(home, dir, "agents"))
			}
		}
	case "hermes":
		if v := strings.TrimSpace(os.Getenv("HERMES_HOME")); v != "" {
			add(v)
		} else {
			add(filepath.Join(home, ".hermes"))
		}
	case "cline":
		switch {
		case strings.TrimSpace(os.Getenv("CLINE_SESSION_DATA_DIR")) != "":
			add(os.Getenv("CLINE_SESSION_DATA_DIR"))
		case strings.TrimSpace(os.Getenv("CLINE_DATA_DIR")) != "":
			add(filepath.Join(os.Getenv("CLINE_DATA_DIR"), "sessions"))
		case strings.TrimSpace(os.Getenv("CLINE_DIR")) != "":
			add(filepath.Join(os.Getenv("CLINE_DIR"), "data", "sessions"))
		default:
			add(filepath.Join(home, ".cline", "data", "sessions"))
		}
		for _, p := range vsCodeGlobalStorageTaskRoots(home, "saoudrizwan.claude-dev") {
			add(p)
		}
	case "roo":
		for _, p := range vsCodeGlobalStorageTaskRoots(home, "rooveterinaryinc.roo-cline") {
			add(p)
		}
	case "kilo":
		if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
			add(filepath.Join(xdg, "kilo"))
		}
		add(filepath.Join(home, ".local", "share", "kilo"))
		if runtime.GOOS == "windows" {
			if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
				add(filepath.Join(appData, "kilo"))
			}
		}
		for _, p := range vsCodeGlobalStorageTaskRoots(home, "kilocode.kilo-code") {
			add(p)
		}
	case "amp":
		if v := strings.TrimSpace(os.Getenv("AMP_DATA_DIR")); v != "" {
			add(filepath.Join(v, "threads"))
		}
		if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
			add(filepath.Join(xdg, "amp", "threads"))
		}
		add(filepath.Join(home, ".local", "share", "amp", "threads"))
		add(filepath.Join(home, ".config", "tokscale", "amp-cache", "threads"))
	case "droid":
		if v := strings.TrimSpace(os.Getenv("DROID_SESSIONS_DIR")); v != "" {
			add(v)
		} else {
			add(filepath.Join(home, ".factory", "sessions"))
		}
	case "goose":
		if v := strings.TrimSpace(os.Getenv("GOOSE_PATH_ROOT")); v != "" && filepath.IsAbs(v) {
			add(v)
		} else {
			if runtime.GOOS == "windows" {
				if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
					add(filepath.Join(appData, "Block", "goose"))
				}
			} else if runtime.GOOS == "darwin" {
				add(filepath.Join(home, "Library", "Application Support", "goose"))
				add(filepath.Join(home, "Library", "Application Support", "Block", "goose"))
			}
			if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
				add(filepath.Join(xdg, "goose"))
			}
			add(filepath.Join(home, ".local", "share", "goose"))
			add(filepath.Join(home, ".local", "share", "Block", "goose"))
		}
	case "zed":
		switch runtime.GOOS {
		case "darwin":
			add(filepath.Join(home, "Library", "Application Support", "Zed", "threads"))
		case "windows":
			if localApp := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); localApp != "" {
				add(filepath.Join(localApp, "Zed", "threads"))
			} else {
				add(filepath.Join(home, "AppData", "Local", "Zed", "threads"))
			}
		default:
			if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
				add(filepath.Join(xdg, "zed", "threads"))
			}
			add(filepath.Join(home, ".local", "share", "zed", "threads"))
		}
	case "kiro":
		add(filepath.Join(home, ".kiro", "sessions", "cli"))
		if runtime.GOOS == "darwin" {
			add(filepath.Join(home, "Library", "Application Support", "kiro-cli"))
		}
		if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
			add(filepath.Join(xdg, "kiro-cli"))
		}
		add(filepath.Join(home, ".local", "share", "kiro-cli"))
	case "grok":
		switch {
		case strings.TrimSpace(os.Getenv("TOKENTRACKER_GROK_HOME")) != "":
			add(os.Getenv("TOKENTRACKER_GROK_HOME"))
		case strings.TrimSpace(os.Getenv("GROK_HOME")) != "":
			add(os.Getenv("GROK_HOME"))
		default:
			add(filepath.Join(home, ".grok"))
		}
	case "zcode":
		add(filepath.Join(home, ".zcode"))
	case "codebuddy":
		add(filepath.Join(home, ".codebuddy", "projects"))
	case "workbuddy":
		add(filepath.Join(home, ".workbuddy", "projects"))
		if v := strings.TrimSpace(os.Getenv("WORKBUDDY_AI_HOME")); v != "" {
			add(filepath.Join(v, "projects"))
		} else {
			add(filepath.Join(home, ".workbuddy-ai", "projects"))
		}
	}
	return out
}

// commandPollExplicitlyZero detects `"command_poll_sec": 0` in raw JSON.
func commandPollExplicitlyZero(data []byte) bool {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return false
	}
	v, ok := raw["command_poll_sec"]
	if !ok {
		return false
	}
	var n int
	if err := json.Unmarshal(v, &n); err != nil {
		return false
	}
	return n == 0
}
