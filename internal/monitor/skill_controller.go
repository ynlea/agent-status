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
	"time"

	"github.com/ynlea/agent-status/internal/skillclients"
	"github.com/ynlea/agent-status/internal/skills"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultSkillSyncInterval   = 60 * time.Second
	defaultSkillReportInterval = 30 * time.Second
	defaultSkillReportDebounce = 2 * time.Second
)

// SkillController 管理监测端本地技能中央库（~/.qingya/skills）、版本化配置同步、
// 归档拉取解包、Fail-Closed 五态分发收敛、滚动快照与运行态上报。
type SkillController struct {
	cfg           *Config
	rep           *Reporter
	logger        *slog.Logger
	dataDir       string
	storeDir      string
	cachePath     string
	ownershipPath string
	snapshotDir   string

	// ClientsEnv 仅用于单测注入隔离的主目录/系统/WSL/Orca 环境；生产环境留空自动探测。
	ClientsEnv *skillclients.Env

	// 以下周期参数可在单测中覆写以加速验证。
	SyncInterval   time.Duration
	ReportInterval time.Duration
	ReportDebounce time.Duration

	envMu         sync.RWMutex
	lastEnv       *apitypes.SkillConfigSyncEnvelope
	syncedVersion int64

	stateMu       sync.RWMutex
	lastStatus    apitypes.SkillMachineStatus
	lastConflicts []apitypes.SkillConflict
	lastSyncErr   string
	lastSyncedAt  *time.Time
	reconciledVer int64
	hasReconciled bool

	opMu       sync.Mutex // 串行化同步、分发收敛与变更类远程命令
	reportOpMu sync.Mutex

	runMu      sync.Mutex
	started    bool
	closed     bool
	cancelLoop context.CancelFunc
	wg         sync.WaitGroup

	syncCh            chan struct{}
	reportCh          chan struct{}
	immediateReportCh chan struct{}
}

// NewSkillController 构建监测端技能控制器，并立即尝试加载本地 0600 离线期望状态缓存。
func NewSkillController(cfg *Config, rep *Reporter, logger *slog.Logger) *SkillController {
	if cfg == nil {
		cfg = &Config{}
	}
	dataDir := cfg.EffectiveSkillsDataDir()
	storeDir := skillclients.CentralStoreDir(dataDir)
	cachePath := filepath.Join(dataDir, "sync-envelope.json")
	ownershipPath := filepath.Join(dataDir, "ownership.json")
	snapshotDir := skillclients.CentralSnapshotsDir(dataDir)

	c := &SkillController{
		cfg:               cfg,
		rep:               rep,
		logger:            logger,
		dataDir:           dataDir,
		storeDir:          storeDir,
		cachePath:         cachePath,
		ownershipPath:     ownershipPath,
		snapshotDir:       snapshotDir,
		SyncInterval:      defaultSkillSyncInterval,
		ReportInterval:    defaultSkillReportInterval,
		ReportDebounce:    defaultSkillReportDebounce,
		syncCh:            make(chan struct{}, 1),
		reportCh:          make(chan struct{}, 1),
		immediateReportCh: make(chan struct{}, 1),
	}

	if cached, err := loadSkillSyncEnvelopeCache(cachePath); err == nil && cached != nil {
		c.lastEnv = cached
		c.syncedVersion = cached.Version
		c.log().Info("已加载本地技能离线同步缓存",
			"缓存路径", cachePath,
			"配置版本", cached.Version,
		)
	} else if err != nil && !os.IsNotExist(err) {
		c.log().Warn("读取本地技能离线同步缓存失败，将在下次同步后重建", "缓存路径", cachePath, "错误", err)
	}

	return c
}

func (c *SkillController) log() *slog.Logger {
	if c != nil && c.logger != nil {
		return c.logger
	}
	return slog.Default()
}

// DataDir 返回本机技能数据根目录（默认 ~/.qingya/skills）。
func (c *SkillController) DataDir() string {
	if c == nil {
		return ""
	}
	return c.dataDir
}

// StoreDir 返回中央受管技能内容目录（<dataDir>/store）。
func (c *SkillController) StoreDir() string {
	if c == nil {
		return ""
	}
	return c.storeDir
}

// CachePath 返回本机 0600 离线同步信封文件路径。
func (c *SkillController) CachePath() string {
	if c == nil {
		return ""
	}
	return c.cachePath
}

// OwnershipPath 返回本机共享目录引用计数账本路径（ownership.json）。
func (c *SkillController) OwnershipPath() string {
	if c == nil {
		return ""
	}
	return c.ownershipPath
}

// SnapshotDir 返回本机滚动快照目录路径（<dataDir>/snapshots）。
func (c *SkillController) SnapshotDir() string {
	if c == nil {
		return ""
	}
	return c.snapshotDir
}

// SyncedVersion 返回当前已同步落盘的服务端技能配置版本号。
func (c *SkillController) SyncedVersion() int64 {
	if c == nil {
		return 0
	}
	c.envMu.RLock()
	defer c.envMu.RUnlock()
	return c.syncedVersion
}

func (c *SkillController) currentEnvelope() *apitypes.SkillConfigSyncEnvelope {
	if c == nil {
		return nil
	}
	c.envMu.RLock()
	defer c.envMu.RUnlock()
	return cloneSkillSyncEnvelope(c.lastEnv)
}

// Start 启动技能配置同步循环与去抖上报循环（幂等）。
func (c *SkillController) Start(ctx context.Context) error {
	if c == nil {
		return nil
	}
	c.runMu.Lock()
	if c.started {
		c.runMu.Unlock()
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	c.started = true
	loopCtx, cancel := context.WithCancel(ctx)
	c.cancelLoop = cancel
	c.runMu.Unlock()

	if c.storeDir != "" {
		_ = os.MkdirAll(c.storeDir, 0o755)
	}

	c.wg.Add(2)
	go c.runSyncLoop(loopCtx)
	go c.runReportLoop(loopCtx)

	c.TriggerSync()
	c.signalImmediateReport()
	return nil
}

// Close 优雅停止后台同步与上报协程，并在退出前尽力补报一次最新状态（幂等）。
func (c *SkillController) Close(ctx context.Context) error {
	if c == nil {
		return nil
	}
	c.runMu.Lock()
	if c.closed {
		c.runMu.Unlock()
		return nil
	}
	wasStarted := c.started
	cancelLoop := c.cancelLoop
	c.closed = true
	c.runMu.Unlock()

	if cancelLoop != nil {
		cancelLoop()
	}
	c.wg.Wait()

	if wasStarted && c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
		flushTimeout := 2 * time.Second
		if ctx != nil {
			if deadline, ok := ctx.Deadline(); ok {
				if rem := time.Until(deadline); rem > 0 && rem < flushTimeout {
					flushTimeout = rem
				}
			}
		}
		flushCtx, cancel := context.WithTimeout(context.Background(), flushTimeout)
		_, _ = c.ReportNow(flushCtx)
		cancel()
	}
	return nil
}

func (c *SkillController) isClosed() bool {
	c.runMu.Lock()
	defer c.runMu.Unlock()
	return c.closed
}

// TriggerSync 非阻塞触发一次异步技能配置同步（如收到 WS skill_config_updated 事件时调用）。
func (c *SkillController) TriggerSync() {
	if c == nil || c.isClosed() {
		return
	}
	select {
	case c.syncCh <- struct{}{}:
	default:
	}
}

func (c *SkillController) signalReport() {
	if c == nil || c.isClosed() {
		return
	}
	select {
	case c.reportCh <- struct{}{}:
	default:
	}
}

func (c *SkillController) signalImmediateReport() {
	if c == nil || c.isClosed() {
		return
	}
	select {
	case c.immediateReportCh <- struct{}{}:
	default:
	}
}

