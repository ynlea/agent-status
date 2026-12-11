package monitor

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/internal/mcpclients"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultMCPSyncInterval    = 60 * time.Second
	defaultMCPReportInterval  = 20 * time.Second
	defaultMCPReportDebounce  = 2 * time.Second
	defaultMCPClientsCacheTTL = 5 * time.Minute
)

// MCPController 管理监测端内嵌的原生 MCP 网关生命周期、配置同步、离线快照缓存与运行态上报。
type MCPController struct {
	cfg         *Config
	rep         *Reporter
	logger      *slog.Logger
	gw          *mcp.Gateway
	dataDir     string
	cachePath   string
	snapshotDir string

	// ClientsEnv 仅用于测试注入隔离的主目录/系统环境；生产环境留空自动探测。
	ClientsEnv *mcpclients.Env

	// 以下周期参数可在单测中覆写以加速验证。
	SyncInterval         time.Duration
	ReportInterval       time.Duration
	ReportDebounce       time.Duration
	ClientDetectInterval time.Duration

	envMu         sync.RWMutex
	lastEnv       *apitypes.MCPConfigSyncEnvelope
	syncedVersion int64

	syncOpMu   sync.Mutex
	reportOpMu sync.Mutex

	clientsMu        sync.RWMutex
	cachedClients    []apitypes.MCPClientSetupStatus
	clientsUpdatedAt time.Time

	runMu      sync.Mutex
	started    bool
	draining   bool
	drained    bool
	closed     bool
	cancelLoop context.CancelFunc
	wg         sync.WaitGroup

	syncCh            chan struct{}
	reportCh          chan struct{}
	immediateReportCh chan struct{}
	clientRefreshCh   chan struct{}
	linkSyncCh        chan struct{}

	liveWatchActive atomic.Bool
	liveSinkMu      sync.RWMutex
	liveSink        func(apitypes.WSEvent)

	stateMu     sync.RWMutex
	stateEngine *StateEngine
}

// NewMCPController 构建嵌入式 MCP 网关控制器，并立即尝试从本地 0600 离线快照恢复上次同步的配置。
func NewMCPController(cfg *Config, rep *Reporter, logger *slog.Logger) *MCPController {
	if cfg == nil {
		cfg = &Config{}
	}
	dataDir := cfg.EffectiveMCPDataDir()
	cachePath := filepath.Join(dataDir, "sync-envelope.json")
	snapshotDir := filepath.Join(dataDir, "client-snapshots")

	c := &MCPController{
		cfg:                  cfg,
		rep:                  rep,
		logger:               logger,
		dataDir:              dataDir,
		cachePath:            cachePath,
		snapshotDir:          snapshotDir,
		SyncInterval:         defaultMCPSyncInterval,
		ReportInterval:       defaultMCPReportInterval,
		ReportDebounce:       defaultMCPReportDebounce,
		ClientDetectInterval: defaultMCPClientsCacheTTL,
		syncCh:               make(chan struct{}, 1),
		reportCh:             make(chan struct{}, 1),
		immediateReportCh:    make(chan struct{}, 1),
		clientRefreshCh:      make(chan struct{}, 1),
		linkSyncCh:           make(chan struct{}, 1),
	}

	// 启动前优先加载离线缓存，确保服务端不可达时本机工具与默认令牌立即可用。
	if cached, err := loadMCPSyncEnvelopeCache(cachePath); err == nil && cached != nil {
		c.lastEnv = cached
		c.syncedVersion = cached.Version
		c.log().Info("已加载本地 MCP 网关离线配置缓存",
			"缓存路径", cachePath,
			"配置版本", cached.Version,
		)
	} else if err != nil && !os.IsNotExist(err) {
		c.log().Warn("读取本地 MCP 网关离线配置缓存失败，将回落默认配置", "缓存路径", cachePath, "错误", err)
	}

	initialEnv := c.withLocalConfigDefaults(c.lastEnv)
	c.gw = mcp.NewGateway(mcp.GatewayOptions{
		MachineID:       cfg.MachineID,
		MachineName:     cfg.MachineName,
		Platform:        effectiveMonitorPlatform(cfg),
		DataDir:         dataDir,
		InitialEnvelope: initialEnv,
		OnStateChanged: func(summary apitypes.MCPMachineSummary) {
			if summary.State == apitypes.MCPGatewayStateDraining || summary.State == apitypes.MCPGatewayStatePortConflict {
				c.signalImmediateReport()
				return
			}
			c.signalReport()
		},
		OnCallRecorded: func(_ apitypes.MCPCallSummary) {
			c.signalReport()
		},
		OnLiveCallEvent: func(ev apitypes.MCPLiveCallEvent) {
			if !c.liveWatchActive.Load() {
				return
			}
			if ev.MachineID == "" && c.cfg != nil {
				ev.MachineID = c.cfg.MachineID
				ev.MachineName = c.cfg.MachineName
			}
			c.emitLiveEvent(apitypes.WSEvent{
				Type:    apitypes.WSMCPLiveCall,
				Payload: ev,
			})
		},
		AgentSessionProvider: c.agentSessionCandidates,
		PeerPIDAlive:         IsPIDAlive,
		Logger: func(format string, args ...any) {
			c.log().Info(fmt.Sprintf(format, args...))
		},
	})
	return c
}

