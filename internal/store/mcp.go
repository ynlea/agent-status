package store

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"net/url"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

var (
	// ErrMCPInvalidInput 表示 MCP 控制面请求参数不合法。
	ErrMCPInvalidInput = errors.New("invalid mcp input")
	// ErrMCPNotFound 表示目标 MCP 配置资源或设备不存在。
	ErrMCPNotFound = errors.New("mcp resource not found")
	// ErrMCPConflict 表示操作与当前约束冲突（例如删除启用状态下的最后一个全局入口令牌）。
	ErrMCPConflict = errors.New("mcp conflict")
	// ErrMCPSecretKeyNotSet 表示服务端未初始化用于加密密钥库的 Master Key。
	ErrMCPSecretKeyNotSet = errors.New("mcp secret encryption key not configured")
)

var (
	mcpSecretNameRe  = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_.-]{0,63}$`)
	mcpAliasSuffixRe = regexp.MustCompile(`^[A-Za-z0-9_.-]{1,64}$`)
)

func mcpInvalidErr(format string, args ...interface{}) error {
	return fmt.Errorf("%w: "+format, append([]interface{}{ErrMCPInvalidInput}, args...)...)
}

func mcpNotFoundErr(format string, args ...interface{}) error {
	return fmt.Errorf("%w: "+format, append([]interface{}{ErrMCPNotFound}, args...)...)
}

func mcpConflictErr(format string, args ...interface{}) error {
	return fmt.Errorf("%w: "+format, append([]interface{}{ErrMCPConflict}, args...)...)
}

// ValidateAndNormalizeMCPSettings 校验并规范化全局 MCP 网关配置。
func ValidateAndNormalizeMCPSettings(s apitypes.MCPGatewaySettings) (apitypes.MCPGatewaySettings, error) {
	s.DefaultServerKey = strings.ToLower(strings.TrimSpace(s.DefaultServerKey))
	if s.DefaultServerKey == "" {
		s.DefaultServerKey = apitypes.MCPDefaultServerKey
	}
	if !apitypes.ValidMCPSlug(s.DefaultServerKey) {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("default_server_key must be a valid slug")
	}
	if s.DefaultListenPort < 1024 || s.DefaultListenPort > 65535 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("default_listen_port must be in [1024..65535]")
	}
	if s.ToolNameBudget < 16 || s.ToolNameBudget > 64 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("tool_name_budget must be in [16..64]")
	}
	if s.IdleStopMinutes < 1 || s.IdleStopMinutes > 1440 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("idle_stop_minutes must be in [1..1440]")
	}
	if s.SessionIdleMinutes < 1 || s.SessionIdleMinutes > 1440 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("session_idle_minutes must be in [1..1440]")
	}
	if s.CallIdleTimeoutSec < 30 || s.CallIdleTimeoutSec > 3600 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("call_idle_timeout_sec must be in [30..3600]")
	}
	if s.CallLogRetentionDays == 0 {
		s.CallLogRetentionDays = apitypes.MCPDefaultCallLogRetentionDays
	}
	if s.CallLogRetentionDays < 1 || s.CallLogRetentionDays > 365 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("call_log_retention_days must be in [1..365]")
	}
	if s.DrainTimeoutSec < 1 || s.DrainTimeoutSec > 60 {
		return apitypes.MCPGatewaySettings{}, mcpInvalidErr("drain_timeout_sec must be in [1..60]")
	}
	return s, nil
}

// ValidateAndNormalizeMCPUpstream 校验并深拷贝单个上游服务模板。
func ValidateAndNormalizeMCPUpstream(u apitypes.MCPUpstreamTemplate, forceScope string) (apitypes.MCPUpstreamTemplate, error) {
	u.ID = strings.ToLower(strings.TrimSpace(u.ID))
	if !apitypes.ValidMCPSlug(u.ID) {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("upstream id %q must be a valid slug", u.ID)
	}
	if forceScope != "" {
		u.Scope = forceScope
	}
	u.Scope = strings.ToLower(strings.TrimSpace(u.Scope))
	if u.Scope == "" {
		u.Scope = apitypes.MCPScopeGlobal
	}
	if u.Scope != apitypes.MCPScopeGlobal && !apitypes.ValidMCPSlug(u.Scope) {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("upstream scope %q must be global or a valid project slug", u.Scope)
	}

	u.Transport = apitypes.NormalizeMCPTransport(u.Transport)
	if !apitypes.ValidMCPTransport(u.Transport) {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("unsupported transport %q", u.Transport)
	}
	u.Command = strings.TrimSpace(u.Command)
	u.Cwd = strings.TrimSpace(u.Cwd)
	u.URL = strings.TrimSpace(u.URL)
	u.Title = strings.TrimSpace(u.Title)
	u.Description = strings.TrimSpace(u.Description)
	u.Icon = strings.TrimSpace(u.Icon)

	switch u.Transport {
	case apitypes.MCPTransportStdio:
		if u.Command == "" {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("stdio upstream %q requires command", u.ID)
		}
	case apitypes.MCPTransportStreamableHTTP, apitypes.MCPTransportSSE:
		if u.URL == "" {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("%s upstream %q requires url", u.Transport, u.ID)
		}
		if !strings.Contains(u.URL, "${") {
			parsed, err := url.Parse(u.URL)
			if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
				return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("upstream %q url must be valid http(s)", u.ID)
			}
		}
	}

	u.ShareScope = strings.ToLower(strings.TrimSpace(u.ShareScope))
	if !apitypes.ValidMCPShareScope(u.ShareScope) {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("invalid share_scope %q", u.ShareScope)
	}
	u.SleepPolicy = strings.ToLower(strings.TrimSpace(u.SleepPolicy))
	if !apitypes.ValidMCPSleepPolicy(u.SleepPolicy) {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("invalid sleep_policy %q", u.SleepPolicy)
	}
	if u.IdleSleepSec != nil && (*u.IdleSleepSec < 0 || *u.IdleSleepSec > 86400) {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("idle_sleep_sec must be in [0..86400]")
	}
	if u.StartupTimeoutSec < 0 || u.StartupTimeoutSec > 600 {
		return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("startup_timeout_sec must be in [0..600]")
	}

	if u.Managed != nil {
		m := cloneMCPManagedConfig(u.Managed)
		m.Runtime = strings.ToLower(strings.TrimSpace(m.Runtime))
		if !apitypes.ValidMCPManagedRuntime(m.Runtime) {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("unsupported managed runtime %q (docker is not supported)", m.Runtime)
		}
		m.Command = strings.TrimSpace(m.Command)
		m.Cwd = strings.TrimSpace(m.Cwd)
		m.ReadyURL = strings.TrimSpace(m.ReadyURL)
		if m.Enabled && m.Command == "" {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("enabled managed process requires command")
		}
		if m.StartTimeoutSec < 0 || m.StartTimeoutSec > 600 {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("managed start_timeout_sec must be in [0..600]")
		}
		if m.StopGraceSec < 0 || m.StopGraceSec > 120 {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("managed stop_grace_sec must be in [0..120]")
		}
		if m.MaxRestarts < 0 || m.MaxRestarts > 100 {
			return apitypes.MCPUpstreamTemplate{}, mcpInvalidErr("managed max_restarts must be in [0..100]")
		}
		u.Managed = m
	}

	u.Args = cloneStringSlice(u.Args)
	u.Env = cloneStringMap(u.Env)
	u.Headers = cloneStringMap(u.Headers)
	u.Tools.Allow = cloneStringSlice(u.Tools.Allow)
	u.Tools.Deny = cloneStringSlice(u.Tools.Deny)
	u.Agents.Only = normalizeStringSliceLower(u.Agents.Only)
	u.Agents.Deny = normalizeStringSliceLower(u.Agents.Deny)
	if u.IdleSleepSec != nil {
		v := *u.IdleSleepSec
		u.IdleSleepSec = &v
	}
	return u, nil
}

// ValidateAndNormalizeMCPProject 校验逻辑项目元数据与内嵌上游列表。
func ValidateAndNormalizeMCPProject(p apitypes.MCPProject) (apitypes.MCPProject, error) {
	p.ID = strings.ToLower(strings.TrimSpace(p.ID))
	if !apitypes.ValidMCPSlug(p.ID) {
		return apitypes.MCPProject{}, mcpInvalidErr("project id %q must be a valid slug", p.ID)
	}
	p.Name = strings.TrimSpace(p.Name)
	if p.Name == "" {
		p.Name = p.ID
	}
	p.Description = strings.TrimSpace(p.Description)
	p.Note = strings.TrimSpace(p.Note)
	p.Color = strings.TrimSpace(p.Color)
	p.DisabledTools = cloneStringSlice(p.DisabledTools)

	if p.Upstreams != nil {
		seen := make(map[string]struct{}, len(p.Upstreams))
		normUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(p.Upstreams))
		for _, raw := range p.Upstreams {
			u, err := ValidateAndNormalizeMCPUpstream(raw, p.ID)
			if err != nil {
				return apitypes.MCPProject{}, err
			}
			if _, dup := seen[u.ID]; dup {
				return apitypes.MCPProject{}, mcpInvalidErr("duplicate upstream %q in project %q", u.ID, p.ID)
			}
			seen[u.ID] = struct{}{}
			normUpstreams = append(normUpstreams, u)
		}
		p.Upstreams = normUpstreams
	}
	return p, nil
}

// ValidateAndNormalizeMCPProxyConfig 校验并规范化设备级网关代理策略。
func ValidateAndNormalizeMCPProxyConfig(in *apitypes.MCPProxyConfig) (*apitypes.MCPProxyConfig, error) {
	if in == nil {
		return nil, nil
	}
	mode := apitypes.NormalizeMCPProxyMode(in.Mode)
	if !apitypes.ValidMCPProxyMode(mode) {
		return nil, mcpInvalidErr("invalid proxy mode %q (expected system, custom, or direct)", in.Mode)
	}
	rawURL := strings.TrimSpace(in.URL)
	noProxy := strings.TrimSpace(in.NoProxy)

	switch mode {
	case apitypes.MCPProxyModeCustom:
		if rawURL == "" {
			return nil, mcpInvalidErr("custom proxy mode requires proxy url")
		}
		if !strings.Contains(rawURL, "://") {
			rawURL = "http://" + rawURL
		}
		parsed, err := url.Parse(rawURL)
		if err != nil || parsed.Host == "" {
			return nil, mcpInvalidErr("invalid proxy url %q", in.URL)
		}
		switch strings.ToLower(parsed.Scheme) {
		case "http", "https", "socks5", "socks5h":
		default:
			return nil, mcpInvalidErr("unsupported proxy scheme %q (expected http, https, socks5, or socks5h)", parsed.Scheme)
		}
		return &apitypes.MCPProxyConfig{
			Mode:    mode,
			URL:     rawURL,
			NoProxy: noProxy,
		}, nil
	case apitypes.MCPProxyModeDirect:
		return &apitypes.MCPProxyConfig{Mode: mode}, nil
	default:
		if noProxy == "" {
			return nil, nil
		}
		return &apitypes.MCPProxyConfig{
			Mode:    apitypes.MCPProxyModeSystem,
			NoProxy: noProxy,
		}, nil
	}
}

// ValidateAndNormalizeMCPDeviceOverride 校验单机覆写配置（强制回环监听地址与合法端口）。
func ValidateAndNormalizeMCPDeviceOverride(o apitypes.MCPDeviceOverride) (apitypes.MCPDeviceOverride, error) {
	o.MachineID = strings.TrimSpace(o.MachineID)
	if o.MachineID == "" {
		return apitypes.MCPDeviceOverride{}, mcpInvalidErr("machine_id required")
	}
	o.ListenHost = strings.TrimSpace(o.ListenHost)
	if o.ListenHost != "" {
		ip := net.ParseIP(o.ListenHost)
		if ip == nil || !ip.IsLoopback() {
			return apitypes.MCPDeviceOverride{}, mcpInvalidErr("listen_host must be empty or a loopback IP (127.0.0.1 / ::1)")
		}
	}
	if o.ListenPort != nil {
		if *o.ListenPort < 1024 || *o.ListenPort > 65535 {
			return apitypes.MCPDeviceOverride{}, mcpInvalidErr("listen_port must be in [1024..65535]")
		}
		p := *o.ListenPort
		o.ListenPort = &p
	}
	if o.Enabled != nil {
		b := *o.Enabled
		o.Enabled = &b
	}
	o.ServerKey = strings.ToLower(strings.TrimSpace(o.ServerKey))
	if o.ServerKey != "" && !apitypes.ValidMCPSlug(o.ServerKey) {
		return apitypes.MCPDeviceOverride{}, mcpInvalidErr("server_key must be a valid slug")
	}

	if o.Proxy != nil {
		p, err := ValidateAndNormalizeMCPProxyConfig(o.Proxy)
		if err != nil {
			return apitypes.MCPDeviceOverride{}, err
		}
		o.Proxy = p
	}

	if len(o.ProjectRoots) > 0 {
		roots := make(map[string]string, len(o.ProjectRoots))
		for k, v := range o.ProjectRoots {
			pid := strings.ToLower(strings.TrimSpace(k))
			if !apitypes.ValidMCPSlug(pid) {
				return apitypes.MCPDeviceOverride{}, mcpInvalidErr("invalid project_roots key %q", k)
			}
			if val := strings.TrimSpace(v); val != "" {
				roots[pid] = val
			}
		}
		o.ProjectRoots = roots
	} else {
		o.ProjectRoots = nil
	}

	if len(o.UpstreamOverrides) > 0 {
		ov := make(map[string]apitypes.MCPUpstreamOverride, len(o.UpstreamOverrides))
		for sid, patch := range o.UpstreamOverrides {
			sc, uid, ok := apitypes.ParseMCPServiceID(sid)
			if !ok || (sc != apitypes.MCPScopeGlobal && !apitypes.ValidMCPSlug(sc)) || !apitypes.ValidMCPSlug(uid) {
				return apitypes.MCPDeviceOverride{}, mcpInvalidErr("invalid upstream_overrides service_id %q", sid)
			}
			ov[apitypes.MCPServiceID(sc, uid)] = cloneMCPUpstreamOverride(patch)
		}
		o.UpstreamOverrides = ov
	} else {
		o.UpstreamOverrides = nil
	}

	if len(o.LocalUpstreams) > 0 {
		seen := make(map[string]struct{}, len(o.LocalUpstreams))
		locals := make([]apitypes.MCPUpstreamTemplate, 0, len(o.LocalUpstreams))
		for _, raw := range o.LocalUpstreams {
			u, err := ValidateAndNormalizeMCPUpstream(raw, "")
			if err != nil {
				return apitypes.MCPDeviceOverride{}, err
			}
			key := apitypes.MCPServiceID(u.Scope, u.ID)
			if _, dup := seen[key]; dup {
				return apitypes.MCPDeviceOverride{}, mcpInvalidErr("duplicate local_upstream %q", key)
			}
			seen[key] = struct{}{}
			locals = append(locals, u)
		}
		o.LocalUpstreams = locals
	} else {
		o.LocalUpstreams = nil
	}
	return o, nil
}

// ValidateMCPSecretScope 校验密钥作用域（仅允许 global 或 machine:<machine_id>）。
func ValidateMCPSecretScope(raw string) (string, error) {
	scope := strings.TrimSpace(raw)
	if scope == "" || scope == apitypes.MCPScopeGlobal {
		return apitypes.MCPScopeGlobal, nil
	}
	if strings.HasPrefix(scope, "machine:") {
		mid := strings.TrimSpace(strings.TrimPrefix(scope, "machine:"))
		if mid == "" {
			return "", mcpInvalidErr("machine secret scope requires machine_id")
		}
		return "machine:" + mid, nil
	}
	return "", mcpInvalidErr("secret scope must be global or machine:<machine_id>")
}

// ValidateMCPSecretName 校验密钥名称格式 ^[A-Za-z_][A-Za-z0-9_.-]{0,63}$。
func ValidateMCPSecretName(raw string) (string, error) {
	name := strings.TrimSpace(raw)
	if !mcpSecretNameRe.MatchString(name) {
		return "", mcpInvalidErr("secret name %q must match ^[A-Za-z_][A-Za-z0-9_.-]{0,63}$", name)
	}
	return name, nil
}

// ValidateAndNormalizeMCPToolOverride 校验工具别名与描述覆写规则。
func ValidateAndNormalizeMCPToolOverride(o apitypes.MCPToolOverride) (apitypes.MCPToolOverride, error) {
	sc, uid, ok := apitypes.ParseMCPServiceID(o.ServiceID)
	if !ok || (sc != apitypes.MCPScopeGlobal && !apitypes.ValidMCPSlug(sc)) || !apitypes.ValidMCPSlug(uid) {
		return apitypes.MCPToolOverride{}, mcpInvalidErr("invalid service_id %q", o.ServiceID)
	}
	o.ServiceID = apitypes.MCPServiceID(sc, uid)
	o.OriginalToolName = strings.TrimSpace(o.OriginalToolName)
	if o.OriginalToolName == "" {
		return apitypes.MCPToolOverride{}, mcpInvalidErr("original_tool_name required")
	}
	o.ScopeType = strings.ToLower(strings.TrimSpace(o.ScopeType))
	if !apitypes.ValidMCPOverrideScope(o.ScopeType) {
		return apitypes.MCPToolOverride{}, mcpInvalidErr("scope_type must be default or client")
	}
	o.ScopeID = strings.ToLower(strings.TrimSpace(o.ScopeID))
	switch o.ScopeType {
	case apitypes.MCPOverrideScopeDefault:
		if o.ScopeID != "" {
			return apitypes.MCPToolOverride{}, mcpInvalidErr("scope_id must be empty when scope_type is default")
		}
	case apitypes.MCPOverrideScopeClient:
		if o.ScopeID == "" || !apitypes.ValidMCPSlug(o.ScopeID) {
			return apitypes.MCPToolOverride{}, mcpInvalidErr("scope_id must be a valid canonical client id when scope_type is client")
		}
	}
	o.AliasSuffix = strings.TrimSpace(o.AliasSuffix)
	o.Description = strings.TrimSpace(o.Description)
	if o.AliasSuffix != "" && !mcpAliasSuffixRe.MatchString(o.AliasSuffix) {
		return apitypes.MCPToolOverride{}, mcpInvalidErr("alias_suffix %q must match ^[A-Za-z0-9_.-]{1,64}$", o.AliasSuffix)
	}
	if o.AliasSuffix == "" && o.Description == "" {
		return apitypes.MCPToolOverride{}, mcpInvalidErr("alias_suffix or description must be non-empty")
	}
	return o, nil
}

// ComputeMCPConfigHash 计算配置同步包的确定性 SHA-256 指纹（排除 GeneratedAt 与 ConfigHash 本身）。
func ComputeMCPConfigHash(env apitypes.MCPConfigSyncEnvelope) string {
	canon := env
	canon.ConfigHash = ""
	canon.GeneratedAt = time.Time{}
	b, err := json.Marshal(canon)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func normalizeMCPCallSummary(machineID, machineName string, now time.Time, raw apitypes.MCPCallSummary) (apitypes.MCPCallSummary, bool) {
	c := raw
	c.CallID = strings.TrimSpace(c.CallID)
	c.UpstreamID = strings.TrimSpace(c.UpstreamID)
	c.ToolName = strings.TrimSpace(c.ToolName)
	if c.CallID == "" || c.UpstreamID == "" || c.ToolName == "" {
		return apitypes.MCPCallSummary{}, false
	}
	c.MachineID = strings.TrimSpace(machineID)
	if c.MachineID == "" {
		c.MachineID = strings.TrimSpace(raw.MachineID)
	}
	if c.MachineID == "" {
		return apitypes.MCPCallSummary{}, false
	}
	if strings.TrimSpace(c.MachineName) == "" {
		c.MachineName = strings.TrimSpace(machineName)
	}
	c.SessionID = strings.TrimSpace(c.SessionID)
	c.AgentSessionID = strings.TrimSpace(c.AgentSessionID)
	c.ClientName = strings.TrimSpace(c.ClientName)
	c.ClientKind = strings.ToLower(strings.TrimSpace(c.ClientKind))
	c.TokenName = strings.TrimSpace(c.TokenName)
	c.ProjectID = strings.ToLower(strings.TrimSpace(c.ProjectID))
	c.ServiceID = strings.TrimSpace(c.ServiceID)
	if c.ServiceID == "" {
		scope := apitypes.MCPScopeGlobal
		if c.ProjectID != "" {
			scope = c.ProjectID
		}
		c.ServiceID = apitypes.MCPServiceID(scope, c.UpstreamID)
	}
	c.OriginalToolName = strings.TrimSpace(c.OriginalToolName)
	c.Status = strings.ToLower(strings.TrimSpace(c.Status))
	if !apitypes.ValidMCPCallStatus(c.Status) {
		c.Status = apitypes.MCPCallStatusOK
	}
	if c.DurationMs < 0 {
		c.DurationMs = 0
	}
	if c.RequestBytes < 0 {
		c.RequestBytes = 0
	}
	if c.ResponseBytes < 0 {
		c.ResponseBytes = 0
	}
	c.ErrorSummary = truncateUTF8Bytes(strings.TrimSpace(c.ErrorSummary), 500)
	if c.OccurredAt.IsZero() {
		c.OccurredAt = now
	}
	c.OccurredAt = c.OccurredAt.UTC()
	return c, true
}

func normalizeMCPCallsQuery(q apitypes.MCPCallsQuery) apitypes.MCPCallsQuery {
	q.MachineID = strings.TrimSpace(q.MachineID)
	q.SessionID = strings.TrimSpace(q.SessionID)
	q.AgentSessionID = strings.TrimSpace(q.AgentSessionID)
	q.Client = strings.ToLower(strings.TrimSpace(q.Client))
	q.ProjectID = strings.ToLower(strings.TrimSpace(q.ProjectID))
	q.UpstreamID = strings.TrimSpace(q.UpstreamID)
	q.Tool = strings.TrimSpace(q.Tool)
	q.Status = strings.ToLower(strings.TrimSpace(q.Status))
	q.Keyword = strings.ToLower(strings.TrimSpace(q.Keyword))
	if q.Limit <= 0 {
		q.Limit = 50
	}
	if q.Limit > 200 {
		q.Limit = 200
	}
	if q.Offset < 0 {
		q.Offset = 0
	}
	return q
}

func normalizeMCPAnalyticsQuery(q apitypes.MCPAnalyticsQuery) (apitypes.MCPAnalyticsQuery, error) {
	q.MachineID = strings.TrimSpace(q.MachineID)
	q.SessionID = strings.TrimSpace(q.SessionID)
	q.AgentSessionID = strings.TrimSpace(q.AgentSessionID)
	q.Client = strings.ToLower(strings.TrimSpace(q.Client))
	q.ProjectID = strings.ToLower(strings.TrimSpace(q.ProjectID))
	q.UpstreamID = strings.TrimSpace(q.UpstreamID)
	q.GroupBy = strings.ToLower(strings.TrimSpace(q.GroupBy))
	if q.GroupBy == "" {
		q.GroupBy = "tool"
	}
	switch q.GroupBy {
	case "tool", "upstream", "project", "client", "machine", "day":
	default:
		return q, mcpInvalidErr("group_by must be tool|upstream|project|client|machine|day")
	}
	if q.Limit <= 0 {
		q.Limit = 50
	}
	if q.Limit > 200 {
		q.Limit = 200
	}
	return q, nil
}

func mcpCallMatchesNonStatus(c apitypes.MCPCallSummary, q apitypes.MCPCallsQuery) bool {
	if !q.From.IsZero() && c.OccurredAt.Before(q.From) {
		return false
	}
	if !q.To.IsZero() && c.OccurredAt.After(q.To) {
		return false
	}
	if q.MachineID != "" && c.MachineID != q.MachineID {
		return false
	}
	if q.AgentSessionID != "" {
		if c.AgentSessionID != q.AgentSessionID {
			return false
		}
		if q.SessionID != "" && c.SessionID != q.SessionID {
			return false
		}
	} else if q.SessionID != "" {
		// 会话详情页按 session_id 联动查询时，同时匹配 MCP 会话与关联的编程代理会话。
		if c.SessionID != q.SessionID && c.AgentSessionID != q.SessionID {
			return false
		}
	}
	if q.Client != "" {
		if strings.ToLower(c.ClientKind) != q.Client && strings.ToLower(c.ClientName) != q.Client {
			return false
		}
	}
	if q.ProjectID != "" && strings.ToLower(c.ProjectID) != q.ProjectID {
		return false
	}
	if q.UpstreamID != "" && c.UpstreamID != q.UpstreamID && c.ServiceID != q.UpstreamID {
		return false
	}
	if q.Tool != "" && c.ToolName != q.Tool && c.OriginalToolName != q.Tool {
		return false
	}
	if q.Keyword != "" {
		hay := strings.ToLower(strings.Join([]string{
			c.ToolName, c.OriginalToolName, c.UpstreamID, c.ServiceID,
			c.ClientName, c.ClientKind, c.ProjectID, c.MachineName,
			c.ErrorSummary, c.SessionID, c.AgentSessionID,
		}, " "))
		if !strings.Contains(hay, q.Keyword) {
			return false
		}
	}
	return true
}

func addMCPCallStatusCount(counts *apitypes.MCPCallStatusCounts, status string) {
	counts.All++
	switch status {
	case apitypes.MCPCallStatusOK:
		counts.OK++
	case apitypes.MCPCallStatusToolError:
		counts.ToolError++
	case apitypes.MCPCallStatusFailed:
		counts.Failed++
	case apitypes.MCPCallStatusBlocked:
		counts.Blocked++
	case apitypes.MCPCallStatusCancelled:
		counts.Cancelled++
	}
}

// buildMCPAnalyticsResponse 从筛选后的调用摘要列表聚合生成统计分布与 P95 耗时指标。
func buildMCPAnalyticsResponse(
	q apitypes.MCPAnalyticsQuery,
	calls []apitypes.MCPCallSummary,
	machineNames map[string]string,
	projectNames map[string]string,
) apitypes.MCPAnalyticsResponse {
	type groupAgg struct {
		key        string
		label      string
		upstreamID string
		callCount  int64
		okCount    int64
		errorCount int64
		blocked    int64
		totalMs    int64
		durations  []int64
	}

	tz := time.FixedZone("custom", q.TZOffsetMin*60)
	var counts apitypes.MCPCallStatusCounts
	var overallMs int64
	byKey := make(map[string]*groupAgg)

	for _, c := range calls {
		addMCPCallStatusCount(&counts, c.Status)
		overallMs += c.DurationMs

		var key, label, upstreamID string
		switch q.GroupBy {
		case "tool":
			key = firstNonEmptyStrStore(c.ToolName, c.OriginalToolName, "unknown")
			label = key
			upstreamID = c.UpstreamID
		case "upstream":
			key = firstNonEmptyStrStore(c.ServiceID, c.UpstreamID, "unknown")
			label = firstNonEmptyStrStore(c.UpstreamID, key)
			upstreamID = c.UpstreamID
		case "project":
			key = c.ProjectID
			if key == "" {
				key = apitypes.MCPScopeGlobal
				label = "全局"
			} else {
				label = firstNonEmptyStrStore(projectNames[key], key)
			}
		case "client":
			key = firstNonEmptyStrStore(c.ClientKind, strings.ToLower(c.ClientName), "unknown")
			label = firstNonEmptyStrStore(c.ClientName, c.ClientKind, "unknown")
		case "machine":
			key = firstNonEmptyStrStore(c.MachineID, "unknown")
			label = firstNonEmptyStrStore(machineNames[c.MachineID], c.MachineName, c.MachineID, "unknown")
		case "day":
			day := c.OccurredAt.In(tz).Format("2006-01-02")
			key = day
			label = day
		}

		agg := byKey[key]
		if agg == nil {
			agg = &groupAgg{key: key, label: label, upstreamID: upstreamID}
			byKey[key] = agg
		}
		agg.callCount++
		if c.Status == apitypes.MCPCallStatusOK {
			agg.okCount++
		}
		if c.Status == apitypes.MCPCallStatusToolError || c.Status == apitypes.MCPCallStatusFailed {
			agg.errorCount++
		}
		if c.Status == apitypes.MCPCallStatusBlocked {
			agg.blocked++
		}
		agg.totalMs += c.DurationMs
		agg.durations = append(agg.durations, c.DurationMs)
	}

	groups := make([]apitypes.MCPAnalyticsGroup, 0, len(byKey))
	for _, agg := range byKey {
		var avgMs, p95Ms int64
		var errRate float64
		if agg.callCount > 0 {
			avgMs = agg.totalMs / agg.callCount
			errRate = float64(agg.errorCount) / float64(agg.callCount)
		}
		if len(agg.durations) > 0 {
			sort.Slice(agg.durations, func(i, j int) bool { return agg.durations[i] < agg.durations[j] })
			idx := int(math.Ceil(0.95*float64(len(agg.durations)))) - 1
			if idx < 0 {
				idx = 0
			}
			if idx >= len(agg.durations) {
				idx = len(agg.durations) - 1
			}
			p95Ms = agg.durations[idx]
		}
		groups = append(groups, apitypes.MCPAnalyticsGroup{
			Key:           agg.key,
			Label:         agg.label,
			UpstreamID:    agg.upstreamID,
			CallCount:     agg.callCount,
			OKCount:       agg.okCount,
			ErrorCount:    agg.errorCount,
			BlockedCount:  agg.blocked,
			ErrorRate:     errRate,
			AvgDurationMs: avgMs,
			P95DurationMs: p95Ms,
			TotalMs:       agg.totalMs,
		})
	}

	sort.Slice(groups, func(i, j int) bool {
		if q.GroupBy == "day" {
			return groups[i].Key < groups[j].Key
		}
		if groups[i].CallCount != groups[j].CallCount {
			return groups[i].CallCount > groups[j].CallCount
		}
		if groups[i].TotalMs != groups[j].TotalMs {
			return groups[i].TotalMs > groups[j].TotalMs
		}
		return groups[i].Key < groups[j].Key
	})
	if len(groups) > q.Limit {
		groups = groups[:q.Limit]
	}

	var overallAvg int64
	if counts.All > 0 {
		overallAvg = overallMs / counts.All
	}
	return apitypes.MCPAnalyticsResponse{
		From:          q.From,
		To:            q.To,
		GroupBy:       q.GroupBy,
		Counts:        counts,
		AvgDurationMs: overallAvg,
		Groups:        groups,
	}
}

func defaultMCPMachineSummary(settings apitypes.MCPGatewaySettings, ov apitypes.MCPDeviceOverride) apitypes.MCPMachineSummary {
	enabled := settings.DefaultEnabled
	if ov.Enabled != nil {
		enabled = *ov.Enabled
	}
	host := ov.ListenHost
	if host == "" {
		host = apitypes.MCPDefaultListenHost
	}
	port := settings.DefaultListenPort
	if ov.ListenPort != nil && *ov.ListenPort > 0 {
		port = *ov.ListenPort
	}
	serverKey := firstNonEmptyStrStore(ov.ServerKey, settings.DefaultServerKey, apitypes.MCPDefaultServerKey)
	addr := net.JoinHostPort(host, fmt.Sprintf("%d", port))
	state := apitypes.MCPGatewayStateDisabled
	if enabled {
		state = "stopped"
	}
	return apitypes.MCPMachineSummary{
		Enabled:     enabled,
		State:       state,
		ListenAddr:  addr,
		EndpointURL: fmt.Sprintf("http://%s/mcp", addr),
		ServerKey:   serverKey,
	}
}

func sortMCPMachinesOverview(items []apitypes.MCPMachineOverviewItem) {
	sort.Slice(items, func(i, j int) bool {
		if items[i].Online != items[j].Online {
			return items[i].Online
		}
		ni := strings.ToLower(items[i].MachineName)
		nj := strings.ToLower(items[j].MachineName)
		if ni != nj {
			return ni < nj
		}
		return items[i].MachineID < items[j].MachineID
	})
}

func cloneStringSlice(in []string) []string {
	if in == nil {
		return nil
	}
	out := make([]string, len(in))
	copy(out, in)
	return out
}

func normalizeStringSliceLower(in []string) []string {
	if len(in) == 0 {
		return nil
	}
	out := make([]string, 0, len(in))
	seen := make(map[string]struct{}, len(in))
	for _, s := range in {
		v := strings.ToLower(strings.TrimSpace(s))
		if v == "" {
			continue
		}
		if _, ok := seen[v]; ok {
			continue
		}
		seen[v] = struct{}{}
		out = append(out, v)
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func cloneStringMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func cloneMCPManagedConfig(in *apitypes.MCPManagedProcessConfig) *apitypes.MCPManagedProcessConfig {
	if in == nil {
		return nil
	}
	cp := *in
	cp.Args = cloneStringSlice(in.Args)
	cp.Env = cloneStringMap(in.Env)
	if in.AutoRestart != nil {
		b := *in.AutoRestart
		cp.AutoRestart = &b
	}
	return &cp
}

func cloneMCPUpstreamTemplate(u apitypes.MCPUpstreamTemplate) apitypes.MCPUpstreamTemplate {
	cp := u
	cp.Args = cloneStringSlice(u.Args)
	cp.Env = cloneStringMap(u.Env)
	cp.Headers = cloneStringMap(u.Headers)
	cp.Tools.Allow = cloneStringSlice(u.Tools.Allow)
	cp.Tools.Deny = cloneStringSlice(u.Tools.Deny)
	cp.Agents.Only = cloneStringSlice(u.Agents.Only)
	cp.Agents.Deny = cloneStringSlice(u.Agents.Deny)
	if u.IdleSleepSec != nil {
		v := *u.IdleSleepSec
		cp.IdleSleepSec = &v
	}
	cp.Managed = cloneMCPManagedConfig(u.Managed)
	return cp
}

func cloneMCPUpstreamOverride(in apitypes.MCPUpstreamOverride) apitypes.MCPUpstreamOverride {
	cp := apitypes.MCPUpstreamOverride{
		Env:          cloneStringMap(in.Env),
		UnsetEnv:     cloneStringSlice(in.UnsetEnv),
		Headers:      cloneStringMap(in.Headers),
		UnsetHeaders: cloneStringSlice(in.UnsetHeaders),
		ManagedEnv:   cloneStringMap(in.ManagedEnv),
	}
	if in.Enabled != nil {
		b := *in.Enabled
		cp.Enabled = &b
	}
	if in.Command != nil {
		v := *in.Command
		cp.Command = &v
	}
	if in.Args != nil {
		sl := cloneStringSlice(*in.Args)
		cp.Args = &sl
	}
	if in.Cwd != nil {
		v := *in.Cwd
		cp.Cwd = &v
	}
	if in.URL != nil {
		v := *in.URL
		cp.URL = &v
	}
	if in.ManagedCommand != nil {
		v := *in.ManagedCommand
		cp.ManagedCommand = &v
	}
	if in.ManagedArgs != nil {
		sl := cloneStringSlice(*in.ManagedArgs)
		cp.ManagedArgs = &sl
	}
	if in.ManagedCwd != nil {
		v := *in.ManagedCwd
		cp.ManagedCwd = &v
	}
	if in.ManagedReadyURL != nil {
		v := *in.ManagedReadyURL
		cp.ManagedReadyURL = &v
	}
	return cp
}

func cloneMCPDeviceOverride(in apitypes.MCPDeviceOverride) apitypes.MCPDeviceOverride {
	cp := apitypes.MCPDeviceOverride{
		MachineID:    in.MachineID,
		ListenHost:   in.ListenHost,
		ServerKey:    in.ServerKey,
		ProjectRoots: cloneStringMap(in.ProjectRoots),
		UpdatedAt:    in.UpdatedAt,
	}
	if in.Enabled != nil {
		b := *in.Enabled
		cp.Enabled = &b
	}
	if in.ListenPort != nil {
		v := *in.ListenPort
		cp.ListenPort = &v
	}
	if in.Proxy != nil {
		p := *in.Proxy
		cp.Proxy = &p
	}
	if len(in.UpstreamOverrides) > 0 {
		cp.UpstreamOverrides = make(map[string]apitypes.MCPUpstreamOverride, len(in.UpstreamOverrides))
		for k, v := range in.UpstreamOverrides {
			cp.UpstreamOverrides[k] = cloneMCPUpstreamOverride(v)
		}
	}
	if len(in.LocalUpstreams) > 0 {
		cp.LocalUpstreams = make([]apitypes.MCPUpstreamTemplate, len(in.LocalUpstreams))
		for i, u := range in.LocalUpstreams {
			cp.LocalUpstreams[i] = cloneMCPUpstreamTemplate(u)
		}
	}
	return cp
}

func cloneMCPMachineSummaryPtr(in *apitypes.MCPMachineSummary) *apitypes.MCPMachineSummary {
	if in == nil {
		return nil
	}
	cp := *in
	return &cp
}

type normalizedMCPVisibilityItem struct {
	Scope      string
	MachineID  string
	UpstreamID string
	Enabled    bool
}

// normalizeMCPAgentVisibilityBatchRequest 校验并按目标去重（保留最后一条）批量代理可见性变更请求。
func normalizeMCPAgentVisibilityBatchRequest(req apitypes.MCPAgentVisibilityBatchRequest) (string, []normalizedMCPVisibilityItem, error) {
	clientID := mcp.NormalizeVisibilityAgentID(req.ClientID)
	if clientID == "" || clientID == "unknown" {
		return "", nil, mcpInvalidErr("client_id is required")
	}
	if len(req.Items) == 0 {
		return "", nil, mcpInvalidErr("items must not be empty")
	}
	if len(req.Items) > 500 {
		return "", nil, mcpInvalidErr("too many items in batch (max 500)")
	}
	type itemKey struct {
		scope      string
		machineID  string
		upstreamID string
	}
	order := make([]itemKey, 0, len(req.Items))
	byKey := make(map[itemKey]normalizedMCPVisibilityItem, len(req.Items))
	for _, raw := range req.Items {
		sc := strings.ToLower(strings.TrimSpace(raw.Scope))
		if sc == "" {
			sc = apitypes.MCPScopeGlobal
		}
		if sc != apitypes.MCPScopeGlobal && sc != "device_local" {
			return "", nil, mcpInvalidErr("unsupported visibility scope %q", raw.Scope)
		}
		uid := strings.ToLower(strings.TrimSpace(raw.UpstreamID))
		if uid == "" {
			return "", nil, mcpInvalidErr("upstream_id is required")
		}
		mid := strings.TrimSpace(raw.MachineID)
		if sc == "device_local" && mid == "" {
			return "", nil, mcpInvalidErr("machine_id is required for device_local upstream %q", uid)
		}
		if sc == apitypes.MCPScopeGlobal {
			mid = ""
		}
		k := itemKey{scope: sc, machineID: mid, upstreamID: uid}
		if _, seen := byKey[k]; !seen {
			order = append(order, k)
		}
		byKey[k] = normalizedMCPVisibilityItem{
			Scope:      sc,
			MachineID:  mid,
			UpstreamID: uid,
			Enabled:    raw.Enabled,
		}
	}
	out := make([]normalizedMCPVisibilityItem, 0, len(order))
	for _, k := range order {
		out = append(out, byKey[k])
	}
	return clientID, out, nil
}
