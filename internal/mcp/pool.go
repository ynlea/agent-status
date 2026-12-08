package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ThinkInAIXYZ/go-mcp/protocol"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// InstanceKey 唯一标识连接池中的一个上游连接实例（支持 global / project / session 三层共享粒度）。
type InstanceKey struct {
	ServiceID  string
	ShareScope string
	ProjectID  string
	SessionID  string
	UpstreamID string
}

// String 返回可读实例键（global:<id> / project:<proj>:<id> / session:<sess>:<id>）。
func (k InstanceKey) String() string {
	switch k.ShareScope {
	case apitypes.MCPShareScopeProject:
		proj := k.ProjectID
		if proj == "" {
			proj = "_global"
		}
		return "project:" + proj + ":" + k.ServiceID
	case apitypes.MCPShareScopeSession:
		return "session:" + k.SessionID + ":" + k.ServiceID
	default:
		return "global:" + k.ServiceID
	}
}

// BuildInstanceKey 按上游 share_scope 与调用上下文构造池实例键。
func BuildInstanceKey(ru ResolvedUpstream, projectID, sessionID string) InstanceKey {
	share := ru.Def.EffectiveShareScope()
	switch share {
	case apitypes.MCPShareScopeProject:
		proj := strings.TrimSpace(projectID)
		if proj == "" && ru.Scope != apitypes.MCPScopeGlobal {
			proj = ru.Scope
		}
		if proj == "" {
			proj = "_global"
		}
		return InstanceKey{
			ServiceID:  ru.ServiceID,
			ShareScope: apitypes.MCPShareScopeProject,
			ProjectID:  proj,
			UpstreamID: ru.Def.ID,
		}
	case apitypes.MCPShareScopeSession:
		sid := strings.TrimSpace(sessionID)
		if sid == "" {
			sid = "_ephemeral"
		}
		return InstanceKey{
			ServiceID:  ru.ServiceID,
			ShareScope: apitypes.MCPShareScopeSession,
			ProjectID:  strings.TrimSpace(projectID),
			SessionID:  sid,
			UpstreamID: ru.Def.ID,
		}
	default:
		return InstanceKey{
			ServiceID:  ru.ServiceID,
			ShareScope: apitypes.MCPShareScopeGlobal,
			UpstreamID: ru.Def.ID,
		}
	}
}

type pooledInstance struct {
	key        InstanceKey
	serviceID  string
	transport  string
	runtimeFP  string
	client     *upstreamClient
	startedAt  time.Time
	lastUsedAt atomic.Int64 // UnixNano
	inFlight   atomic.Int32
}

func (p *pooledInstance) touch() {
	p.lastUsedAt.Store(time.Now().UnixNano())
}

func (p *pooledInstance) lastActive() time.Time {
	ns := p.lastUsedAt.Load()
	if ns == 0 {
		return p.startedAt
	}
	return time.Unix(0, ns).UTC()
}

// UpstreamPool 管理全部上游连接实例、单飞启动、指纹漂移替换、目录缓存与空闲回收。
type UpstreamPool struct {
	mu            sync.RWMutex
	instances     map[string]*pooledInstance // InstanceKey.String() -> instance
	catalogs      map[string]*UpstreamCatalog
	sleepingStdio map[string]bool
	lastErrors    map[string]string

	flightMu    sync.Mutex
	flightLocks map[string]*sync.Mutex

	baseDataDir    string
	managed        *ManagedRuntime
	logs           *ServiceLogStore
	getRedactor    func() *Redactor
	onCatalogEvent func(serviceID string)
	onStateEvent   func()
}

// NewUpstreamPool 创建上游连接池。
func NewUpstreamPool(
	baseDataDir string,
	managed *ManagedRuntime,
	logs *ServiceLogStore,
	onCatalogEvent func(serviceID string),
	onStateEvent func(),
) *UpstreamPool {
	return &UpstreamPool{
		instances:      make(map[string]*pooledInstance),
		catalogs:       make(map[string]*UpstreamCatalog),
		sleepingStdio:  make(map[string]bool),
		lastErrors:     make(map[string]string),
		flightLocks:    make(map[string]*sync.Mutex),
		baseDataDir:    baseDataDir,
		managed:        managed,
		logs:           logs,
		onCatalogEvent: onCatalogEvent,
		onStateEvent:   onStateEvent,
	}
}

func (p *UpstreamPool) SetRedactorGetter(fn func() *Redactor) {
	p.mu.Lock()
	p.getRedactor = fn
	p.mu.Unlock()
}

func (p *UpstreamPool) redactError(msg string) string {
	p.mu.RLock()
	fn := p.getRedactor
	p.mu.RUnlock()
	if fn != nil {
		if r := fn(); r != nil {
			return r.RedactErrorText(msg)
		}
	}
	return RedactErrorText(msg)
}

