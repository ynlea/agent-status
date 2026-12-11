package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/ThinkInAIXYZ/go-mcp/transport"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

var (
	// ErrPortConflict 表示本地回环端口已被其他进程占用（调用方可降级为 port_conflict 而非崩溃退出）。
	ErrPortConflict = errors.New("mcp gateway listen port conflict")
	// ErrGatewayDisabled 表示当前设备配置已关闭本地 MCP 网关。
	ErrGatewayDisabled = errors.New("mcp gateway disabled")
)

// GatewayOptions 配置嵌入监测端运行的原生 MCP 网关引擎。
type GatewayOptions struct {
	MachineID           string
	MachineName         string
	Platform            string
	DataDir             string
	CallStorePath       string
	CatalogCachePath    string
	FallbackTokenPath   string
	CallStoreCapacity   int
	DisableAutoProbe    bool
	ReconcileDebounce   time.Duration
	MaintenanceInterval time.Duration
	InitialEnvelope     *apitypes.MCPConfigSyncEnvelope
	OnStateChanged       func(summary apitypes.MCPMachineSummary)
	OnCallRecorded       func(summary apitypes.MCPCallSummary)
	OnLiveCallEvent      func(ev apitypes.MCPLiveCallEvent)
	AgentSessionProvider func() []AgentSessionCandidate
	PeerPIDResolver      func(remoteAddr, localAddr string) (int, []int)
	PeerPIDAlive         func(pid int) bool
	PeerCwdResolver      func(pid int) string
	Logger               func(format string, args ...any)
}

// ToolTestRequest 承载单工具试跑或路由干跑参数。
type ToolTestRequest struct {
	ServiceID  string          `json:"service_id,omitempty"`
	Scope      string          `json:"scope,omitempty"`
	UpstreamID string          `json:"upstream_id,omitempty"`
	ToolName   string          `json:"tool_name"`
	Arguments  json.RawMessage `json:"arguments,omitempty"`
	ProjectID  string          `json:"project_id,omitempty"`
	ClientKind string          `json:"client_kind,omitempty"`
	DryRun     bool            `json:"dry_run,omitempty"`
	Timeout    time.Duration   `json:"-"`
}

// Gateway 是内嵌在监测端进程中的多设备原生 MCP 网关外观与生命周期协调器。
type Gateway struct {
	opts GatewayOptions

	cfgMu          sync.RWMutex
	cfg            *EffectiveConfig
	fallbackTokens []apitypes.MCPEntryToken
	red            *Redactor

	stateMu      sync.RWMutex
	state        string
	lastError    string
	boundAddr    string
	httpServer   *http.Server
	srvTransport transport.ServerTransport
	started      bool

	draining      atomic.Bool
	drainMu       sync.Mutex
	inFlightCalls atomic.Int32
	inFlightWG    sync.WaitGroup

	liveCallsMu sync.RWMutex
	liveCalls   map[string]apitypes.MCPLiveCallEvent

	stopMaintOnce sync.Once
	stopMaintCh   chan struct{}
	maintWG       sync.WaitGroup

	logs             *ServiceLogStore
	memCache         *ProcessMemoryCache
	peerPIDs         *peerPIDCache
	managed          *ManagedRuntime
	pool             *UpstreamPool
	sessions         *SessionStore
	calls            *LocalCallStore
	prober           *probeScheduler
	catalogCachePath string
	catalogSaveMu    sync.Mutex
}

// NewGateway 初始化嵌入式 MCP 网关（不立即绑定端口，需调用 Start）。
func NewGateway(opts GatewayOptions) *Gateway {
	if opts.MaintenanceInterval <= 0 {
		opts.MaintenanceInterval = 5 * time.Second
	}
	if opts.ReconcileDebounce <= 0 {
		opts.ReconcileDebounce = defaultReconcileDebounce
	}
	callPath := strings.TrimSpace(opts.CallStorePath)
	if callPath == "" && strings.TrimSpace(opts.DataDir) != "" {
		callPath = filepath.Join(opts.DataDir, "mcp-calls.jsonl")
	}
	fallbackPath := strings.TrimSpace(opts.FallbackTokenPath)
	if fallbackPath == "" && strings.TrimSpace(opts.DataDir) != "" {
		fallbackPath = filepath.Join(opts.DataDir, "mcp-local-fallback.json")
	}
	catalogPath := strings.TrimSpace(opts.CatalogCachePath)
	if catalogPath == "" && strings.TrimSpace(opts.DataDir) != "" {
		catalogPath = filepath.Join(opts.DataDir, "catalog-cache.json")
	}

	g := &Gateway{
		opts:             opts,
		state:            apitypes.MCPGatewayStateDisabled,
		stopMaintCh:      make(chan struct{}),
		memCache:         NewProcessMemoryCache(),
		peerPIDs:         newPeerPIDCache(opts.PeerPIDResolver),
		catalogCachePath: catalogPath,
		liveCalls:        make(map[string]apitypes.MCPLiveCallEvent),
	}

	if tok, err := LoadOrCreateFallbackToken(fallbackPath); err == nil {
		g.fallbackTokens = []apitypes.MCPEntryToken{tok}
	}

	initialCfg := ResolveEffectiveConfig(opts.InitialEnvelope, g.fallbackTokens)
	g.cfg = initialCfg
	g.red = NewRedactor(initialCfg.KnownSecrets)

	g.logs = NewServiceLogStore(g.red)
	g.calls = NewLocalCallStore(callPath, opts.CallStoreCapacity, func(sum apitypes.MCPCallSummary) {
		if g.opts.OnCallRecorded != nil {
			g.opts.OnCallRecorded(sum)
		}
	})
	g.managed = NewManagedRuntime(opts.DataDir, g.logs, g.EffectiveConfig, g.emitStateChange)
	g.managed.SetRedactorGetter(g.redactor)
	g.pool = NewUpstreamPool(
		opts.DataDir,
		g.managed,
		g.logs,
		func(serviceID string) {
			g.onUpstreamCatalogChanged(serviceID)
		},
		g.emitStateChange,
	)
	g.pool.SetRedactorGetter(g.redactor)
	if cachedCats, err := loadCatalogCache(catalogPath); err == nil && len(cachedCats) > 0 {
		g.pool.LoadCatalogs(cachedCats, initialCfg)
	}
	g.prober = newProbeScheduler(g)
	g.sessions = NewSessionStore(
		opts.ReconcileDebounce,
		g.EffectiveConfig,
		g.pool.CatalogSnapshot,
		g.calls.RecentToolCallCounts,
		func(sessionID string) {
			g.pool.StopSessionInstances(sessionID)
		},
		g.emitStateChange,
	)

	return g
}

