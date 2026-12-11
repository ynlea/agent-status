package apitypes

import (
	"encoding/json"
	"strings"
	"time"
)

// 原生多设备 MCP 网关默认配置与协议常量。
const (
	MCPDefaultListenHost             = "127.0.0.1"
	MCPDefaultListenPort             = 18790
	MCPDefaultServerKey              = "qingya"
	MCPDefaultToolNameBudget         = 52
	MCPDefaultIdleStopMinutes        = 10
	MCPDefaultSessionIdleMinutes     = 30
	MCPDefaultCallIdleTimeoutSec     = 300
	MCPDefaultCallLogRetentionDays   = 30
	MCPDefaultIdleSleepSec           = 600
	MCPDefaultManagedStartTimeoutSec = 30
	MCPDefaultManagedStopGraceSec    = 5
	MCPDefaultManagedMaxRestarts     = 3
	MCPDefaultDrainTimeoutSec        = 15

	// 自动路由模式内置元工具名。
	MCPMetaToolUseProject = "qingya__use_project"
	MCPMetaToolCallTool   = "qingya__call_tool"

	// 全局作用域标识。
	MCPScopeGlobal = "global"

	// 上游传输协议枚举。
	MCPTransportStdio          = "stdio"
	MCPTransportStreamableHTTP = "streamable_http"
	MCPTransportSSE            = "sse"

	// 上游实例复用粒度枚举。
	MCPShareScopeGlobal  = "global"
	MCPShareScopeProject = "project"
	MCPShareScopeSession = "session"

	// 托管服务休眠策略枚举。
	MCPSleepPolicyOnDemand = "on_demand"
	MCPSleepPolicyAlwaysOn = "always_on"
	MCPSleepPolicyManual   = "manual"

	// 本地托管进程运行时类型（不含 Docker）。
	MCPManagedRuntimeBinary = "binary"
	MCPManagedRuntimePython = "python"
	MCPManagedRuntimeNode   = "node"
	MCPManagedRuntimeScript = "script"

	// 托管服务生命周期状态枚举。
	MCPLifecycleStopped  = "stopped"
	MCPLifecycleStarting = "starting"
	MCPLifecycleRunning  = "running"
	MCPLifecycleSleeping = "sleeping"
	MCPLifecycleStopping = "stopping"
	MCPLifecycleFailed   = "failed"

	// 上游服务展示状态枚举。
	MCPUpstreamStatusRunning  = "running"
	MCPUpstreamStatusReady    = "ready"
	MCPUpstreamStatusStandby  = "standby"
	MCPUpstreamStatusUnprobed = "unprobed"
	MCPUpstreamStatusFailed   = "failed"
	MCPUpstreamStatusExited   = "exited"
	MCPUpstreamStatusDisabled = "disabled"
	MCPUpstreamStatusStarting = "starting"
	MCPUpstreamStatusSleeping = "sleeping"
	MCPUpstreamStatusStopping = "stopping"
	MCPUpstreamStatusStopped  = "stopped"

	// 上游服务五态健康汇总模型。
	MCPUpstreamHealthRunning  = "running"
	MCPUpstreamHealthReady    = "ready"
	MCPUpstreamHealthUnprobed = "unprobed"
	MCPUpstreamHealthOffline  = "offline"
	MCPUpstreamHealthDisabled = "disabled"

	// 单机本地网关运行状态枚举。
	MCPGatewayStateRunning      = "running"
	MCPGatewayStateDisabled     = "disabled"
	MCPGatewayStatePortConflict = "port_conflict"
	MCPGatewayStateError        = "error"
	MCPGatewayStateDraining     = "draining"

	// 工具覆写作用域与解析来源枚举。
	MCPOverrideScopeDefault   = "default"
	MCPOverrideScopeClient    = "client"
	MCPOverrideSourceUpstream = "upstream"
	MCPOverrideSourceDefault  = "default"
	MCPOverrideSourceClient   = "client"

	// 工具调用结果状态枚举。
	MCPCallStatusOK        = "ok"
	MCPCallStatusToolError = "tool_error"
	MCPCallStatusFailed    = "failed"
	MCPCallStatusBlocked   = "blocked"
	MCPCallStatusCancelled = "cancelled"

	// 客户端配置快照来源类型。
	MCPSnapshotKindApply      = "apply"
	MCPSnapshotKindRemove     = "remove"
	MCPSnapshotKindPreRestore = "pre_restore"

	// 客户端配置扫描导入目标层级。
	MCPImportTargetGlobal         = "global"
	MCPImportTargetDeviceOverride = "device_override"
	MCPImportTargetProject        = "project"

	// 客户端配置文件格式枚举。
	MCPClientFormatJSON  = "json"
	MCPClientFormatJSONC = "jsonc"
	MCPClientFormatTOML  = "toml"

	// 导入候选冲突状态枚举。
	MCPImportConflictNone         = "none"
	MCPImportConflictExistsGlobal = "exists_global"
	MCPImportConflictExistsDevice = "exists_device"
)

// MCPPresetClientIDs 列出内置支持的 16 个预设客户端规范标识。
var MCPPresetClientIDs = []string{
	"claude-code",
	"codex",
	"cursor",
	"antigravity",
	"windsurf",
	"vscode",
	"opencode",
	"gemini-cli",
	"kimi",
	"kiro-cli",
	"pi",
	"trae",
	"qoder",
	"zcode",
	"codebuddy",
	"workbuddy",
}

// NormalizeMCPTransport 规范化上游传输协议名称（兼容 http 别名）。
func NormalizeMCPTransport(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "stdio":
		return MCPTransportStdio
	case "http", "streamable_http", "streamable-http", "streamablehttp":
		return MCPTransportStreamableHTTP
	case "sse":
		return MCPTransportSSE
	default:
		return strings.ToLower(strings.TrimSpace(raw))
	}
}

// ValidMCPTransport 校验上游传输协议是否合法。
func ValidMCPTransport(t string) bool {
	switch NormalizeMCPTransport(t) {
	case MCPTransportStdio, MCPTransportStreamableHTTP, MCPTransportSSE:
		return true
	default:
		return false
	}
}

// ValidMCPShareScope 校验上游复用粒度是否合法。
func ValidMCPShareScope(s string) bool {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", MCPShareScopeGlobal, MCPShareScopeProject, MCPShareScopeSession:
		return true
	default:
		return false
	}
}

// ValidMCPSleepPolicy 校验休眠策略是否合法。
func ValidMCPSleepPolicy(p string) bool {
	switch strings.ToLower(strings.TrimSpace(p)) {
	case "", MCPSleepPolicyOnDemand, MCPSleepPolicyAlwaysOn, MCPSleepPolicyManual:
		return true
	default:
		return false
	}
}

// ValidMCPManagedRuntime 校验本地托管进程运行时是否合法（明确排除 Docker）。
func ValidMCPManagedRuntime(r string) bool {
	switch strings.ToLower(strings.TrimSpace(r)) {
	case "", MCPManagedRuntimeBinary, MCPManagedRuntimePython, MCPManagedRuntimeNode, MCPManagedRuntimeScript:
		return true
	default:
		return false
	}
}

// ValidMCPOverrideScope 校验工具覆写作用域是否合法。
func ValidMCPOverrideScope(scope string) bool {
	switch strings.ToLower(strings.TrimSpace(scope)) {
	case MCPOverrideScopeDefault, MCPOverrideScopeClient:
		return true
	default:
		return false
	}
}

// ValidMCPCallStatus 校验调用记录状态枚举是否合法。
func ValidMCPCallStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case MCPCallStatusOK, MCPCallStatusToolError, MCPCallStatusFailed,
		MCPCallStatusBlocked, MCPCallStatusCancelled:
		return true
	default:
		return false
	}
}