func (p *UpstreamPool) flightLock(key string) *sync.Mutex {
	p.flightMu.Lock()
	defer p.flightMu.Unlock()
	lk := p.flightLocks[key]
	if lk == nil {
		lk = &sync.Mutex{}
		p.flightLocks[key] = lk
	}
	return lk
}

// GetOrConnect 按需获取或创建与配置指纹一致的上游连接实例（如带托管进程会先唤醒）。
func (p *UpstreamPool) GetOrConnect(
	ctx context.Context,
	cfg *EffectiveConfig,
	ru ResolvedUpstream,
	projectID, sessionID, agent string,
) (*pooledInstance, error) {
	if !ru.Def.Enabled {
		return nil, fmt.Errorf("upstream %s is disabled", ru.ServiceID)
	}
	proj := strings.TrimSpace(projectID)
	if proj == "" && ru.Scope != apitypes.MCPScopeGlobal {
		proj = ru.Scope
	}
	// ShareScope=global 的全局上游不得因某个会话切换活跃项目而变更 projectRoot 或触发指纹漂移重启
	projectRoot := ""
	if ru.Scope != apitypes.MCPScopeGlobal || ru.Def.EffectiveShareScope() != apitypes.MCPShareScopeGlobal {
		projectRoot = cfg.ProjectRootFor(proj)
	}
	proxyFP := cfg.EffectiveProxy.Fingerprint()
	runtimeFP := RuntimeFingerprint(ru.Def, projectRoot, proxyFP)
	key := BuildInstanceKey(ru, proj, sessionID)
	keyStr := key.String()

	// 快速路径
	p.mu.RLock()
	if inst := p.instances[keyStr]; inst != nil && inst.runtimeFP == runtimeFP && !inst.client.IsClosed() {
		inst.touch()
		p.mu.RUnlock()
		return inst, nil
	}
	p.mu.RUnlock()

	lk := p.flightLock(keyStr)
	lk.Lock()
	defer lk.Unlock()

	// 持单飞锁二次检查
	p.mu.Lock()
	if inst := p.instances[keyStr]; inst != nil {
		if inst.runtimeFP == runtimeFP && !inst.client.IsClosed() {
			inst.touch()
			p.mu.Unlock()
			return inst, nil
		}
		delete(p.instances, keyStr)
		p.mu.Unlock()
		_ = inst.client.Close()
	} else {
		p.mu.Unlock()
	}

	// 若配置了本地托管伴随进程，先按需唤醒
	if ru.Def.Managed != nil && ru.Def.Managed.Enabled && p.managed != nil {
		if err := p.managed.EnsureRunning(ctx, cfg, ru.ServiceID, projectRoot); err != nil {
			p.recordError(ru.ServiceID, err)
			return nil, err
		}
	}

	dataDir := ServiceDataDirFor(p.baseDataDir, ru.Scope, ru.Def.ID)
	expCtx := ExpandContext{
		ProjectID:      proj,
		ProjectRoot:    projectRoot,
		Agent:          agent,
		ServiceDataDir: dataDir,
		Secrets:        cfg.ResolvedSecrets,
	}
	expanded := ExpandUpstreamRuntime(ru, expCtx)
	if len(expanded.MissingSecrets) > 0 {
		err := fmt.Errorf("upstream %s missing required secret(s): %s", ru.ServiceID, strings.Join(expanded.MissingSecrets, ", "))
		p.recordError(ru.ServiceID, err)
		return nil, err
	}
	if expanded.UsedDataDir && dataDir != "" {
		_ = os.MkdirAll(dataDir, 0o700)
	}

	startupSec := ru.Def.StartupTimeoutSec
	if startupSec <= 0 {
		startupSec = 30
	}
	if startupSec > 86400 {
		startupSec = 86400
	}
	connectTimeout := time.Duration(startupSec) * time.Second
	if expanded.Transport != apitypes.MCPTransportStdio && connectTimeout > 15*time.Second {
		connectTimeout = 15 * time.Second
	}

	var tr upstreamTransport
	var err error
	switch expanded.Transport {
	case apitypes.MCPTransportStdio:
		if strings.TrimSpace(expanded.Command) == "" {
			err = fmt.Errorf("stdio upstream %s command is empty", ru.ServiceID)
		} else {
			tr = newStdioClientTransport(stdioTransportConfig{
				ServiceID: ru.ServiceID,
				Command:   expanded.Command,
				Args:      expanded.Args,
				Env:       expanded.Env,
				Cwd:       ResolveStdioCwd(expanded.Cwd, projectRoot),
				StopGrace: time.Duration(apitypes.MCPDefaultManagedStopGraceSec) * time.Second,
				Logs:      p.logs,
				Proxy:     cfg.EffectiveProxy,
			})
		}
	case apitypes.MCPTransportStreamableHTTP:
		tr, err = newStreamableHTTPClientTransport(httpTransportConfig{
			URL:            expanded.URL,
			Headers:        expanded.Headers,
			ConnectTimeout: connectTimeout,
			ProxyFunc:      BuildHTTPProxyFunc(cfg.EffectiveProxy),
		})
	case apitypes.MCPTransportSSE:
		tr, err = newSSEClientTransport(sseTransportConfig{
			URL:            expanded.URL,
			Headers:        expanded.Headers,
			ConnectTimeout: connectTimeout,
			ProxyFunc:      BuildHTTPProxyFunc(cfg.EffectiveProxy),
		})
	default:
		err = fmt.Errorf("unsupported transport %q for upstream %s", ru.Def.Transport, ru.ServiceID)
	}
	if err != nil {
		p.recordError(ru.ServiceID, err)
		return nil, err
	}

	serviceID := ru.ServiceID
	cli := newUpstreamClient(tr, func() {
		if p.onCatalogEvent != nil {
			p.onCatalogEvent(serviceID)
		}
	})

	connCtx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	if err := cli.Connect(connCtx); err != nil {
		_ = cli.Close()
		p.recordError(ru.ServiceID, err)
		return nil, err
	}

	now := time.Now().UTC()
	inst := &pooledInstance{
		key:       key,
		serviceID: ru.ServiceID,
		transport: expanded.Transport,
		runtimeFP: runtimeFP,
		client:    cli,
		startedAt: now,
	}
	inst.touch()

	p.mu.Lock()
	p.instances[keyStr] = inst
	delete(p.sleepingStdio, ru.ServiceID)
	delete(p.lastErrors, ru.ServiceID)
	p.mu.Unlock()

	p.notifyState()
	return inst, nil
}