func (g *Gateway) logf(format string, args ...any) {
	if g.opts.Logger != nil {
		g.opts.Logger(format, args...)
	}
}

// resolvePeerCwd 解析客户端进程工作目录；若测试注入了自定义 PeerPIDResolver 且未注入 PeerCwdResolver，则不误读宿主机 /proc。
func (g *Gateway) resolvePeerCwd(pid int) string {
	if g == nil || pid <= 1 {
		return ""
	}
	if g.opts.PeerCwdResolver != nil {
		return strings.TrimSpace(g.opts.PeerCwdResolver(pid))
	}
	if g.opts.PeerPIDResolver != nil {
		return ""
	}
	return readProcessCwd(pid)
}

func (g *Gateway) redactor() *Redactor {
	g.cfgMu.RLock()
	r := g.red
	g.cfgMu.RUnlock()
	if r == nil {
		return NewRedactor(nil)
	}
	return r
}

// EffectiveConfig 返回当前不可变生效配置快照。
func (g *Gateway) EffectiveConfig() *EffectiveConfig {
	g.cfgMu.RLock()
	defer g.cfgMu.RUnlock()
	return g.cfg
}

// DefaultEntryToken 返回优先用于本机客户端一键接入的入口令牌。
func (g *Gateway) DefaultEntryToken() (apitypes.MCPEntryToken, bool) {
	cfg := g.EffectiveConfig()
	if cfg == nil || len(cfg.EntryTokens) == 0 {
		return apitypes.MCPEntryToken{}, false
	}
	for _, ct := range cfg.EntryTokens {
		if ct.Meta.IsDefault {
			m := ct.Meta
			m.Token = ct.Raw
			return m, true
		}
	}
	m := cfg.EntryTokens[0].Meta
	m.Token = cfg.EntryTokens[0].Raw
	return m, true
}

// EntryTokens 返回当前对本机生效的所有入口令牌（含明文 Token，供本地客户端接入层使用）。
func (g *Gateway) EntryTokens() []apitypes.MCPEntryToken {
	cfg := g.EffectiveConfig()
	if cfg == nil {
		return nil
	}
	out := make([]apitypes.MCPEntryToken, 0, len(cfg.EntryTokens))
	for _, ct := range cfg.EntryTokens {
		m := ct.Meta
		m.Token = ct.Raw
		out = append(out, m)
	}
	return out
}

// ListenAddr 返回当前实际监听地址（如 127.0.0.1:18790）。
func (g *Gateway) ListenAddr() string {
	g.stateMu.RLock()
	bound := g.boundAddr
	g.stateMu.RUnlock()
	if bound != "" {
		return bound
	}
	if cfg := g.EffectiveConfig(); cfg != nil {
		return cfg.ListenAddr
	}
	return formatListenAddr(apitypes.MCPDefaultListenHost, apitypes.MCPDefaultListenPort)
}

// EndpointURL 返回本地 Streamable HTTP 网关完整接入地址。
func (g *Gateway) EndpointURL() string {
	return fmt.Sprintf("http://%s/mcp", g.ListenAddr())
}

// Start 启动本地回环 HTTP 网关与 5s 后台维护协程；端口冲突时记录 port_conflict 状态并返回包装的 ErrPortConflict。
func (g *Gateway) Start(ctx context.Context) error {
	g.stateMu.Lock()
	if g.started {
		g.stateMu.Unlock()
		return nil
	}
	g.started = true
	g.stateMu.Unlock()

	g.maintWG.Add(1)
	go g.maintenanceLoop()

	cfg := g.EffectiveConfig()
	if !cfg.Enabled {
		g.setState(apitypes.MCPGatewayStateDisabled, "")
		return nil
	}
	err := g.bindAndServe(cfg.ListenAddr)
	if err == nil {
		g.managed.StartAlwaysOn(cfg)
		g.prober.Schedule(cfg)
	}
	return err
}