func (c *SkillController) runSyncLoop(ctx context.Context) {
	defer c.wg.Done()
	interval := c.SyncInterval
	if interval <= 0 {
		interval = defaultSkillSyncInterval
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	doSync := func(label string) {
		if c.isClosed() {
			return
		}
		syncCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
		_, _, err := c.SyncNow(syncCtx)
		cancel()
		if err != nil && !errors.Is(err, context.Canceled) {
			c.log().Warn(label, "错误", c.redactText(err.Error()))
		}
	}

	for {
		select {
		case <-ctx.Done():
			return
		case <-c.syncCh:
			doSync("拉取并收敛技能配置失败（保留本地缓存继续运行）")
		case <-ticker.C:
			doSync("定时同步技能配置失败（保留本地缓存继续运行）")
		}
	}
}

func (c *SkillController) runReportLoop(ctx context.Context) {
	defer c.wg.Done()
	interval := c.ReportInterval
	if interval <= 0 {
		interval = defaultSkillReportInterval
	}
	debounce := c.ReportDebounce
	if debounce <= 0 {
		debounce = defaultSkillReportDebounce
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
		if c.rep == nil || c.cfg == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
			return
		}
		repCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		_, err := c.ReportNow(repCtx)
		cancel()
		if err != nil && !errors.Is(err, context.Canceled) {
			c.log().Warn("上报本机技能状态失败", "错误", c.redactText(err.Error()))
		}
	}

	for {
		select {
		case <-ctx.Done():
			return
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

// SyncNow 立即向中心服务端拉取版本化技能同步信封（支持 304），下载缺失归档并在本机执行 Fail-Closed 收敛。
func (c *SkillController) SyncNow(ctx context.Context) (apitypes.SkillMachineStatus, bool, error) {
	if c == nil {
		return apitypes.SkillMachineStatus{}, false, fmt.Errorf("skill controller not initialized")
	}
	if ctx == nil {
		ctx = context.Background()
	}

	c.opMu.Lock()
	defer c.opMu.Unlock()

	if c.rep == nil || c.cfg == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
		// 离线/单机 CLI 模式：按已有本地缓存收敛或刷新本机状态。
		cached := c.currentEnvelope()
		if cached != nil {
			_, status, err := c.reconcileLocked(ctx, cached, false)
			return status, true, err
		}
		return c.buildStatusLocked(nil, nil, nil, ""), true, nil
	}

	sinceVer := c.SyncedVersion()
	env, notModified, err := c.rep.SyncSkillsConfig(ctx, sinceVer)
	if err != nil {
		c.stateMu.Lock()
		c.lastSyncErr = c.redactText(err.Error())
		c.stateMu.Unlock()
		return c.currentStatusLocked(), false, err
	}

	if notModified {
		cached := c.currentEnvelope()
		c.stateMu.RLock()
		needReconcile := cached != nil && (!c.hasReconciled || c.reconciledVer != cached.Version || len(c.lastStatus.PendingBundles) > 0)
		c.stateMu.RUnlock()
		if needReconcile {
			_, status, rerr := c.reconcileLocked(ctx, cached, false)
			if rerr != nil {
				return status, true, rerr
			}
			c.signalImmediateReport()
			return status, true, nil
		}
		now := time.Now().UTC()
		c.stateMu.Lock()
		c.lastSyncErr = ""
		c.lastSyncedAt = &now
		c.lastStatus.LastError = ""
		c.lastStatus.LastSyncedAt = &now
		if c.lastStatus.SyncState == apitypes.SkillSyncStateError {
			switch {
			case len(c.lastConflicts) > 0:
				c.lastStatus.SyncState = apitypes.SkillSyncStateConflict
			case len(c.lastStatus.PendingBundles) > 0:
				c.lastStatus.SyncState = apitypes.SkillSyncStatePending
			default:
				c.lastStatus.SyncState = apitypes.SkillSyncStateSynced
			}
		}
		c.stateMu.Unlock()
		return c.currentStatusLocked(), true, nil
	}

	if err := saveSkillSyncEnvelopeCache(c.cachePath, env); err != nil {
		c.log().Warn("写入本地技能离线同步缓存失败", "缓存路径", c.cachePath, "错误", c.redactText(err.Error()))
	}

	c.envMu.Lock()
	c.lastEnv = cloneSkillSyncEnvelope(env)
	c.syncedVersion = env.Version
	c.envMu.Unlock()

	_, status, rerr := c.reconcileLocked(ctx, env, false)
	c.signalImmediateReport()
	return status, false, rerr
}

// ReportNow 向中心服务端上报本机最新技能扫描与落盘快照，并在服务端版本领先时自动唤醒同步。
func (c *SkillController) ReportNow(ctx context.Context) (apitypes.SkillReportResponse, error) {
	if c == nil || c.rep == nil || c.cfg == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
		return apitypes.SkillReportResponse{}, nil
	}
	if ctx == nil {
		ctx = context.Background()
	}

	c.reportOpMu.Lock()
	defer c.reportOpMu.Unlock()

	status := c.CurrentStatus()
	req := apitypes.SkillReportRequest{
		MachineID:   c.cfg.MachineID,
		MachineName: c.cfg.MachineName,
		Platform:    effectiveMonitorPlatform(c.cfg),
		ReportedAt:  time.Now().UTC(),
		Status:      status,
	}

	resp, err := c.rep.ReportSkillsStatus(ctx, req)
	if err != nil {
		return resp, err
	}
	if resp.ConfigVersion > c.SyncedVersion() && !c.isClosed() {
		c.TriggerSync()
	}
	return resp, nil
}

// CurrentStatus 返回本机最新聚合的技能运行态摘要（尚未执行过同步时即时探测磁盘现状）。
func (c *SkillController) CurrentStatus() apitypes.SkillMachineStatus {
	if c == nil {
		return apitypes.SkillMachineStatus{}
	}
	c.stateMu.RLock()
	if c.lastStatus.MachineID != "" || !c.lastStatus.UpdatedAt.IsZero() {
		st := c.lastStatus
		c.stateMu.RUnlock()
		return st
	}
	c.stateMu.RUnlock()

	c.opMu.Lock()
	defer c.opMu.Unlock()
	return c.currentStatusLocked()
}

// currentStatusLocked 供已持有 c.opMu 的路径读取最新状态，避免在尚未初始化时重入 c.opMu 死锁。
func (c *SkillController) currentStatusLocked() apitypes.SkillMachineStatus {
	c.stateMu.RLock()
	if c.lastStatus.MachineID != "" || !c.lastStatus.UpdatedAt.IsZero() {
		st := c.lastStatus
		c.stateMu.RUnlock()
		return st
	}
	c.stateMu.RUnlock()
	return c.buildStatusLocked(c.currentEnvelope(), nil, nil, "")
}

// PreviewOrApply 执行只读差异预览（dryRun=true）或立即按当前期望状态落盘收敛（dryRun=false）。
func (c *SkillController) PreviewOrApply(ctx context.Context, dryRun bool) (apitypes.SkillPreviewApplyResult, error) {
	return c.PreviewOrApplyTarget(ctx, dryRun, 0)
}

// PreviewOrApplyTarget 当 targetVersion 领先本地已同步版本（或本地无缓存）时先从服务端拉取最新期望信封，
// 再单次执行只读差异预览（dryRun=true，不写缓存与磁盘）或落盘收敛（dryRun=false），避免二次收敛吞掉真实动作与计数。
func (c *SkillController) PreviewOrApplyTarget(ctx context.Context, dryRun bool, targetVersion int64) (apitypes.SkillPreviewApplyResult, error) {
	if c == nil {
		return apitypes.SkillPreviewApplyResult{}, fmt.Errorf("skill controller not initialized")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	c.opMu.Lock()
	defer c.opMu.Unlock()

	env := c.currentEnvelope()
	if (env == nil || targetVersion > c.SyncedVersion()) &&
		c.rep != nil && c.cfg != nil && strings.TrimSpace(c.cfg.ServerURL) != "" {
		syncCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
		fetched, notModified, err := c.rep.SyncSkillsConfig(syncCtx, c.SyncedVersion())
		cancel()
		if err != nil {
			return apitypes.SkillPreviewApplyResult{}, fmt.Errorf("sync skill config: %w", err)
		}
		if !notModified && fetched != nil {
			env = cloneSkillSyncEnvelope(fetched)
			if !dryRun {
				if err := saveSkillSyncEnvelopeCache(c.cachePath, fetched); err != nil {
					c.log().Warn("写入本地技能离线同步缓存失败", "缓存路径", c.cachePath, "错误", c.redactText(err.Error()))
				}
				c.envMu.Lock()
				c.lastEnv = cloneSkillSyncEnvelope(fetched)
				c.syncedVersion = fetched.Version
				c.envMu.Unlock()
			}
		}
	}

	if env == nil {
		env = &apitypes.SkillConfigSyncEnvelope{
			MachineID: c.machineID(),
			Settings:  apitypes.DefaultSkillSettings(),
		}
	}
	res, _, err := c.reconcileLocked(ctx, env, dryRun)
	if !dryRun && err == nil {
		c.signalImmediateReport()
	}
	return res, err
}

// reconcileLocked 对比服务端期望信封与本机磁盘状态，下载缺失归档并执行五态安全收敛或只读预览。
// 调用方必须持有 c.opMu。
func (c *SkillController) reconcileLocked(
	ctx context.Context,
	env *apitypes.SkillConfigSyncEnvelope,
	dryRun bool,
) (apitypes.SkillPreviewApplyResult, apitypes.SkillMachineStatus, error) {
	if env == nil {
		env = &apitypes.SkillConfigSyncEnvelope{
			MachineID: c.machineID(),
			Settings:  apitypes.DefaultSkillSettings(),
		}
	}
	if !dryRun && c.storeDir != "" {
		_ = os.MkdirAll(c.storeDir, 0o755)
	}

	machineID := c.machineID()
	clientEnv := c.effectiveClientsEnv(env)
	projects := c.projectBindingsFromEnvelope(env)
	report := skillclients.DiscoverTargets(clientEnv, skillclients.DiscoverOptions{
		Projects:         projects,
		IncludeOrca:      true,
		IncludeWSL:       true,
		IncludeUniversal: true,
	})

	ledger, err := skills.LoadOwnershipLedger(c.ownershipPath)
	if err != nil {
		c.log().Warn("加载本机技能所有权账本失败，将使用空账本继续（Fail-Closed）", "路径", c.ownershipPath, "错误", err)
		ledger = skills.NewOwnershipLedger()
	}

	// 1. 整理本机适用的技能记录索引
	skillsByID := make(map[string]apitypes.SkillRecord, len(env.Skills))
	for _, rec := range env.Skills {
		if !apitypes.ValidSkillSlug(rec.Slug) {
			continue
		}
		if rec.Scope == apitypes.SkillScopeDeviceLocal &&
			strings.TrimSpace(rec.MachineID) != "" &&
			strings.TrimSpace(rec.MachineID) != machineID {
			continue
		}
		skillsByID[rec.ID] = rec
	}

	// 2. 合并本机生效的分配矩阵（单机规则覆盖通配规则）并解析本机已添加接管的代理清单
	effectiveAssignments := resolveMachineAssignments(env.Assignments, machineID)
	managedSet := managedClientsForMachine(env, machineID)

	// 3. 收集所有启用分配引用的技能并按需下载缺失归档至本地中央库 <dataDir>/store/<slug>/
	neededSkillIDs := make(map[string]bool)
	for _, a := range effectiveAssignments {
		if a.Enabled && isClientManaged(a.ClientID, managedSet, env.Settings) {
			neededSkillIDs[a.SkillID] = true
		}
	}
	for id, rec := range skillsByID {
		if rec.Enabled && rec.Scope == apitypes.SkillScopeGlobal {
			neededSkillIDs[id] = true
		}
	}

	var pendingBundles []string
	pendingSet := make(map[string]bool)
	bundleOpts := bundleOptionsFromSettings(env.Settings)
	readyCentralDirs := make(map[string]string, len(neededSkillIDs))

	sortedSkillIDs := make([]string, 0, len(neededSkillIDs))
	for id := range neededSkillIDs {
		sortedSkillIDs = append(sortedSkillIDs, id)
	}
	sort.Strings(sortedSkillIDs)

	for _, sid := range sortedSkillIDs {
		rec, ok := skillsByID[sid]
		if !ok || !rec.Enabled {
			continue
		}
		centralDir := filepath.Join(c.storeDir, rec.Slug)
		ready, err := c.ensureCentralSkillLocked(ctx, rec, centralDir, bundleOpts, dryRun)
		if err != nil {
			c.log().Warn("准备中央库技能包失败", "技能", rec.Slug, "归档哈希", rec.BundleSHA256, "错误", c.redactText(err.Error()))
		}
		if ready {
			readyCentralDirs[sid] = centralDir
		} else if rec.BundleSHA256 != "" && !pendingSet[rec.BundleSHA256] {
			pendingSet[rec.BundleSHA256] = true
			pendingBundles = append(pendingBundles, rec.BundleSHA256)
		}
	}

	// 4. 逐条执行或预览启用分配的部署计划，同时登记本轮期望存活的 (canonicalKey, refID) 集合
	actions := make([]apitypes.SkillApplyAction, 0)
	conflicts := make([]apitypes.SkillConflict, 0)
	desiredRefs := make(map[string]map[string]bool) // canonicalKey -> refID -> true

	addDesiredRef := func(canonKey, refID string) {
		if canonKey == "" || refID == "" {
			return
		}
		if desiredRefs[canonKey] == nil {
			desiredRefs[canonKey] = make(map[string]bool)
		}
		desiredRefs[canonKey][refID] = true
	}

	appliedCount := 0
	skippedCount := 0

	for _, a := range effectiveAssignments {
		if !a.Enabled {
			continue
		}
		if !isClientManaged(a.ClientID, managedSet, env.Settings) {
			skippedCount++
			continue
		}
		rec, ok := skillsByID[a.SkillID]
		if !ok || !rec.Enabled {
			continue
		}
		centralDir, ready := readyCentralDirs[rec.ID]
		if !ready {
			skippedCount++
			continue
		}

		matchedTargets := matchAssignmentTargets(a, report.AllTargets, env.Settings)
		if len(matchedTargets) == 0 {
			skippedCount++
			continue
		}

		for _, tgt := range matchedTargets {
			spec, _ := skillclients.LookupSpec(clientEnv, tgt.ClientID)
			// 项目级写入二次守卫：必须为已显式开启写入的项目绑定，且绝不触碰 .gitignore。
			if tgt.Origin == skillclients.OriginProject {
				if _, err := skillclients.ValidateTargetRoot(clientEnv, tgt.ClientID, tgt.Path, true, projects...); err != nil {
					skippedCount++
					continue
				}
			}

			desiredMode := resolveEffectiveDeployMode(spec, tgt, rec, a, env.Settings)
			tk := skillTargetKey(tgt)
			refID := skillTargetRefID(tgt)
			targetPath := filepath.Join(tgt.Path, rec.Slug)
			canonKey := skills.CanonicalTargetKey(tgt.Path, rec.Slug)
			addDesiredRef(canonKey, refID)

			deployReq := skills.DeployRequest{
				SkillID:         rec.ID,
				SkillSlug:       rec.Slug,
				ClientID:        tgt.ClientID,
				TargetKey:       tk,
				RefID:           refID,
				SkillsParentDir: tgt.Path,
				CentralSkillDir: centralDir,
				DeployMode:      desiredMode,
				CrossBoundary:   tgt.CrossBoundary,
				BundleSHA256:    rec.BundleSHA256,
				SourceVersion:   rec.Version,
			}

			unlock := skillclients.AcquirePathLock(targetPath, clientEnv.EffectiveGOOS())
			if dryRun {
				plan, perr := skills.PlanDeploy(deployReq, ledger)
				unlock()
				if perr != nil {
					skippedCount++
					continue
				}
				act := apitypes.SkillApplyAction{
					SkillID:        rec.ID,
					SkillSlug:      rec.Slug,
					ClientID:       tgt.ClientID,
					TargetKey:      tk,
					TargetPath:     plan.TargetPath,
					Action:         plan.Action,
					DeployMode:     plan.DesiredDeployMode,
					PreviousState:  plan.PreviousState,
					SharedRefCount: ledger.ActiveRefCount(plan.CanonicalKey),
					Reason:         plan.Reason,
				}
				if plan.Conflict != nil {
					cp := *plan.Conflict
					cp.MachineID = machineID
					conflicts = append(conflicts, cp)
				}
				actions = append(actions, act)
				continue
			}

			res, aerr := skills.ApplyDeploy(deployReq, ledger)
			unlock()
			if aerr != nil {
				c.log().Warn("部署技能至代理目录失败",
					"技能", rec.Slug,
					"代理", tgt.ClientID,
					"目标路径", targetPath,
					"错误", c.redactText(aerr.Error()),
				)
				skippedCount++
				continue
			}

			if res.Applied {
				appliedCount++
			}
			if res.Conflict != nil {
				cp := *res.Conflict
				cp.MachineID = machineID
				conflicts = append(conflicts, cp)
			}
			actions = append(actions, apitypes.SkillApplyAction{
				SkillID:        rec.ID,
				SkillSlug:      rec.Slug,
				ClientID:       tgt.ClientID,
				TargetKey:      tk,
				TargetPath:     res.TargetPath,
				Action:         res.Action,
				DeployMode:     res.EffectiveMode,
				PreviousState:  res.PreviousState,
				ResultState:    res.ResultState,
				SharedRefCount: res.SharedRefCount,
				Reason:         res.Reason,
			})
		}
	}

	// 5. 清理已被关闭或取消分配的历史受管引用（走共享物理目录引用计数仲裁，绝不误删未托管或仍在被其他代理使用的技能）
	type staleRef struct {
		canonKey string
		entry    skills.OwnershipEntry
		refID    string
	}
	var staleRefs []staleRef
	canonKeys := make([]string, 0, len(ledger.Entries))
	for k := range ledger.Entries {
		canonKeys = append(canonKeys, k)
	}
	sort.Strings(canonKeys)
	for _, k := range canonKeys {
		ent := ledger.Entries[k]
		if ent == nil {
			continue
		}
		for _, refID := range ent.Refs {
			if !desiredRefs[k][refID] {
				staleRefs = append(staleRefs, staleRef{canonKey: k, entry: *ent, refID: refID})
			}
		}
	}

	for _, sr := range staleRefs {
		if !apitypes.ValidSkillSlug(sr.entry.SkillSlug) || strings.TrimSpace(sr.entry.TargetPath) == "" {
			continue
		}
		clientID, tk := splitSkillRefID(sr.refID)
		parentDir := filepath.Dir(sr.entry.TargetPath)
		centralDir := sr.entry.CentralPath
		if centralDir == "" {
			centralDir = filepath.Join(c.storeDir, sr.entry.SkillSlug)
		}

		// 白名单路径防护：仅移除仍处于合法目标根目录内的受管条目。
		if _, err := skillclients.ValidateTargetRoot(clientEnv, clientID, parentDir, false, projects...); err != nil {
			skippedCount++
			continue
		}

		rmReq := skills.RemoveRequest{
			SkillID:         sr.entry.SkillID,
			SkillSlug:       sr.entry.SkillSlug,
			ClientID:        clientID,
			TargetKey:       tk,
			RefID:           sr.refID,
			SkillsParentDir: parentDir,
			CentralSkillDir: centralDir,
		}

		unlock := skillclients.AcquirePathLock(sr.entry.TargetPath, clientEnv.EffectiveGOOS())
		if dryRun {
			plan, perr := skills.PlanRemove(rmReq, ledger)
			unlock()
			if perr != nil {
				skippedCount++
				continue
			}
			if plan.Conflict != nil {
				cp := *plan.Conflict
				cp.MachineID = machineID
				conflicts = append(conflicts, cp)
			}
			actions = append(actions, apitypes.SkillApplyAction{
				SkillID:        sr.entry.SkillID,
				SkillSlug:      sr.entry.SkillSlug,
				ClientID:       clientID,
				TargetKey:      tk,
				TargetPath:     plan.TargetPath,
				Action:         plan.Action,
				PreviousState:  plan.PreviousState,
				SharedRefCount: len(plan.OtherRefs),
				Reason:         plan.Reason,
			})
			continue
		}

		// 删除最后一个受管引用且将真正移除磁盘对象前，先保留一份 before_remove 滚动快照以支持回滚。
		var beforeRemoveSnapID string
		if rmPlan, perr := skills.PlanRemove(rmReq, ledger); perr == nil && rmPlan != nil && rmPlan.Action == apitypes.SkillApplyActionRemove {
			unlock()
			if snap, serr := skillclients.CreateSnapshot(clientEnv, c.snapshotDir, skillclients.SnapshotRequest{
				ClientID:  clientID,
				RootPath:  parentDir,
				SkillName: sr.entry.SkillSlug,
				Reason:    "before_remove:" + sr.entry.SkillID,
				Kind:      skillclients.SnapshotKindBeforeRemove,
				Projects:  projects,
			}); serr == nil {
				beforeRemoveSnapID = snap.ID
			} else {
				c.log().Warn("删除前创建技能滚动快照失败（继续按 Fail-Closed 校验移除）",
					"技能", sr.entry.SkillSlug,
					"路径", sr.entry.TargetPath,
					"错误", serr,
				)
			}
			unlock = skillclients.AcquirePathLock(sr.entry.TargetPath, clientEnv.EffectiveGOOS())
		}

		res, rerr := skills.ApplyRemove(rmReq, ledger)
		unlock()
		if rerr != nil {
			c.log().Warn("移除已停用技能失败", "技能", sr.entry.SkillSlug, "路径", sr.entry.TargetPath, "错误", rerr)
			skippedCount++
			continue
		}
		if res.RemovedFromFS || res.Action == apitypes.SkillApplyActionDecrementRef {
			appliedCount++
		}
		if res.Conflict != nil {
			cp := *res.Conflict
			cp.MachineID = machineID
			conflicts = append(conflicts, cp)
		}
		snapIDForAction := ""
		if res.RemovedFromFS {
			snapIDForAction = beforeRemoveSnapID
		}
		actions = append(actions, apitypes.SkillApplyAction{
			SkillID:        sr.entry.SkillID,
			SkillSlug:      sr.entry.SkillSlug,
			ClientID:       clientID,
			TargetKey:      tk,
			TargetPath:     res.TargetPath,
			Action:         res.Action,
			PreviousState:  res.PreviousState,
			ResultState:    res.ResultState,
			SharedRefCount: res.SharedRefCount,
			SnapshotID:     snapIDForAction,
			Reason:         res.Reason,
		})
	}

	if !dryRun {
		if err := skills.SaveOwnershipLedger(c.ownershipPath, ledger); err != nil {
			c.log().Warn("持久化技能所有权账本失败", "路径", c.ownershipPath, "错误", err)
		}
	}

	previewRes := apitypes.SkillPreviewApplyResult{
		OK:            true,
		DryRun:        dryRun,
		ConfigVersion: env.Version,
		Actions:       actions,
		Conflicts:     conflicts,
		AppliedCount:  appliedCount,
		ConflictCount: len(conflicts),
		SkippedCount:  skippedCount,
	}

	var status apitypes.SkillMachineStatus
	if !dryRun {
		now := time.Now().UTC()
		status = c.buildStatusLocked(env, conflicts, pendingBundles, "")
		status.LastSyncedAt = &now
		c.stateMu.Lock()
		c.lastStatus = status
		c.lastConflicts = append([]apitypes.SkillConflict(nil), conflicts...)
		c.lastSyncErr = ""
		c.lastSyncedAt = &now
		c.reconciledVer = env.Version
		c.hasReconciled = true
		c.stateMu.Unlock()
	} else {
		status = c.currentStatusLocked()
	}

	return previewRes, status, nil
}

// ensureCentralSkillLocked 确保 <storeDir>/<slug>/ 存在且与期望 TreeSHA256 一致；
// 若本地缺失或版本落后，从服务端按内容寻址 SHA-256 流式下载并安全解包后原子替换。
func (c *SkillController) ensureCentralSkillLocked(
	ctx context.Context,
	rec apitypes.SkillRecord,
	centralDir string,
	opts skills.BundleOptions,
	dryRun bool,
) (bool, error) {
	if st, err := os.Stat(centralDir); err == nil && st.IsDir() {
		if rec.TreeSHA256 == "" {
			return true, nil
		}
		if h, herr := skills.HashDir(centralDir); herr == nil && h.TreeSHA256 == rec.TreeSHA256 {
			return true, nil
		}
	}

	if dryRun {
		// 预览阶段不下载落盘，若本地已有旧版则可用于对比；彻底缺失则返回 false 记为待下载。
		if st, err := os.Stat(centralDir); err == nil && st.IsDir() {
			return true, nil
		}
		return false, nil
	}

	if strings.TrimSpace(rec.BundleSHA256) == "" || c.rep == nil || c.cfg == nil || strings.TrimSpace(c.cfg.ServerURL) == "" {
		if st, err := os.Stat(centralDir); err == nil && st.IsDir() {
			return true, nil
		}
		return false, nil
	}

	data, err := c.rep.DownloadSkillBundle(ctx, rec.BundleSHA256, opts.MaxCompressedBytes)
	if err != nil {
		return false, err
	}

	if err := os.MkdirAll(c.storeDir, 0o755); err != nil {
		return false, err
	}
	stagedDir := filepath.Join(c.storeDir, fmt.Sprintf(".%s.unpack.%d", rec.Slug, time.Now().UnixNano()))
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.RemoveAll(stagedDir)
		}
	}()

	meta, err := skills.UnpackTarGz(bytes.NewReader(data), stagedDir, &opts)
	if err != nil {
		return false, fmt.Errorf("unpack skill bundle %s: %w", rec.BundleSHA256, err)
	}
	if rec.TreeSHA256 != "" && meta.TreeSHA256 != "" && meta.TreeSHA256 != rec.TreeSHA256 {
		return false, fmt.Errorf("unpacked tree sha256 mismatch for %s: got %s, want %s", rec.Slug, meta.TreeSHA256, rec.TreeSHA256)
	}

	if err := atomicSwapDirectory(stagedDir, centralDir); err != nil {
		return false, fmt.Errorf("install central skill %q: %w", rec.Slug, err)
	}
	cleanup = false
	return true, nil
}

