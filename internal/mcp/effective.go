package mcp

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ResolvedUpstream 描述经模板层、单机覆写层和设备本地服务合并后的上游定义。
type ResolvedUpstream struct {
	ServiceID string
	Scope     string
	LocalOnly bool
	Def       apitypes.MCPUpstreamTemplate
}

// EffectiveConfig 是监测端本机由 MCPConfigSyncEnvelope 解析生成的不可变运行快照。
type EffectiveConfig struct {
	Version         int64
	ConfigHash      string
	MachineID       string
	GeneratedAt     time.Time
	Settings        apitypes.MCPGatewaySettings
	DeviceOverride  apitypes.MCPDeviceOverride
	Enabled         bool
	ListenHost      string
	ListenPort      int
	ListenAddr      string
	EndpointURL     string
	ServerKey       string
	Proxy           *apitypes.MCPProxyConfig
	EffectiveProxy  ResolvedProxy
	Projects        map[string]apitypes.MCPProject
	ProjectIDs      []string
	ProjectRoots    map[string]string
	Upstreams       map[string]ResolvedUpstream            // service_id -> ResolvedUpstream
	GlobalUpstreams map[string]ResolvedUpstream            // upstream_id -> ResolvedUpstream
	ProjectUpstream map[string]map[string]ResolvedUpstream // project_id -> upstream_id -> ResolvedUpstream
	EntryTokens     []CompiledEntryToken
	ToolOverrides   []apitypes.MCPToolOverride
	ResolvedSecrets map[string]string
	KnownSecrets    []string
}

// HasProject 精确匹配项目 ID 是否存在。
func (c *EffectiveConfig) HasProject(projectID string) bool {
	if c == nil || projectID == "" {
		return false
	}
	_, ok := c.Projects[projectID]
	return ok
}

// FindProjectCaseInsensitive 在已注册项目中执行忽略大小写的项目 ID 查找。
func (c *EffectiveConfig) FindProjectCaseInsensitive(raw string) (apitypes.MCPProject, bool) {
	if c == nil {
		return apitypes.MCPProject{}, false
	}
	target := strings.TrimSpace(raw)
	if target == "" {
		return apitypes.MCPProject{}, false
	}
	if p, ok := c.Projects[target]; ok {
		return p, true
	}
	for _, pid := range c.ProjectIDs {
		if strings.EqualFold(pid, target) {
			return c.Projects[pid], true
		}
	}
	return apitypes.MCPProject{}, false
}

// ProjectRootFor 返回某项目在本机映射的工作区绝对路径。
func (c *EffectiveConfig) ProjectRootFor(projectID string) string {
	if c == nil || projectID == "" {
		return ""
	}
	return strings.TrimSpace(c.ProjectRoots[projectID])
}

// MatchProjectByPath 按最长目录前缀匹配本机绝对路径所属的已注册项目。
// 当 onlyEligible 为 true 时，仅在“对该客户端存在已启用且可见上游”的项目中匹配；若同一最长前缀命中多个项目则保守返回空。
func (c *EffectiveConfig) MatchProjectByPath(rawPath string, visibilityAgent string, onlyEligible bool) (string, bool) {
	if c == nil || len(c.ProjectRoots) == 0 {
		return "", false
	}
	normPath := normalizeFSPathForMatch(rawPath)
	if normPath == "" {
		return "", false
	}

	bestLen := 0
	var bestIDs []string
	for _, pid := range c.ProjectIDs {
		root := normalizeFSPathForMatch(c.ProjectRootFor(pid))
		if root == "" {
			continue
		}
		if normPath != root && !isSubPathNormalized(normPath, root) {
			continue
		}
		if onlyEligible && len(ResolveVisibleUpstreams(c, false, pid, visibilityAgent)) == 0 {
			continue
		}
		rootLen := len(root)
		if rootLen > bestLen {
			bestLen = rootLen
			bestIDs = bestIDs[:0]
			bestIDs = append(bestIDs, pid)
		} else if rootLen == bestLen {
			bestIDs = append(bestIDs, pid)
		}
	}
	if len(bestIDs) == 1 {
		return bestIDs[0], true
	}
	return "", false
}