func (g *Gateway) bindAndServe(addr string) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		if isAddrInUseErr(err) {
			wrapped := fmt.Errorf("%w (%s): %v", ErrPortConflict, addr, err)
			g.setState(apitypes.MCPGatewayStatePortConflict, wrapped.Error())
			g.logf("mcp gateway port conflict on %s: %v", addr, err)
			return wrapped
		}
		g.setState(apitypes.MCPGatewayStateError, err.Error())
		return err
	}

	handler, srvTr, err := g.newHTTPHandler()
	if err != nil {
		_ = ln.Close()
		g.setState(apitypes.MCPGatewayStateError, err.Error())
		return err
	}

	srv := &http.Server{
		Addr:              ln.Addr().String(),
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	g.stateMu.Lock()
	g.httpServer = srv
	g.srvTransport = srvTr
	g.boundAddr = ln.Addr().String()
	g.state = apitypes.MCPGatewayStateRunning
	g.lastError = ""
	g.stateMu.Unlock()

	go func() {
		if serveErr := srv.Serve(ln); serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			g.logf("mcp gateway http server error: %v", serveErr)
			g.setState(apitypes.MCPGatewayStateError, serveErr.Error())
		}
	}()

	g.emitStateChange()
	return nil
}

func (g *Gateway) stopHTTPServer(ctx context.Context) {
	g.stateMu.Lock()
	srv := g.httpServer
	g.httpServer = nil
	g.srvTransport = nil
	g.boundAddr = ""
	g.stateMu.Unlock()

	if srv != nil {
		shutCtx := ctx
		if shutCtx == nil {
			var cancel context.CancelFunc
			shutCtx, cancel = context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
		}
		_ = srv.Shutdown(shutCtx)
	}
}

// BeginDrain 是 DrainAndStop 的兼容别名（对应架构契约 3.2 self_update 排空协议）。
func (g *Gateway) BeginDrain(ctx context.Context, timeout time.Duration) error {
	if timeout <= 0 {
		if cfg := g.EffectiveConfig(); cfg != nil && cfg.Settings.DrainTimeoutSec > 0 {
			timeout = time.Duration(cfg.Settings.DrainTimeoutSec) * time.Second
		} else {
			timeout = time.Duration(apitypes.MCPDefaultDrainTimeoutSec) * time.Second
		}
	}
	drainCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	return g.DrainAndStop(drainCtx)
}

// beginInFlightCall 在排空互斥锁下原子登记一次在途工具调用，避免与 DrainAndStop 的 WaitGroup.Wait 产生数据竞态。
func (g *Gateway) beginInFlightCall() bool {
	g.drainMu.Lock()
	defer g.drainMu.Unlock()
	if g.draining.Load() {
		return false
	}
	g.inFlightCalls.Add(1)
	g.inFlightWG.Add(1)
	return true
}

func (g *Gateway) endInFlightCall() {
	g.inFlightCalls.Add(-1)
	g.inFlightWG.Done()
}

// trackLiveCallStart 登记正在执行的工具调用并实时回调（仅在有订阅者时由上层转发）。
func (g *Gateway) trackLiveCallStart(ev apitypes.MCPLiveCallEvent) {
	ev.Phase = apitypes.MCPLiveCallPhaseStarted
	if ev.StartedAt.IsZero() {
		ev.StartedAt = time.Now().UTC()
	}
	if ev.At.IsZero() {
		ev.At = ev.StartedAt
	}
	if ev.CallID != "" {
		g.liveCallsMu.Lock()
		if g.liveCalls == nil {
			g.liveCalls = make(map[string]apitypes.MCPLiveCallEvent)
		}
		g.liveCalls[ev.CallID] = ev
		g.liveCallsMu.Unlock()
	}
	if g.opts.OnLiveCallEvent != nil {
		g.opts.OnLiveCallEvent(ev)
	}
}

// trackLiveCallFinish 移除已结束的在途调用并推送完成事件。
func (g *Gateway) trackLiveCallFinish(ev apitypes.MCPLiveCallEvent) {
	ev.Phase = apitypes.MCPLiveCallPhaseFinished
	if ev.At.IsZero() {
		ev.At = time.Now().UTC()
	}
	if ev.CallID != "" {
		g.liveCallsMu.Lock()
		delete(g.liveCalls, ev.CallID)
		g.liveCallsMu.Unlock()
	}
	if g.opts.OnLiveCallEvent != nil {
		g.opts.OnLiveCallEvent(ev)
	}
}

// ActiveLiveCalls 返回当前所有正在执行中的工具调用快照（按开始时间倒序）。
func (g *Gateway) ActiveLiveCalls() []apitypes.MCPLiveCallEvent {
	g.liveCallsMu.RLock()
	out := make([]apitypes.MCPLiveCallEvent, 0, len(g.liveCalls))
	for _, ev := range g.liveCalls {
		out = append(out, ev)
	}
	g.liveCallsMu.RUnlock()
	sort.Slice(out, func(i, j int) bool {
		return out[i].StartedAt.After(out[j].StartedAt)
	})
	return out
}

