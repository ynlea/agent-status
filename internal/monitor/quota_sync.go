package monitor

import (
	"context"
	"encoding/json"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type quotaDiskCache struct {
	Snapshots    map[string]apitypes.AgentQuotaSnapshot `json:"snapshots"`
	Diagnostics  []apitypes.QuotaDiagnostic             `json:"diagnostics,omitempty"`
	BackoffUntil map[string]time.Time                   `json:"backoff_until,omitempty"`
}

// QuotaSyncer 独立周期采集本机所有已登录代理的订阅额度，并上报服务端。
// 与 UsageSyncer 与 StateEngine 解耦，避免网络或 CLI 慢请求阻塞会话状态上报。
type QuotaSyncer struct {
	Cfg       *Config
	Rep       *Reporter
	Logger    *slog.Logger
	Providers []QuotaProvider
	Env       QuotaFetchEnv

	mu       sync.Mutex
	cache    quotaDiskCache
	path     string
	notifyCh chan struct{}
}

func NewQuotaSyncer(cfg *Config, rep *Reporter, logger *slog.Logger) *QuotaSyncer {
	if logger == nil {
		logger = slog.Default()
	}
	cachePath := ""
	if cfg != nil {
		cachePath = cfg.EffectiveQuotaStateFile()
	} else {
		home, _ := os.UserHomeDir()
		cachePath = filepath.Join(home, ".agent-status", "quota-cache.json")
	}
	q := &QuotaSyncer{
		Cfg:       cfg,
		Rep:       rep,
		Logger:    logger,
		Providers: defaultQuotaProviders(),
		Env:       QuotaFetchEnv{Cfg: cfg},
		path:      cachePath,
		notifyCh:  make(chan struct{}, 1),
	}
	q.cache = quotaDiskCache{
		Snapshots:    map[string]apitypes.AgentQuotaSnapshot{},
		BackoffUntil: map[string]time.Time{},
	}
	_ = q.load()
	return q
}

func (q *QuotaSyncer) load() error {
	raw, err := os.ReadFile(q.path)
	if err != nil {
		return err
	}
	var c quotaDiskCache
	if err := json.Unmarshal(raw, &c); err != nil {
		return err
	}
	if c.Snapshots == nil {
		c.Snapshots = map[string]apitypes.AgentQuotaSnapshot{}
	}
	if c.BackoffUntil == nil {
		c.BackoffUntil = map[string]time.Time{}
	}
	q.cache = c
	return nil
}

func (q *QuotaSyncer) save() error {
	if strings.TrimSpace(q.path) == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(q.path), 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(q.cache, "", "  ")
	if err != nil {
		return err
	}
	tmp := q.path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, q.path)
}

// Diagnostics 返回最近一次采集得到的全部代理诊断信息。
func (q *QuotaSyncer) Diagnostics() []apitypes.QuotaDiagnostic {
	q.mu.Lock()
	defer q.mu.Unlock()
	out := make([]apitypes.QuotaDiagnostic, len(q.cache.Diagnostics))
	copy(out, q.cache.Diagnostics)
	return out
}

// CurrentAccountKey 返回本机最近一次已识别的代理账号键（排除 default），供用量采集零开销复用。
func (q *QuotaSyncer) CurrentAccountKey(agent string) string {
	if q == nil {
		return ""
	}
	slug := strings.ToLower(strings.TrimSpace(agent))
	if slug == "" {
		return ""
	}
	q.mu.Lock()
	snap, ok := q.cache.Snapshots[slug]
	q.mu.Unlock()
	if !ok {
		return ""
	}
	k := strings.TrimSpace(snap.AccountKey)
	if k == "" || k == "default" {
		return ""
	}
	return k
}