// CallTool 在连接池实例上执行上游工具调用（遇到 404 会话过期自动重建连接重试一次）。
func (p *UpstreamPool) CallTool(
	ctx context.Context,
	cfg *EffectiveConfig,
	ru ResolvedUpstream,
	projectID, sessionID, agent string,
	toolName string,
	args map[string]any,
	idleTimeout time.Duration,
	onProgress func(*protocol.ProgressNotification),
) (*RawCallToolResult, json.RawMessage, error) {
	if idleTimeout <= 0 && cfg != nil {
		idleTimeout = time.Duration(cfg.Settings.CallIdleTimeoutSec) * time.Second
	}
	for attempt := 0; attempt < 2; attempt++ {
		inst, err := p.GetOrConnect(ctx, cfg, ru, projectID, sessionID, agent)
		if err != nil {
			return nil, nil, err
		}
		inst.inFlight.Add(1)
		inst.touch()
		res, raw, err := inst.client.CallTool(ctx, toolName, args, idleTimeout, onProgress)
		inst.inFlight.Add(-1)
		inst.touch()

		if err != nil && errors.Is(err, ErrUpstreamSessionExpired) && attempt == 0 {
			p.evictInstance(inst.key.String(), inst)
			continue
		}
		return res, raw, err
	}
	return nil, nil, errors.New("upstream call failed after session reinit retry")
}

// RefreshCatalog 探测指定上游并更新工具目录缓存（指纹未变时除非强制刷新才重新拉取）。
func (p *UpstreamPool) RefreshCatalog(ctx context.Context, cfg *EffectiveConfig, ru ResolvedUpstream, force bool) (*UpstreamCatalog, error) {
	proj := ""
	if ru.Scope != apitypes.MCPScopeGlobal {
		proj = ru.Scope
	}
	projectRoot := cfg.ProjectRootFor(proj)
	catFP := CatalogFingerprint(ru.Def, projectRoot)

	if !force {
		p.mu.RLock()
		if existing := p.catalogs[ru.ServiceID]; existing != nil && existing.Fingerprint == catFP && existing.LastError == "" {
			p.mu.RUnlock()
			return existing, nil
		}
		p.mu.RUnlock()
	}

	inst, err := p.GetOrConnect(ctx, cfg, ru, proj, "_probe", "gateway")
	if err != nil {
		redacted := p.redactError(err.Error())
		p.mu.Lock()
		p.lastErrors[ru.ServiceID] = redacted
		if cur := p.catalogs[ru.ServiceID]; cur != nil {
			cur.LastError = redacted
		}
		p.mu.Unlock()
		return nil, err
	}

	tools, err := inst.client.ListTools(ctx)
	if err != nil {
		p.recordError(ru.ServiceID, err)
		return nil, err
	}
	srvName, srvVer, instructions := inst.client.ServerInfo()
	cat := &UpstreamCatalog{
		ServiceID:     ru.ServiceID,
		ServerName:    srvName,
		ServerVersion: srvVer,
		Instructions:  instructions,
		Tools:         tools,
		FetchedAt:     time.Now().UTC(),
		Fingerprint:   catFP,
	}
	p.mu.Lock()
	p.catalogs[ru.ServiceID] = cat
	delete(p.lastErrors, ru.ServiceID)
	p.mu.Unlock()

	if p.onCatalogEvent != nil {
		p.onCatalogEvent(ru.ServiceID)
	}
	p.notifyState()
	return cat, nil
}