// MatchProjectByPaths 从一组绝对路径线索中解析唯一归属项目；若多条路径指向不同项目则返回空。
func (c *EffectiveConfig) MatchProjectByPaths(rawPaths []string, visibilityAgent string, onlyEligible bool) (string, bool) {
	matched := ""
	for _, p := range rawPaths {
		pid, ok := c.MatchProjectByPath(p, visibilityAgent, onlyEligible)
		if !ok {
			continue
		}
		if matched == "" {
			matched = pid
		} else if matched != pid {
			return "", false
		}
	}
	if matched == "" {
		return "", false
	}
	return matched, true
}

// normalizeSettings 补齐并裁剪全局网关设置的合法边界。
func normalizeSettings(in apitypes.MCPGatewaySettings) apitypes.MCPGatewaySettings {
	def := apitypes.DefaultMCPGatewaySettings()
	s := in
	if strings.TrimSpace(s.DefaultServerKey) == "" {
		s.DefaultServerKey = def.DefaultServerKey
	}
	if s.DefaultListenPort < 1024 || s.DefaultListenPort > 65535 {
		s.DefaultListenPort = def.DefaultListenPort
	}
	if s.ToolNameBudget < 16 || s.ToolNameBudget > 64 {
		s.ToolNameBudget = def.ToolNameBudget
	}
	if s.IdleStopMinutes < 1 || s.IdleStopMinutes > 1440 {
		s.IdleStopMinutes = def.IdleStopMinutes
	}
	if s.SessionIdleMinutes < 1 || s.SessionIdleMinutes > 1440 {
		s.SessionIdleMinutes = def.SessionIdleMinutes
	}
	if s.CallIdleTimeoutSec < 30 || s.CallIdleTimeoutSec > 3600 {
		s.CallIdleTimeoutSec = def.CallIdleTimeoutSec
	}
	if s.CallLogRetentionDays < 1 || s.CallLogRetentionDays > 3650 {
		s.CallLogRetentionDays = def.CallLogRetentionDays
	}
	if s.DrainTimeoutSec < 1 || s.DrainTimeoutSec > 60 {
		s.DrainTimeoutSec = def.DrainTimeoutSec
	}
	return s
}