// buildStatusLocked 汇总本机技能中央库、代理扫描目录、冲突列表与快照数量，生成上报状态结构体。
func (c *SkillController) buildStatusLocked(
	env *apitypes.SkillConfigSyncEnvelope,
	conflicts []apitypes.SkillConflict,
	pendingBundles []string,
	lastErr string,
) apitypes.SkillMachineStatus {
	clientEnv := c.effectiveClientsEnv(env)
	projects := c.projectBindingsFromEnvelope(env)
	report := skillclients.DiscoverTargets(clientEnv, skillclients.DiscoverOptions{
		Projects:         projects,
		IncludeOrca:      true,
		IncludeWSL:       true,
		IncludeUniversal: true,
	})

	ledger, err := skills.LoadOwnershipLedger(c.ownershipPath)
	if err != nil {
		ledger = skills.NewOwnershipLedger()
	}

	var settings apitypes.SkillSettings
	if env != nil {
		settings = env.Settings
	} else {
		settings = apitypes.DefaultSkillSettings()
	}
	managedSet := managedClientsForMachine(env, c.machineID())
	relevantPeers := collectRelevantPeerClients(report.AllTargets, managedSet)

	clientsOut := make([]apitypes.SkillClientStatus, 0, len(report.AllTargets))
	seenManagedPaths := make(map[string]struct{})
	seenUnmanagedPaths := make(map[string]struct{})
	conflictCountByKey := make(map[string]int, len(conflicts))
	for _, cf := range conflicts {
		k := cf.ClientID + "\x00" + cf.TargetKey
		conflictCountByKey[k]++
	}

	var universalTarget *skillclients.SkillTargetRoot
	for i := range report.AllTargets {
		t := &report.AllTargets[i]
		if t.Universal && t.Scope == skillclients.ScopeGlobal && t.Origin == skillclients.OriginNative {
			universalTarget = t
			break
		}
	}

	recordUniqueSkillCounts := func(cs apitypes.SkillClientStatus) {
		parent := cs.CanonicalDir
		if strings.TrimSpace(parent) == "" {
			parent = cs.SkillsDir
		}
		for _, d := range cs.DeployedSkills {
			key := skills.CanonicalTargetKey(parent, d.Slug)
			if key == "" {
				key = d.Path
			}
			if isManagedDeployedState(d.State) {
				seenManagedPaths[key] = struct{}{}
			} else {
				seenUnmanagedPaths[key] = struct{}{}
			}
		}
	}

	for _, tgt := range report.AllTargets {
		// 通用共享目录（~/.agents/skills）单独收敛为 universal_dir，不再在每个代理下重复铺卡片。
		if tgt.Universal && !tgt.Primary {
			continue
		}
		tk := skillTargetKey(tgt)
		cc := conflictCountByKey[tgt.ClientID+"\x00"+tk]
		isManaged := isClientManaged(tgt.ClientID, managedSet, settings)
		if !isManaged && cc == 0 {
			continue
		}
		// 对已接管代理，主目录始终展示；非主变体（如 CLI/Orca/WSL/项目）仅在已安装或存在时展示。
		if !tgt.Primary && !tgt.Installed && !tgt.Exists && cc == 0 {
			continue
		}
		cs := c.inspectClientTargetStatus(clientEnv, tgt, env, ledger, cc)
		cs.Managed = isManaged
		cs.Universal = tgt.Universal
		cs.SharedWithClients = filterPeerClients(cs.SharedWithClients, tgt.ClientID, relevantPeers)
		recordUniqueSkillCounts(cs)
		clientsOut = append(clientsOut, cs)
	}

	var universalDir *apitypes.SkillClientStatus
	if universalTarget != nil && (universalTarget.Exists || settings.SyncUniversalGlobalDir) {
		u := c.inspectUniversalDirStatus(clientEnv, *universalTarget, env, ledger, relevantPeers, settings.SyncUniversalGlobalDir)
		universalDir = &u
		if u.Managed {
			recordUniqueSkillCounts(u)
		}
	}

	deployedCount := len(seenManagedPaths)
	unmanagedCount := len(seenUnmanagedPaths)

	managedSkillCount := len(c.ListLocalStoreSkills())
	snapCount := 0
	if snaps, err := skillclients.ListSnapshots(c.snapshotDir, ""); err == nil {
		snapCount = len(snaps)
	}

	syncState := apitypes.SkillSyncStateSynced
	switch {
	case strings.TrimSpace(lastErr) != "":
		syncState = apitypes.SkillSyncStateError
	case len(conflicts) > 0:
		syncState = apitypes.SkillSyncStateConflict
	case len(pendingBundles) > 0:
		syncState = apitypes.SkillSyncStatePending
	}

	var cfgVer int64
	var cfgHash string
	if env != nil {
		cfgVer = env.Version
		cfgHash = env.ConfigHash
	}

	c.stateMu.RLock()
	lastSyncedAt := c.lastSyncedAt
	if lastErr == "" {
		lastErr = c.lastSyncErr
	}
	c.stateMu.RUnlock()

	if lastErr != "" && syncState == apitypes.SkillSyncStateSynced {
		syncState = apitypes.SkillSyncStateError
	}

	return apitypes.SkillMachineStatus{
		MachineID:         c.machineID(),
		MachineName:       c.machineName(),
		Platform:          effectiveMonitorPlatform(c.cfg),
		Online:            true,
		SyncState:         syncState,
		ConfigVersion:     cfgVer,
		ConfigHash:        cfgHash,
		CentralStoreDir:   c.storeDir,
		ManagedSkillCount: managedSkillCount,
		DeployedCount:     deployedCount,
		UnmanagedCount:    unmanagedCount,
		ConflictCount:     len(conflicts),
		SnapshotCount:     snapCount,
		PendingBundles:    pendingBundles,
		Clients:           clientsOut,
		UniversalDir:      universalDir,
		Conflicts:         conflicts,
		LastError:         lastErr,
		LastSyncedAt:      lastSyncedAt,
		UpdatedAt:         time.Now().UTC(),
	}
}