// Collect 并发采集所有（或指定）代理的订阅额度，不主动上报服务端。
func (q *QuotaSyncer) Collect(ctx context.Context, agentFilter string, force bool) ([]apitypes.AgentQuotaSnapshot, []apitypes.QuotaDiagnostic) {
	filter := strings.ToLower(strings.TrimSpace(agentFilter))
	now := q.Env.now()

	type jobResult struct {
		idx int
		res QuotaFetchResult
	}
	providers := q.Providers
	if len(providers) == 0 {
		providers = defaultQuotaProviders()
	}

	var activeIdx []int
	results := make([]QuotaFetchResult, len(providers))
	for i, prov := range providers {
		slug := prov.Agent()
		if filter != "" && slug != filter {
			continue
		}
		if q.Cfg != nil && q.Cfg.QuotaAgentDisabled(slug) {
			results[i] = QuotaFetchResult{
				Diagnostic: apitypes.QuotaDiagnostic{
					Agent: slug, Disabled: true, Status: "disabled", Message: "已在配置中关闭该代理额度采集",
				},
			}
			continue
		}

		// 检查限流退避窗口（非强制刷新时复用上次缓存）。
		q.mu.Lock()
		until, hasBackoff := q.cache.BackoffUntil[slug]
		cachedSnap, hasCached := q.cache.Snapshots[slug]
		q.mu.Unlock()
		if !force && hasBackoff && now.Before(until) {
			if hasCached {
				results[i] = QuotaFetchResult{
					Snapshot: cachedSnap,
					Diagnostic: apitypes.QuotaDiagnostic{
						Agent: slug, Installed: true, LoggedIn: true, Source: cachedSnap.Source,
						Status: cachedSnap.Status, Message: "处于限流退避期，沿用上次缓存",
					},
					Reportable: true,
				}
			} else {
				results[i] = QuotaFetchResult{
					Diagnostic: apitypes.QuotaDiagnostic{
						Agent: slug, Installed: true, LoggedIn: true, Status: "rate_limited", Message: "处于限流退避期",
					},
				}
			}
			continue
		}
		activeIdx = append(activeIdx, i)
	}

	// 限制并发度为 4，防止同时拉起过多子进程或并发请求。
	sem := make(chan struct{}, 4)
	var wg sync.WaitGroup
	for _, idx := range activeIdx {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			env := q.Env
			env.Cfg = q.Cfg
			env.Force = force
			results[i] = providers[i].Fetch(ctx, env)
		}(idx)
	}
	wg.Wait()

	var snapshots []apitypes.AgentQuotaSnapshot
	var diagnostics []apitypes.QuotaDiagnostic

	q.mu.Lock()
	defer q.mu.Unlock()

	for i, prov := range providers {
		slug := prov.Agent()
		if filter != "" && slug != filter {
			continue
		}
		r := results[i]
		if r.Diagnostic.Agent == "" {
			r.Diagnostic.Agent = slug
		}
		diagnostics = append(diagnostics, r.Diagnostic)

		if r.RetryAfter > 0 {
			q.cache.BackoffUntil[slug] = now.Add(r.RetryAfter)
		} else if r.Reportable && r.Snapshot.Status == apitypes.QuotaStatusOK {
			delete(q.cache.BackoffUntil, slug)
		}

		if r.Reportable {
			snap := r.Snapshot
			if snap.Agent == "" {
				snap.Agent = slug
			}
			if snap.AccountKey == "" {
				snap.AccountKey = "default"
			}
			if snap.CapturedAt.IsZero() {
				snap.CapturedAt = now
			}
			// 若本次失败/限流未带回桶数据，优先合并本地缓存中的桶数据。
			if len(snap.Buckets) == 0 && snap.Status != apitypes.QuotaStatusOK {
				if prev, ok := q.cache.Snapshots[slug]; ok && len(prev.Buckets) > 0 {
					snap.Buckets = prev.Buckets
					if snap.PlanTier == "" {
						snap.PlanTier = prev.PlanTier
					}
					if (snap.AccountKey == "" || snap.AccountKey == "default") && prev.AccountKey != "" && prev.AccountKey != "default" {
						snap.AccountKey = prev.AccountKey
					}
					if snap.AccountLabel == "" {
						snap.AccountLabel = prev.AccountLabel
					}
					if !prev.CapturedAt.IsZero() {
						snap.CapturedAt = prev.CapturedAt
					}
				} else {
					// 从未成功获取过有效订阅额度（例如普通非订阅账号返回 401/403）：仅记入诊断，不在主界面生成空卡片。
					delete(q.cache.Snapshots, slug)
					continue
				}
			}
			q.cache.Snapshots[slug] = snap
			snapshots = append(snapshots, snap)
		} else {
			// 未登录或已关闭：清理旧缓存，确保已登出代理不再出现在主列表。
			delete(q.cache.Snapshots, slug)
		}
	}

	if filter == "" {
		q.cache.Diagnostics = diagnostics
	}
	_ = q.save()
	return snapshots, diagnostics
}

// SyncOnce 执行一次全量或指定代理采集并上报服务端。
func (q *QuotaSyncer) SyncOnce(ctx context.Context, agentFilter string, force bool) (int, error) {
	snaps, diags := q.Collect(ctx, agentFilter, force)
	if q.Rep == nil {
		return len(snaps), nil
	}
	full := strings.TrimSpace(agentFilter) == ""
	if err := q.Rep.ReportQuotas(full, snaps, diags); err != nil {
		return len(snaps), err
	}
	return len(snaps), nil
}

// TriggerAsyncRefresh 触发一次后台异步立即刷新。
func (q *QuotaSyncer) TriggerAsyncRefresh(agentFilter string) {
	if q == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		defer cancel()
		n, err := q.SyncOnce(ctx, agentFilter, true)
		if err != nil {
			q.Logger.Warn("订阅额度手动刷新失败", "代理", agentFilter, "错误", err)
			return
		}
		q.Logger.Info("订阅额度手动刷新完成", "代理", agentFilter, "有效快照数", n)
	}()
}

// RunLoop 启动后台周期额度同步循环，直到 stop 关闭。
func (q *QuotaSyncer) RunLoop(stop <-chan struct{}) {
	if q == nil {
		return
	}
	runTick := func(reason string) {
		ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		defer cancel()
		n, err := q.SyncOnce(ctx, "", false)
		if err != nil {
			q.Logger.Warn("订阅额度上报失败", "原因", reason, "错误", err)
			return
		}
		q.Logger.Info("订阅额度已同步", "原因", reason, "已登录代理数", n)
	}

	// 启动后立即采集一次基线。
	runTick("startup")

	interval := 300 * time.Second
	if q.Cfg != nil {
		interval = time.Duration(q.Cfg.EffectiveQuotaIntervalSec()) * time.Second
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-stop:
			return
		case <-ticker.C:
			runTick("interval")
		case <-q.notifyCh:
			runTick("notify")
		}
	}
}