// TestUpstream 执行上游连通性探测与目录刷新，返回标准 MCPUpstreamTestResult。
func (p *UpstreamPool) TestUpstream(ctx context.Context, cfg *EffectiveConfig, serviceID string, timeout time.Duration) apitypes.MCPUpstreamTestResult {
	start := time.Now()
	res := apitypes.MCPUpstreamTestResult{
		ServiceID: serviceID,
	}
	ru, ok := cfg.Upstreams[serviceID]
	if !ok {
		res.Error = fmt.Sprintf("upstream %s not found", serviceID)
		res.DurationMs = time.Since(start).Milliseconds()
		return res
	}
	res.Transport = apitypes.NormalizeMCPTransport(ru.Def.Transport)
	if timeout <= 0 {
		timeout = 20 * time.Second
	}
	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cat, err := p.RefreshCatalog(probeCtx, cfg, ru, true)
	res.DurationMs = time.Since(start).Milliseconds()
	if err != nil {
		res.Error = p.redactError(err.Error())
		return res
	}

	res.OK = true
	res.ServerName = cat.ServerName
	res.ServerVersion = cat.ServerVersion
	res.Instructions = cat.Instructions
	res.ToolCount = len(cat.Tools)

	var proj *apitypes.MCPProject
	if ru.Scope != apitypes.MCPScopeGlobal {
		if pr, ok := cfg.Projects[ru.Scope]; ok {
			proj = &pr
		}
	}

	items := make([]apitypes.MCPCatalogToolItem, 0, len(cat.Tools))
	totalTokens := 0
	for _, t := range cat.Tools {
		ov := ResolveToolOverride(
			ru.ServiceID, ru.Scope, ru.Def.ID,
			t.Name, t.Description, "",
			cfg.Settings.ToolNameBudget, cfg.ToolOverrides, t.InputSchema,
		)
		allowed := IsToolAllowed(ru.Def.Tools, t.Name)
		projDisabled := IsProjectToolDisabled(proj, ru.Scope, ru.Def.ID, t.Name, ov.ExposedName, ov.EffectiveName)
		items = append(items, apitypes.MCPCatalogToolItem{
			OriginalName:            t.Name,
			ExposedName:             ov.ExposedName,
			EffectiveName:           ov.EffectiveName,
			AliasSuffix:             ov.AliasSuffix,
			Description:             t.Description,
			EffectiveDescription:    ov.EffectiveDescription,
			OverrideSource:          ov.OverrideSource,
			AliasSource:             ov.AliasSource,
			DescriptionSource:       ov.DescriptionSource,
			EstimatedTokens:         ov.EstimatedTokens,
			OriginalEstimatedTokens: ov.OriginalEstimatedTokens,
			InputSchema:             t.InputSchema,
			Allowed:                 allowed && !projDisabled,
			ProjectDisabled:         projDisabled,
		})
		if allowed && !projDisabled {
			totalTokens += ov.EstimatedTokens
		}
	}
	res.Tools = items
	res.EstimatedTokens = totalTokens
	return res
}

// CatalogSnapshot 返回全部已缓存工具目录的浅拷贝映射。
func (p *UpstreamPool) CatalogSnapshot() map[string]*UpstreamCatalog {
	p.mu.RLock()
	defer p.mu.RUnlock()
	out := make(map[string]*UpstreamCatalog, len(p.catalogs))
	for k, v := range p.catalogs {
		out[k] = v
	}
	return out
}

// SetCatalog 写入/预置目录缓存（用于测试或离线恢复）。
func (p *UpstreamPool) SetCatalog(cat *UpstreamCatalog) {
	if cat == nil || cat.ServiceID == "" {
		return
	}
	p.mu.Lock()
	p.catalogs[cat.ServiceID] = cat
	p.mu.Unlock()
}

// LoadCatalogs 批量加载本地持久化目录缓存；对已缓存目录的按需 stdio 服务默认标为休眠态，重启即用且零常驻。
func (p *UpstreamPool) LoadCatalogs(cats map[string]*UpstreamCatalog, cfg *EffectiveConfig) {
	if len(cats) == 0 {
		return
	}
	p.mu.Lock()
	for sid, cat := range cats {
		if cat == nil || strings.TrimSpace(sid) == "" {
			continue
		}
		if cfg != nil {
			ru, ok := cfg.Upstreams[sid]
			if !ok {
				continue
			}
			proj := ""
			if ru.Scope != apitypes.MCPScopeGlobal {
				proj = ru.Scope
			}
			expectedFP := CatalogFingerprint(ru.Def, cfg.ProjectRootFor(proj))
			if cat.Fingerprint != "" && cat.Fingerprint != expectedFP {
				continue
			}
			if ru.Def.Enabled &&
				apitypes.NormalizeMCPTransport(ru.Def.Transport) == apitypes.MCPTransportStdio &&
				effectiveSleepPolicy(ru.Def.SleepPolicy) == apitypes.MCPSleepPolicyOnDemand {
				p.sleepingStdio[sid] = true
			}
		}
		cp := *cat
		cp.LastError = ""
		p.catalogs[sid] = &cp
	}
	p.mu.Unlock()
}