func (c *SkillController) inspectClientTargetStatus(
	clientEnv skillclients.Env,
	tgt skillclients.SkillTargetRoot,
	env *apitypes.SkillConfigSyncEnvelope,
	ledger *skills.OwnershipLedger,
	conflictCount int,
) apitypes.SkillClientStatus {
	spec, _ := skillclients.LookupSpec(clientEnv, tgt.ClientID)
	tk := skillTargetKey(tgt)
	refID := skillTargetRefID(tgt)

	cs := apitypes.SkillClientStatus{
		ClientID:            tgt.ClientID,
		DisplayName:         tgt.DisplayName,
		TargetKey:           tk,
		Environment:         mapOriginToEnvironment(tgt.Origin),
		AccountLabel:        targetAccountLabel(tgt),
		Installed:           tgt.Installed,
		Universal:           tgt.Universal,
		CrossBoundary:       tgt.CrossBoundary,
		SkillsDir:           tgt.Path,
		CanonicalDir:        tgt.CanonicalPath,
		SharedWithClients:   append([]string(nil), tgt.SharedWithClients...),
		DefaultDeployMode:   string(spec.DefaultDeployMode),
		EffectiveDeployMode: string(tgt.EffectiveMode),
		ConflictCount:       conflictCount,
		ReloadHint:          spec.ReloadHint,
		Notes:               spec.Notes,
		ProjectID:           tgt.ProjectID,
	}
	if env != nil && env.Settings.AgentDeployModes != nil {
		if ov, ok := env.Settings.AgentDeployModes[tgt.ClientID]; ok && strings.TrimSpace(ov) != "" {
			cs.EffectiveDeployMode = string(skillclients.EffectiveDeployMode(spec, tgt.Scope, tgt.CrossBoundary, skillclients.DeployMode(ov)))
		}
	}

	discovered, err := skillclients.ScanSkillsInRoot(tgt, c.storeDir)
	if err != nil {
		return cs
	}

	deployed := make([]apitypes.SkillDeployedItem, 0, len(discovered))
	for _, d := range discovered {
		slug := skillSlugFromDiscoveredName(d.Name)
		centralDir := filepath.Join(c.storeDir, slug)
		insp, ierr := skills.InspectTarget(d.Path, centralDir, ledger, refID)
		state := apitypes.SkillTargetStateUnmanagedExternal
		deployMode := "external"
		treeHash := ""
		skillID := ""
		if d.Manifest != nil {
			skillID = d.Manifest.SkillID
		}
		if ierr == nil && insp != nil {
			state = insp.State
			if insp.DeployMode != "" {
				deployMode = insp.DeployMode
			}
			treeHash = insp.CurrentTreeSHA256
			if insp.Manifest != nil && insp.Manifest.SkillID != "" {
				skillID = insp.Manifest.SkillID
			}
		} else if d.Managed {
			state = apitypes.SkillTargetStateManagedClean
			if d.IsSymlink {
				deployMode = apitypes.SkillDeployModeSymlink
			} else if d.IsJunction {
				deployMode = apitypes.SkillDeployModeJunction
			} else {
				deployMode = apitypes.SkillDeployModeCopy
			}
		}

		if state == apitypes.SkillTargetStateManagedClean || state == apitypes.SkillTargetStateManagedDirty || state == apitypes.SkillTargetStateSharedByOtherAgent {
			cs.ManagedCount++
		} else {
			cs.UnmanagedCount++
		}
		deployed = append(deployed, apitypes.SkillDeployedItem{
			SkillID:    skillID,
			Slug:       d.Name,
			Path:       d.Path,
			State:      state,
			DeployMode: deployMode,
			TreeSHA256: treeHash,
			ReadOnly:   d.ReadOnly,
		})
	}
	cs.DeployedSkills = deployed
	return cs
}

