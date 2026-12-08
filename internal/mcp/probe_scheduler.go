package mcp

import (
	"context"
	"sort"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultAutoProbeWorkers = 3
	defaultAutoProbeTimeout = 20 * time.Second
	maxAutoProbeRetries     = 2
)

var autoProbeBackoffs = []time.Duration{
	5 * time.Second,
	20 * time.Second,
}

type probeJob struct {
	serviceID   string
	fingerprint string
}

type probeFailureState struct {
	fingerprint string
	attempts    int
	nextRetry   time.Time
}

// probeScheduler 在后台自动探测缺失或配置漂移的上游工具目录，并在探测完成后按需立即休眠释放进程。
type probeScheduler struct {
	gw *Gateway

	rootCtx context.Context
	cancel  context.CancelFunc

	sem chan struct{}

	mu       sync.Mutex
	closed   bool
	inFlight map[string]string // serviceID -> fingerprint
	failures map[string]*probeFailureState
	timers   map[string]*time.Timer
	waiters  []chan struct{}
	wg       sync.WaitGroup
}

func newProbeScheduler(gw *Gateway) *probeScheduler {
	ctx, cancel := context.WithCancel(context.Background())
	return &probeScheduler{
		gw:       gw,
		rootCtx:  ctx,
		cancel:   cancel,
		sem:      make(chan struct{}, defaultAutoProbeWorkers),
		inFlight: make(map[string]string),
		failures: make(map[string]*probeFailureState),
		timers:   make(map[string]*time.Timer),
	}
}

// Schedule 扫描当前生效配置中已启用且缺少匹配目录缓存的服务，触发后台一次性探测。
func (s *probeScheduler) Schedule(cfg *EffectiveConfig) {
	if s == nil || cfg == nil || !cfg.Enabled || s.gw.opts.DisableAutoProbe {
		return
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}

	// 清理已被移除或禁用的服务失败记录与重试定时器。
	for sid := range s.failures {
		ru, ok := cfg.Upstreams[sid]
		if !ok || !ru.Def.Enabled {
			delete(s.failures, sid)
			if t, ok := s.timers[sid]; ok {
				t.Stop()
				delete(s.timers, sid)
			}
		}
	}

	sids := make([]string, 0, len(cfg.Upstreams))
	for sid := range cfg.Upstreams {
		sids = append(sids, sid)
	}
	sort.Strings(sids)

	now := time.Now()
	jobs := make([]probeJob, 0)
	for _, sid := range sids {
		ru := cfg.Upstreams[sid]
		if !ru.Def.Enabled {
			continue
		}
		proj := ""
		if ru.Scope != apitypes.MCPScopeGlobal {
			proj = ru.Scope
		}
		fp := CatalogFingerprint(ru.Def, cfg.ProjectRootFor(proj))
		if s.gw.pool.HasFreshCatalog(sid, fp) {
			delete(s.failures, sid)
			if t, ok := s.timers[sid]; ok {
				t.Stop()
				delete(s.timers, sid)
			}
			continue
		}
		if curFP, running := s.inFlight[sid]; running && curFP == fp {
			continue
		}
		if fail := s.failures[sid]; fail != nil && fail.fingerprint == fp {
			if fail.attempts >= maxAutoProbeRetries || now.Before(fail.nextRetry) {
				continue
			}
		}
		if t, ok := s.timers[sid]; ok {
			t.Stop()
			delete(s.timers, sid)
		}
		s.inFlight[sid] = fp
		jobs = append(jobs, probeJob{serviceID: sid, fingerprint: fp})
		s.wg.Add(1)
	}
	s.mu.Unlock()

	for _, job := range jobs {
		j := job
		go s.runJob(j)
	}
}

func (s *probeScheduler) runJob(job probeJob) {
	defer s.wg.Done()
	defer s.finishJob(job)

	// 限制并发探测数量，避免一次性导入十几个服务时瞬时拉起过多子进程。
	select {
	case s.sem <- struct{}{}:
		defer func() { <-s.sem }()
	case <-s.rootCtx.Done():
		return
	}

	cfg := s.gw.EffectiveConfig()
	if cfg == nil || !cfg.Enabled || s.gw.draining.Load() {
		return
	}
	ru, ok := cfg.Upstreams[job.serviceID]
	if !ok || !ru.Def.Enabled {
		return
	}
	proj := ""
	if ru.Scope != apitypes.MCPScopeGlobal {
		proj = ru.Scope
	}
	curFP := CatalogFingerprint(ru.Def, cfg.ProjectRootFor(proj))
	if curFP != job.fingerprint {
		return
	}
	if s.gw.pool.HasFreshCatalog(job.serviceID, curFP) {
		return
	}

	timeout := defaultAutoProbeTimeout
	if ru.Def.StartupTimeoutSec > 0 {
		timeout = time.Duration(ru.Def.StartupTimeoutSec) * time.Second
		if timeout < 5*time.Second {
			timeout = 5 * time.Second
		}
		if timeout > 45*time.Second {
			timeout = 45 * time.Second
		}
	}
	probeCtx, cancel := context.WithTimeout(s.rootCtx, timeout)
	defer cancel()

	_, err := s.gw.pool.RefreshCatalog(probeCtx, cfg, ru, false)
	if err != nil {
		if s.rootCtx.Err() != nil {
			return
		}
		s.recordFailure(job)
		return
	}

	// 探测成功：立即清除失败计数，并把默认 on_demand 服务休眠释放内存，做到“目录就绪、平时零常驻”。
	s.clearFailure(job.serviceID)
	s.sleepIfOnDemand(ru)
	s.gw.persistCatalogCache()
}