// HasFreshCatalog 判断指定服务是否已存在与当前配置指纹一致且无报错的目录缓存。
func (p *UpstreamPool) HasFreshCatalog(serviceID, expectedFP string) bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	cat := p.catalogs[serviceID]
	if cat == nil || cat.LastError != "" {
		return false
	}
	if expectedFP != "" && cat.Fingerprint != expectedFP {
		return false
	}
	return true
}

// HasInFlightForService 判断指定上游服务当前是否有正在执行的工具调用。
func (p *UpstreamPool) HasInFlightForService(serviceID string) bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	for _, inst := range p.instances {
		if inst.serviceID == serviceID && inst.inFlight.Load() > 0 {
			return true
		}
	}
	return false
}

// SleepServiceIfIdle 仅在指定服务没有任何在途调用时关闭其池实例（自动探测后释放临时子进程，避免误杀真实请求）。
func (p *UpstreamPool) SleepServiceIfIdle(serviceID string, markSleeping bool) int {
	p.mu.Lock()
	var victims []*pooledInstance
	for _, inst := range p.instances {
		if inst.serviceID == serviceID && inst.inFlight.Load() > 0 {
			p.mu.Unlock()
			return 0
		}
	}
	for k, inst := range p.instances {
		if inst.serviceID == serviceID {
			victims = append(victims, inst)
			delete(p.instances, k)
		}
	}
	if markSleeping {
		p.sleepingStdio[serviceID] = true
	}
	p.mu.Unlock()

	for _, inst := range victims {
		_ = inst.client.Close()
	}
	if len(victims) > 0 {
		p.notifyState()
	}
	return len(victims)
}

// StopSessionInstances 关闭指定会话独享（ShareScope::Session）的全部上游实例。
func (p *UpstreamPool) StopSessionInstances(sessionID string) int {
	if strings.TrimSpace(sessionID) == "" {
		return 0
	}
	p.mu.Lock()
	var victims []*pooledInstance
	for k, inst := range p.instances {
		if inst.key.ShareScope == apitypes.MCPShareScopeSession && inst.key.SessionID == sessionID {
			victims = append(victims, inst)
			delete(p.instances, k)
		}
	}
	p.mu.Unlock()

	for _, inst := range victims {
		_ = inst.client.Close()
	}
	if len(victims) > 0 {
		p.notifyState()
	}
	return len(victims)
}

// SleepServiceInstances 停止某个上游服务的全部连接池实例（stdio 会标记为 sleeping）。
func (p *UpstreamPool) SleepServiceInstances(serviceID string, markSleeping bool) int {
	p.mu.Lock()
	var victims []*pooledInstance
	for k, inst := range p.instances {
		if inst.serviceID == serviceID {
			victims = append(victims, inst)
			delete(p.instances, k)
		}
	}
	if markSleeping {
		p.sleepingStdio[serviceID] = true
	} else {
		delete(p.sleepingStdio, serviceID)
	}
	p.mu.Unlock()

	for _, inst := range victims {
		_ = inst.client.Close()
	}
	if len(victims) > 0 {
		p.notifyState()
	}
	return len(victims)
}

// SleepAllStdio 休眠所有运行中的 stdio 上游实例（includeAlwaysOn=false 时跳过 always_on）。
func (p *UpstreamPool) SleepAllStdio(cfg *EffectiveConfig, includeAlwaysOn bool) int {
	p.mu.Lock()
	var victims []*pooledInstance
	sleptServices := make(map[string]struct{})
	for k, inst := range p.instances {
		if inst.transport != apitypes.MCPTransportStdio {
			continue
		}
		if !includeAlwaysOn && cfg != nil {
			if ru, ok := cfg.Upstreams[inst.serviceID]; ok && effectiveSleepPolicy(ru.Def.SleepPolicy) == apitypes.MCPSleepPolicyAlwaysOn {
				continue
			}
		}
		victims = append(victims, inst)
		sleptServices[inst.serviceID] = struct{}{}
		delete(p.instances, k)
	}
	for sid := range sleptServices {
		p.sleepingStdio[sid] = true
	}
	p.mu.Unlock()

	for _, inst := range victims {
		_ = inst.client.Close()
	}
	if len(victims) > 0 {
		p.notifyState()
	}
	return len(sleptServices)
}