// LocalStoreSkill 描述本地中央库 ~/.qingya/skills/store/<slug>/ 中的技能摘要（供 CLI 与离线状态使用）。
type LocalStoreSkill struct {
	Slug        string `json:"slug"`
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	Path        string `json:"path"`
	TreeSHA256  string `json:"tree_sha256,omitempty"`
	FileCount   int    `json:"file_count"`
	TotalBytes  int64  `json:"total_bytes"`
	Scope       string `json:"scope,omitempty"`
	RecordID    string `json:"record_id,omitempty"`
}

// ListLocalStoreSkills 列出本地中央受管库目录中的全部技能。
func (c *SkillController) ListLocalStoreSkills() []LocalStoreSkill {
	if c == nil || strings.TrimSpace(c.storeDir) == "" {
		return []LocalStoreSkill{}
	}
	entries, err := os.ReadDir(c.storeDir)
	if err != nil {
		return []LocalStoreSkill{}
	}

	recordsBySlug := map[string]apitypes.SkillRecord{}
	if env := c.currentEnvelope(); env != nil {
		for _, r := range env.Skills {
			recordsBySlug[r.Slug] = r
		}
	}

	out := make([]LocalStoreSkill, 0, len(entries))
	for _, ent := range entries {
		name := ent.Name()
		if name == "" || strings.HasPrefix(name, ".") {
			continue
		}
		ok, _ := skillclients.IsTraversableDirEntry(c.storeDir, ent, os.Stat)
		if !ok {
			continue
		}
		skillDir := filepath.Join(c.storeDir, name)
		item := LocalStoreSkill{
			Slug: name,
			Name: name,
			Path: skillDir,
		}
		if parsed, perr := skills.ParseSkillFile(filepath.Join(skillDir, skillclients.SkillMarkdownFilename)); perr == nil && parsed != nil {
			if strings.TrimSpace(parsed.Frontmatter.Name) != "" {
				item.Name = parsed.Frontmatter.Name
			}
			item.Description = parsed.Frontmatter.Description
		}
		if h, herr := skills.HashDir(skillDir); herr == nil && h != nil {
			item.TreeSHA256 = h.TreeSHA256
			item.FileCount = h.FileCount
			item.TotalBytes = h.TotalBytes
		}
		if rec, found := recordsBySlug[name]; found {
			item.Scope = rec.Scope
			item.RecordID = rec.ID
			if item.Description == "" {
				item.Description = rec.Description
			}
		}
		out = append(out, item)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].Slug < out[j].Slug
	})
	return out
}