// SetStateEngine 绑定同进程的监控状态引擎，供本地 MCP 网关按会话快照与宿主 PID 做实时关联。
func (c *MCPController) SetStateEngine(engine *StateEngine) {
	if c == nil {
		return
	}
	c.stateMu.Lock()
	c.stateEngine = engine
	c.stateMu.Unlock()
	if engine != nil {
		engine.SetOnCandidatesChanged(c.signalLinkSync)
	}
}

func (c *MCPController) signalLinkSync() {
	if c == nil || c.linkSyncCh == nil {
		return
	}
	select {
	case c.linkSyncCh <- struct{}{}:
	default:
	}
}

func (c *MCPController) agentSessionCandidates() []mcp.AgentSessionCandidate {
	if c == nil {
		return nil
	}
	c.stateMu.RLock()
	engine := c.stateEngine
	c.stateMu.RUnlock()
	if engine == nil {
		return nil
	}
	raw := engine.SnapshotLinkCandidates()
	if len(raw) == 0 {
		return nil
	}
	out := make([]mcp.AgentSessionCandidate, len(raw))
	for i, item := range raw {
		out[i] = mcp.AgentSessionCandidate{
			SessionID:       item.Session.SessionID,
			Agent:           item.Session.Agent,
			DisplayName:     item.Session.DisplayName,
			State:           item.Session.State,
			Cwd:             item.Session.Cwd,
			ParentSessionID: item.Session.ParentSessionID,
			OwnerPID:        item.OwnerPID,
			UpdatedAt:       item.Session.UpdatedAt,
			StartedAt:       item.Session.StartedAt,
		}
	}
	return out
}

func effectiveMonitorPlatform(cfg *Config) string {
	if cfg != nil && strings.TrimSpace(cfg.Platform) != "" {
		return strings.TrimSpace(cfg.Platform)
	}
	if runtime.GOOS == "windows" {
		return "windows"
	}
	return "linux"
}

func (c *MCPController) log() *slog.Logger {
	if c != nil && c.logger != nil {
		return c.logger
	}
	return slog.Default()
}

// Gateway 返回底层嵌入式 *mcp.Gateway 实例。
func (c *MCPController) Gateway() *mcp.Gateway {
	if c == nil {
		return nil
	}
	return c.gw
}

// SetLiveSink 注册或清理监测端 WebSocket 上行实时事件发送器；断连清空时自动关闭按需推流。
func (c *MCPController) SetLiveSink(fn func(apitypes.WSEvent)) {
	if c == nil {
		return
	}
	c.liveSinkMu.Lock()
	c.liveSink = fn
	c.liveSinkMu.Unlock()
	if fn == nil {
		c.liveWatchActive.Store(false)
	}
}