// ReapIdle 回收已断开连接与超过空闲阈值的上游实例。
func (p *UpstreamPool) ReapIdle(cfg *EffectiveConfig, totalOnlineSessions int, onlineByProject map[string]int) int {
	if cfg == nil {
		return 0
	}
	defaultIdle := time.Duration(cfg.Settings.IdleStopMinutes) * time.Minute
	now := time.Now()

	p.mu.Lock()
	var victims []*pooledInstance
	for k, inst := range p.instances {
		if inst.client.IsClosed() {
			victims = append(victims, inst)
			delete(p.instances, k)
			continue
		}
		if inst.inFlight.Load() > 0 {
			continue
		}
		ru, ok := cfg.Upstreams[inst.serviceID]
		if !ok || !ru.Def.Enabled {
			victims = append(victims, inst)
			delete(p.instances, k)
			continue
		}
		policy := effectiveSleepPolicy(ru.Def.SleepPolicy)
		if policy != apitypes.MCPSleepPolicyOnDemand {
			continue
		}
		idleSec := ru.Def.EffectiveIdleSleepSec()
		if idleSec <= 0 {
			continue
		}
		limit := time.Duration(idleSec) * time.Second
		if idleSec == apitypes.MCPDefaultIdleSleepSec {
			limit = defaultIdle
		}
		if now.Sub(inst.lastActive()) < limit {
			continue
		}

		isLocal := inst.transport == apitypes.MCPTransportStdio || (ru.Def.Managed != nil && ru.Def.Managed.Enabled)
		if isLocal {
			victims = append(victims, inst)
			delete(p.instances, k)
			if inst.transport == apitypes.MCPTransportStdio {
				p.sleepingStdio[inst.serviceID] = true
			}
			continue
		}
		// 远程无托管上游仅在无关联在线会话时回收
		switch inst.key.ShareScope {
		case apitypes.MCPShareScopeGlobal:
			if totalOnlineSessions == 0 {
				victims = append(victims, inst)
				delete(p.instances, k)
			}
		case apitypes.MCPShareScopeProject:
			if onlineByProject[inst.key.ProjectID] == 0 {
				victims = append(victims, inst)
				delete(p.instances, k)
			}
		case apitypes.MCPShareScopeSession:
			victims = append(victims, inst)
			delete(p.instances, k)
		}
	}
	p.mu.Unlock()

	for _, inst := range victims {
		_ = inst.client.Close()
	}
	if len(victims) > 0 {
		p.notifyState()
	}
	return len(victims)
}

// ReconcileConfig 清理已被删除、禁用或配置指纹漂移的实例与目录缓存。
func (p *UpstreamPool) ReconcileConfig(cfg *EffectiveConfig) {
	if cfg == nil {
		return
	}
	p.mu.Lock()
	var victims []*pooledInstance
	for k, inst := range p.instances {
		ru, ok := cfg.Upstreams[inst.serviceID]
		if !ok || !ru.Def.Enabled {
			victims = append(victims, inst)
			delete(p.instances, k)
			continue
		}
		proj := inst.key.ProjectID
		if proj == "_global" {
			proj = ""
		}
		if proj == "" && ru.Scope != apitypes.MCPScopeGlobal {
			proj = ru.Scope
		}
		fp := RuntimeFingerprint(ru.Def, cfg.ProjectRootFor(proj), cfg.EffectiveProxy.Fingerprint())
		if inst.runtimeFP != fp {
			victims = append(victims, inst)
			delete(p.instances, k)
		}
	}
	for sid, cat := range p.catalogs {
		ru, ok := cfg.Upstreams[sid]
		if !ok {
			delete(p.catalogs, sid)
			delete(p.sleepingStdio, sid)
			delete(p.lastErrors, sid)
			continue
		}
		proj := ""
		if ru.Scope != apitypes.MCPScopeGlobal {
			proj = ru.Scope
		}
		if cat.Fingerprint != "" && cat.Fingerprint != CatalogFingerprint(ru.Def, cfg.ProjectRootFor(proj)) {
			delete(p.catalogs, sid)
		}
	}
	p.mu.Unlock()

	if len(victims) == 1 {
		_ = victims[0].client.Close()
		return
	}
	if len(victims) > 1 {
		var wg sync.WaitGroup
		for _, inst := range victims {
			cur := inst
			wg.Add(1)
			go func() {
				defer wg.Done()
				_ = cur.client.Close()
			}()
		}
		wg.Wait()
	}
}

// StopAll 并行关闭所有连接池实例并终止全部 stdio 子进程树。
func (p *UpstreamPool) StopAll() {
	p.mu.Lock()
	victims := make([]*pooledInstance, 0, len(p.instances))
	for k, inst := range p.instances {
		victims = append(victims, inst)
		delete(p.instances, k)
	}
	p.mu.Unlock()

	var wg sync.WaitGroup
	for _, inst := range victims {
		cur := inst
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = cur.client.Close()
		}()
	}
	wg.Wait()
}