// ValidMCPSlug 校验服务/项目/令牌标识格式：1..64 字符，小写字母或数字开头，仅含小写字母、数字、-、_。
func ValidMCPSlug(raw string) bool {
	s := strings.TrimSpace(raw)
	if len(s) == 0 || len(s) > 64 {
		return false
	}
	if s == MCPScopeGlobal || s == "__global__" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if i == 0 && !isAlphaNum {
			return false
		}
		if !isAlphaNum && c != '-' && c != '_' {
			return false
		}
	}
	return true
}

// MCPServiceID 组装规范服务标识 `<scope>/<upstream_id>`。
func MCPServiceID(scope, upstreamID string) string {
	sc := strings.TrimSpace(scope)
	if sc == "" {
		sc = MCPScopeGlobal
	}
	return sc + "/" + strings.TrimSpace(upstreamID)
}

// ParseMCPServiceID 拆解 `<scope>/<upstream_id>` 格式的服务标识。
func ParseMCPServiceID(serviceID string) (scope, upstreamID string, ok bool) {
	sc, name, found := strings.Cut(strings.TrimSpace(serviceID), "/")
	if !found {
		return "", "", false
	}
	sc = strings.TrimSpace(sc)
	name = strings.TrimSpace(name)
	if sc == "" || name == "" {
		return "", "", false
	}
	return sc, name, true
}

// MCPUpstreamHealthForStatus 将细粒度上游状态归并为五态健康模型。
func MCPUpstreamHealthForStatus(status string) string {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case MCPUpstreamStatusDisabled:
		return MCPUpstreamHealthDisabled
	case MCPUpstreamStatusRunning:
		return MCPUpstreamHealthRunning
	case MCPUpstreamStatusFailed, MCPUpstreamStatusExited:
		return MCPUpstreamHealthOffline
	case MCPUpstreamStatusUnprobed:
		return MCPUpstreamHealthUnprobed
	default:
		return MCPUpstreamHealthReady
	}
}

// DefaultMCPGatewaySettings 返回网关全局默认配置。
func DefaultMCPGatewaySettings() MCPGatewaySettings {
	return MCPGatewaySettings{
		DefaultServerKey:     MCPDefaultServerKey,
		DefaultListenPort:    MCPDefaultListenPort,
		DefaultEnabled:       true,
		ToolNameBudget:       MCPDefaultToolNameBudget,
		IdleStopMinutes:      MCPDefaultIdleStopMinutes,
		SessionIdleMinutes:   MCPDefaultSessionIdleMinutes,
		CallIdleTimeoutSec:   MCPDefaultCallIdleTimeoutSec,
		CallLogRetentionDays: MCPDefaultCallLogRetentionDays,
		RecordCallPayloads:   true,
		FreezeSessionTools:   true,
		DrainTimeoutSec:      MCPDefaultDrainTimeoutSec,
	}
}

// ---- 全局配置、模板、项目、设备覆写与加密密钥 ----

// MCPGatewaySettings 描述中心服务端保存的全局网关运行策略。
type MCPGatewaySettings struct {
	DefaultServerKey     string    `json:"default_server_key"`
	DefaultListenPort    int       `json:"default_listen_port"`
	DefaultEnabled       bool      `json:"default_enabled"`
	ToolNameBudget       int       `json:"tool_name_budget"`
	IdleStopMinutes      int       `json:"idle_stop_minutes"`
	SessionIdleMinutes   int       `json:"session_idle_minutes"`
	CallIdleTimeoutSec   int       `json:"call_idle_timeout_sec"`
	CallLogRetentionDays int       `json:"call_log_retention_days"`
	RecordCallPayloads   bool      `json:"record_call_payloads"`
	FreezeSessionTools   bool      `json:"freeze_session_tools"`
	DrainTimeoutSec      int       `json:"drain_timeout_sec"`
	UpdatedAt            time.Time `json:"updated_at,omitempty"`
}

// MCPToolFilterRules 控制单个上游服务的工具白名单/黑名单。
type MCPToolFilterRules struct {
	Allow []string `json:"allow,omitempty"`
	Deny  []string `json:"deny,omitempty"`
}

// MCPAgentVisibilityRules 控制哪些客户端/代理可见该上游服务；
// Only 非空时仅允许列表内的代理可见，Deny 中的代理始终屏蔽（Deny 优先于 Only）。
type MCPAgentVisibilityRules struct {
	Only []string `json:"only,omitempty"`
	Deny []string `json:"deny,omitempty"`
}

// MCPManagedProcessConfig 描述本地脚本/二进制托管进程生命周期配置（无 Docker）。
type MCPManagedProcessConfig struct {
	Enabled         bool              `json:"enabled"`
	Runtime         string            `json:"runtime,omitempty"` // binary | python | node | script
	Command         string            `json:"command,omitempty"`
	Args            []string          `json:"args,omitempty"`
	Cwd             string            `json:"cwd,omitempty"`
	Env             map[string]string `json:"env,omitempty"`
	ReadyURL        string            `json:"ready_url,omitempty"`
	StartTimeoutSec int               `json:"start_timeout_sec,omitempty"`
	StopGraceSec    int               `json:"stop_grace_sec,omitempty"`
	AutoRestart     *bool             `json:"auto_restart,omitempty"`
	MaxRestarts     int               `json:"max_restarts,omitempty"`
}

// MCPUpstreamTemplate 描述单个 MCP 上游服务模板（可用于全局、项目或设备本地覆写层）。
// env、headers、args、url 中的 `${ENV_VAR}` 在设备本机环境变量解析，`${secret:NAME}` 从中心加密密钥库下发后解析。
type MCPUpstreamTemplate struct {
	ID                string                   `json:"id"`
	Scope             string                   `json:"scope,omitempty"` // global | <project_id>
	Title             string                   `json:"title,omitempty"`
	Description       string                   `json:"description,omitempty"`
	Icon              string                   `json:"icon,omitempty"` // 仅界面展示，不进入 MCP 协议
	Transport         string                   `json:"transport"`      // stdio | streamable_http | sse
	Command           string                   `json:"command,omitempty"`
	Args              []string                 `json:"args,omitempty"`
	Env               map[string]string        `json:"env,omitempty"`
	Cwd               string                   `json:"cwd,omitempty"`
	URL               string                   `json:"url,omitempty"`
	Headers           map[string]string        `json:"headers,omitempty"`
	ShareScope        string                   `json:"share_scope,omitempty"` // global | project | session
	Tools             MCPToolFilterRules       `json:"tools,omitempty"`
	Agents            MCPAgentVisibilityRules  `json:"agents,omitempty"`
	StartupTimeoutSec int                      `json:"startup_timeout_sec,omitempty"`
	Enabled           bool                     `json:"enabled"`
	SleepPolicy       string                   `json:"sleep_policy,omitempty"` // on_demand | always_on | manual
	IdleSleepSec      *int                     `json:"idle_sleep_sec,omitempty"`
	Managed           *MCPManagedProcessConfig `json:"managed,omitempty"`
	UpdatedAt         time.Time                `json:"updated_at,omitempty"`
}

// EffectiveShareScope 返回未显式指定时的默认复用粒度（stdio 默认 session，远程默认 global）。
func (u MCPUpstreamTemplate) EffectiveShareScope() string {
	if s := strings.ToLower(strings.TrimSpace(u.ShareScope)); s != "" {
		return s
	}
	if NormalizeMCPTransport(u.Transport) == MCPTransportStdio {
		return MCPShareScopeSession
	}
	return MCPShareScopeGlobal
}

// EffectiveIdleSleepSec 返回未显式指定时的默认空闲休眠秒数（0 表示关闭自动休眠）。
func (u MCPUpstreamTemplate) EffectiveIdleSleepSec() int {
	if u.IdleSleepSec != nil {
		if *u.IdleSleepSec < 0 {
			return 0
		}
		return *u.IdleSleepSec
	}
	return MCPDefaultIdleSleepSec
}