// SetLiveWatch 按需开启或关闭实时路由事件推流；开启时立即补发当前在途调用快照。
func (c *MCPController) SetLiveWatch(active bool) {
	if c == nil {
		return
	}
	c.liveWatchActive.Store(active)
	if !active || c.gw == nil {
		return
	}
	mid := ""
	if c.cfg != nil {
		mid = c.cfg.MachineID
	}
	inFlight := c.gw.ActiveLiveCalls()
	for i := range inFlight {
		if inFlight[i].MachineID == "" {
			inFlight[i].MachineID = mid
		}
	}
	c.emitLiveEvent(apitypes.WSEvent{
		Type: apitypes.WSMCPLiveSnapshot,
		Payload: apitypes.WSMCPLiveSnapshotPayload{
			MachineID: mid,
			InFlight:  inFlight,
			At:        time.Now().UTC(),
		},
	})
}

// IsLiveWatchActive 返回当前是否处于实时路由按需推流态。
func (c *MCPController) IsLiveWatchActive() bool {
	return c != nil && c.liveWatchActive.Load()
}

func (c *MCPController) emitLiveEvent(ev apitypes.WSEvent) {
	if c == nil {
		return
	}
	c.liveSinkMu.RLock()
	sink := c.liveSink
	c.liveSinkMu.RUnlock()
	if sink != nil {
		sink(ev)
	}
}

// DataDir 返回本机 MCP 网关数据目录。
func (c *MCPController) DataDir() string {
	if c == nil {
		return ""
	}
	return c.dataDir
}

// CachePath 返回本机离线配置同步快照文件路径。
func (c *MCPController) CachePath() string {
	if c == nil {
		return ""
	}
	return c.cachePath
}

// SnapshotDir 返回本机客户端配置回滚快照目录路径。
func (c *MCPController) SnapshotDir() string {
	if c == nil {
		return ""
	}
	return c.snapshotDir
}

// SyncedVersion 返回本机当前已应用的服务端配置版本号。
func (c *MCPController) SyncedVersion() int64 {
	if c == nil {
		return 0
	}
	c.envMu.RLock()
	defer c.envMu.RUnlock()
	return c.syncedVersion
}

// MachineSummary 返回挂载到心跳和设备总览的轻量 MCP 网关摘要。
func (c *MCPController) MachineSummary() *apitypes.MCPMachineSummary {
	if c == nil || c.gw == nil {
		return nil
	}
	return c.gw.MachineSummary()
}

// ActiveSessionCount 返回当前连接到本地网关的活跃 MCP 会话数量。
func (c *MCPController) ActiveSessionCount() int {
	if c == nil || c.gw == nil {
		return 0
	}
	return c.gw.ActiveSessionCount()
}

// InFlightCalls 返回当前正在执行的 MCP 工具调用数量。
func (c *MCPController) InFlightCalls() int {
	if c == nil || c.gw == nil {
		return 0
	}
	return c.gw.InFlightCalls()
}

// DrainTimeout 返回配置或默认的升级排空超时时间（默认 15s）。
func (c *MCPController) DrainTimeout() time.Duration {
	if c != nil && c.gw != nil {
		if eff := c.gw.EffectiveConfig(); eff != nil && eff.Settings.DrainTimeoutSec > 0 {
			return time.Duration(eff.Settings.DrainTimeoutSec) * time.Second
		}
	}
	return time.Duration(apitypes.MCPDefaultDrainTimeoutSec) * time.Second
}

// ListLocalCalls 查询监测端本机保存的脱敏调用明细列表。
func (c *MCPController) ListLocalCalls(filter mcp.CallDetailFilter) []apitypes.MCPCallDetail {
	if c == nil || c.gw == nil {
		return []apitypes.MCPCallDetail{}
	}
	items := c.gw.ListCallDetails(filter)
	if items == nil {
		return []apitypes.MCPCallDetail{}
	}
	return items
}