// normalizeLoopbackHost 严格限制仅允许回环地址（127.0.0.1 / ::1），其余一律回落 127.0.0.1。
func normalizeLoopbackHost(raw string) string {
	h := strings.TrimSpace(raw)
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

func formatListenAddr(host string, port int) string {
	if strings.Contains(host, ":") {
		return fmt.Sprintf("[%s]:%d", host, port)
	}
	return fmt.Sprintf("%s:%d", host, port)
}

func cloneUpstreamTemplate(in apitypes.MCPUpstreamTemplate) apitypes.MCPUpstreamTemplate {
	out := in
	out.Transport = apitypes.NormalizeMCPTransport(in.Transport)
	if len(in.Args) > 0 {
		out.Args = append([]string(nil), in.Args...)
	}
	if len(in.Env) > 0 {
		out.Env = make(map[string]string, len(in.Env))
		for k, v := range in.Env {
			out.Env[k] = v
		}
	}
	if len(in.Headers) > 0 {
		out.Headers = make(map[string]string, len(in.Headers))
		for k, v := range in.Headers {
			out.Headers[k] = v
		}
	}
	if len(in.Tools.Allow) > 0 {
		out.Tools.Allow = append([]string(nil), in.Tools.Allow...)
	}
	if len(in.Tools.Deny) > 0 {
		out.Tools.Deny = append([]string(nil), in.Tools.Deny...)
	}
	if len(in.Agents.Only) > 0 {
		out.Agents.Only = append([]string(nil), in.Agents.Only...)
	}
	if len(in.Agents.Deny) > 0 {
		out.Agents.Deny = append([]string(nil), in.Agents.Deny...)
	}
	if in.IdleSleepSec != nil {
		v := *in.IdleSleepSec
		out.IdleSleepSec = &v
	}
	if in.Managed != nil {
		m := *in.Managed
		if len(in.Managed.Args) > 0 {
			m.Args = append([]string(nil), in.Managed.Args...)
		}
		if len(in.Managed.Env) > 0 {
			m.Env = make(map[string]string, len(in.Managed.Env))
			for k, v := range in.Managed.Env {
				m.Env[k] = v
			}
		}
		if in.Managed.AutoRestart != nil {
			b := *in.Managed.AutoRestart
			m.AutoRestart = &b
		}
		out.Managed = &m
	}
	return out
}

func applyUpstreamOverride(base apitypes.MCPUpstreamTemplate, ov apitypes.MCPUpstreamOverride) apitypes.MCPUpstreamTemplate {
	u := cloneUpstreamTemplate(base)
	if ov.Enabled != nil {
		u.Enabled = *ov.Enabled
	}
	if ov.Command != nil {
		u.Command = *ov.Command
	}
	if ov.Args != nil {
		u.Args = append([]string(nil), (*ov.Args)...)
	}
	if ov.Cwd != nil {
		u.Cwd = *ov.Cwd
	}
	if ov.URL != nil {
		u.URL = *ov.URL
	}
	if len(ov.Env) > 0 {
		if u.Env == nil {
			u.Env = make(map[string]string, len(ov.Env))
		}
		for k, v := range ov.Env {
			u.Env[k] = v
		}
	}
	for _, k := range ov.UnsetEnv {
		delete(u.Env, k)
	}
	if len(ov.Headers) > 0 {
		if u.Headers == nil {
			u.Headers = make(map[string]string, len(ov.Headers))
		}
		for k, v := range ov.Headers {
			u.Headers[k] = v
		}
	}
	for _, k := range ov.UnsetHeaders {
		delete(u.Headers, k)
	}
	if ov.ManagedCommand != nil || ov.ManagedArgs != nil || ov.ManagedCwd != nil || len(ov.ManagedEnv) > 0 || ov.ManagedReadyURL != nil {
		if u.Managed == nil {
			u.Managed = &apitypes.MCPManagedProcessConfig{Enabled: true}
		}
		if ov.ManagedCommand != nil {
			u.Managed.Command = *ov.ManagedCommand
		}
		if ov.ManagedArgs != nil {
			u.Managed.Args = append([]string(nil), (*ov.ManagedArgs)...)
		}
		if ov.ManagedCwd != nil {
			u.Managed.Cwd = *ov.ManagedCwd
		}
		if len(ov.ManagedEnv) > 0 {
			if u.Managed.Env == nil {
				u.Managed.Env = make(map[string]string, len(ov.ManagedEnv))
			}
			for k, v := range ov.ManagedEnv {
				u.Managed.Env[k] = v
			}
		}
		if ov.ManagedReadyURL != nil {
			u.Managed.ReadyURL = *ov.ManagedReadyURL
		}
	}
	return u
}

// ResolveEffectiveConfig 将同步下发包与单机覆写合并为不可变运行快照。
// 当同步包中未提供任何有效入口令牌时，使用 fallbackTokens 作为兜底鉴权凭据。
func ResolveEffectiveConfig(env *apitypes.MCPConfigSyncEnvelope, fallbackTokens []apitypes.MCPEntryToken) *EffectiveConfig {
	var src apitypes.MCPConfigSyncEnvelope
	if env != nil {
		src = *env
	} else {
		src.Settings = apitypes.DefaultMCPGatewaySettings()
	}

	settings := normalizeSettings(src.Settings)
	ov := src.DeviceOverride

	enabled := settings.DefaultEnabled
	if ov.Enabled != nil {
		enabled = *ov.Enabled
	}
	listenHost := normalizeLoopbackHost(ov.ListenHost)
	listenPort := settings.DefaultListenPort
	if ov.ListenPort != nil && *ov.ListenPort >= 1024 && *ov.ListenPort <= 65535 {
		listenPort = *ov.ListenPort
	}
	listenAddr := formatListenAddr(listenHost, listenPort)
	endpointURL := fmt.Sprintf("http://%s/mcp", listenAddr)

	serverKey := strings.TrimSpace(ov.ServerKey)
	if serverKey == "" {
		serverKey = strings.TrimSpace(settings.DefaultServerKey)
	}
	if serverKey == "" {
		serverKey = apitypes.MCPDefaultServerKey
	}

	cfg := &EffectiveConfig{
		Version:         src.Version,
		ConfigHash:      src.ConfigHash,
		MachineID:       src.MachineID,
		GeneratedAt:     src.GeneratedAt,
		Settings:        settings,
		DeviceOverride:  ov,
		Enabled:         enabled,
		ListenHost:      listenHost,
		ListenPort:      listenPort,
		ListenAddr:      listenAddr,
		EndpointURL:     endpointURL,
		ServerKey:       serverKey,
		Proxy:           ov.Proxy,
		EffectiveProxy:  ResolveEffectiveProxy(ov.Proxy),
		Projects:        make(map[string]apitypes.MCPProject, len(src.Projects)),
		ProjectRoots:    make(map[string]string, len(ov.ProjectRoots)),
		Upstreams:       make(map[string]ResolvedUpstream, len(src.Upstreams)+len(ov.LocalUpstreams)),
		GlobalUpstreams: make(map[string]ResolvedUpstream),
		ProjectUpstream: make(map[string]map[string]ResolvedUpstream),
		ToolOverrides:   append([]apitypes.MCPToolOverride(nil), src.ToolOverrides...),
		ResolvedSecrets: make(map[string]string, len(src.ResolvedSecrets)),
	}

	for pid, root := range ov.ProjectRoots {
		cfg.ProjectRoots[pid] = strings.TrimSpace(root)
	}

	registerUpstream := func(scope string, tpl apitypes.MCPUpstreamTemplate, localOnly bool) {
		sc := strings.TrimSpace(scope)
		if sc == "" {
			sc = apitypes.MCPScopeGlobal
		}
		id := strings.TrimSpace(tpl.ID)
		if id == "" {
			return
		}
		def := cloneUpstreamTemplate(tpl)
		def.ID = id
		def.Scope = sc
		sid := apitypes.MCPServiceID(sc, id)
		if !localOnly {
			if patch, ok := ov.UpstreamOverrides[sid]; ok {
				def = applyUpstreamOverride(def, patch)
			} else if sc == apitypes.MCPScopeGlobal {
				if patch, ok := ov.UpstreamOverrides[id]; ok {
					def = applyUpstreamOverride(def, patch)
				}
			}
		}
		ru := ResolvedUpstream{
			ServiceID: sid,
			Scope:     sc,
			LocalOnly: localOnly,
			Def:       def,
		}
		cfg.Upstreams[sid] = ru
		if sc == apitypes.MCPScopeGlobal {
			cfg.GlobalUpstreams[id] = ru
		} else {
			if cfg.ProjectUpstream[sc] == nil {
				cfg.ProjectUpstream[sc] = make(map[string]ResolvedUpstream)
			}
			cfg.ProjectUpstream[sc][id] = ru
		}
	}

	// 1. 全局模板层
	for _, u := range src.Upstreams {
		sc := strings.TrimSpace(u.Scope)
		if sc == "" {
			sc = apitypes.MCPScopeGlobal
		}
		registerUpstream(sc, u, false)
	}

	// 2. 逻辑项目与项目级上游层
	for _, p := range src.Projects {
		pid := strings.TrimSpace(p.ID)
		if pid == "" {
			continue
		}
		cp := p
		cp.ID = pid
		if len(p.DisabledTools) > 0 {
			cp.DisabledTools = append([]string(nil), p.DisabledTools...)
		}
		cp.Upstreams = nil
		cfg.Projects[pid] = cp
		cfg.ProjectIDs = append(cfg.ProjectIDs, pid)
		for _, u := range p.Upstreams {
			registerUpstream(pid, u, false)
		}
	}
	sort.Strings(cfg.ProjectIDs)

	// 3. 设备本地专属上游层（同 service_id 覆盖模板）
	for _, u := range ov.LocalUpstreams {
		sc := strings.TrimSpace(u.Scope)
		if sc == "" {
			sc = apitypes.MCPScopeGlobal
		}
		registerUpstream(sc, u, true)
	}

	// 4. 入口令牌（同步包优先，无有效令牌时回落本机兜底令牌）
	compiled := CompileEntryTokens(src.EntryTokens)
	if len(compiled) == 0 && len(fallbackTokens) > 0 {
		compiled = CompileEntryTokens(fallbackTokens)
	}
	cfg.EntryTokens = compiled

	// 5. 密钥拷贝与已知敏感值清单（供脱敏器屏蔽）
	known := make([]string, 0, len(src.ResolvedSecrets)+len(compiled))
	for k, v := range src.ResolvedSecrets {
		cfg.ResolvedSecrets[k] = v
		if len(strings.TrimSpace(v)) >= 6 {
			known = append(known, v)
		}
	}
	for _, t := range compiled {
		if len(t.Raw) >= 6 {
			known = append(known, t.Raw)
		}
	}
	cfg.KnownSecrets = known

	if cfg.ConfigHash == "" {
		cfg.ConfigHash = computeEffectiveConfigHash(cfg)
	}
	return cfg
}

func computeEffectiveConfigHash(cfg *EffectiveConfig) string {
	type hashInput struct {
		Version      int64                       `json:"version"`
		Enabled      bool                        `json:"enabled"`
		ListenAddr   string                      `json:"listen_addr"`
		ServerKey    string                      `json:"server_key"`
		Proxy        *apitypes.MCPProxyConfig    `json:"proxy,omitempty"`
		Settings     apitypes.MCPGatewaySettings `json:"settings"`
		ProjectIDs   []string                    `json:"project_ids"`
		ProjectRoots map[string]string           `json:"project_roots"`
		UpstreamIDs  []string                    `json:"upstream_ids"`
		Overrides    []apitypes.MCPToolOverride  `json:"overrides"`
	}
	upIDs := make([]string, 0, len(cfg.Upstreams))
	for sid := range cfg.Upstreams {
		upIDs = append(upIDs, sid)
	}
	sort.Strings(upIDs)
	b, _ := json.Marshal(hashInput{
		Version:      cfg.Version,
		Enabled:      cfg.Enabled,
		ListenAddr:   cfg.ListenAddr,
		ServerKey:    cfg.ServerKey,
		Proxy:        cfg.Proxy,
		Settings:     cfg.Settings,
		ProjectIDs:   cfg.ProjectIDs,
		ProjectRoots: cfg.ProjectRoots,
		UpstreamIDs:  upIDs,
		Overrides:    cfg.ToolOverrides,
	})
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:8])
}