// MCPProject 描述跨设备共享的逻辑项目定义（实际本机路径由各设备 MCPDeviceOverride.ProjectRoots 映射）。
type MCPProject struct {
	ID            string                `json:"id"`
	Name          string                `json:"name"`
	Description   string                `json:"description,omitempty"` // 暴露在自动路由项目索引中
	Note          string                `json:"note,omitempty"`        // 仅界面备注，不进入 MCP 协议
	Color         string                `json:"color,omitempty"`       // #rrggbb，仅界面配色，不进入 MCP 协议
	DisabledTools []string              `json:"disabled_tools,omitempty"`
	Upstreams     []MCPUpstreamTemplate `json:"upstreams,omitempty"`
	UpdatedAt     time.Time             `json:"updated_at,omitempty"`
}

// MCPUpstreamOverride 描述某台设备对单个全局/项目模板的字段级覆写。
type MCPUpstreamOverride struct {
	Enabled         *bool             `json:"enabled,omitempty"`
	Command         *string           `json:"command,omitempty"`
	Args            *[]string         `json:"args,omitempty"`
	Cwd             *string           `json:"cwd,omitempty"`
	URL             *string           `json:"url,omitempty"`
	Env             map[string]string `json:"env,omitempty"`
	UnsetEnv        []string          `json:"unset_env,omitempty"`
	Headers         map[string]string `json:"headers,omitempty"`
	UnsetHeaders    []string          `json:"unset_headers,omitempty"`
	ManagedCommand  *string           `json:"managed_command,omitempty"`
	ManagedArgs     *[]string         `json:"managed_args,omitempty"`
	ManagedCwd      *string           `json:"managed_cwd,omitempty"`
	ManagedEnv      map[string]string `json:"managed_env,omitempty"`
	ManagedReadyURL *string           `json:"managed_ready_url,omitempty"`
}

// 设备网关网络代理模式枚举。
const (
	MCPProxyModeSystem = "system" // 跟随设备系统/环境变量代理（默认）
	MCPProxyModeCustom = "custom" // 使用手动指定的代理地址
	MCPProxyModeDirect = "direct" // 强制直连，不走代理
)

// NormalizeMCPProxyMode 规范化代理模式字符串，空值默认回落为 system。
func NormalizeMCPProxyMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", MCPProxyModeSystem:
		return MCPProxyModeSystem
	case MCPProxyModeCustom:
		return MCPProxyModeCustom
	case MCPProxyModeDirect:
		return MCPProxyModeDirect
	default:
		return strings.ToLower(strings.TrimSpace(raw))
	}
}

// ValidMCPProxyMode 判断是否为受支持的代理模式。
func ValidMCPProxyMode(raw string) bool {
	switch NormalizeMCPProxyMode(raw) {
	case MCPProxyModeSystem, MCPProxyModeCustom, MCPProxyModeDirect:
		return true
	default:
		return false
	}
}

// MCPProxyConfig 描述单台设备上本地 MCP 网关的网络代理策略。
type MCPProxyConfig struct {
	Mode    string `json:"mode,omitempty"`     // system | custom | direct（默认 system）
	URL     string `json:"url,omitempty"`      // 自定义代理地址（http/https/socks5/socks5h）
	NoProxy string `json:"no_proxy,omitempty"` // 逗号分隔的直连白名单
}

// MCPDetectedProxyInfo 描述从目标设备操作系统与环境变量中探测到的当前代理配置。
type MCPDetectedProxyInfo struct {
	Detected bool   `json:"detected"`
	Source   string `json:"source,omitempty"` // env | windows_registry | macos_scutil | gnome_gsettings | kde_kioslaverc | none
	URL      string `json:"url,omitempty"`    // 主要代理地址（已脱敏凭据）
	HTTPURL  string `json:"http_url,omitempty"`
	HTTPSURL string `json:"https_url,omitempty"`
	SOCKSURL string `json:"socks_url,omitempty"`
	NoProxy  string `json:"no_proxy,omitempty"`
}

// MCPProxyTestResult 是远程命令 mcp_test_proxy 返回的代理连通性探测结果。
type MCPProxyTestResult struct {
	OK             bool                 `json:"ok"`
	Mode           string               `json:"mode"`
	TargetURL      string               `json:"target_url"`
	EffectiveProxy string               `json:"effective_proxy,omitempty"`
	ProxySource    string               `json:"proxy_source,omitempty"`
	StatusCode     int                  `json:"status_code,omitempty"`
	LatencyMs      int64                `json:"latency_ms"`
	Error          string               `json:"error,omitempty"`
	SystemProxy    MCPDetectedProxyInfo `json:"system_proxy"`
}

// MCPDeviceOverride 描述单台设备上的本机差异配置（端口、开关、代理、工作区路径映射、模板覆写及设备专属本地服务）。
type MCPDeviceOverride struct {
	MachineID         string                         `json:"machine_id"`
	Enabled           *bool                          `json:"enabled,omitempty"`
	ListenHost        string                         `json:"listen_host,omitempty"` // 仅允许回环地址 127.0.0.1 或 ::1
	ListenPort        *int                           `json:"listen_port,omitempty"`
	ServerKey         string                         `json:"server_key,omitempty"`
	Proxy             *MCPProxyConfig                `json:"proxy,omitempty"`              // 本机网关网络代理策略
	ProjectRoots      map[string]string              `json:"project_roots,omitempty"`      // project_id -> 本机工作区绝对路径
	UpstreamOverrides map[string]MCPUpstreamOverride `json:"upstream_overrides,omitempty"` // service_id (<scope>/<id>) -> 覆写项
	LocalUpstreams    []MCPUpstreamTemplate          `json:"local_upstreams,omitempty"`    // 仅本设备生效的本地服务
	UpdatedAt         time.Time                      `json:"updated_at,omitempty"`
}