// Start 启动本地 MCP 网关与后台配置同步/运行态上报循环。
// 遇到本地端口冲突（mcp.ErrPortConflict）时记录 port_conflict 降级状态并告警，绝不退出或阻塞主监控。
func (c *MCPController) Start(ctx context.Context) error {
	if c == nil || c.gw == nil {
		return nil
	}
	c.runMu.Lock()
	if c.started {
		c.runMu.Unlock()
		return nil
	}
	c.started = true
	loopCtx, cancel := context.WithCancel(ctx)
	c.cancelLoop = cancel
	c.runMu.Unlock()

	if err := c.gw.Start(loopCtx); err != nil {
		if errors.Is(err, mcp.ErrPortConflict) {
			c.log().Warn("本地 MCP 网关端口冲突，已进入降级状态（不影响会话/用量/额度监控）",
				"监听地址", c.gw.ListenAddr(),
				"错误", c.redactError(err.Error()),
			)
		} else {
			c.log().Warn("本地 MCP 网关启动异常，已降级继续运行",
				"监听地址", c.gw.ListenAddr(),
				"错误", c.redactError(err.Error()),
			)
		}
	} else {
		sum := c.gw.MachineSummary()
		c.log().Info("本地 MCP 网关已启动",
			"启用", sum.Enabled,
			"状态", sum.State,
			"监听地址", sum.ListenAddr,
			"配置版本", sum.ConfigVersion,
		)
	}

	c.wg.Add(3)
	go c.runSyncLoop(loopCtx)
	go c.runReportLoop(loopCtx)
	go c.runClientRefreshLoop(loopCtx)

	// 启动后立即异步拉取最新服务端配置并上报运行态。
	c.TriggerSync()
	c.signalImmediateReport()
	return nil
}

// TriggerSync 非阻塞触发一次异步配置同步（如收到 WS mcp_config_updated 通知时调用）。
func (c *MCPController) TriggerSync() {
	if c == nil || c.isDraining() {
		return
	}
	select {
	case c.syncCh <- struct{}{}:
	default:
	}
}

func (c *MCPController) signalReport() {
	if c == nil {
		return
	}
	select {
	case c.reportCh <- struct{}{}:
	default:
	}
}

func (c *MCPController) signalImmediateReport() {
	if c == nil {
		return
	}
	select {
	case c.immediateReportCh <- struct{}{}:
	default:
	}
}

func (c *MCPController) isDraining() bool {
	c.runMu.Lock()
	defer c.runMu.Unlock()
	return c.draining || c.drained || c.closed
}

func (c *MCPController) runSyncLoop(ctx context.Context) {
	defer c.wg.Done()
	interval := c.SyncInterval
	if interval <= 0 {
		interval = defaultMCPSyncInterval
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-c.syncCh:
			if c.isDraining() {
				continue
			}
			syncCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
			if _, _, err := c.SyncNow(syncCtx); err != nil && !errors.Is(err, context.Canceled) {
				c.log().Warn("拉取服务端 MCP 配置失败（保留本地缓存继续运行）", "错误", c.redactError(err.Error()))
			}
			cancel()
		case <-ticker.C:
			if c.isDraining() {
				continue
			}
			syncCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
			if _, _, err := c.SyncNow(syncCtx); err != nil && !errors.Is(err, context.Canceled) {
				c.log().Warn("定时同步 MCP 配置失败（保留本地缓存继续运行）", "错误", c.redactError(err.Error()))
			}
			cancel()
		}
	}
}