// ---- 模板变量与密钥占位符展开 ----

// ExpandContext 提供运行时展开 `${secret:NAME}`、`${ENV_VAR}` 与项目变量所需的上下文。
type ExpandContext struct {
	ProjectID      string
	ProjectRoot    string
	Agent          string
	ServiceDataDir string
	Secrets        map[string]string
	Getenv         func(string) string // 可选，用于单元测试注入；默认 os.LookupEnv
	LookupEnv      func(string) (string, bool)
}

// ExpandResult 保存单次模板展开的结果与缺失密钥列表。
type ExpandResult struct {
	Value          string
	MissingSecrets []string
	UsedDataDir    bool
}

// ExpandTemplate 展开字符串中的所有 `${...}` 占位符。
// 支持：`${secret:NAME}`、`${env:VAR}`、`${PROJECT_ROOT}`/`${PROJECT_DIR}`/`${WORKSPACE}`/`${projectRoot}`、
// `${project}`、`${agent}`、`${serviceDataDir}`、`${VAR:-default}`、`${VAR}`。
func ExpandTemplate(raw string, ctx ExpandContext) ExpandResult {
	if !strings.Contains(raw, "${") {
		return ExpandResult{Value: raw}
	}
	lookupEnv := ctx.LookupEnv
	if lookupEnv == nil {
		if ctx.Getenv != nil {
			lookupEnv = func(k string) (string, bool) {
				v := ctx.Getenv(k)
				return v, v != ""
			}
		} else {
			lookupEnv = os.LookupEnv
		}
	}

	var out strings.Builder
	out.Grow(len(raw))
	var missingSecrets []string
	usedDataDir := false

	i := 0
	for i < len(raw) {
		idx := strings.Index(raw[i:], "${")
		if idx < 0 {
			out.WriteString(raw[i:])
			break
		}
		start := i + idx
		endRel := strings.IndexByte(raw[start+2:], '}')
		if endRel < 0 {
			out.WriteString(raw[i:])
			break
		}
		end := start + 2 + endRel
		out.WriteString(raw[i:start])
		token := raw[start+2 : end]
		literal := raw[start : end+1]

		switch {
		case strings.HasPrefix(token, "secret:"):
			secName := strings.TrimSpace(strings.TrimPrefix(token, "secret:"))
			if val, ok := ctx.Secrets[secName]; ok {
				out.WriteString(val)
			} else if envVal, ok := lookupEnv(secName); ok {
				// 兼容本机环境变量覆盖同名密钥
				out.WriteString(envVal)
			} else {
				missingSecrets = append(missingSecrets, secName)
			}
		case strings.HasPrefix(token, "env:"):
			envName := strings.TrimSpace(strings.TrimPrefix(token, "env:"))
			if val, ok := lookupEnv(envName); ok {
				out.WriteString(val)
			}
		case token == "PROJECT_ROOT" || token == "PROJECT_DIR" || token == "WORKSPACE" ||
			token == "projectRoot" || token == "workspaceFolder" || token == "workspaceRoot":
			out.WriteString(ctx.ProjectRoot)
		case token == "project" || token == "PROJECT":
			out.WriteString(ctx.ProjectID)
		case token == "agent" || token == "AGENT":
			if strings.TrimSpace(ctx.Agent) != "" {
				out.WriteString(ctx.Agent)
			} else {
				out.WriteString("unknown")
			}
		case token == "serviceDataDir" || token == "SERVICE_DATA_DIR":
			usedDataDir = true
			out.WriteString(ctx.ServiceDataDir)
		case strings.Contains(token, ":-"):
			name, defVal, _ := strings.Cut(token, ":-")
			name = strings.TrimSpace(name)
			if val, ok := lookupEnv(name); ok && val != "" {
				out.WriteString(val)
			} else {
				out.WriteString(defVal)
			}
		default:
			if val, ok := lookupEnv(strings.TrimSpace(token)); ok {
				out.WriteString(val)
			} else {
				out.WriteString(literal)
			}
		}

		i = end + 1
	}

	return ExpandResult{
		Value:          out.String(),
		MissingSecrets: missingSecrets,
		UsedDataDir:    usedDataDir,
	}
}