// DrainAndStop 进入 draining 状态拒绝新调用，等待在途调用完成（直至 ctx 超时），随后关闭 HTTP、会话及所有子进程树。
func (g *Gateway) DrainAndStop(ctx context.Context) error {
	g.drainMu.Lock()
	g.draining.Store(true)
	g.drainMu.Unlock()
	g.setState(apitypes.MCPGatewayStateDraining, "")

	if ctx == nil {
		timeout := time.Duration(apitypes.MCPDefaultDrainTimeoutSec) * time.Second
		if cfg := g.EffectiveConfig(); cfg != nil && cfg.Settings.DrainTimeoutSec > 0 {
			timeout = time.Duration(cfg.Settings.DrainTimeoutSec) * time.Second
		}
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.Background(), timeout)
		defer cancel()
	}

	// 等待在途工具调用自然排空
	drainDone := make(chan struct{})
	go func() {
		g.inFlightWG.Wait()
		close(drainDone)
	}()

	var drainErr error
	select {
	case <-drainDone:
	case <-ctx.Done():
		drainErr = ctx.Err()
	}

	// 停止后台自动探测与维护循环、关闭 HTTP、清理全部会话与子进程树
	g.prober.Close()
	g.stopMaintOnce.Do(func() { close(g.stopMaintCh) })
	g.maintWG.Wait()

	shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	g.stopHTTPServer(shutCtx)

	g.sessions.CloseAllSessions()
	g.pool.StopAll()
	g.managed.StopAll()

	g.setState(apitypes.MCPGatewayStateDisabled, "")
	return drainErr
}

// ApplySyncEnvelope 应用中心下发的版本化配置同步包并热更新网关、连接池、托管进程与前缀缓存。
func (g *Gateway) ApplySyncEnvelope(env *apitypes.MCPConfigSyncEnvelope) error {
	nextCfg := ResolveEffectiveConfig(env, g.fallbackTokens)
	nextRed := NewRedactor(nextCfg.KnownSecrets)

	g.cfgMu.Lock()
	prevCfg := g.cfg
	g.cfg = nextCfg
	g.red = nextRed
	g.cfgMu.Unlock()

	g.logs.SetRedactor(nextRed)

	// 协调 HTTP 监听开关与端口变更
	g.stateMu.RLock()
	started := g.started
	hasServer := g.httpServer != nil
	g.stateMu.RUnlock()

	var bindErr error
	if started && !g.draining.Load() {
		if !nextCfg.Enabled {
			if hasServer {
				g.stopHTTPServer(context.Background())
				g.sessions.CloseAllSessions()
			}
			g.setState(apitypes.MCPGatewayStateDisabled, "")
		} else {
			needRebind := !hasServer || (prevCfg != nil && prevCfg.ListenAddr != nextCfg.ListenAddr)
			if needRebind {
				if hasServer {
					g.stopHTTPServer(context.Background())
				}
				bindErr = g.bindAndServe(nextCfg.ListenAddr)
			}
		}
	}

	// 协调连接池与托管进程配置漂移
	g.pool.ReconcileConfig(nextCfg)
	g.managed.ReconcileConfig(nextCfg)
	g.persistCatalogCache()
	if started && nextCfg.Enabled && !g.draining.Load() {
		g.managed.StartAlwaysOn(nextCfg)
		g.prober.Schedule(nextCfg)
	}

	// 前缀缓存状态机：freeze_session_tools 从 true -> false 时立即取消防抖并刷新，否则走尾部防抖
	if prevCfg != nil && prevCfg.Settings.FreezeSessionTools && !nextCfg.Settings.FreezeSessionTools {
		g.sessions.OnFreezeModeDisabled()
	} else {
		g.sessions.ScheduleReconcile()
	}

	g.emitStateChange()
	return bindErr
}

func (g *Gateway) onUpstreamCatalogChanged(_ string) {
	g.persistCatalogCache()
	g.sessions.ScheduleReconcile()
	g.emitStateChange()
}

func (g *Gateway) persistCatalogCache() {
	if strings.TrimSpace(g.catalogCachePath) == "" || g.pool == nil {
		return
	}
	g.catalogSaveMu.Lock()
	defer g.catalogSaveMu.Unlock()
	if err := saveCatalogCache(g.catalogCachePath, g.pool.CatalogSnapshot()); err != nil {
		g.logf("persist mcp catalog cache failed: %v", err)
	}
}

// WaitProbes 等待指定服务（为空则等待全部）的后台自动目录探测完成或 ctx 超时。
func (g *Gateway) WaitProbes(ctx context.Context, serviceIDs []string) {
	if g == nil || g.prober == nil {
		return
	}
	g.prober.Wait(ctx, serviceIDs)
}

func (g *Gateway) maintenanceLoop() {
	defer g.maintWG.Done()
	ticker := time.NewTicker(g.opts.MaintenanceInterval)
	defer ticker.Stop()

	for {
		select {
		case <-g.stopMaintCh:
			return
		case <-ticker.C:
			cfg := g.EffectiveConfig()
			g.sessions.ReapExpired(cfg, g.opts.PeerPIDAlive)
			activeSessions, _, byProject := g.sessions.SnapshotActiveSessions()
			g.pool.ReapIdle(cfg, len(activeSessions), byProject)
			g.managed.ReapIdle(cfg)
		}
	}
}

func (g *Gateway) setState(state, lastErr string) {
	g.stateMu.Lock()
	g.state = state
	g.lastError = lastErr
	g.stateMu.Unlock()
	g.emitStateChange()
}