func (c *MCPController) runReportLoop(ctx context.Context) {
	defer c.wg.Done()
	interval := c.ReportInterval
	if interval <= 0 {
		interval = defaultMCPReportInterval
	}
	debounce := c.ReportDebounce
	if debounce <= 0 {
		debounce = defaultMCPReportDebounce
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	var debounceTimer *time.Timer
	var debounceC <-chan time.Time
	stopDebounce := func() {
		if debounceTimer != nil {
			if !debounceTimer.Stop() {
				select {
				case <-debounceTimer.C:
				default:
				}
			}
			debounceTimer = nil
			debounceC = nil
		}
	}
	defer stopDebounce()

	doReport := func() {
		if c.rep == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
			return
		}
		repCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		_, err := c.ReportNow(repCtx)
		cancel()
		if err != nil && !errors.Is(err, context.Canceled) {
			c.log().Warn("上报 MCP 网关运行态失败", "错误", c.redactError(err.Error()))
		}
	}

	for {
		select {
		case <-ctx.Done():
			return
		case <-c.linkSyncCh:
			if c.gw != nil {
				c.gw.SyncAgentSessionLinks()
			}
		case <-c.immediateReportCh:
			stopDebounce()
			doReport()
		case <-c.reportCh:
			if debounceTimer == nil {
				debounceTimer = time.NewTimer(debounce)
				debounceC = debounceTimer.C
			} else {
				if !debounceTimer.Stop() {
					select {
					case <-debounceTimer.C:
					default:
					}
				}
				debounceTimer.Reset(debounce)
			}
		case <-debounceC:
			debounceTimer = nil
			debounceC = nil
			doReport()
		case <-ticker.C:
			stopDebounce()
			doReport()
		}
	}
}

// SyncNow 立即向中心服务端拉取 MCP 配置同步包（支持 304），成功后原子写入 0600 离线缓存并热更新网关。
func (c *MCPController) SyncNow(ctx context.Context) (*apitypes.MCPMachineSummary, bool, error) {
	if c == nil || c.gw == nil {
		return nil, false, fmt.Errorf("mcp gateway not initialized")
	}
	if c.rep == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
		return c.gw.MachineSummary(), true, nil
	}

	c.syncOpMu.Lock()
	defer c.syncOpMu.Unlock()

	if c.isDraining() {
		return c.gw.MachineSummary(), true, nil
	}

	sinceVer := c.SyncedVersion()
	env, notModified, err := c.rep.SyncMCPConfig(ctx, sinceVer)
	if err != nil {
		return c.gw.MachineSummary(), false, err
	}
	if notModified {
		// 若当前处于端口冲突状态，尝试按缓存配置重新绑定一次（例如原占用进程已退出）。
		if sum := c.gw.MachineSummary(); sum != nil && sum.State == apitypes.MCPGatewayStatePortConflict {
			c.envMu.RLock()
			cached := c.lastEnv
			c.envMu.RUnlock()
			if cached != nil {
				_ = c.gw.ApplySyncEnvelope(c.withLocalConfigDefaults(cached))
			}
		}
		return c.gw.MachineSummary(), true, nil
	}

	if err := saveMCPSyncEnvelopeCache(c.cachePath, env); err != nil {
		c.log().Warn("写入本地 MCP 离线配置缓存失败", "缓存路径", c.cachePath, "错误", c.redactError(err.Error()))
	}

	c.envMu.Lock()
	c.lastEnv = cloneSyncEnvelope(env)
	c.syncedVersion = env.Version
	c.envMu.Unlock()

	if err := c.gw.ApplySyncEnvelope(c.withLocalConfigDefaults(env)); err != nil {
		if errors.Is(err, mcp.ErrPortConflict) {
			c.log().Warn("热更新 MCP 网关端口冲突，已进入降级状态",
				"监听地址", c.gw.ListenAddr(),
				"配置版本", env.Version,
				"错误", c.redactError(err.Error()),
			)
		} else {
			c.log().Warn("应用 MCP 配置同步包时监听更新失败", "错误", c.redactError(err.Error()))
		}
	} else {
		c.log().Info("已同步并应用最新 MCP 网关配置",
			"配置版本", env.Version,
			"监听地址", c.gw.ListenAddr(),
		)
	}

	c.signalImmediateReport()
	return c.gw.MachineSummary(), false, nil
}