// MCPSecretMeta 是中心加密密钥库对外展示的脱敏元数据（绝不向普通控制面 GET 接口返回明文）。
type MCPSecretMeta struct {
	Name        string    `json:"name"`
	Scope       string    `json:"scope"` // global | machine:<machine_id>
	Description string    `json:"description,omitempty"`
	MaskedHint  string    `json:"masked_hint"`
	HasValue    bool      `json:"has_value"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// MCPSecretUpsertRequest 用于创建或更新加密存储的密钥值。
type MCPSecretUpsertRequest struct {
	Scope       string `json:"scope,omitempty"` // 默认 global，可设为 machine:<machine_id>
	Description string `json:"description,omitempty"`
	Value       string `json:"value"` // 仅写入传输，服务端立刻 AES-256-GCM 加密落盘
}

// MCPEntryToken 描述多命名网关入口令牌（可绑定 client_kind / agent 用于可见性与工具覆写解析）。
type MCPEntryToken struct {
	ID          string    `json:"id"`
	Name        string    `json:"name"`
	TokenSuffix string    `json:"token_suffix"`
	// Token 仅在创建、轮换、单令牌显式查看及监测端配置同步包中返回，列表接口中留空。
	Token      string    `json:"token,omitempty"`
	Agent      string    `json:"agent,omitempty"`
	ClientKind string    `json:"client_kind,omitempty"`
	Color      string    `json:"color,omitempty"`
	MachineID  string    `json:"machine_id,omitempty"` // 空表示跨设备通用
	IsDefault  bool      `json:"is_default,omitempty"`
	CreatedAt  time.Time `json:"created_at,omitempty"`
	UpdatedAt  time.Time `json:"updated_at,omitempty"`
}

// MCPEntryTokenUpsertRequest 用于创建或更新入口令牌元数据。
type MCPEntryTokenUpsertRequest struct {
	Name       string `json:"name"`
	Agent      string `json:"agent,omitempty"`
	ClientKind string `json:"client_kind,omitempty"`
	Color      string `json:"color,omitempty"`
	MachineID  string `json:"machine_id,omitempty"`
}

// MCPToolOverride 描述工具级别名与描述覆写（客户端级优先于全局默认级）。
type MCPToolOverride struct {
	ServiceID        string    `json:"service_id"`
	OriginalToolName string    `json:"original_tool_name"`
	ScopeType        string    `json:"scope_type"`         // default | client
	ScopeID          string    `json:"scope_id,omitempty"` // scope_type=client 时必填规范客户端 ID
	AliasSuffix      string    `json:"alias_suffix,omitempty"`
	Description      string    `json:"description,omitempty"`
	UpdatedAt        time.Time `json:"updated_at,omitempty"`
}

// MCPResolvedToolOverride 描述经客户端/默认/上游三级合并与预算截断后的生效工具元数据。
type MCPResolvedToolOverride struct {
	OriginalName            string `json:"original_name"`
	ExposedName             string `json:"exposed_name"`
	EffectiveName           string `json:"effective_name"`
	AliasSuffix             string `json:"alias_suffix,omitempty"`
	EffectiveDescription    string `json:"effective_description,omitempty"`
	OverrideSource          string `json:"override_source"` // upstream | default | client
	AliasSource             string `json:"alias_source"`
	DescriptionSource       string `json:"description_source"`
	EstimatedTokens         int    `json:"estimated_tokens"`
	OriginalEstimatedTokens int    `json:"original_estimated_tokens"`
}

// MCPConfigSnapshot 是管理端 GET /api/v1/mcp/config 返回的脱敏完整配置快照。
type MCPConfigSnapshot struct {
	Version         int64                 `json:"version"`
	Settings        MCPGatewaySettings    `json:"settings"`
	Upstreams       []MCPUpstreamTemplate `json:"upstreams"`
	Projects        []MCPProject          `json:"projects"`
	DeviceOverrides []MCPDeviceOverride   `json:"device_overrides"`
	EntryTokens     []MCPEntryToken       `json:"entry_tokens"` // 列表脱敏，不含明文 Token
	ToolOverrides   []MCPToolOverride     `json:"tool_overrides"`
	Secrets         []MCPSecretMeta       `json:"secrets"` // 仅元数据与脱敏提示，不含明文
	UpdatedAt       time.Time             `json:"updated_at"`
}

// MCPConfigSyncEnvelope 是中心服务端向已鉴权监测端下发的版本化配置同步包（含本机生效密钥明文）。
type MCPConfigSyncEnvelope struct {
	Version         int64                 `json:"version"`
	ConfigHash      string                `json:"config_hash"`
	MachineID       string                `json:"machine_id"`
	GeneratedAt     time.Time             `json:"generated_at"`
	Settings        MCPGatewaySettings    `json:"settings"`
	DeviceOverride  MCPDeviceOverride     `json:"device_override"`
	Upstreams       []MCPUpstreamTemplate `json:"upstreams"`
	Projects        []MCPProject          `json:"projects"`
	EntryTokens     []MCPEntryToken       `json:"entry_tokens"` // 含明文 Token，供本地鉴权与客户端接入
	ToolOverrides   []MCPToolOverride     `json:"tool_overrides"`
	ResolvedSecrets map[string]string     `json:"resolved_secrets,omitempty"` // 本机生效密钥明文（机级覆盖全局）
}

// ---- 单机网关运行状态、工具目录缓存、托管服务与上报载荷 ----

// MCPMachineSummary 是挂载在 Machine 与心跳 ReportRequest 上的轻量网关运行摘要（用于状态展示与升级安全提醒）。
type MCPMachineSummary struct {
	Enabled             bool      `json:"enabled"`
	State               string    `json:"state"` // running | disabled | port_conflict | error | draining
	ListenAddr          string    `json:"listen_addr,omitempty"`
	EndpointURL         string    `json:"endpoint_url,omitempty"`
	ServerKey           string    `json:"server_key,omitempty"`
	ConfigVersion       int64     `json:"config_version,omitempty"`
	ConfigHash          string    `json:"config_hash,omitempty"`
	PendingSyncSessions int       `json:"pending_sync_sessions,omitempty"`
	ActiveSessions      int       `json:"active_sessions,omitempty"`
	InFlightCalls       int       `json:"in_flight_calls,omitempty"`
	UpstreamCount       int       `json:"upstream_count,omitempty"`
	RunningUpstreams    int       `json:"running_upstreams,omitempty"`
	SleepingUpstreams   int       `json:"sleeping_upstreams,omitempty"`
	FailedUpstreams     int       `json:"failed_upstreams,omitempty"`
	TotalTools          int       `json:"total_tools,omitempty"`
	ExposedTools        int       `json:"exposed_tools,omitempty"`
	EstimatedTokens     int       `json:"estimated_tokens,omitempty"`
	TotalMemoryBytes    int64     `json:"total_memory_bytes,omitempty"`
	LastError           string    `json:"last_error,omitempty"`
	UpdatedAt           time.Time `json:"updated_at,omitempty"`
}

// MCPManagedServiceStatus 描述单个托管进程或 stdio 上游的实时生命周期与内存占用快照。
type MCPManagedServiceStatus struct {
	State        string     `json:"state"` // stopped | starting | running | sleeping | stopping | failed
	Managed      bool       `json:"managed"`
	Runtime      string     `json:"runtime,omitempty"`
	SleepPolicy  string     `json:"sleep_policy,omitempty"`
	IdleSleepSec int        `json:"idle_sleep_sec,omitempty"`
	PID          int        `json:"pid,omitempty"`
	MemoryBytes  int64      `json:"memory_bytes,omitempty"`
	LastActiveAt *time.Time `json:"last_active_at,omitempty"`
	StartedAt    *time.Time `json:"started_at,omitempty"`
	RestartCount int        `json:"restart_count,omitempty"`
	LastError    string     `json:"last_error,omitempty"`
}

// MCPUpstreamInstanceInfo 描述连接池中单个活跃上游实例。
type MCPUpstreamInstanceInfo struct {
	Key           string     `json:"key"`
	ShareScope    string     `json:"share_scope"`
	ProjectID     string     `json:"project_id,omitempty"`
	SessionID     string     `json:"session_id,omitempty"`
	Transport     string     `json:"transport"`
	PID           int        `json:"pid,omitempty"`
	MemoryBytes   int64      `json:"memory_bytes,omitempty"`
	InFlightCalls int        `json:"in_flight_calls,omitempty"`
	StartedAt     *time.Time `json:"started_at,omitempty"`
	LastActiveAt  *time.Time `json:"last_active_at,omitempty"`
}

// MCPCatalogToolItem 描述工具目录缓存中单条工具元数据与词元估算。
type MCPCatalogToolItem struct {
	OriginalName            string          `json:"original_name"`
	ExposedName             string          `json:"exposed_name"`
	EffectiveName           string          `json:"effective_name"`
	AliasSuffix             string          `json:"alias_suffix,omitempty"`
	Description             string          `json:"description,omitempty"`
	EffectiveDescription    string          `json:"effective_description,omitempty"`
	OverrideSource          string          `json:"override_source,omitempty"`
	AliasSource             string          `json:"alias_source,omitempty"`
	DescriptionSource       string          `json:"description_source,omitempty"`
	EstimatedTokens         int             `json:"estimated_tokens"`
	OriginalEstimatedTokens int             `json:"original_estimated_tokens"`
	InputSchema             json.RawMessage `json:"input_schema,omitempty"`
	Allowed                 bool            `json:"allowed"`
	ProjectDisabled         bool            `json:"project_disabled,omitempty"`
}

// MCPUpstreamRuntime 描述单台设备上某个上游服务的运行态、目录摘要与内存指标。
type MCPUpstreamRuntime struct {
	ServiceID               string                    `json:"service_id"`
	Scope                   string                    `json:"scope"`
	UpstreamID              string                    `json:"upstream_id"`
	Title                   string                    `json:"title,omitempty"`
	Transport               string                    `json:"transport"`
	ShareScope              string                    `json:"share_scope"`
	Enabled                 bool                      `json:"enabled"`
	Managed                 bool                      `json:"managed"`
	LocalOnly               bool                      `json:"local_only,omitempty"`
	Status                  string                    `json:"status"`
	Health                  string                    `json:"health"`
	Lifecycle               MCPManagedServiceStatus   `json:"lifecycle"`
	ExposedTools            int                       `json:"exposed_tools"`
	TotalTools              int                       `json:"total_tools"`
	EstimatedTokens         int                       `json:"estimated_tokens"`
	OriginalEstimatedTokens int                       `json:"original_estimated_tokens"`
	RunningInstances        int                       `json:"running_instances"`
	MemoryBytes             int64                     `json:"memory_bytes,omitempty"`
	CatalogFetchedAt        *time.Time                `json:"catalog_fetched_at,omitempty"`
	Instructions            string                    `json:"instructions,omitempty"`
	LastError               string                    `json:"last_error,omitempty"`
	Instances               []MCPUpstreamInstanceInfo `json:"instances,omitempty"`
	Tools                   []MCPCatalogToolItem      `json:"tools,omitempty"`
}

const (
	MCPLinkConfidenceExact    = "exact"
	MCPLinkConfidenceInferred = "inferred"
)

// MCPActiveSession 描述连接到本地网关的单个 MCP 客户端会话。
type MCPActiveSession struct {
	SessionID         string    `json:"session_id"`
	ClientName        string    `json:"client_name"`
	ClientKind        string    `json:"client_kind,omitempty"`
	TokenName         string    `json:"token_name,omitempty"`
	TokenSuffix       string    `json:"token_suffix,omitempty"`
	Color             string    `json:"color,omitempty"`
	ProjectID         string    `json:"project_id,omitempty"`
	AutoMode          bool      `json:"auto_mode"`
	PendingSync       bool      `json:"pending_sync"`
	ConfigVersion     int64     `json:"config_version,omitempty"`
	InFlightCalls     int       `json:"in_flight_calls,omitempty"`
	ToolCount         int       `json:"tool_count,omitempty"`
	ConnectedAt       time.Time `json:"connected_at"`
	LastActiveAt      time.Time `json:"last_active_at"`
	AgentSessionID    string    `json:"agent_session_id,omitempty"`    // 关联的监控代理会话 ID
	AgentSessionName  string    `json:"agent_session_name,omitempty"`  // 关联的监控会话标题快照
	AgentSessionState string    `json:"agent_session_state,omitempty"` // 关联的监控会话实时状态（working/done/confirm/idle）
	AgentSlug         string    `json:"agent_slug,omitempty"`          // 关联的监控代理标识（如 claude/antigravity/codex）
	AgentSessionCwd   string    `json:"agent_session_cwd,omitempty"`   // 关联的监控会话工作目录
	LinkConfidence    string    `json:"link_confidence,omitempty"`     // exact | inferred
}

// MCPGatewayReportRequest 是监测端向中心服务端 POST /api/v1/mcp/report 上报的运行态与紧凑调用摘要。
type MCPGatewayReportRequest struct {
	MachineID      string                 `json:"machine_id"`
	MachineName    string                 `json:"machine_name,omitempty"`
	Platform       string                 `json:"platform,omitempty"`
	ReportedAt     time.Time              `json:"reported_at"`
	Summary        MCPMachineSummary      `json:"summary"`
	Upstreams      []MCPUpstreamRuntime   `json:"upstreams,omitempty"`
	ActiveSessions []MCPActiveSession     `json:"active_sessions,omitempty"`
	Calls          []MCPCallSummary       `json:"calls,omitempty"`
	ClientStatuses []MCPClientSetupStatus `json:"client_statuses,omitempty"`
}

// MCPGatewayReportResponse 是 POST /api/v1/mcp/report 的响应体。
type MCPGatewayReportResponse struct {
	OK            bool  `json:"ok"`
	CallsAccepted int   `json:"calls_accepted"`
	ConfigVersion int64 `json:"config_version"` // 服务端当前最新配置版本，便于监测端判断是否需要拉取
}

// MCPMachineDetailResponse 是 GET /api/v1/mcp/machines/{id} 的设备网关详情响应。
type MCPMachineDetailResponse struct {
	MachineID      string                 `json:"machine_id"`
	MachineName    string                 `json:"machine_name,omitempty"`
	Platform       string                 `json:"platform,omitempty"`
	Online         bool                   `json:"online"`
	ConfigVersion  int64                  `json:"config_version"`
	Summary        MCPMachineSummary      `json:"summary"`
	Override       MCPDeviceOverride      `json:"override"`
	Upstreams      []MCPUpstreamRuntime   `json:"upstreams"`
	ActiveSessions []MCPActiveSession     `json:"active_sessions"`
	ClientStatuses []MCPClientSetupStatus `json:"client_statuses,omitempty"`
	UpdatedAt      time.Time              `json:"updated_at,omitempty"`
}

// MCPMachineOverviewItem 是 GET /api/v1/mcp/machines 中的单机摘要条目。
type MCPMachineOverviewItem struct {
	MachineID   string            `json:"machine_id"`
	MachineName string            `json:"machine_name"`
	Platform    string            `json:"platform"`
	Online      bool              `json:"online"`
	Summary     MCPMachineSummary `json:"summary"`
}

// MCPMachinesOverviewResponse 是 GET /api/v1/mcp/machines 的多设备总览响应。
type MCPMachinesOverviewResponse struct {
	ConfigVersion int64                    `json:"config_version"`
	Machines      []MCPMachineOverviewItem `json:"machines"`
}

// ---- 可观测性：紧凑调用摘要、本机脱敏详情、重放、试跑与日志 ----

// MCPCallSummary 是同步到中心服务端 SQLite 的脱敏紧凑调用摘要（不含完整请求/响应载荷）。
type MCPCallSummary struct {
	CallID           string    `json:"call_id"`
	MachineID        string    `json:"machine_id"`
	MachineName      string    `json:"machine_name,omitempty"`
	SessionID        string    `json:"session_id,omitempty"`
	AgentSessionID   string    `json:"agent_session_id,omitempty"` // 关联的编程代理会话 ID（可选）
	ClientName       string    `json:"client_name,omitempty"`
	ClientKind       string    `json:"client_kind,omitempty"`
	TokenName        string    `json:"token_name,omitempty"`
	ProjectID        string    `json:"project_id,omitempty"`
	UpstreamID       string    `json:"upstream_id"`
	ServiceID        string    `json:"service_id"`
	ToolName         string    `json:"tool_name"`
	OriginalToolName string    `json:"original_tool_name,omitempty"`
	Status           string    `json:"status"` // ok | tool_error | failed | blocked | cancelled
	DurationMs       int64     `json:"duration_ms"`
	ErrorSummary     string    `json:"error_summary,omitempty"`
	HasDetail        bool      `json:"has_detail,omitempty"`
	RequestBytes     int64     `json:"request_bytes,omitempty"`
	ResponseBytes    int64     `json:"response_bytes,omitempty"`
	OccurredAt       time.Time `json:"occurred_at"`
}

// MCPCallDetail 是留在监测端本机、通过 mcp_get_call_detail 命令按需拉取的脱敏完整调用明细。
type MCPCallDetail struct {
	MCPCallSummary
	RequestJSON       string `json:"request_json,omitempty"`
	ResponseJSON      string `json:"response_json,omitempty"`
	RequestTruncated  bool   `json:"request_truncated,omitempty"`
	ResponseTruncated bool   `json:"response_truncated,omitempty"`
	Redacted          bool   `json:"redacted"`
}

// MCPCallStatusCounts 统计不同调用状态的数量分布。
type MCPCallStatusCounts struct {
	All       int64 `json:"all"`
	OK        int64 `json:"ok"`
	ToolError int64 `json:"tool_error"`
	Failed    int64 `json:"failed"`
	Blocked   int64 `json:"blocked"`
	Cancelled int64 `json:"cancelled"`
}

// MCPCallsQuery 过滤 GET /api/v1/mcp/calls 查询条件。
type MCPCallsQuery struct {
	MachineID      string
	SessionID      string
	AgentSessionID string
	Client         string
	ProjectID      string
	UpstreamID     string
	Tool           string
	Status         string
	Keyword        string
	From           time.Time
	To             time.Time
	Limit          int
	Offset         int
}

// MCPCallsListResponse 是 GET /api/v1/mcp/calls 的分页响应。
type MCPCallsListResponse struct {
	Items   []MCPCallSummary    `json:"items"`
	Total   int64               `json:"total"`
	Limit   int                 `json:"limit"`
	Offset  int                 `json:"offset"`
	HasMore bool                `json:"has_more"`
	Counts  MCPCallStatusCounts `json:"counts"`
}

// MCPAnalyticsQuery 过滤 GET /api/v1/mcp/analytics 调用分布统计（支持与会话/用量视图联动）。
type MCPAnalyticsQuery struct {
	From           time.Time
	To             time.Time
	MachineID      string
	SessionID      string
	AgentSessionID string
	Client         string
	ProjectID      string
	UpstreamID     string
	GroupBy        string // tool | upstream | project | client | machine | day
	TZOffsetMin    int
	Limit          int
}

// MCPAnalyticsGroup 是调用分布统计中的单行分组指标。
type MCPAnalyticsGroup struct {
	Key           string  `json:"key"`
	Label         string  `json:"label,omitempty"`
	UpstreamID    string  `json:"upstream_id,omitempty"`
	CallCount     int64   `json:"call_count"`
	OKCount       int64   `json:"ok_count"`
	ErrorCount    int64   `json:"error_count"`
	BlockedCount  int64   `json:"blocked_count,omitempty"`
	ErrorRate     float64 `json:"error_rate"`
	AvgDurationMs int64   `json:"avg_duration_ms"`
	P95DurationMs int64   `json:"p95_duration_ms,omitempty"`
	TotalMs       int64   `json:"total_duration_ms"`
}

// MCPAnalyticsResponse 是 GET /api/v1/mcp/analytics 的响应体。
type MCPAnalyticsResponse struct {
	From          time.Time           `json:"from"`
	To            time.Time           `json:"to"`
	GroupBy       string              `json:"group_by"`
	Counts        MCPCallStatusCounts `json:"counts"`
	AvgDurationMs int64               `json:"avg_duration_ms"`
	Groups        []MCPAnalyticsGroup `json:"groups"`
}

// MCPToolContentBlock 表示单次工具试跑或重放返回的内容块。
type MCPToolContentBlock struct {
	Type        string `json:"type"`
	Text        string `json:"text,omitempty"`
	Data        string `json:"data,omitempty"`
	MIMEType    string `json:"mime_type,omitempty"`
	URI         string `json:"uri,omitempty"`
	Name        string `json:"name,omitempty"`
	Description string `json:"description,omitempty"`
}

// MCPToolTestResult 是 mcp_test_tool / mcp_replay_call 命令写入 result_json 的执行结果。
type MCPToolTestResult struct {
	OK                bool                  `json:"ok"`
	DryRun            bool                  `json:"dry_run,omitempty"`
	IsError           bool                  `json:"is_error,omitempty"`
	DurationMs        int64                 `json:"duration_ms"`
	ServiceID         string                `json:"service_id,omitempty"`
	ResolvedUpstream  string                `json:"resolved_upstream,omitempty"`
	ResolvedTool      string                `json:"resolved_tool,omitempty"`
	EffectiveName     string                `json:"effective_name,omitempty"`
	Content           []MCPToolContentBlock `json:"content,omitempty"`
	StructuredContent json.RawMessage       `json:"structured_content,omitempty"`
	RedactedRequest   string                `json:"redacted_request,omitempty"`
	RedactedResponse  string                `json:"redacted_response,omitempty"`
	Truncated         bool                  `json:"truncated,omitempty"`
	Error             string                `json:"error,omitempty"`
}

// MCPUpstreamTestResult 是 mcp_test_upstream 命令写入 result_json 的连通性探测与目录刷新结果。
type MCPUpstreamTestResult struct {
	OK              bool                 `json:"ok"`
	ServiceID       string               `json:"service_id"`
	Transport       string               `json:"transport"`
	DurationMs      int64                `json:"duration_ms"`
	ServerName      string               `json:"server_name,omitempty"`
	ServerVersion   string               `json:"server_version,omitempty"`
	Instructions    string               `json:"instructions,omitempty"`
	ToolCount       int                  `json:"tool_count"`
	EstimatedTokens int                  `json:"estimated_tokens"`
	Tools           []MCPCatalogToolItem `json:"tools,omitempty"`
	Error           string               `json:"error,omitempty"`
}

// MCPServiceLogEntry 是单条脱敏服务运行日志。
type MCPServiceLogEntry struct {
	Timestamp time.Time `json:"timestamp"`
	Stream    string    `json:"stream"` // stdout | stderr | lifecycle
	Line      string    `json:"line"`
}

// MCPServiceLogsResult 是 mcp_get_service_logs 命令写入 result_json 的日志响应。
type MCPServiceLogsResult struct {
	ServiceID string               `json:"service_id"`
	Entries   []MCPServiceLogEntry `json:"entries"`
	Total     int                  `json:"total"`
	Capacity  int                  `json:"capacity"`
	Truncated bool                 `json:"truncated,omitempty"`
}

// MCPLifecycleActionResult 是 wake/sleep/sleep_all 命令写入 result_json 的操作结果。
type MCPLifecycleActionResult struct {
	OK         bool                     `json:"ok"`
	Action     string                   `json:"action"` // wake | sleep | sleep_all
	ServiceID  string                   `json:"service_id,omitempty"`
	Status     string                   `json:"status,omitempty"`
	Health     string                   `json:"health,omitempty"`
	Lifecycle  *MCPManagedServiceStatus `json:"lifecycle,omitempty"`
	SleptCount int                      `json:"slept_count,omitempty"`
	Error      string                   `json:"error,omitempty"`
}

// MCPFlushPrefixCacheResult 是 mcp_flush_prefix_cache 命令写入 result_json 的手动同步结果。
type MCPFlushPrefixCacheResult struct {
	OK             bool  `json:"ok"`
	SyncedSessions int   `json:"synced_sessions"`
	ActiveSessions int   `json:"active_sessions"`
	ConfigVersion  int64 `json:"config_version"`
}

// ---- 客户端一键接入、配置扫描导入、差异预览与快照回滚 ----

// MCPClientPathState 描述单个客户端候选配置文件的探测结果。
type MCPClientPathState struct {
	Path            string   `json:"path"`
	FileExists      bool     `json:"file_exists"`
	Configured      bool     `json:"configured"`
	ReusableOldMCPs []string `json:"reusable_old_mcps,omitempty"`
}

// MCPClientSetupStatus 描述某台设备上单个预设客户端的接入状态。
type MCPClientSetupStatus struct {
	Client          string               `json:"client"`
	DisplayName     string               `json:"display_name,omitempty"`
	Format          string               `json:"format"` // json | jsonc | toml
	Supported       bool                 `json:"supported"`
	Installed       bool                 `json:"installed"`
	DefaultPath     string               `json:"default_path,omitempty"`
	CandidatePaths  []string             `json:"candidate_paths,omitempty"`
	FileExists      bool                 `json:"file_exists"`
	Configured      bool                 `json:"configured"`
	ServerKey       string               `json:"server_key,omitempty"`
	ReusableOldMCPs []string             `json:"reusable_old_mcps,omitempty"`
	PathStates      []MCPClientPathState `json:"path_states,omitempty"`
}

// MCPClientSnapshot 描述写入客户端配置前生成的回滚快照元数据。
type MCPClientSnapshot struct {
	ID                string    `json:"id"`
	Client            string    `json:"client"`
	TargetPath        string    `json:"target_path"`
	BackupFile        string    `json:"backup_file,omitempty"`
	ExistedBefore     bool      `json:"existed_before"`
	SHA256Before      string    `json:"sha256_before,omitempty"`
	CreatedAt         time.Time `json:"created_at"`
	ArchivedUpstreams []string  `json:"archived_upstreams,omitempty"`
	ServerKey         string    `json:"server_key"`
	Kind              string    `json:"kind"` // apply | pre_restore
	MatchesCurrent    bool      `json:"matches_current,omitempty"`
}

// MCPClientPreviewResult 是 mcp_preview_client 命令返回的只读差异预览结果。
type MCPClientPreviewResult struct {
	OK              bool     `json:"ok"`
	Client          string   `json:"client"`
	TargetPath      string   `json:"target_path"`
	ServerKey       string   `json:"server_key"`
	FileExists      bool     `json:"file_exists"`
	Configured      bool     `json:"configured"`
	UpToDate        bool     `json:"up_to_date"`
	ReusableOldMCPs []string `json:"reusable_old_mcps,omitempty"`
	CurrentContent  string   `json:"current_content,omitempty"`
	ProposedContent string   `json:"proposed_content,omitempty"`
	DiffText        string   `json:"diff_text,omitempty"`
	Truncated       bool     `json:"truncated,omitempty"`
}

// MCPClientApplyResult 是 mcp_apply_client 命令返回的原子写入与快照备份结果。
type MCPClientApplyResult struct {
	OK                bool               `json:"ok"`
	Client            string             `json:"client"`
	TargetPath        string             `json:"target_path"`
	ServerKey         string             `json:"server_key"`
	Configured        bool               `json:"configured"`
	Unchanged         bool               `json:"unchanged"`
	ArchivedUpstreams []string           `json:"archived_upstreams,omitempty"`
	Snapshot          *MCPClientSnapshot `json:"snapshot,omitempty"`
}

// MCPClientSnapshotsResult 是 mcp_list_snapshots 命令返回的快照清单。
type MCPClientSnapshotsResult struct {
	Items []MCPClientSnapshot `json:"items"`
}

// MCPClientSnapshotContent 是 mcp_get_snapshot 命令返回的快照与当前文件对比内容。
type MCPClientSnapshotContent struct {
	Snapshot               MCPClientSnapshot `json:"snapshot"`
	SnapshotContent        string            `json:"snapshot_content,omitempty"`
	CurrentContent         string            `json:"current_content,omitempty"`
	RestoredPreviewContent string            `json:"restored_preview_content,omitempty"`
	SnapshotBytes          int               `json:"snapshot_bytes"`
	CurrentBytes           int               `json:"current_bytes"`
	Truncated              bool              `json:"truncated,omitempty"`
	Binary                 bool              `json:"binary,omitempty"`
}

// MCPClientRestoreResult 是 mcp_restore_snapshot 命令返回的快照回滚结果。
type MCPClientRestoreResult struct {
	OK                   bool   `json:"ok"`
	RestoredID           string `json:"restored_id"`
	Client               string `json:"client"`
	TargetPath           string `json:"target_path"`
	RemovedFile          bool   `json:"removed_file"`
	PreRestoreSnapshotID string `json:"pre_restore_snapshot_id,omitempty"`
	AlreadyMatched       bool   `json:"already_matched"`
	ReusedExistingBackup bool   `json:"reused_existing_backup"`
	BackupCreated        bool   `json:"backup_created"`
}

// MCPClientDeleteSnapshotsResult 是 mcp_delete_snapshots 命令返回的删除结果。
type MCPClientDeleteSnapshotsResult struct {
	OK           bool   `json:"ok"`
	DeletedCount int    `json:"deleted_count"`
	ID           string `json:"id,omitempty"`
}

// MCPImportCandidate 描述从本机现有客户端配置文件扫描提取出的一条待导入 MCP 服务。
type MCPImportCandidate struct {
	ID                 string              `json:"id"`
	SourceClient       string              `json:"source_client"`
	SourcePath         string              `json:"source_path"`
	RawName            string              `json:"raw_name"`
	SuggestedID        string              `json:"suggested_id"`
	Transport          string              `json:"transport"`
	IsRemote           bool                `json:"is_remote"`
	DefaultTarget      string              `json:"default_target"` // 远程默认 global，本地默认 device_override
	RedactedDefinition MCPUpstreamTemplate `json:"redacted_definition"`
	DetectedSecrets    []string            `json:"detected_secrets,omitempty"` // 检出的疑似敏感 env/header 键名
	Conflict           string              `json:"conflict,omitempty"`         // none | exists_global | exists_device
	SkippedReason      string              `json:"skipped_reason,omitempty"`
}

// MCPClientScanResult 是 mcp_scan_clients 命令返回的全量客户端探测与可导入服务清单。
type MCPClientScanResult struct {
	MachineID  string                 `json:"machine_id"`
	MCPBaseURL string                 `json:"mcp_base_url,omitempty"`
	Clients    []MCPClientSetupStatus `json:"clients"`
	Candidates []MCPImportCandidate   `json:"candidates"`
	ScannedAt  time.Time              `json:"scanned_at"`
}

// MCPImportSelection 描述用户在预览中确认的一条导入选择（允许调整目标层级与服务 ID）。
type MCPImportSelection struct {
	CandidateID    string `json:"candidate_id"`
	SourceClient   string `json:"source_client,omitempty"`
	SourcePath     string `json:"source_path,omitempty"`
	RawName        string `json:"raw_name,omitempty"`
	Target         string `json:"target"` // global | device_override | project
	ProjectID      string `json:"project_id,omitempty"`
	UpstreamID     string `json:"upstream_id,omitempty"`
	Overwrite      bool   `json:"overwrite,omitempty"`
	ExtractSecrets bool   `json:"extract_secrets,omitempty"` // 将检出密钥值抽离存入中心加密密钥库并用 ${secret:NAME} 替换
}

// MCPClientImportResult 是 mcp_import_clients 命令返回的导入执行汇总。
type MCPClientImportResult struct {
	OK             bool     `json:"ok"`
	Imported       int      `json:"imported"`
	Created        int      `json:"created"`
	Updated        int      `json:"updated"`
	Skipped        int      `json:"skipped"`
	SecretsCreated int      `json:"secrets_created,omitempty"`
	ConfigVersion  int64    `json:"config_version,omitempty"`
	ImportedIDs    []string `json:"imported_ids,omitempty"`
	Warnings       []string `json:"warnings,omitempty"`
}

// MCPImportCommitSecret 表示监测端在导入时提取并提交服务端加密入库的单条密钥。
type MCPImportCommitSecret struct {
	Name        string `json:"name"`
	Scope       string `json:"scope,omitempty"` // 默认 global 或 machine:<machine_id>
	Description string `json:"description,omitempty"`
	Value       string `json:"value"`
}

// MCPImportCommitRequest 是监测端执行 mcp_import_clients 后向 POST /api/v1/mcp/import/commit 提交的原子落库请求。
type MCPImportCommitRequest struct {
	MachineID            string                  `json:"machine_id"`
	Overwrite            bool                    `json:"overwrite,omitempty"`
	GlobalUpstreams      []MCPUpstreamTemplate   `json:"global_upstreams,omitempty"`
	DeviceLocalUpstreams []MCPUpstreamTemplate   `json:"device_local_upstreams,omitempty"`
	ProjectUpstreams     []MCPUpstreamTemplate   `json:"project_upstreams,omitempty"` // Scope 为对应 project_id
	Secrets              []MCPImportCommitSecret `json:"secrets,omitempty"`
}

// ---- 控制面列表与变更响应包装类型 ----

// MCPMutationResponse 是配置写操作接口的统一响应体。
type MCPMutationResponse struct {
	OK           bool                 `json:"ok"`
	Version      int64                `json:"version"`
	Settings     *MCPGatewaySettings  `json:"settings,omitempty"`
	Upstream     *MCPUpstreamTemplate `json:"upstream,omitempty"`
	Project      *MCPProject          `json:"project,omitempty"`
	Override     *MCPDeviceOverride   `json:"override,omitempty"`
	Secret       *MCPSecretMeta       `json:"secret,omitempty"`
	Token        *MCPEntryToken       `json:"token,omitempty"`
	ToolOverride *MCPToolOverride     `json:"tool_override,omitempty"`
}

// MCPAgentVisibilityBatchItem 描述单条上游服务的代理可见性目标状态。
type MCPAgentVisibilityBatchItem struct {
	Scope      string `json:"scope,omitempty"`      // global | device_local（默认 global）
	MachineID  string `json:"machine_id,omitempty"` // scope 为 device_local 时必填
	UpstreamID string `json:"upstream_id"`
	Enabled    bool   `json:"enabled"`
}

// MCPAgentVisibilityBatchRequest 是 POST /api/v1/mcp/agents/visibility/batch 的请求体。
type MCPAgentVisibilityBatchRequest struct {
	ClientID string                        `json:"client_id"`
	Items    []MCPAgentVisibilityBatchItem `json:"items"`
}

// MCPAgentVisibilityBatchResponse 是批量更新 MCP 代理可见性的响应体。
type MCPAgentVisibilityBatchResponse struct {
	OK               bool                  `json:"ok"`
	Version          int64                 `json:"version"`
	UpdatedUpstreams []MCPUpstreamTemplate `json:"updated_upstreams,omitempty"`
	UpdatedOverrides []MCPDeviceOverride   `json:"updated_overrides,omitempty"`
}

// MCPUpstreamsListResponse 是 GET /api/v1/mcp/upstreams 的响应体。
type MCPUpstreamsListResponse struct {
	Version int64                 `json:"version"`
	Items   []MCPUpstreamTemplate `json:"items"`
}

// MCPProjectsListResponse 是 GET /api/v1/mcp/projects 的响应体。
type MCPProjectsListResponse struct {
	Version int64        `json:"version"`
	Items   []MCPProject `json:"items"`
}

// MCPSecretsListResponse 是 GET /api/v1/mcp/secrets 的脱敏元数据列表响应。
type MCPSecretsListResponse struct {
	Version int64           `json:"version"`
	Items   []MCPSecretMeta `json:"items"`
}

// MCPEntryTokensListResponse 是 GET /api/v1/mcp/tokens 的脱敏令牌列表响应。
type MCPEntryTokensListResponse struct {
	Version int64           `json:"version"`
	Items   []MCPEntryToken `json:"items"`
}

// MCPToolOverridesListResponse 是 GET /api/v1/mcp/tool-overrides 的列表响应。
type MCPToolOverridesListResponse struct {
	Version int64             `json:"version"`
	Items   []MCPToolOverride `json:"items"`
}

// ---- 远程命令嵌套载荷与 WebSocket 事件载荷 ----

// MCPCommandPayload 承载所有 mcp_* 远程命令的强类型参数（嵌套于 CommandPayload.MCP）。
type MCPCommandPayload struct {
	// 通用定位字段
	ServiceID  string `json:"service_id,omitempty"`  // <scope>/<upstream_id>
	Scope      string `json:"scope,omitempty"`       // global | <project_id>
	UpstreamID string `json:"upstream_id,omitempty"` // 上游服务 slug
	ProjectID  string `json:"project_id,omitempty"`

	// 客户端接入 / 预览 / 快照回滚参数
	Client            string   `json:"client,omitempty"`      // 16 预设客户端规范 ID
	TargetPath        string   `json:"target_path,omitempty"` // 候选路径覆盖
	ServerKey         string   `json:"server_key,omitempty"`  // 默认 qingya，可自定义
	TokenID           string   `json:"token_id,omitempty"`    // 绑定指定入口令牌 ID
	ArchiveOldMCPs    bool     `json:"archive_old_mcps,omitempty"`
	ArchiveKeys       []string `json:"archive_keys,omitempty"`
	SnapshotID        string   `json:"snapshot_id,omitempty"`
	ExpectedSHA256    string   `json:"expected_sha256,omitempty"` // 回滚 CAS 校验
	KeepLatest        int      `json:"keep_latest,omitempty"`     // 快照清理保留份数
	IncludeCandidates bool     `json:"include_candidates,omitempty"`

	// 客户端扫描导入参数
	Imports []MCPImportSelection `json:"imports,omitempty"`

	// 单工具试跑 / 调用明细 / 重放 / 日志参数
	ToolName   string          `json:"tool_name,omitempty"`
	ClientKind string          `json:"client_kind,omitempty"`
	Arguments  json.RawMessage `json:"arguments,omitempty"`
	DryRun     bool            `json:"dry_run,omitempty"`
	TimeoutSec int             `json:"timeout_sec,omitempty"`
	CallID     string          `json:"call_id,omitempty"`
	LogLines   int             `json:"log_lines,omitempty"`

	// 托管进程与前缀缓存同步参数
	IncludeAlwaysOn bool     `json:"include_always_on,omitempty"`
	SessionIDs      []string `json:"session_ids,omitempty"` // 空表示同步所有待更新会话
	TargetVersion   int64    `json:"target_version,omitempty"`

	// 设备网络代理检测与连通性测试参数
	Proxy   *MCPProxyConfig `json:"proxy,omitempty"`
	TestURL string          `json:"test_url,omitempty"`
}

// WSMCPConfigUpdatedPayload 通过 WebSocket 广播或定向通知配置版本变更。
type WSMCPConfigUpdatedPayload struct {
	Version   int64     `json:"version"`
	MachineID string    `json:"machine_id,omitempty"` // 非空表示单机覆写变更，空表示全局变更
	Reason    string    `json:"reason,omitempty"`
	At        time.Time `json:"at"`
}

// WSMCPStatusUpdatedPayload 通过 WebSocket 向客户端推送某台设备网关运行态刷新。
type WSMCPStatusUpdatedPayload struct {
	MachineID string            `json:"machine_id"`
	Summary   MCPMachineSummary `json:"summary"`
	At        time.Time         `json:"at"`
}

// WSMCPCallsUpdatedPayload 通过 WebSocket 通知前端已有新调用摘要入库。
type WSMCPCallsUpdatedPayload struct {
	MachineID string    `json:"machine_id"`
	Accepted  int       `json:"accepted"`
	At        time.Time `json:"at"`
}

const (
	MCPLiveCallPhaseStarted  = "started"
	MCPLiveCallPhaseFinished = "finished"
)

// WSMCPLiveWatchPayload 服务端向监测端按需下发实时路由推流开关（仅在实时路由页打开时开启）。
type WSMCPLiveWatchPayload struct {
	MachineID string    `json:"machine_id"`
	Active    bool      `json:"active"`
	At        time.Time `json:"at"`
}

// MCPLiveCallEvent 描述单次工具调用在本地网关上的实时流转事件（开始执行 / 执行完成）。
type MCPLiveCallEvent struct {
	CallID           string    `json:"call_id"`
	MachineID        string    `json:"machine_id"`
	MachineName      string    `json:"machine_name,omitempty"`
	SessionID        string    `json:"session_id,omitempty"`
	AgentSessionID   string    `json:"agent_session_id,omitempty"`
	ClientName       string    `json:"client_name,omitempty"`
	ClientKind       string    `json:"client_kind,omitempty"`
	TokenName        string    `json:"token_name,omitempty"`
	ProjectID        string    `json:"project_id,omitempty"`
	UpstreamID       string    `json:"upstream_id"`
	ServiceID        string    `json:"service_id"`
	ToolName         string    `json:"tool_name"`
	OriginalToolName string    `json:"original_tool_name,omitempty"`
	Phase            string    `json:"phase"`            // started | finished
	Status           string    `json:"status,omitempty"` // ok | tool_error | failed | blocked | cancelled
	DurationMs       int64     `json:"duration_ms,omitempty"`
	ErrorSummary     string    `json:"error_summary,omitempty"`
	StartedAt        time.Time `json:"started_at"`
	At               time.Time `json:"at"`
}

// WSMCPLiveSnapshotPayload 实时路由订阅建连时同步当前仍在执行中的工具调用列表。
type WSMCPLiveSnapshotPayload struct {
	MachineID string             `json:"machine_id"`
	InFlight  []MCPLiveCallEvent `json:"in_flight"`
	At        time.Time          `json:"at"`
}