func (g *Gateway) emitStateChange() {
	if g.opts.OnStateChanged != nil {
		if sum := g.MachineSummary(); sum != nil {
			g.opts.OnStateChanged(*sum)
		}
	}
}

// ---- 状态摘要与完整运行态上报 ----

// Summary 是 MachineSummary 的便捷别名（契约 3.2）。
func (g *Gateway) Summary() *apitypes.MCPMachineSummary {
	return g.MachineSummary()
}

// MachineSummary 构建挂载在心跳与机器列表上的轻量网关摘要。
func (g *Gateway) MachineSummary() *apitypes.MCPMachineSummary {
	cfg := g.EffectiveConfig()
	upstreams, totalMem := g.pool.BuildUpstreamRuntimes(cfg, g.memCache)
	sessions, pendingSync, _ := g.sessions.SnapshotActiveSessions()
	return g.buildMachineSummary(cfg, upstreams, totalMem, len(sessions), pendingSync)
}

func (g *Gateway) buildMachineSummary(
	cfg *EffectiveConfig,
	upstreams []apitypes.MCPUpstreamRuntime,
	totalMem int64,
	activeSessions int,
	pendingSync int,
) *apitypes.MCPMachineSummary {
	g.stateMu.RLock()
	state := g.state
	lastErr := g.lastError
	g.stateMu.RUnlock()

	runningUp, sleepingUp, failedUp := 0, 0, 0
	totalTools, exposedTools, estTokens := 0, 0, 0
	for _, u := range upstreams {
		switch u.Status {
		case apitypes.MCPUpstreamStatusRunning:
			runningUp++
		case apitypes.MCPUpstreamStatusSleeping:
			sleepingUp++
		case apitypes.MCPUpstreamStatusFailed, apitypes.MCPUpstreamStatusExited:
			failedUp++
		}
		totalTools += u.TotalTools
		exposedTools += u.ExposedTools
		estTokens += u.EstimatedTokens
	}

	var ver int64
	var hash, serverKey string
	var enabled bool
	if cfg != nil {
		ver = cfg.Version
		hash = cfg.ConfigHash
		serverKey = cfg.ServerKey
		enabled = cfg.Enabled
	}

	return &apitypes.MCPMachineSummary{
		Enabled:             enabled,
		State:               state,
		ListenAddr:          g.ListenAddr(),
		EndpointURL:         g.EndpointURL(),
		ServerKey:           serverKey,
		ConfigVersion:       ver,
		ConfigHash:          hash,
		PendingSyncSessions: pendingSync,
		ActiveSessions:      activeSessions,
		InFlightCalls:       int(g.inFlightCalls.Load()),
		UpstreamCount:       len(upstreams),
		RunningUpstreams:    runningUp,
		SleepingUpstreams:   sleepingUp,
		FailedUpstreams:     failedUp,
		TotalTools:          totalTools,
		ExposedTools:        exposedTools,
		EstimatedTokens:     estTokens,
		TotalMemoryBytes:    totalMem,
		LastError:           lastErr,
		UpdatedAt:           time.Now().UTC(),
	}
}

// BuildReport 组装上报给中心服务端 POST /api/v1/mcp/report 的完整运行态与待确认调用摘要。
func (g *Gateway) BuildReport() apitypes.MCPGatewayReportRequest {
	cfg := g.EffectiveConfig()
	g.refreshAllSessionLinks(cfg)
	upstreams, totalMem := g.pool.BuildUpstreamRuntimes(cfg, g.memCache)
	sessions, pendingSync, _ := g.sessions.SnapshotActiveSessions()
	summary := g.buildMachineSummary(cfg, upstreams, totalMem, len(sessions), pendingSync)
	pendingCalls := g.calls.PeekPendingSummaries(200)

	return apitypes.MCPGatewayReportRequest{
		MachineID:      g.opts.MachineID,
		MachineName:    g.opts.MachineName,
		Platform:       g.opts.Platform,
		ReportedAt:     time.Now().UTC(),
		Summary:        *summary,
		Upstreams:      upstreams,
		ActiveSessions: sessions,
		Calls:          pendingCalls,
	}
}

func (g *Gateway) agentSessionCandidates() []AgentSessionCandidate {
	if g == nil || g.opts.AgentSessionProvider == nil {
		return nil
	}
	return g.opts.AgentSessionProvider()
}

func (g *Gateway) resolveAgentSessionLink(req SessionLinkRequest) SessionLinkResult {
	if strings.TrimSpace(req.ExplicitSessionID) == "" && g.opts.AgentSessionProvider == nil {
		return SessionLinkResult{}
	}
	return MatchAgentSession(req, g.agentSessionCandidates())
}

func (g *Gateway) refreshAllSessionLinks(cfg *EffectiveConfig) bool {
	if g == nil || g.sessions == nil || g.opts.AgentSessionProvider == nil {
		return false
	}
	return g.sessions.RefreshSessionLinks(cfg, g.agentSessionCandidates())
}

// SyncAgentSessionLinks 主动清理已退出进程的残留连接并刷新会话归属；若有变化则触发状态上报。
func (g *Gateway) SyncAgentSessionLinks() bool {
	if g == nil || g.sessions == nil {
		return false
	}
	cfg := g.EffectiveConfig()
	reaped := g.sessions.ReapExpired(cfg, g.opts.PeerPIDAlive)
	linkedChanged := g.refreshAllSessionLinks(cfg)
	if len(reaped) > 0 || linkedChanged {
		g.emitStateChange()
		return true
	}
	return false
}