// BuildFullReport 组装完整运行态上报体（包含缓存的 16 客户端接入状态）。
func (c *MCPController) BuildFullReport() apitypes.MCPGatewayReportRequest {
	if c == nil || c.gw == nil {
		return apitypes.MCPGatewayReportRequest{}
	}
	rep := c.gw.BuildReport()
	if rep.MachineID == "" && c.cfg != nil {
		rep.MachineID = c.cfg.MachineID
		rep.MachineName = c.cfg.MachineName
		rep.Platform = effectiveMonitorPlatform(c.cfg)
	}
	rep.ClientStatuses = c.getOrRefreshClientStatuses(false)
	return rep
}

// ReportNow 执行一次完整的 POST /api/v1/mcp/report，仅在 HTTP 2xx 后确认出站调用摘要并检查配置版本追赶。
func (c *MCPController) ReportNow(ctx context.Context) (apitypes.MCPGatewayReportResponse, error) {
	if c == nil || c.gw == nil {
		return apitypes.MCPGatewayReportResponse{}, nil
	}
	if c.rep == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
		return apitypes.MCPGatewayReportResponse{}, nil
	}

	c.reportOpMu.Lock()
	defer c.reportOpMu.Unlock()

	req := c.BuildFullReport()
	resp, err := c.rep.ReportMCPGateway(ctx, req)
	if err != nil {
		return resp, err
	}

	// 严格仅在服务端返回 HTTP 2xx 后确认出站调用摘要，避免网络故障丢记录。
	if len(req.Calls) > 0 {
		c.gw.AckReportedCalls(len(req.Calls))
	}

	// 若服务端配置版本领先本机，立即触发一次配置同步。
	if resp.ConfigVersion > c.SyncedVersion() && !c.isDraining() {
		c.TriggerSync()
	}

	// 若本次上报打满单批上限（200 条），立即继续排空剩余调用摘要。
	if len(req.Calls) >= 200 && !c.isDraining() {
		c.signalImmediateReport()
	}
	return resp, nil
}

// DrainForUpgrade 在自更新替换二进制或进程退出前优雅排空在途工具调用（默认最多等待 15 秒），
// 并释放本地监听端口与所有 stdio/托管子进程树。
func (c *MCPController) DrainForUpgrade(ctx context.Context, timeout time.Duration) error {
	if c == nil || c.gw == nil {
		return nil
	}
	if timeout <= 0 {
		timeout = c.DrainTimeout()
	}

	c.runMu.Lock()
	if c.drained {
		c.runMu.Unlock()
		return nil
	}
	wasStarted := c.started
	c.draining = true
	cancelLoop := c.cancelLoop
	c.runMu.Unlock()

	var drainErr error
	if wasStarted {
		if ctx == nil {
			ctx = context.Background()
		}
		drainErr = c.gw.BeginDrain(ctx, timeout)
	}

	if cancelLoop != nil {
		cancelLoop()
	}
	c.wg.Wait()

	// 排空完成后尽力补报一次最终状态与排空期间结束的调用摘要。
	if wasStarted && c.rep != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
		flushCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_, _ = c.ReportNow(flushCtx)
		cancel()
	}

	c.runMu.Lock()
	c.drained = true
	c.closed = true
	c.runMu.Unlock()
	return drainErr
}

// Close 优雅停止本地 MCP 网关和所有后台协程（幂等）。
func (c *MCPController) Close(ctx context.Context) error {
	if c == nil {
		return nil
	}
	timeout := c.DrainTimeout()
	if ctx != nil {
		if deadline, ok := ctx.Deadline(); ok {
			if rem := time.Until(deadline); rem > 0 && rem < timeout {
				timeout = rem
			}
		}
	}
	return c.DrainForUpgrade(ctx, timeout)
}

func (c *MCPController) clientsEnv() mcpclients.Env {
	if c != nil && c.ClientsEnv != nil {
		return *c.ClientsEnv
	}
	return mcpclients.DetectEnv()
}