// sleepIfOnDemand 在探测完成后按休眠策略回收临时探测进程，避免自动探测把按需服务留在内存中常驻。
func (s *probeScheduler) sleepIfOnDemand(ru ResolvedUpstream) {
	if effectiveSleepPolicy(ru.Def.SleepPolicy) != apitypes.MCPSleepPolicyOnDemand {
		return
	}
	isStdio := apitypes.NormalizeMCPTransport(ru.Def.Transport) == apitypes.MCPTransportStdio
	isManaged := ru.Def.Managed != nil && ru.Def.Managed.Enabled
	if !isStdio && !isManaged {
		return
	}
	// 仅在无真实在途调用时休眠，避免误杀并发到达的真实工具请求。
	if !s.gw.pool.HasInFlightForService(ru.ServiceID) {
		s.gw.pool.SleepServiceIfIdle(ru.ServiceID, isStdio && !isManaged)
		if isManaged && s.gw.managed != nil {
			_ = s.gw.managed.SleepService(ru.ServiceID, false)
		}
	}
}

func (s *probeScheduler) finishJob(job probeJob) {
	s.mu.Lock()
	if s.inFlight[job.serviceID] == job.fingerprint {
		delete(s.inFlight, job.serviceID)
	}
	waiters := s.waiters
	s.waiters = nil
	s.mu.Unlock()

	for _, ch := range waiters {
		close(ch)
	}
}

func (s *probeScheduler) clearFailure(serviceID string) {
	s.mu.Lock()
	delete(s.failures, serviceID)
	if t, ok := s.timers[serviceID]; ok {
		t.Stop()
		delete(s.timers, serviceID)
	}
	s.mu.Unlock()
}

func (s *probeScheduler) recordFailure(job probeJob) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	st := s.failures[job.serviceID]
	if st == nil || st.fingerprint != job.fingerprint {
		st = &probeFailureState{fingerprint: job.fingerprint}
		s.failures[job.serviceID] = st
	}
	st.attempts++
	if st.attempts >= maxAutoProbeRetries {
		return
	}
	delay := autoProbeBackoffs[st.attempts-1]
	st.nextRetry = time.Now().Add(delay)
	if old, ok := s.timers[job.serviceID]; ok {
		old.Stop()
	}
	s.timers[job.serviceID] = time.AfterFunc(delay, func() {
		s.Schedule(s.gw.EffectiveConfig())
	})
}

// Wait 等待指定服务（为空时等待全部在途自动探测）完成或 ctx 超时，用于导入后尽量即时呈现工具目录。
func (s *probeScheduler) Wait(ctx context.Context, serviceIDs []string) {
	if s == nil {
		return
	}
	want := make(map[string]struct{}, len(serviceIDs))
	for _, sid := range serviceIDs {
		if sid != "" {
			want[sid] = struct{}{}
		}
	}

	for {
		s.mu.Lock()
		pending := false
		if len(want) == 0 {
			pending = len(s.inFlight) > 0
		} else {
			for sid := range want {
				if _, ok := s.inFlight[sid]; ok {
					pending = true
					break
				}
			}
		}
		if !pending || s.closed {
			s.mu.Unlock()
			return
		}
		ch := make(chan struct{})
		s.waiters = append(s.waiters, ch)
		s.mu.Unlock()

		select {
		case <-ch:
		case <-ctx.Done():
			return
		case <-s.rootCtx.Done():
			return
		}
	}
}

// Close 取消所有在途自动探测与重试定时器，并等待后台探测协程优雅退出。
func (s *probeScheduler) Close() {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	for sid, t := range s.timers {
		t.Stop()
		delete(s.timers, sid)
	}
	waiters := s.waiters
	s.waiters = nil
	s.mu.Unlock()

	for _, ch := range waiters {
		close(ch)
	}
	s.cancel()
	s.wg.Wait()
}