// AckReportedCalls 确认前 count 条调用摘要已被中心服务端接收，将其移出待发送队列。
func (g *Gateway) AckReportedCalls(count int) {
	g.calls.AckPendingSummaries(count)
}

func (g *Gateway) ActiveSessionCount() int {
	return g.sessions.ActiveCount()
}

func (g *Gateway) InFlightCalls() int {
	return int(g.inFlightCalls.Load())
}

// ---- 控制与观测 API（供远程 mcp_* 命令与本地 CLI 直接调用） ----

// TestUpstream 连接指定上游服务并刷新工具目录缓存与词元估算。
func (g *Gateway) TestUpstream(ctx context.Context, serviceID string, timeout time.Duration) apitypes.MCPUpstreamTestResult {
	return g.pool.TestUpstream(ctx, g.EffectiveConfig(), serviceID, timeout)
}

// TestTool 执行单工具试跑或路由/策略干跑（dry_run=true 时仅验证路由与权限，不触发上游调用）。
func (g *Gateway) TestTool(ctx context.Context, req ToolTestRequest) apitypes.MCPToolTestResult {
	start := time.Now()
	cfg := g.EffectiveConfig()
	res := apitypes.MCPToolTestResult{
		DryRun: req.DryRun,
	}

	serviceID := strings.TrimSpace(req.ServiceID)
	if serviceID == "" && strings.TrimSpace(req.UpstreamID) != "" {
		serviceID = apitypes.MCPServiceID(req.Scope, req.UpstreamID)
	}

	visID := NormalizeVisibilityAgentID(req.ClientKind)
	argsMap := map[string]any{}
	if len(bytes.TrimSpace(req.Arguments)) > 0 && string(bytes.TrimSpace(req.Arguments)) != "null" {
		if err := json.Unmarshal(req.Arguments, &argsMap); err != nil {
			res.Error = fmt.Sprintf("invalid arguments json: %v", err)
			res.DurationMs = time.Since(start).Milliseconds()
			return res
		}
	}
	redReq, _, reqTrunc := g.redactor().PreparePayloadForStorage(argsMap)
	res.RedactedRequest = redReq
	res.Truncated = reqTrunc

	ru, ok := cfg.Upstreams[serviceID]
	if !ok {
		// 若未传 service_id，尝试按会话视图解析暴露工具名
		autoMode := strings.TrimSpace(req.ProjectID) == ""
		view := BuildSessionView(cfg, g.pool.CatalogSnapshot(), g.calls.RecentToolCallCounts(), autoMode, strings.TrimSpace(req.ProjectID), visID, nil)
		tgt, errMsg, found := ResolveToolInMapping(view, nil, req.ToolName)
		if !found {
			if errMsg == "" {
				errMsg = fmt.Sprintf("upstream/tool not found: service_id=%q tool=%q", serviceID, req.ToolName)
			}
			res.Error = errMsg
			res.DurationMs = time.Since(start).Milliseconds()
			return res
		}
		serviceID = tgt.ServiceID
		ru = cfg.Upstreams[serviceID]
		req.ToolName = tgt.OriginalName
	}

	res.ServiceID = ru.ServiceID
	res.ResolvedUpstream = ru.Def.ID
	origTool := resolveServiceOriginalToolName(cfg, g.pool.CatalogSnapshot()[ru.ServiceID], ru, req.ToolName, visID)

	ov := ResolveToolOverride(
		ru.ServiceID, ru.Scope, ru.Def.ID,
		origTool, "", visID,
		cfg.Settings.ToolNameBudget, cfg.ToolOverrides, nil,
	)
	res.ResolvedTool = origTool
	res.EffectiveName = ov.EffectiveName

	projID := strings.TrimSpace(req.ProjectID)
	if projID == "" && ru.Scope != apitypes.MCPScopeGlobal {
		projID = ru.Scope
	}
	target := ToolRouteTarget{
		ServiceID:       ru.ServiceID,
		Scope:           ru.Scope,
		UpstreamID:      ru.Def.ID,
		OriginalName:    origTool,
		ExposedName:     ov.EffectiveName,
		OrigExposedName: ov.ExposedName,
	}
	if err := ValidateToolTargetLive(cfg, target, visID, projID, true); err != nil {
		res.Error = g.redactor().TruncateError1KB(err.Error())
		res.DurationMs = time.Since(start).Milliseconds()
		return res
	}

	if req.DryRun {
		res.OK = true
		res.DurationMs = time.Since(start).Milliseconds()
		return res
	}

	callCtx := ctx
	var cancel context.CancelFunc
	if req.Timeout > 0 {
		callCtx, cancel = context.WithTimeout(ctx, req.Timeout)
		defer cancel()
	}
	rawRes, rawRespBytes, err := g.pool.CallTool(
		callCtx, cfg, ru,
		projID, "_test", visID,
		origTool, argsMap,
		req.Timeout, nil,
	)
	res.DurationMs = time.Since(start).Milliseconds()
	if err != nil {
		res.Error = g.redactor().TruncateError1KB(err.Error())
		return res
	}

	red := g.redactor()
	redResp, _, respTrunc := red.PreparePayloadForStorage(rawRespBytes)
	res.RedactedResponse = redResp
	res.Truncated = res.Truncated || respTrunc
	res.IsError = rawRes.IsError
	res.OK = !rawRes.IsError
	if len(bytes.TrimSpace(rawRes.StructuredContent)) > 0 {
		redSC, scTrunc := red.RedactStructuredJSON(rawRes.StructuredContent, MaxCallPayloadBytes)
		res.StructuredContent = redSC
		res.Truncated = res.Truncated || scTrunc
	}
	contentBlocks, contentTrunc := convertRawContentBlocks(rawRes.Content, red)
	res.Content = contentBlocks
	res.Truncated = res.Truncated || contentTrunc
	if rawRes.IsError {
		res.Error = red.TruncateError1KB(extractFirstTextContent(rawRes.Content))
	}
	return res
}