func (c *MCPController) enabledUpstreamKeys() []string {
	if c == nil || c.gw == nil {
		return nil
	}
	eff := c.gw.EffectiveConfig()
	if eff == nil {
		return nil
	}
	seen := make(map[string]struct{}, len(eff.Upstreams)*2)
	keys := make([]string, 0, len(eff.Upstreams)*2)
	add := func(s string) {
		s = strings.TrimSpace(s)
		if s == "" {
			return
		}
		if _, dup := seen[s]; dup {
			return
		}
		seen[s] = struct{}{}
		keys = append(keys, s)
	}
	for _, ru := range eff.Upstreams {
		if !ru.Def.Enabled {
			continue
		}
		add(ru.Def.ID)
		add(ru.Def.Title)
	}
	sort.Strings(keys)
	return keys
}

// RefreshClientStatuses 强制重新探测本机 16 个预设客户端接入状态并更新内存缓存。
func (c *MCPController) RefreshClientStatuses() []apitypes.MCPClientSetupStatus {
	return c.getOrRefreshClientStatuses(true)
}

// patchCachedClientStatus 在单客户端写入/移除网关配置后立即修正内存缓存，避免等待全量 16 端扫描。
func (c *MCPController) patchCachedClientStatus(clientID string, configured bool, serverKey, targetPath string) {
	if c == nil {
		return
	}
	norm := strings.ToLower(strings.TrimSpace(clientID))
	if norm == "" {
		return
	}
	c.clientsMu.Lock()
	defer c.clientsMu.Unlock()
	for i := range c.cachedClients {
		if strings.ToLower(strings.TrimSpace(c.cachedClients[i].Client)) != norm {
			continue
		}
		c.cachedClients[i].Configured = configured
		if configured {
			c.cachedClients[i].FileExists = true
			if strings.TrimSpace(serverKey) != "" {
				c.cachedClients[i].ServerKey = strings.TrimSpace(serverKey)
			}
		} else {
			c.cachedClients[i].ServerKey = ""
		}
		if strings.TrimSpace(targetPath) != "" && strings.TrimSpace(c.cachedClients[i].DefaultPath) == "" {
			c.cachedClients[i].DefaultPath = strings.TrimSpace(targetPath)
		}
		c.clientsUpdatedAt = time.Now().UTC()
		break
	}
}

// triggerClientStatusesRefreshAsync 非阻塞触发后台 16 客户端全量重扫并在完成后上报最新状态。
func (c *MCPController) triggerClientStatusesRefreshAsync() {
	if c == nil || c.isDraining() || c.clientRefreshCh == nil {
		return
	}
	select {
	case c.clientRefreshCh <- struct{}{}:
	default:
	}
}

func (c *MCPController) runClientRefreshLoop(ctx context.Context) {
	defer c.wg.Done()
	for {
		select {
		case <-ctx.Done():
			return
		case <-c.clientRefreshCh:
			if c.isDraining() {
				return
			}
			c.RefreshClientStatuses()
			c.signalReport()
		}
	}
}

func (c *MCPController) setCachedClientStatuses(statuses []apitypes.MCPClientSetupStatus) {
	if c == nil {
		return
	}
	cp := append([]apitypes.MCPClientSetupStatus(nil), statuses...)
	c.clientsMu.Lock()
	c.cachedClients = cp
	c.clientsUpdatedAt = time.Now().UTC()
	c.clientsMu.Unlock()
}

func (c *MCPController) getOrRefreshClientStatuses(force bool) []apitypes.MCPClientSetupStatus {
	if c == nil || c.gw == nil {
		return nil
	}
	ttl := c.ClientDetectInterval
	if ttl <= 0 {
		ttl = defaultMCPClientsCacheTTL
	}
	if !force {
		c.clientsMu.RLock()
		if len(c.cachedClients) > 0 && time.Since(c.clientsUpdatedAt) < ttl {
			out := append([]apitypes.MCPClientSetupStatus(nil), c.cachedClients...)
			c.clientsMu.RUnlock()
			return out
		}
		c.clientsMu.RUnlock()
	}

	eff := c.gw.EffectiveConfig()
	serverKey := c.cfg.EffectiveMCPServerKey()
	if eff != nil && strings.TrimSpace(eff.ServerKey) != "" {
		serverKey = eff.ServerKey
	}
	statuses := mcpclients.DetectClients(c.clientsEnv(), c.gw.EndpointURL(), serverKey, c.enabledUpstreamKeys())
	c.setCachedClientStatuses(statuses)
	return statuses
}