func (c *SkillController) effectiveClientsEnv(env *apitypes.SkillConfigSyncEnvelope) skillclients.Env {
	var base skillclients.Env
	if c != nil && c.ClientsEnv != nil {
		base = *c.ClientsEnv
	} else {
		base = skillclients.DetectEnv()
	}
	if c != nil && strings.TrimSpace(c.dataDir) != "" {
		base.CentralSkillsDir = c.dataDir
	}
	if env != nil && len(env.Settings.CustomClients) > 0 {
		goos := base.EffectiveGOOS()
		custom := append([]skillclients.CustomSkillClientSpec(nil), base.CustomClients...)
		for _, cc := range env.Settings.CustomClients {
			if !cc.Enabled {
				continue
			}
			if plat := strings.ToLower(strings.TrimSpace(cc.Platform)); plat != "" && plat != goos {
				continue
			}
			custom = append(custom, skillclients.CustomSkillClientSpec{
				ID:                cc.ID,
				DisplayName:       cc.DisplayName,
				GlobalDir:         cc.GlobalPath,
				ProjectRelDir:     cc.ProjectPath,
				DefaultDeployMode: skillclients.DeployMode(cc.DeployMode),
				MaxScanDepth:      cc.MaxScanDepth,
				Notes:             cc.Notes,
			})
		}
		base.CustomClients = custom
	}
	return base
}