// BuildUpstreamRuntimes 汇总全部已配置上游的运行状态、目录词元估算、实例信息与去重进程树内存。
func (p *UpstreamPool) BuildUpstreamRuntimes(cfg *EffectiveConfig, memCache *ProcessMemoryCache) ([]apitypes.MCPUpstreamRuntime, int64) {
	if cfg == nil {
		return nil, 0
	}
	sids := make([]string, 0, len(cfg.Upstreams))
	for sid := range cfg.Upstreams {
		sids = append(sids, sid)
	}
	sort.Strings(sids)

	p.mu.RLock()
	instByService := make(map[string][]*pooledInstance)
	for _, inst := range p.instances {
		if !inst.client.IsClosed() {
			instByService[inst.serviceID] = append(instByService[inst.serviceID], inst)
		}
	}
	cats := make(map[string]*UpstreamCatalog, len(p.catalogs))
	for k, v := range p.catalogs {
		cats[k] = v
	}
	sleeping := make(map[string]bool, len(p.sleepingStdio))
	for k, v := range p.sleepingStdio {
		sleeping[k] = v
	}
	errs := make(map[string]string, len(p.lastErrors))
	for k, v := range p.lastErrors {
		errs[k] = v
	}
	p.mu.RUnlock()

	var managedPIDs map[string]int
	if p.managed != nil {
		managedPIDs = p.managed.PIDsByService()
	}

	// 单次进程表快照采样全部托管进程与 stdio 实例的去重进程树内存
	pidGroups := make(map[string][]int)
	allRootPIDs := make([]int, 0)
	for _, sid := range sids {
		var roots []int
		if pid := managedPIDs[sid]; pid > 0 {
			roots = append(roots, pid)
			allRootPIDs = append(allRootPIDs, pid)
		}
		for _, inst := range instByService[sid] {
			if pid := inst.client.PID(); pid > 0 {
				roots = append(roots, pid)
				allRootPIDs = append(allRootPIDs, pid)
				pidGroups["inst:"+inst.key.String()] = []int{pid}
			}
		}
		if len(roots) > 0 {
			pidGroups["svc:"+sid] = roots
		}
	}
	if len(allRootPIDs) > 0 {
		pidGroups["__total__"] = allRootPIDs
	}

	var sampled map[string]int64
	if memCache != nil && len(pidGroups) > 0 {
		sampled = memCache.SampleGroups(pidGroups)
	}

	out := make([]apitypes.MCPUpstreamRuntime, 0, len(sids))
	for _, sid := range sids {
		ru := cfg.Upstreams[sid]
		cat := cats[sid]
		insts := instByService[sid]
		hasCatalog := cat != nil

		var lifecycle apitypes.MCPManagedServiceStatus
		if p.managed != nil {
			lifecycle = p.managed.StatusFor(ru, hasCatalog)
		} else {
			lifecycle = apitypes.MCPManagedServiceStatus{
				State:        apitypes.MCPLifecycleStopped,
				Managed:      ru.Def.Managed != nil && ru.Def.Managed.Enabled,
				SleepPolicy:  effectiveSleepPolicy(ru.Def.SleepPolicy),
				IdleSleepSec: ru.Def.EffectiveIdleSleepSec(),
			}
		}
		// 对 stdio 服务补充实时运行/休眠态与 PID
		if ru.Def.Transport == apitypes.MCPTransportStdio && !lifecycle.Managed {
			if len(insts) > 0 {
				lifecycle.State = apitypes.MCPLifecycleRunning
				lifecycle.PID = insts[0].client.PID()
				started := insts[0].startedAt
				lastAct := insts[0].lastActive()
				lifecycle.StartedAt = &started
				lifecycle.LastActiveAt = &lastAct
			} else if sleeping[sid] {
				lifecycle.State = apitypes.MCPLifecycleSleeping
			}
		}
		svcMem := sampled["svc:"+sid]
		lifecycle.MemoryBytes = svcMem

		var proj *apitypes.MCPProject
		if ru.Scope != apitypes.MCPScopeGlobal {
			if pr, ok := cfg.Projects[ru.Scope]; ok {
				proj = &pr
			}
		}

		var toolItems []apitypes.MCPCatalogToolItem
		exposedCount := 0
		estTokens := 0
		origTokens := 0
		var fetchedAt *time.Time
		instructions := ""
		if cat != nil {
			t := cat.FetchedAt
			fetchedAt = &t
			instructions = cat.Instructions
			toolItems = make([]apitypes.MCPCatalogToolItem, 0, len(cat.Tools))
			for _, ct := range cat.Tools {
				ov := ResolveToolOverride(
					ru.ServiceID, ru.Scope, ru.Def.ID,
					ct.Name, ct.Description, "",
					cfg.Settings.ToolNameBudget, cfg.ToolOverrides, ct.InputSchema,
				)
				allowed := IsToolAllowed(ru.Def.Tools, ct.Name)
				projDis := IsProjectToolDisabled(proj, ru.Scope, ru.Def.ID, ct.Name, ov.ExposedName, ov.EffectiveName)
				effectiveAllowed := allowed && !projDis
				toolItems = append(toolItems, apitypes.MCPCatalogToolItem{
					OriginalName:            ct.Name,
					ExposedName:             ov.ExposedName,
					EffectiveName:           ov.EffectiveName,
					AliasSuffix:             ov.AliasSuffix,
					Description:             ct.Description,
					EffectiveDescription:    ov.EffectiveDescription,
					OverrideSource:          ov.OverrideSource,
					AliasSource:             ov.AliasSource,
					DescriptionSource:       ov.DescriptionSource,
					EstimatedTokens:         ov.EstimatedTokens,
					OriginalEstimatedTokens: ov.OriginalEstimatedTokens,
					InputSchema:             ct.InputSchema,
					Allowed:                 effectiveAllowed,
					ProjectDisabled:         projDis,
				})
				if effectiveAllowed {
					exposedCount++
					estTokens += ov.EstimatedTokens
					origTokens += ov.OriginalEstimatedTokens
				}
			}
		}

		instInfos := make([]apitypes.MCPUpstreamInstanceInfo, 0, len(insts))
		for _, inst := range insts {
			st := inst.startedAt
			la := inst.lastActive()
			instInfos = append(instInfos, apitypes.MCPUpstreamInstanceInfo{
				Key:           inst.key.String(),
				ShareScope:    inst.key.ShareScope,
				ProjectID:     inst.key.ProjectID,
				SessionID:     inst.key.SessionID,
				Transport:     inst.transport,
				PID:           inst.client.PID(),
				MemoryBytes:   sampled["inst:"+inst.key.String()],
				InFlightCalls: int(inst.inFlight.Load()),
				StartedAt:     &st,
				LastActiveAt:  &la,
			})
		}

		lastErr := errs[sid]
		if lastErr == "" && lifecycle.LastError != "" {
			lastErr = lifecycle.LastError
		}

		status := computeUpstreamStatus(ru, lifecycle, len(insts), hasCatalog, lastErr)
		out = append(out, apitypes.MCPUpstreamRuntime{
			ServiceID:               sid,
			Scope:                   ru.Scope,
			UpstreamID:              ru.Def.ID,
			Title:                   ru.Def.Title,
			Transport:               apitypes.NormalizeMCPTransport(ru.Def.Transport),
			ShareScope:              ru.Def.EffectiveShareScope(),
			Enabled:                 ru.Def.Enabled,
			Managed:                 ru.Def.Managed != nil && ru.Def.Managed.Enabled,
			LocalOnly:               ru.LocalOnly,
			Status:                  status,
			Health:                  apitypes.MCPUpstreamHealthForStatus(status),
			Lifecycle:               lifecycle,
			ExposedTools:            exposedCount,
			TotalTools:              len(toolItems),
			EstimatedTokens:         estTokens,
			OriginalEstimatedTokens: origTokens,
			RunningInstances:        len(insts),
			MemoryBytes:             svcMem,
			CatalogFetchedAt:        fetchedAt,
			Instructions:            instructions,
			LastError:               lastErr,
			Instances:               instInfos,
			Tools:                   toolItems,
		})
	}
	return out, sampled["__total__"]
}