// ExpandedUpstream 保存展开占位符后可直接启动/连接的上游运行时参数（切勿直接落盘或写入日志）。
type ExpandedUpstream struct {
	ServiceID      string
	Scope          string
	ID             string
	Transport      string
	Command        string
	Args           []string
	Env            map[string]string
	Cwd            string
	URL            string
	Headers        map[string]string
	Managed        *apitypes.MCPManagedProcessConfig
	MissingSecrets []string
	UsedDataDir    bool
}

// ExpandUpstreamRuntime 对上游定义及托管进程配置执行运行时变量与密钥展开。
func ExpandUpstreamRuntime(ru ResolvedUpstream, ctx ExpandContext) ExpandedUpstream {
	def := ru.Def
	var missing []string
	missingSet := make(map[string]struct{})
	usedDataDir := false

	exp := func(s string) string {
		res := ExpandTemplate(s, ctx)
		if res.UsedDataDir {
			usedDataDir = true
		}
		for _, m := range res.MissingSecrets {
			if _, dup := missingSet[m]; !dup {
				missingSet[m] = struct{}{}
				missing = append(missing, m)
			}
		}
		return res.Value
	}

	out := ExpandedUpstream{
		ServiceID: ru.ServiceID,
		Scope:     ru.Scope,
		ID:        def.ID,
		Transport: apitypes.NormalizeMCPTransport(def.Transport),
		Command:   exp(def.Command),
		Cwd:       exp(def.Cwd),
		URL:       exp(def.URL),
	}
	if len(def.Args) > 0 {
		out.Args = make([]string, len(def.Args))
		for i, a := range def.Args {
			out.Args[i] = exp(a)
		}
	}
	if len(def.Env) > 0 {
		out.Env = make(map[string]string, len(def.Env))
		for k, v := range def.Env {
			out.Env[k] = exp(v)
		}
	}
	if len(def.Headers) > 0 {
		out.Headers = make(map[string]string, len(def.Headers))
		for k, v := range def.Headers {
			out.Headers[k] = exp(v)
		}
	}
	if def.Managed != nil && def.Managed.Enabled {
		m := *def.Managed
		m.Command = exp(def.Managed.Command)
		m.Cwd = exp(def.Managed.Cwd)
		m.ReadyURL = exp(def.Managed.ReadyURL)
		if len(def.Managed.Args) > 0 {
			m.Args = make([]string, len(def.Managed.Args))
			for i, a := range def.Managed.Args {
				m.Args[i] = exp(a)
			}
		}
		if len(def.Managed.Env) > 0 {
			m.Env = make(map[string]string, len(def.Managed.Env))
			for k, v := range def.Managed.Env {
				m.Env[k] = exp(v)
			}
		}
		out.Managed = &m
	}
	sort.Strings(missing)
	out.MissingSecrets = missing
	out.UsedDataDir = usedDataDir
	return out
}