func (c *SkillController) projectBindingsFromEnvelope(env *apitypes.SkillConfigSyncEnvelope) []skillclients.ProjectBinding {
	if env == nil || len(env.ProjectRoots) == 0 {
		return nil
	}
	machineID := c.machineID()
	writableProjects := make(map[string]bool)
	for _, a := range env.Assignments {
		if a.Scope != apitypes.SkillScopeProject || strings.TrimSpace(a.ProjectID) == "" {
			continue
		}
		if a.MachineID != "" && a.MachineID != "*" && a.MachineID != machineID {
			continue
		}
		if a.Enabled {
			writableProjects[strings.TrimSpace(a.ProjectID)] = true
		}
	}

	pids := make([]string, 0, len(env.ProjectRoots))
	for pid := range env.ProjectRoots {
		pids = append(pids, pid)
	}
	sort.Strings(pids)

	out := make([]skillclients.ProjectBinding, 0, len(pids))
	for _, pid := range pids {
		root := strings.TrimSpace(env.ProjectRoots[pid])
		if root == "" {
			continue
		}
		out = append(out, skillclients.ProjectBinding{
			ProjectID:    pid,
			Name:         pid,
			RootPath:     root,
			WriteEnabled: writableProjects[pid],
		})
	}
	return out
}

func (c *SkillController) machineID() string {
	if c != nil && c.cfg != nil && strings.TrimSpace(c.cfg.MachineID) != "" {
		return strings.TrimSpace(c.cfg.MachineID)
	}
	return ""
}

func (c *SkillController) machineName() string {
	if c != nil && c.cfg != nil {
		return strings.TrimSpace(c.cfg.MachineName)
	}
	return ""
}

func (c *SkillController) redactText(raw string) string {
	out := raw
	if env := c.currentEnvelope(); env != nil {
		for _, secret := range env.ResolvedSecrets {
			s := strings.TrimSpace(secret)
			if len(s) >= 6 {
				out = strings.ReplaceAll(out, s, "***")
			}
		}
	}
	if c != nil && c.cfg != nil && len(strings.TrimSpace(c.cfg.Key)) >= 6 {
		out = strings.ReplaceAll(out, strings.TrimSpace(c.cfg.Key), "***")
	}
	return out
}

// resolveMachineAssignments 筛选并归并适用于当前机器的分配矩阵（指定机器 ID 覆盖通配规则 ""/"*"）。
func resolveMachineAssignments(all []apitypes.SkillAssignment, machineID string) []apitypes.SkillAssignment {
	type keyed struct {
		assignment apitypes.SkillAssignment
		specific   bool
	}
	merged := make(map[string]keyed, len(all))
	for _, a := range all {
		mid := strings.TrimSpace(a.MachineID)
		isWildcard := mid == "" || mid == "*"
		if !isWildcard && mid != machineID {
			continue
		}
		scope := strings.ToLower(strings.TrimSpace(a.Scope))
		if scope == "" {
			scope = apitypes.SkillScopeGlobal
		}
		clientID := strings.TrimSpace(a.ClientID)
		if canon, ok := skillclients.ResolveClientID(clientID); ok {
			clientID = canon
		} else {
			clientID = strings.ToLower(clientID)
		}
		a.Scope = scope
		a.ClientID = clientID
		a.TargetKey = strings.TrimSpace(a.TargetKey)
		a.ProjectID = strings.TrimSpace(a.ProjectID)

		k := strings.Join([]string{a.SkillID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID}, "\x00")
		prev, exists := merged[k]
		if !exists || (!prev.specific && !isWildcard) || (prev.specific == !isWildcard && a.UpdatedAt.After(prev.assignment.UpdatedAt)) {
			merged[k] = keyed{assignment: a, specific: !isWildcard}
		}
	}

	keys := make([]string, 0, len(merged))
	for k := range merged {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	out := make([]apitypes.SkillAssignment, 0, len(keys))
	for _, k := range keys {
		out = append(out, merged[k].assignment)
	}
	return out
}

func matchAssignmentTargets(a apitypes.SkillAssignment, all []skillclients.SkillTargetRoot, settings apitypes.SkillSettings) []skillclients.SkillTargetRoot {
	var out []skillclients.SkillTargetRoot
	if a.ClientID == "universal" {
		if !settings.SyncUniversalGlobalDir || a.Scope == apitypes.SkillScopeProject {
			return nil
		}
		for _, t := range all {
			if t.Universal && t.Scope == skillclients.ScopeGlobal && t.Origin == skillclients.OriginNative {
				return []skillclients.SkillTargetRoot{t}
			}
		}
		return nil
	}
	for _, t := range all {
		if t.ClientID != a.ClientID {
			continue
		}
		if a.Scope == apitypes.SkillScopeProject {
			if t.Scope != skillclients.ScopeProject || t.ProjectID != a.ProjectID {
				continue
			}
			if a.TargetKey != "" {
				if skillTargetKey(t) == a.TargetKey {
					out = append(out, t)
				}
				continue
			}
			if t.Primary {
				out = append(out, t)
			}
			continue
		}

		if t.Scope != skillclients.ScopeGlobal {
			continue
		}
		tk := skillTargetKey(t)
		if a.TargetKey != "" {
			if tk == a.TargetKey {
				out = append(out, t)
			}
			continue
		}
		if t.Primary && (t.Origin == skillclients.OriginNative || t.Origin == skillclients.OriginCustom) {
			out = append(out, t)
		} else if settings.SyncUniversalGlobalDir && t.Universal && t.Origin == skillclients.OriginNative {
			out = append(out, t)
		}
	}
	return out
}

func isManagedDeployedState(state string) bool {
	return state == apitypes.SkillTargetStateManagedClean ||
		state == apitypes.SkillTargetStateManagedDirty ||
		state == apitypes.SkillTargetStateSharedByOtherAgent
}

// managedClientsForMachine 解析当前设备已显式添加接管的代理 ID 集合（默认为空，绝不自动接管）。
func managedClientsForMachine(env *apitypes.SkillConfigSyncEnvelope, machineID string) map[string]bool {
	out := make(map[string]bool)
	if env == nil || len(env.Settings.ManagedClients) == 0 {
		return out
	}
	addList := func(list []string) {
		for _, raw := range list {
			cid := strings.TrimSpace(raw)
			if cid == "" {
				continue
			}
			if canon, ok := skillclients.ResolveClientID(cid); ok {
				cid = canon
			} else {
				cid = strings.ToLower(cid)
			}
			out[cid] = true
		}
	}
	if mid := strings.TrimSpace(machineID); mid != "" {
		addList(env.Settings.ManagedClients[mid])
	}
	if wild, ok := env.Settings.ManagedClients["*"]; ok {
		addList(wild)
	}
	return out
}

func isClientManaged(clientID string, managedSet map[string]bool, settings apitypes.SkillSettings) bool {
	cid := strings.TrimSpace(clientID)
	if cid == "" {
		return false
	}
	if strings.EqualFold(cid, "universal") {
		return settings.SyncUniversalGlobalDir
	}
	if canon, ok := skillclients.ResolveClientID(cid); ok {
		cid = canon
	} else {
		cid = strings.ToLower(cid)
	}
	return managedSet[cid]
}

// collectRelevantPeerClients 收集本机已接管或真实已安装的代理集合，避免共享提示列出二十多个未安装预设。
func collectRelevantPeerClients(targets []skillclients.SkillTargetRoot, managedSet map[string]bool) map[string]bool {
	out := make(map[string]bool, len(managedSet)+8)
	for cid := range managedSet {
		out[cid] = true
	}
	for _, t := range targets {
		if t.Installed {
			out[t.ClientID] = true
		}
	}
	return out
}

func filterPeerClients(peers []string, selfClientID string, relevant map[string]bool) []string {
	if len(peers) == 0 {
		return nil
	}
	out := make([]string, 0, len(peers))
	seen := make(map[string]bool, len(peers))
	for _, p := range peers {
		if p == "" || p == selfClientID || seen[p] {
			continue
		}
		if len(relevant) > 0 && !relevant[p] {
			continue
		}
		seen[p] = true
		out = append(out, p)
	}
	sort.Strings(out)
	return out
}

func (c *SkillController) inspectUniversalDirStatus(
	clientEnv skillclients.Env,
	tgt skillclients.SkillTargetRoot,
	env *apitypes.SkillConfigSyncEnvelope,
	ledger *skills.OwnershipLedger,
	relevantPeers map[string]bool,
	managed bool,
) apitypes.SkillClientStatus {
	uTarget := tgt
	uTarget.ClientID = "universal"
	uTarget.DisplayName = "通用共享技能目录"
	cs := c.inspectClientTargetStatus(clientEnv, uTarget, env, ledger, 0)
	cs.ClientID = "universal"
	cs.DisplayName = "通用共享技能目录"
	cs.TargetKey = "universal"
	cs.Environment = apitypes.SkillClientEnvNative
	cs.AccountLabel = ""
	cs.Installed = tgt.Exists
	cs.Managed = managed
	cs.Universal = true
	cs.Notes = "多个支持通用标准的代理会共同读取此目录，可按需开启统一同步。"
	allPeers := append([]string{tgt.ClientID}, tgt.SharedWithClients...)
	cs.SharedWithClients = filterPeerClients(allPeers, "universal", relevantPeers)
	return cs
}

func resolveEffectiveDeployMode(
	spec skillclients.SkillClientSpec,
	tgt skillclients.SkillTargetRoot,
	rec apitypes.SkillRecord,
	a apitypes.SkillAssignment,
	settings apitypes.SkillSettings,
) string {
	if tgt.CrossBoundary {
		return apitypes.SkillDeployModeCopy
	}
	var override skillclients.DeployMode
	for _, cand := range []string{
		a.DeployMode,
		rec.DeployMode,
		settings.AgentDeployModes[tgt.ClientID],
	} {
		norm := apitypes.NormalizeSkillDeployMode(cand)
		if strings.TrimSpace(cand) != "" && norm != apitypes.SkillDeployModeAuto && apitypes.ValidSkillDeployMode(norm) {
			override = skillclients.DeployMode(norm)
			break
		}
	}
	eff := skillclients.EffectiveDeployMode(spec, tgt.Scope, tgt.CrossBoundary, override)
	if eff == skillclients.DeployModeAuto {
		if def := apitypes.NormalizeSkillDeployMode(settings.DefaultDeployMode); def != apitypes.SkillDeployModeAuto && apitypes.ValidSkillDeployMode(def) {
			return def
		}
	}
	return string(eff)
}

func bundleOptionsFromSettings(settings apitypes.SkillSettings) skills.BundleOptions {
	opts := skills.DefaultBundleOptions()
	if settings.MaxBundleCompressedBytes > 0 && settings.MaxBundleCompressedBytes <= apitypes.SkillDefaultMaxCompressedBytes {
		opts.MaxCompressedBytes = settings.MaxBundleCompressedBytes
	}
	if settings.MaxBundleUncompressedBytes > 0 && settings.MaxBundleUncompressedBytes <= apitypes.SkillDefaultMaxUncompressedBytes {
		opts.MaxUncompressedBytes = settings.MaxBundleUncompressedBytes
	}
	if settings.MaxBundleFileCount > 0 && settings.MaxBundleFileCount <= apitypes.SkillDefaultMaxFileCount {
		opts.MaxFileCount = settings.MaxBundleFileCount
	}
	return opts
}

func skillTargetKey(t skillclients.SkillTargetRoot) string {
	switch t.Origin {
	case skillclients.OriginOrcaAccount:
		return "orca:" + t.AccountID
	case skillclients.OriginWSL:
		base := "wsl:" + t.WSLDistro + "/" + t.WSLUser
		if t.AccountID != "" {
			return base + ":orca:" + t.AccountID
		}
		if t.Universal && !t.Primary {
			return base + ":universal"
		}
		return base
	case skillclients.OriginProject:
		if t.Universal && !t.Primary {
			return "project:" + t.ProjectID + ":universal"
		}
		return "project:" + t.ProjectID
	default:
		if t.Primary {
			return ""
		}
		if t.Universal {
			return "universal"
		}
		return "variant:" + sanitizeKeySegment(t.Label)
	}
}

func skillTargetRefID(t skillclients.SkillTargetRoot) string {
	tk := skillTargetKey(t)
	if tk == "" {
		return t.ClientID
	}
	return t.ClientID + ":" + tk
}

func splitSkillRefID(refID string) (clientID, targetKey string) {
	idx := strings.IndexByte(refID, ':')
	if idx < 0 {
		return refID, ""
	}
	return refID[:idx], refID[idx+1:]
}

func sanitizeKeySegment(raw string) string {
	low := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	lastDash := false
	for _, r := range low {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			lastDash = false
		} else if !lastDash && b.Len() > 0 {
			b.WriteByte('-')
			lastDash = true
		}
	}
	return strings.Trim(b.String(), "-")
}