// ReplayCall 从本地调用记录中读取历史请求并在当前设备重放执行（支持覆盖 arguments）。
func (g *Gateway) ReplayCall(ctx context.Context, callID string, overrideArgs json.RawMessage, timeout time.Duration) apitypes.MCPToolTestResult {
	detail, ok := g.calls.Get(callID)
	if !ok {
		return apitypes.MCPToolTestResult{
			OK:    false,
			Error: fmt.Sprintf("call record %q not found in local store", callID),
		}
	}
	args := overrideArgs
	if len(bytes.TrimSpace(args)) == 0 && strings.TrimSpace(detail.RequestJSON) != "" {
		args = json.RawMessage(detail.RequestJSON)
	}
	toolName := detail.OriginalToolName
	if toolName == "" {
		toolName = detail.ToolName
	}
	return g.TestTool(ctx, ToolTestRequest{
		ServiceID:  detail.ServiceID,
		ToolName:   toolName,
		Arguments:  args,
		ProjectID:  detail.ProjectID,
		ClientKind: detail.ClientKind,
		Timeout:    timeout,
	})
}

func (g *Gateway) GetCallDetail(callID string) (*apitypes.MCPCallDetail, bool) {
	return g.calls.Get(callID)
}

func (g *Gateway) ListCallDetails(filter CallDetailFilter) []apitypes.MCPCallDetail {
	return g.calls.List(filter)
}

func (g *Gateway) GetServiceLogs(serviceID string, maxLines int) apitypes.MCPServiceLogsResult {
	return g.logs.Get(serviceID, maxLines)
}

func (g *Gateway) ClearServiceLogs(serviceID string) {
	g.logs.Clear(serviceID)
}

// WakeService 手动唤醒托管本地进程或预连接指定上游服务。
func (g *Gateway) WakeService(ctx context.Context, serviceID string) apitypes.MCPLifecycleActionResult {
	cfg := g.EffectiveConfig()
	res := apitypes.MCPLifecycleActionResult{
		Action:    "wake",
		ServiceID: serviceID,
	}
	ru, ok := cfg.Upstreams[serviceID]
	if !ok {
		res.Error = fmt.Sprintf("upstream %s not found", serviceID)
		return res
	}
	if ru.Def.Managed != nil && ru.Def.Managed.Enabled {
		if err := g.managed.WakeService(ctx, cfg, serviceID); err != nil {
			res.Error = g.redactor().TruncateError1KB(err.Error())
			lc := g.managed.StatusFor(ru, false)
			res.Lifecycle = &lc
			return res
		}
		lc := g.managed.StatusFor(ru, true)
		res.OK = true
		res.Status = apitypes.MCPUpstreamStatusRunning
		res.Health = apitypes.MCPUpstreamHealthRunning
		res.Lifecycle = &lc
		return res
	}

	proj := ""
	if ru.Scope != apitypes.MCPScopeGlobal {
		proj = ru.Scope
	}
	if _, err := g.pool.GetOrConnect(ctx, cfg, ru, proj, "_wake", "gateway"); err != nil {
		res.Error = g.redactor().TruncateError1KB(err.Error())
		return res
	}
	res.OK = true
	res.Status = apitypes.MCPUpstreamStatusRunning
	res.Health = apitypes.MCPUpstreamHealthRunning
	return res
}

// SleepService 手动休眠指定托管服务及/或其 stdio 连接池实例。
func (g *Gateway) SleepService(_ context.Context, serviceID string) apitypes.MCPLifecycleActionResult {
	cfg := g.EffectiveConfig()
	res := apitypes.MCPLifecycleActionResult{
		Action:    "sleep",
		ServiceID: serviceID,
	}
	ru, ok := cfg.Upstreams[serviceID]
	if !ok {
		res.Error = fmt.Sprintf("upstream %s not found", serviceID)
		return res
	}
	slept := 0
	if ru.Def.Managed != nil && ru.Def.Managed.Enabled {
		if g.managed.SleepService(serviceID, false) {
			slept++
		}
	}
	if g.pool.SleepServiceInstances(serviceID, ru.Def.Transport == apitypes.MCPTransportStdio) > 0 && slept == 0 {
		slept++
	}
	lc := g.managed.StatusFor(ru, true)
	res.OK = true
	res.Status = apitypes.MCPUpstreamStatusSleeping
	res.Health = apitypes.MCPUpstreamHealthReady
	res.Lifecycle = &lc
	res.SleptCount = slept
	return res
}