// ResolveStdioCwd 按约定回落 stdio 工作目录：expanded cwd -> 存在的 projectRoot -> homeDir -> "."。
func ResolveStdioCwd(expandedCwd, projectRoot string) string {
	if s := strings.TrimSpace(expandedCwd); s != "" {
		return s
	}
	if s := strings.TrimSpace(projectRoot); s != "" {
		if st, err := os.Stat(s); err == nil && st.IsDir() {
			return s
		}
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return home
	}
	return "."
}

// ResolveManagedCwd 按约定回落托管进程工作目录：expanded managed.cwd -> 存在的 projectRoot -> serviceDataDir -> "."。
func ResolveManagedCwd(expandedCwd, projectRoot, serviceDataDir string) string {
	if s := strings.TrimSpace(expandedCwd); s != "" {
		return s
	}
	if s := strings.TrimSpace(projectRoot); s != "" {
		if st, err := os.Stat(s); err == nil && st.IsDir() {
			return s
		}
	}
	if s := strings.TrimSpace(serviceDataDir); s != "" {
		return s
	}
	return "."
}

// ServiceDataDirFor 返回某个服务专属的持久化数据目录。
func ServiceDataDirFor(baseDataDir, scope, upstreamID string) string {
	if strings.TrimSpace(baseDataDir) == "" {
		return ""
	}
	safeScope := sanitizePathSegment(scope)
	safeID := sanitizePathSegment(upstreamID)
	return filepath.Join(baseDataDir, "mcp-services", safeScope, safeID)
}