func mapOriginToEnvironment(origin skillclients.OriginKind) string {
	switch origin {
	case skillclients.OriginOrcaAccount:
		return apitypes.SkillClientEnvOrca
	case skillclients.OriginWSL:
		return apitypes.SkillClientEnvWSL
	case skillclients.OriginProject:
		return apitypes.SkillClientEnvProject
	case skillclients.OriginCustom:
		return apitypes.SkillClientEnvCustom
	default:
		return apitypes.SkillClientEnvNative
	}
}

func targetAccountLabel(t skillclients.SkillTargetRoot) string {
	switch t.Origin {
	case skillclients.OriginOrcaAccount:
		return t.AccountID
	case skillclients.OriginWSL:
		if t.AccountID != "" {
			return fmt.Sprintf("%s/%s (%s)", t.WSLDistro, t.WSLUser, t.AccountID)
		}
		return fmt.Sprintf("%s/%s", t.WSLDistro, t.WSLUser)
	case skillclients.OriginProject:
		return t.ProjectID
	default:
		if !t.Primary && t.Label != "" && t.Label != t.DisplayName {
			return t.Label
		}
		return ""
	}
}

func skillSlugFromDiscoveredName(name string) string {
	norm := strings.Trim(strings.ReplaceAll(strings.TrimSpace(name), "\\", "/"), "/")
	if idx := strings.LastIndexByte(norm, '/'); idx >= 0 {
		norm = norm[idx+1:]
	}
	return sanitizeSlugCandidate(norm)
}

func sanitizeSlugCandidate(raw string) string {
	low := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for i := 0; i < len(low) && b.Len() < 64; i++ {
		c := low[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			if b.Len() == 0 && (c == '-' || c == '_') {
				continue
			}
			b.WriteByte(c)
		} else if b.Len() > 0 {
			b.WriteByte('-')
		}
	}
	res := strings.TrimRight(b.String(), "-_")
	if apitypes.ValidSkillSlug(res) {
		return res
	}
	return "skill-" + res
}

func atomicSwapDirectory(stagedDir, targetDir string) error {
	var oldBackup string
	if _, err := os.Lstat(targetDir); err == nil {
		oldBackup = fmt.Sprintf("%s.prev.%d", targetDir, time.Now().UnixNano())
		if err := os.Rename(targetDir, oldBackup); err != nil {
			return err
		}
	} else if !os.IsNotExist(err) {
		return err
	}

	if err := os.Rename(stagedDir, targetDir); err != nil {
		if oldBackup != "" {
			_ = os.Rename(oldBackup, targetDir)
		}
		return err
	}
	if oldBackup != "" {
		_ = os.RemoveAll(oldBackup)
	}
	return nil
}

func cloneSkillSyncEnvelope(src *apitypes.SkillConfigSyncEnvelope) *apitypes.SkillConfigSyncEnvelope {
	if src == nil {
		return nil
	}
	raw, err := json.Marshal(src)
	if err != nil {
		cp := *src
		return &cp
	}
	var dst apitypes.SkillConfigSyncEnvelope
	if err := json.Unmarshal(raw, &dst); err != nil {
		cp := *src
		return &cp
	}
	return &dst
}

func loadSkillSyncEnvelopeCache(path string) (*apitypes.SkillConfigSyncEnvelope, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
	if len(bytes.TrimSpace(data)) == 0 {
		return nil, os.ErrNotExist
	}
	var env apitypes.SkillConfigSyncEnvelope
	if err := json.Unmarshal(data, &env); err != nil {
		return nil, fmt.Errorf("parse skill sync cache: %w", err)
	}
	return &env, nil
}

func saveSkillSyncEnvelopeCache(path string, env *apitypes.SkillConfigSyncEnvelope) error {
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