func computeUpstreamStatus(ru ResolvedUpstream, lc apitypes.MCPManagedServiceStatus, runningInsts int, hasCatalog bool, lastErr string) string {
	if !ru.Def.Enabled {
		return apitypes.MCPUpstreamStatusDisabled
	}
	switch lc.State {
	case apitypes.MCPLifecycleStarting:
		return apitypes.MCPUpstreamStatusStarting
	case apitypes.MCPLifecycleStopping:
		return apitypes.MCPUpstreamStatusStopping
	case apitypes.MCPLifecycleFailed:
		return apitypes.MCPUpstreamStatusFailed
	case apitypes.MCPLifecycleSleeping:
		if runningInsts == 0 {
			return apitypes.MCPUpstreamStatusSleeping
		}
	case apitypes.MCPLifecycleRunning:
		return apitypes.MCPUpstreamStatusRunning
	}
	if runningInsts > 0 {
		return apitypes.MCPUpstreamStatusRunning
	}
	if lastErr != "" {
		return apitypes.MCPUpstreamStatusFailed
	}
	if hasCatalog {
		return apitypes.MCPUpstreamStatusReady
	}
	return apitypes.MCPUpstreamStatusUnprobed
}

func (p *UpstreamPool) evictInstance(keyStr string, inst *pooledInstance) {
	p.mu.Lock()
	if cur := p.instances[keyStr]; cur == inst {
		delete(p.instances, keyStr)
	}
	p.mu.Unlock()
	_ = inst.client.Close()
}

func (p *UpstreamPool) recordError(serviceID string, err error) {
	if err == nil {
		return
	}
	redacted := p.redactError(err.Error())
	p.mu.Lock()
	p.lastErrors[serviceID] = redacted
	p.mu.Unlock()
	if p.logs != nil {
		p.logs.Push(serviceID, "stderr", err.Error())
	}
	p.notifyState()
}

func (p *UpstreamPool) notifyState() {
	if p.onStateEvent != nil {
		p.onStateEvent()
	}
}