// SleepAll 一键休眠本机所有托管本地服务与 stdio 子进程。
func (g *Gateway) SleepAll(_ context.Context, includeAlwaysOn bool) apitypes.MCPLifecycleActionResult {
	cfg := g.EffectiveConfig()
	mSlept := g.managed.SleepAll(cfg, includeAlwaysOn)
	sSlept := g.pool.SleepAllStdio(cfg, includeAlwaysOn)
	return apitypes.MCPLifecycleActionResult{
		OK:         true,
		Action:     "sleep_all",
		SleptCount: mSlept + sSlept,
	}
}

// FlushPrefixCache 将待同步配置立即应用到指定（或全部）活跃会话并发送 notifications/tools/list_changed。
func (g *Gateway) FlushPrefixCache(sessionIDs ...string) apitypes.MCPFlushPrefixCacheResult {
	return g.sessions.FlushPrefixCache(sessionIDs...)
}

// resolveServiceOriginalToolName 将传入的工具名（原始名、别名后缀、完整暴露名或预算截断名）反解为上游原始工具名。
func resolveServiceOriginalToolName(cfg *EffectiveConfig, cat *UpstreamCatalog, ru ResolvedUpstream, rawToolName, clientID string) string {
	raw := strings.TrimSpace(rawToolName)
	if raw == "" {
		return ""
	}
	prefix := ru.Def.ID + "__"
	stripped := strings.TrimPrefix(raw, prefix)

	// 收集候选原始工具名：已缓存目录工具 + 配置中该服务已声明的工具覆写
	seen := make(map[string]struct{})
	var candidates []string
	addCand := func(name string) {
		n := strings.TrimSpace(name)
		if n == "" {
			return
		}
		if _, dup := seen[n]; dup {
			return
		}
		seen[n] = struct{}{}
		candidates = append(candidates, n)
	}
	if cat != nil {
		for _, ct := range cat.Tools {
			addCand(ct.Name)
		}
	}
	if cfg != nil {
		for _, rec := range cfg.ToolOverrides {
			if overrideMatchesService(rec.ServiceID, ru.ServiceID, ru.Scope, ru.Def.ID) {
				addCand(rec.OriginalToolName)
			}
		}
	}

	budget := apitypes.MCPDefaultToolNameBudget
	var overrides []apitypes.MCPToolOverride
	if cfg != nil {
		budget = cfg.Settings.ToolNameBudget
		overrides = cfg.ToolOverrides
	}

	// 优先精确匹配 OriginalName / EffectiveName / ExposedName
	for _, orig := range candidates {
		ov := ResolveToolOverride(ru.ServiceID, ru.Scope, ru.Def.ID, orig, "", clientID, budget, overrides, nil)
		if raw == orig || raw == ov.EffectiveName || raw == ov.ExposedName {
			return orig
		}
	}
	// 其次匹配 AliasSuffix 或去掉 <upstream>__ 前缀后的原始名/别名/截断后缀
	for _, orig := range candidates {
		ov := ResolveToolOverride(ru.ServiceID, ru.Scope, ru.Def.ID, orig, "", clientID, budget, overrides, nil)
		_, effSuffix, _ := strings.Cut(ov.EffectiveName, "__")
		_, expSuffix, _ := strings.Cut(ov.ExposedName, "__")
		if (ov.AliasSuffix != "" && (raw == ov.AliasSuffix || stripped == ov.AliasSuffix)) ||
			stripped == orig ||
			(effSuffix != "" && (raw == effSuffix || stripped == effSuffix)) ||
			(expSuffix != "" && (raw == expSuffix || stripped == expSuffix)) {
			return orig
		}
	}
	return stripped
}

func convertRawContentBlocks(raw []json.RawMessage, red *Redactor) ([]apitypes.MCPToolContentBlock, bool) {
	if len(raw) == 0 {
		return nil, false
	}
	out := make([]apitypes.MCPToolContentBlock, 0, len(raw))
	anyTruncated := false
	for _, b := range raw {
		var blk struct {
			Type        string `json:"type"`
			Text        string `json:"text"`
			Data        string `json:"data"`
			MIMEType    string `json:"mimeType"`
			URI         string `json:"uri"`
			Name        string `json:"name"`
			Description string `json:"description"`
		}
		if json.Unmarshal(b, &blk) != nil {
			continue
		}
		text := blk.Text
		uri := blk.URI
		desc := blk.Description
		if red != nil {
			if text != "" {
				text = red.RedactErrorText(text)
			}
			if uri != "" {
				uri = red.RedactErrorText(uri)
			}
			if desc != "" {
				desc = red.RedactErrorText(desc)
			}
		}
		if len(text) > MaxCallPayloadBytes {
			var trunc bool
			text, trunc = TruncateUTF8Bytes(text, MaxCallPayloadBytes)
			anyTruncated = anyTruncated || trunc
		}
		out = append(out, apitypes.MCPToolContentBlock{
			Type:        blk.Type,
			Text:        text,
			Data:        blk.Data,
			MIMEType:    blk.MIMEType,
			URI:         uri,
			Name:        blk.Name,
			Description: desc,
		})
	}
	return out, anyTruncated
}

func isAddrInUseErr(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, syscall.EADDRINUSE) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "address already in use") ||
		strings.Contains(msg, "only one usage of each socket address")
}