// withLocalConfigDefaults 将 monitor.json 中的本机默认覆盖合并到同步包副本中（服务端单机 DeviceOverride 优先）。
func (c *MCPController) withLocalConfigDefaults(src *apitypes.MCPConfigSyncEnvelope) *apitypes.MCPConfigSyncEnvelope {
	var env apitypes.MCPConfigSyncEnvelope
	if src != nil {
		env = *cloneSyncEnvelope(src)
	} else {
		env = apitypes.MCPConfigSyncEnvelope{
			MachineID: c.cfg.MachineID,
			Settings:  apitypes.DefaultMCPGatewaySettings(),
		}
	}
	if env.MachineID == "" && c.cfg != nil {
		env.MachineID = c.cfg.MachineID
	}
	if env.DeviceOverride.MachineID == "" {
		env.DeviceOverride.MachineID = env.MachineID
	}
	if c.cfg != nil {
		if env.DeviceOverride.Enabled == nil && c.cfg.MCPGatewayEnabled != nil {
			v := *c.cfg.MCPGatewayEnabled
			env.DeviceOverride.Enabled = &v
		}
		if strings.TrimSpace(env.DeviceOverride.ListenHost) == "" && strings.TrimSpace(c.cfg.MCPListenHost) != "" {
			env.DeviceOverride.ListenHost = c.cfg.EffectiveMCPListenHost()
		}
		if env.DeviceOverride.ListenPort == nil && c.cfg.MCPPort >= 1024 && c.cfg.MCPPort <= 65535 {
			p := c.cfg.MCPPort
			env.DeviceOverride.ListenPort = &p
		}
		if strings.TrimSpace(env.DeviceOverride.ServerKey) == "" && strings.TrimSpace(c.cfg.MCPServerKey) != "" {
			env.DeviceOverride.ServerKey = c.cfg.EffectiveMCPServerKey()
		}
	}
	return &env
}

func (c *MCPController) redactor() *mcp.Redactor {
	if c != nil && c.gw != nil {
		if eff := c.gw.EffectiveConfig(); eff != nil {
			return mcp.NewRedactor(eff.KnownSecrets)
		}
	}
	return mcp.NewRedactor(nil)
}

func (c *MCPController) redactError(raw string) string {
	return c.redactor().RedactErrorText(raw)
}

func cloneSyncEnvelope(src *apitypes.MCPConfigSyncEnvelope) *apitypes.MCPConfigSyncEnvelope {
	if src == nil {
		return nil
	}
	raw, err := json.Marshal(src)
	if err != nil {
		cp := *src
		return &cp
	}
	var dst apitypes.MCPConfigSyncEnvelope
	if err := json.Unmarshal(raw, &dst); err != nil {
		cp := *src
		return &cp
	}
	return &dst
}

func loadMCPSyncEnvelopeCache(path string) (*apitypes.MCPConfigSyncEnvelope, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
	if len(bytes.TrimSpace(data)) == 0 {
		return nil, os.ErrNotExist
	}
	var env apitypes.MCPConfigSyncEnvelope
	if err := json.Unmarshal(data, &env); err != nil {
		return nil, fmt.Errorf("parse mcp sync cache: %w", err)
	}
	return &env, nil
}

func saveMCPSyncEnvelopeCache(path string, env *apitypes.MCPConfigSyncEnvelope) error {
	if strings.TrimSpace(path) == "" || env == nil {
		return nil
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(env); err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.tmp.%d", path, time.Now().UnixNano())
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(buf.Bytes()); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Chmod(tmp, 0o600); err != nil && runtime.GOOS != "windows" {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}