func sanitizePathSegment(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return "global"
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	return b.String()
}

// ---- 配置指纹（目录指纹与运行指纹） ----

// CatalogFingerprint 计算工具目录缓存指纹（前 16 位小写 SHA-256 hex）。
// 仅包含会影响上游连接与工具目录的字段；过滤/可见性/描述/图标/休眠策略变更不触发目录失效。
func CatalogFingerprint(def apitypes.MCPUpstreamTemplate, projectRoot string) string {
	type managedPart struct {
		Runtime string            `json:"runtime,omitempty"`
		Command string            `json:"command,omitempty"`
		Args    []string          `json:"args,omitempty"`
		Env     map[string]string `json:"env,omitempty"`
		Cwd     string            `json:"cwd,omitempty"`
	}
	type payload struct {
		Transport   string            `json:"transport"`
		Command     string            `json:"command,omitempty"`
		Args        []string          `json:"args,omitempty"`
		Env         map[string]string `json:"env,omitempty"`
		Cwd         string            `json:"cwd,omitempty"`
		URL         string            `json:"url,omitempty"`
		Headers     map[string]string `json:"headers,omitempty"`
		Managed     *managedPart      `json:"managed,omitempty"`
		ProjectRoot string            `json:"project_root,omitempty"`
	}
	p := payload{
		Transport:   apitypes.NormalizeMCPTransport(def.Transport),
		Command:     def.Command,
		Args:        def.Args,
		Env:         def.Env,
		Cwd:         def.Cwd,
		URL:         def.URL,
		Headers:     def.Headers,
		ProjectRoot: projectRoot,
	}
	if def.Managed != nil && def.Managed.Enabled {
		p.Managed = &managedPart{
			Runtime: def.Managed.Runtime,
			Command: def.Managed.Command,
			Args:    def.Managed.Args,
			Env:     def.Managed.Env,
			Cwd:     def.Managed.Cwd,
		}
	}
	b, _ := json.Marshal(p)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:8])
}

// RuntimeFingerprint 计算运行实例配置漂移指纹（前 16 位小写 SHA-256 hex）。
func RuntimeFingerprint(def apitypes.MCPUpstreamTemplate, projectRoot string, proxyFP ...string) string {
	type payload struct {
		Transport         string                            `json:"transport"`
		Command           string                            `json:"command,omitempty"`
		Args              []string                          `json:"args,omitempty"`
		Env               map[string]string                 `json:"env,omitempty"`
		Cwd               string                            `json:"cwd,omitempty"`
		URL               string                            `json:"url,omitempty"`
		Headers           map[string]string                 `json:"headers,omitempty"`
		ShareScope        string                            `json:"share_scope"`
		StartupTimeoutSec int                               `json:"startup_timeout_sec,omitempty"`
		Managed           *apitypes.MCPManagedProcessConfig `json:"managed,omitempty"`
		ProjectRoot       string                            `json:"project_root,omitempty"`
		ProxyFP           string                            `json:"proxy_fp,omitempty"`
	}
	pfp := ""
	if len(proxyFP) > 0 {
		pfp = proxyFP[0]
	}
	p := payload{
		Transport:         apitypes.NormalizeMCPTransport(def.Transport),
		Command:           def.Command,
		Args:              def.Args,
		Env:               def.Env,
		Cwd:               def.Cwd,
		URL:               def.URL,
		Headers:           def.Headers,
		ShareScope:        def.EffectiveShareScope(),
		StartupTimeoutSec: def.StartupTimeoutSec,
		Managed:           def.Managed,
		ProjectRoot:       projectRoot,
		ProxyFP:           pfp,
	}
	b, _ := json.Marshal(p)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:8])
}
