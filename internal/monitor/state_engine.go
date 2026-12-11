package monitor

import (
	"context"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fsnotify/fsnotify"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// AgentParadigm classifies how a coding agent emits lifecycle state signals.
const (
	ParadigmHook          = "hook"
	ParadigmSpecialHook   = "special_hook"
	ParadigmPlugin        = "plugin"
	ParadigmStructuredLog = "structured_log"
	ParadigmPassive       = "passive"
)

// StalePolicy defines per-state staleness thresholds for an agent channel.
type StalePolicy struct {
	WorkingStale         time.Duration
	CrossBoundaryWorking time.Duration
	ConfirmStale         time.Duration
	DoneStale            time.Duration
	IdleDrop             time.Duration
}

var (
	defaultExactStale = StalePolicy{
		WorkingStale:         45 * time.Minute,
		CrossBoundaryWorking: 10 * time.Minute,
		ConfirmStale:         30 * time.Minute,
		DoneStale:            10 * time.Minute,
		IdleDrop:             24 * time.Hour,
	}
	defaultPassiveStale = StalePolicy{
		WorkingStale:         2 * time.Minute,
		CrossBoundaryWorking: 2 * time.Minute,
		ConfirmStale:         30 * time.Minute,
		DoneStale:            10 * time.Minute,
		IdleDrop:             24 * time.Hour,
	}
)

// AgentSpec describes capabilities and signal paradigm for one of the 26 supported agents.
type AgentSpec struct {
	Slug             string
	Paradigm         string
	SupportsHook     bool
	SupportsConfirm  bool
	SupportsDone     bool
	SupportsSubagent bool
	Note             string
	Stale            StalePolicy
}

var allAgentSpecs = []AgentSpec{
	// Paradigm A: Claude-compatible command hooks (11)
	{Slug: "claude", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: true, Note: "原生 Command Hook，完整四态与子代理隔离", Stale: defaultExactStale},
	{Slug: "codex", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: true, Note: "v0.122+ Hook 与 Rollout 日志双通道融合", Stale: defaultExactStale},
	{Slug: "gemini", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "settings.json Hook（BeforeAgent/AfterAgent/Notification）", Stale: defaultExactStale},
	{Slug: "dsh", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "Claude 兼容 Command Hook", Stale: defaultExactStale},
	{Slug: "copilot", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: true, Note: "仅接入只读生命周期与 notification，不接管审批决策", Stale: defaultExactStale},
	{Slug: "kimi", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "config.toml Hook 协议", Stale: defaultExactStale},
	{Slug: "qwen", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "settings.json Claude 兼容 Hook", Stale: defaultExactStale},
	{Slug: "droid", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "Factory Droid settings.json Hook", Stale: defaultExactStale},
	{Slug: "grok", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "settings.json Command Hook", Stale: defaultExactStale},
	{Slug: "codebuddy", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "settings.json Hook（Windows 自动使用正斜杠路径）", Stale: defaultExactStale},
	{Slug: "workbuddy", Paradigm: ParadigmHook, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "settings.json Hook + 项目 JSONL 只读回退", Stale: defaultExactStale},

	// Paradigm B: Specialized command hooks (3)
	{Slug: "antigravity", Paradigm: ParadigmSpecialHook, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: true, Note: "仅接入 PreInvocation 与 Stop（安全返回 {}，通过本地元信息折叠子代理）", Stale: defaultExactStale},
	{Slug: "kiro", Paradigm: ParadigmSpecialHook, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "camelCase 扁平 Hook，始终返回退出码 0", Stale: defaultExactStale},
	{Slug: "goose", Paradigm: ParadigmSpecialHook, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "config.yaml Hook + SQLite 只读回退", Stale: defaultExactStale},

	// Paradigm C: In-process plugins / extensions (8)
	{Slug: "pi", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "本地扩展写 marker，未装扩展时自动回退只读 JSONL 推断", Stale: defaultExactStale},
	{Slug: "omp", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "支持 tool_approval_requested/resolved 精确四态", Stale: defaultExactStale},
	{Slug: "omo", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "Pi 系扩展写 marker + JSONL 回退", Stale: defaultExactStale},
	{Slug: "opencode", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: true, Note: "兼容 1.x 与 2.x 插件路径，只读观测 permission.ask", Stale: defaultExactStale},
	{Slug: "kilo", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "CLI 插件 + VS Code 任务日志双路径", Stale: defaultExactStale},
	{Slug: "amp", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "支持项目级插件 + 全局线程文件只读回退", Stale: defaultExactStale},
	{Slug: "hermes", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "纯标准库 Python 插件 + SQLite 回退", Stale: defaultExactStale},
	{Slug: "openclaw", Paradigm: ParadigmPlugin, SupportsHook: true, SupportsConfirm: false, SupportsDone: true, SupportsSubagent: false, Note: "类型化 api.on 插件 + SQLite WAL 回退", Stale: defaultExactStale},

	// Paradigm D: Structured IDE task logs (2)
	{Slug: "cline", Paradigm: ParadigmStructuredLog, SupportsHook: false, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "直读 ui_messages.json 与 CLI sessions 结构化状态", Stale: defaultExactStale},
	{Slug: "roo", Paradigm: ParadigmStructuredLog, SupportsHook: false, SupportsConfirm: true, SupportsDone: true, SupportsSubagent: false, Note: "直读 VS Code globalStorage ui_messages.json 结构化状态", Stale: defaultExactStale},

	// Paradigm E: Pure passive WAL/file inference (2)
	{Slug: "zed", Paradigm: ParadigmPassive, SupportsHook: false, SupportsConfirm: false, SupportsDone: false, SupportsSubagent: false, Note: "纯只读 SQLite WAL 活跃度推断（仅 working/idle）", Stale: defaultPassiveStale},
	{Slug: "zcode", Paradigm: ParadigmPassive, SupportsHook: false, SupportsConfirm: false, SupportsDone: false, SupportsSubagent: false, Note: "纯只读数据文件活跃度推断（仅 working/idle）", Stale: defaultPassiveStale},
}

var agentSpecBySlug = func() map[string]AgentSpec {
	m := make(map[string]AgentSpec, len(allAgentSpecs))
	for _, s := range allAgentSpecs {
		m[s.Slug] = s
	}
	return m
}()

// AllAgentSpecs returns the ordered registry of all 26 supported agents.
func AllAgentSpecs() []AgentSpec {
	out := make([]AgentSpec, len(allAgentSpecs))
	copy(out, allAgentSpecs)
	return out
}

// LookupAgentSpec returns the AgentSpec for a normalized slug.
func LookupAgentSpec(slug string) (AgentSpec, bool) {
	s, ok := agentSpecBySlug[strings.ToLower(strings.TrimSpace(slug))]
	return s, ok
}

// CapabilitiesList returns compact capability labels for UI rendering.
func (s AgentSpec) CapabilitiesList() []string {
	var caps []string
	if s.SupportsHook {
		switch s.Paradigm {
		case ParadigmPlugin:
			caps = append(caps, "插件事件")
		default:
			caps = append(caps, "Hook 事件")
		}
	} else if s.Paradigm == ParadigmStructuredLog {
		caps = append(caps, "结构化日志")
	} else {
		caps = append(caps, "只读文件推断")
	}
	if s.SupportsConfirm {
		caps = append(caps, "待确认")
	}
	if s.SupportsDone {
		caps = append(caps, "完成态")
	}
	if s.SupportsSubagent {
		caps = append(caps, "子代理")
	}
	return caps
}

// FoldSubagentStates universally aggregates child sessions into their root session across all agents.
// Priority: confirm > working > done > idle. Child rows remain in the slice for SessionDetail tree rendering.
func FoldSubagentStates(sessions []apitypes.Session) []apitypes.Session {
	if len(sessions) == 0 {
		return sessions
	}
	type parentKey struct {
		agent string
		id    string
	}
	childrenByParent := make(map[parentKey][]int)
	for i, s := range sessions {
		if strings.TrimSpace(s.ParentSessionID) == "" {
			continue
		}
		k := parentKey{agent: strings.ToLower(s.Agent), id: s.ParentSessionID}
		childrenByParent[k] = append(childrenByParent[k], i)
	}
	if len(childrenByParent) == 0 {
		return sessions
	}
	out := make([]apitypes.Session, len(sessions))
	copy(out, sessions)
	for i := range out {
		root := &out[i]
		if strings.TrimSpace(root.ParentSessionID) != "" {
			continue
		}
		kids := childrenByParent[parentKey{agent: strings.ToLower(root.Agent), id: root.SessionID}]
		if len(kids) == 0 {
			continue
		}
		best := root.State
		bestReason := root.AttentionReason
		latest := root.UpdatedAt
		var childHint string
		for _, ci := range kids {
			ch := sessions[ci]
			if ch.State.Priority() > best.Priority() {
				best = ch.State
				if ch.State == apitypes.StateConfirm && ch.AttentionReason != "" {
					bestReason = ch.AttentionReason
				}
			} else if ch.State == apitypes.StateConfirm && best == apitypes.StateConfirm && bestReason == "" && ch.AttentionReason != "" {
				bestReason = ch.AttentionReason
			}
			if ch.UpdatedAt.After(latest) {
				latest = ch.UpdatedAt
			}
			if childHint == "" {
				if name := strings.TrimSpace(ch.DisplayName); name != "" {
					childHint = name
				}
			}
		}
		root.State = best
		if best == apitypes.StateConfirm {
			root.AttentionReason = bestReason
		} else {
			root.AttentionReason = ""
		}
		if !latest.IsZero() {
			root.UpdatedAt = latest
		}
		if strings.TrimSpace(root.Message) == "" && childHint != "" {
			root.Message = "子任务: " + childHint
		}
	}
	return out
}

// StateEngine is the unified multi-agent session status aggregator and reconciler.
// It watches local marker directories via fsnotify, fuses Codex rollout logs + structured
// IDE task logs + passive WAL/file activity, enforces inferred-only semantics, sweeps dead PIDs,
// and folds subagent states universally.
type StateEngine struct {
	cfg    *Config
	logger *slog.Logger

	// Injectable hooks for deterministic tests.
	isPIDAlive func(int) bool
	nowFn      func() time.Time

	mu               sync.RWMutex
	codexWatch       *CodexFileSource
	watcher          *fsnotify.Watcher
	watchedDirs      map[string]struct{}
	cancel           context.CancelFunc
	changes          chan struct{}
	lastDigest          string
	lastPrune           time.Time
	lastCandidates      []SessionLinkCandidate
	lastCandidatesAt    time.Time
	lastCandidatesSig   string
	onCandidatesChanged func()
}

// SetOnCandidatesChanged 注册会话候选变化回调（用于同进程内嵌 MCP 网关即时同步归属与清理死进程连接）。
func (e *StateEngine) SetOnCandidatesChanged(fn func()) {
	if e == nil {
		return
	}
	e.mu.Lock()
	e.onCandidatesChanged = fn
	e.mu.Unlock()
}

// SessionLinkCandidate 承载单条监控会话及其本机宿主 PID，供嵌入式 MCP 网关做关联匹配。
type SessionLinkCandidate struct {
	Session  apitypes.Session
	OwnerPID int
}

const linkCandidatesCacheTTL = 1500 * time.Millisecond

// SnapshotLinkCandidates 返回带本机宿主 PID 的活跃会话候选，优先命中近期缓存以避免高频工具调用重复扫盘。
func (e *StateEngine) SnapshotLinkCandidates() []SessionLinkCandidate {
	if e == nil {
		return nil
	}
	now := e.nowFn()
	e.mu.RLock()
	if len(e.lastCandidates) > 0 && now.Sub(e.lastCandidatesAt) <= linkCandidatesCacheTTL {
		out := append([]SessionLinkCandidate(nil), e.lastCandidates...)
		e.mu.RUnlock()
		return out
	}
	e.mu.RUnlock()

	e.Snapshot()

	e.mu.RLock()
	out := append([]SessionLinkCandidate(nil), e.lastCandidates...)
	e.mu.RUnlock()
	return out
}

// NewStateEngine creates a unified StateEngine bound to cfg.
func NewStateEngine(cfg *Config, logger *slog.Logger) *StateEngine {
	if logger == nil {
		logger = slog.Default()
	}
	return &StateEngine{
		cfg:         cfg,
		logger:      logger,
		isPIDAlive:  IsPIDAlive,
		nowFn:       func() time.Time { return time.Now().UTC() },
		watchedDirs: make(map[string]struct{}),
		changes:     make(chan struct{}, 1),
	}
}

// Changes emits notifications whenever markers, Codex rollouts, or liveness sweeps change state.
func (e *StateEngine) Changes() <-chan struct{} {
	return e.changes
}

// CodexWatchReady reports whether real-time Codex file watching is active.
func (e *StateEngine) CodexWatchReady() bool {
	e.mu.RLock()
	cw := e.codexWatch
	e.mu.RUnlock()
	return cw != nil && cw.Ready()
}

// Start launches marker fsnotify watching, optional Codex file watching, and periodic reconciliation.
func (e *StateEngine) Start(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	e.mu.Lock()
	e.cancel = cancel
	e.mu.Unlock()

	// Ensure native markers root exists so fsnotify can immediately watch new agent subdirs.
	nativeMarkers := e.cfg.EffectiveMarkersDir()
	_ = os.MkdirAll(nativeMarkers, 0o755)

	w, err := fsnotify.NewWatcher()
	if err != nil {
		e.logger.Warn("创建状态信号目录监听失败，将使用定时轮询", "错误", err)
	} else {
		e.mu.Lock()
		e.watcher = w
		e.mu.Unlock()
		e.refreshMarkerWatches(w)
	}

	// Start real-time Codex rollout watcher when enabled and codex mode allows file signals.
	if e.cfg.FileWatchEnabled() && e.cfg.StatusAgentMode("codex") != StatusModeOff && e.cfg.StatusAgentMode("codex") != StatusModeHook {
		codexRoots := e.cfg.StatusDataRoots("codex")
		if len(codexRoots) > 0 {
			cw := NewCodexFileSource(codexRoots[0], e.logger, CodexFileWatchOptions{})
			if err := cw.Start(ctx); err != nil {
				e.logger.Warn("Codex 会话文件监听启动失败，将使用定时扫描", "错误", err)
			} else {
				e.mu.Lock()
				e.codexWatch = cw
				e.mu.Unlock()
				go func() {
					src := cw.Changes()
					for {
						select {
						case <-ctx.Done():
							return
						case <-src:
							e.notifyChange()
						}
					}
				}()
			}
		}
	}

	go e.loop(ctx, w)
	return nil
}

// Stop shuts down all watchers and goroutines owned by StateEngine.
func (e *StateEngine) Stop() {
	e.mu.Lock()
	cancel := e.cancel
	w := e.watcher
	cw := e.codexWatch
	e.watcher = nil
	e.codexWatch = nil
	e.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if w != nil {
		_ = w.Close()
	}
	if cw != nil {
		cw.Stop()
	}
}

// Reload refreshes marker directory watches and signals an immediate snapshot report.
func (e *StateEngine) Reload() {
	e.mu.RLock()
	w := e.watcher
	e.mu.RUnlock()
	if w != nil {
		e.refreshMarkerWatches(w)
	}
	e.notifyChange()
}

func (e *StateEngine) notifyChange() {
	select {
	case e.changes <- struct{}{}:
	default:
	}
}

func (e *StateEngine) refreshMarkerWatches(w *fsnotify.Watcher) {
	if w == nil || e.cfg == nil {
		return
	}
	for _, root := range e.cfg.MarkersDirs() {
		if strings.TrimSpace(root.Dir) == "" {
			continue
		}
		info, err := os.Stat(root.Dir)
		if err != nil || !info.IsDir() {
			continue
		}
		e.addWatchDir(w, root.Dir)
		entries, err := os.ReadDir(root.Dir)
		if err != nil {
			continue
		}
		for _, ent := range entries {
			if ent.IsDir() {
				e.addWatchDir(w, filepath.Join(root.Dir, ent.Name()))
			}
		}
	}
}

func (e *StateEngine) addWatchDir(w *fsnotify.Watcher, dir string) {
	clean := filepath.Clean(dir)
	e.mu.Lock()
	defer e.mu.Unlock()
	if _, ok := e.watchedDirs[clean]; ok {
		return
	}
	if err := w.Add(clean); err == nil {
		e.watchedDirs[clean] = struct{}{}
	}
}

func (e *StateEngine) loop(ctx context.Context, w *fsnotify.Watcher) {
	sweepTicker := time.NewTicker(5 * time.Second)
	defer sweepTicker.Stop()

	var eventsCh <-chan fsnotify.Event
	var errsCh <-chan error
	if w != nil {
		eventsCh = w.Events
		errsCh = w.Errors
	}

	for {
		select {
		case <-ctx.Done():
			return
		case err, ok := <-errsCh:
			if !ok {
				errsCh = nil
				continue
			}
			e.logger.Warn("状态信号目录监听异常", "错误", err)
		case ev, ok := <-eventsCh:
			if !ok {
				eventsCh = nil
				continue
			}
			if ev.Op&fsnotify.Create != 0 {
				if info, err := os.Stat(ev.Name); err == nil && info.IsDir() {
					e.addWatchDir(w, ev.Name)
				}
			}
			if strings.Contains(filepath.Base(ev.Name), ".tmp.") {
				continue
			}
			e.notifyChange()
		case <-sweepTicker.C:
			if w != nil {
				e.refreshMarkerWatches(w)
			}
			now := e.nowFn()
			e.mu.Lock()
			shouldPrune := e.lastPrune.IsZero() || now.Sub(e.lastPrune) >= 10*time.Minute
			if shouldPrune {
				e.lastPrune = now
			}
			e.mu.Unlock()
			if shouldPrune {
				PruneStaleMarkers(e.cfg.EffectiveMarkersDir(), 24*time.Hour, now)
			}
			// Emit change notification only when reconciled snapshot digest actually changed
			// (e.g. a PID died, a WSL marker arrived, or a passive WAL file became active/idle).
			snap := e.Snapshot()
			digest := sessionsDigest(snap)
			e.mu.Lock()
			changed := digest != e.lastDigest
			e.lastDigest = digest
			e.mu.Unlock()
			if changed {
				e.notifyChange()
			}
		}
	}
}

func sessionsDigest(sessions []apitypes.Session) string {
	var b strings.Builder
	for _, s := range sessions {
		b.WriteString(s.Agent)
		b.WriteByte('|')
		b.WriteString(s.SessionID)
		b.WriteByte('|')
		b.WriteString(string(s.State))
		b.WriteByte('|')
		b.WriteString(s.Confidence)
		b.WriteByte('|')
		b.WriteString(s.AttentionReason)
		b.WriteByte('|')
		b.WriteString(s.ParentSessionID)
		b.WriteByte('|')
		b.WriteString(s.Message)
		b.WriteByte('\n')
	}
	return b.String()
}

// Snapshot computes the authoritative, fused, reconciled session list across all 26 agents.
func (e *StateEngine) Snapshot() []apitypes.Session {
	now := e.nowFn()
	if e.cfg == nil {
		return []apitypes.Session{}
	}

	// 1. Collect & reconcile local marker bus (native + WSL cross-boundary).
	rawMarkers := ReadAllMarkers(e.cfg.MarkersDirs())
	markerByKey := make(map[string]MarkerEntry, len(rawMarkers))
	codexMarkers := make([]MarkerEntry, 0, 4)

	for _, m := range rawMarkers {
		if m.SessionID == "unknown" || m.SessionID == "test-sum" {
			continue
		}
		mode := e.cfg.StatusAgentMode(m.Agent)
		if mode == StatusModeOff || mode == StatusModeFile {
			continue
		}
		reconciled, keep := e.reconcileMarker(m, now)
		if !keep {
			continue
		}
		if reconciled.Agent == "codex" {
			codexMarkers = append(codexMarkers, reconciled)
			continue
		}
		key := reconciled.Agent + "\x00" + reconciled.SessionID
		markerByKey[key] = reconciled
	}

	resultByKey := make(map[string]apitypes.Session, len(markerByKey)+16)
	for key, m := range markerByKey {
		resultByKey[key] = markerToSession(m)
	}

	// 2. Codex multi-signal fusion (rollout logs + v0.122+ hooks).
	codexMode := e.cfg.StatusAgentMode("codex")
	if codexMode != StatusModeOff {
		var rollouts []CodexSessionMeta
		if codexMode != StatusModeHook {
			rollouts = e.collectCodexRollouts()
		}
		fusedCodex := fuseCodexSignals(codexMarkers, rollouts, now)
		for _, s := range fusedCodex {
			resultByKey["codex\x00"+s.SessionID] = s
		}
	}

	// 3. Structured IDE task logs (Cline / Roo / Kilo VS Code ui_messages.json + Cline CLI).
	for _, agent := range []string{"cline", "roo", "kilo"} {
		mode := e.cfg.StatusAgentMode(agent)
		if mode == StatusModeOff || mode == StatusModeHook {
			continue
		}
		roots := e.cfg.StatusDataRoots(agent)
		for _, sess := range scanClineFamilyStates(agent, roots, now) {
			key := sess.Agent + "\x00" + sess.SessionID
			if existing, exists := resultByKey[key]; exists {
				// Exact marker wins if newer; still borrow richer display/cwd/assistant text.
				resultByKey[key] = mergeSessionMeta(existing, sess)
			} else {
				resultByKey[key] = sess
			}
		}
	}

	// 4. Passive / file fallback across remaining agents (strictly ConfidenceInferred, working<->idle only).
	for _, spec := range allAgentSpecs {
		if spec.Slug == "codex" || spec.Slug == "cline" || spec.Slug == "roo" {
			continue
		}
		mode := e.cfg.StatusAgentMode(spec.Slug)
		if mode == StatusModeOff || mode == StatusModeHook {
			continue
		}
		roots := e.cfg.StatusDataRoots(spec.Slug)
		if len(roots) == 0 {
			continue
		}
		for _, sess := range scanPassiveAgentStates(spec.Slug, roots, now) {
			// Enforce Lock #6: inferred channels ONLY transition working <-> idle, NEVER done/confirm.
			sess = enforceInferredSemantics(sess)
			key := sess.Agent + "\x00" + sess.SessionID
			if existing, exists := resultByKey[key]; exists {
				// Fresh marker wins over passive file scan (never let mtime overwrite exact done/idle/confirm).
				resultByKey[key] = mergeSessionMeta(existing, sess)
				continue
			}
			// Avoid duplicate passive entry when an exact marker for the same agent + cwd
			// uses a synthetic session ID; skip for antigravity where conversation_id is exact
			// and multiple independent tabs often share one project cwd.
			if sess.Agent != "antigravity" && hasExactMarkerForAgentCwd(resultByKey, sess.Agent, sess.Cwd, now) {
				continue
			}
			resultByKey[key] = sess
		}
	}

	out := make([]apitypes.Session, 0, len(resultByKey))
	for _, s := range resultByKey {
		if s.Confidence == apitypes.ConfidenceInferred {
			s = enforceInferredSemantics(s)
		}
		out = append(out, s)
	}

	// 4.5 Enrich Antigravity sessions with parent_conversation_id, title, agent_name,
	// and live background-task run state from conversation_summaries.db before universal subagent folding.
	enrichAntigravitySessions(out, e.cfg.StatusDataRoots("antigravity"), markerByKey, now)

	// 5. Universal subagent folding + deterministic sort.
	out = FoldSubagentStates(out)
	sort.Slice(out, func(i, j int) bool {
		if out[i].Agent != out[j].Agent {
			return out[i].Agent < out[j].Agent
		}
		return out[i].SessionID < out[j].SessionID
	})

	// 同步缓存带宿主 PID 的会话候选，供同进程嵌入式 MCP 网关低开销读取。
	// 同时按 (agent, cwd) 记录唯一宿主 PID，补全被动扫盘会话（如 Antigravity）缺失的 OwnerPID。
	ownerPIDByKey := make(map[string]int, len(markerByKey)+len(codexMarkers))
	ownerPIDByAgentCwd := make(map[string]int, len(markerByKey))
	recordAgentCwdPID := func(agent, cwd string, pid int) {
		if pid <= 1 {
			return
		}
		normCwd := normalizeCwdForPIDMatch(cwd)
		if normCwd == "" {
			return
		}
		ck := agent + "\x00" + normCwd
		if prev, exists := ownerPIDByAgentCwd[ck]; !exists {
			ownerPIDByAgentCwd[ck] = pid
		} else if prev != pid {
			ownerPIDByAgentCwd[ck] = -1 // 多进程共享同一目录时标记歧义，避免误借 PID
		}
	}
	for key, m := range markerByKey {
		if m.PID > 0 {
			ownerPIDByKey[key] = m.PID
			recordAgentCwdPID(m.Agent, m.Cwd, m.PID)
		}
	}
	for _, m := range codexMarkers {
		if m.PID > 0 {
			key := "codex\x00" + m.SessionID
			if ownerPIDByKey[key] == 0 {
				ownerPIDByKey[key] = m.PID
			}
			recordAgentCwdPID("codex", m.Cwd, m.PID)
		}
	}
	candidates := make([]SessionLinkCandidate, len(out))
	for i, s := range out {
		pid := ownerPIDByKey[s.Agent+"\x00"+s.SessionID]
		if pid <= 1 && strings.TrimSpace(s.ParentSessionID) != "" {
			pid = ownerPIDByKey[s.Agent+"\x00"+strings.TrimSpace(s.ParentSessionID)]
		}
		if pid <= 1 && strings.TrimSpace(s.Cwd) != "" {
			if byCwd := ownerPIDByAgentCwd[s.Agent+"\x00"+normalizeCwdForPIDMatch(s.Cwd)]; byCwd > 1 {
				pid = byCwd
			}
		}
		candidates[i] = SessionLinkCandidate{
			Session:  s,
			OwnerPID: pid,
		}
	}
	sig := formatLinkCandidatesSignature(candidates)
	e.mu.Lock()
	changed := sig != e.lastCandidatesSig
	e.lastCandidates = candidates
	e.lastCandidatesAt = now
	e.lastCandidatesSig = sig
	cb := e.onCandidatesChanged
	e.mu.Unlock()
	if changed && cb != nil {
		cb()
	}

	return out
}

func normalizeCwdForPIDMatch(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = strings.ReplaceAll(s, "\\", "/")
	s = strings.TrimRight(s, "/")
	return strings.ToLower(s)
}

func formatLinkCandidatesSignature(candidates []SessionLinkCandidate) string {
	if len(candidates) == 0 {
		return ""
	}
	var b strings.Builder
	for i, c := range candidates {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(c.Session.Agent)
		b.WriteByte('|')
		b.WriteString(c.Session.SessionID)
		b.WriteByte('|')
		b.WriteString(string(c.Session.State))
		b.WriteByte('|')
		b.WriteString(strconv.Itoa(c.OwnerPID))
		b.WriteByte('|')
		b.WriteString(c.Session.Cwd)
	}
	return b.String()
}

func (e *StateEngine) collectCodexRollouts() []CodexSessionMeta {
	e.mu.RLock()
	cw := e.codexWatch
	e.mu.RUnlock()

	roots := e.cfg.StatusDataRoots("codex")
	var all []CodexSessionMeta
	byID := make(map[string]int)
	addOrKeepNewer := func(m CodexSessionMeta) {
		if idx, dup := byID[m.Session.SessionID]; dup {
			if m.Session.UpdatedAt.After(all[idx].Session.UpdatedAt) {
				all[idx] = m
			}
			return
		}
		byID[m.Session.SessionID] = len(all)
		all = append(all, m)
	}

	if cw != nil && cw.Ready() {
		for _, m := range cw.SnapshotWithMeta() {
			addOrKeepNewer(m)
		}
		// Scan any additional roots (e.g. WSL or Orca managed codex sessions).
		for i := 1; i < len(roots); i++ {
			extra, _ := ScanCodexWithMeta(roots[i])
			for _, m := range extra {
				addOrKeepNewer(m)
			}
		}
		return all
	}

	for _, r := range roots {
		metas, _ := ScanCodexWithMeta(r)
		for _, m := range metas {
			addOrKeepNewer(m)
		}
	}
	return all
}

func (e *StateEngine) reconcileMarker(m MarkerEntry, now time.Time) (MarkerEntry, bool) {
	spec, ok := LookupAgentSpec(m.Agent)
	policy := defaultExactStale
	if ok {
		policy = spec.Stale
	}
	// PID liveness sweep (native OS only; cross-boundary WSL markers use shorter staleness instead).
	if !m.CrossBoundary && m.PID > 0 && e.isPIDAlive != nil && !e.isPIDAlive(m.PID) {
		if m.State == apitypes.StateWorking || m.State == apitypes.StateConfirm {
			m.State = apitypes.StateIdle
			m.AttentionReason = ""
		}
	}

	age := now.Sub(m.UpdatedAt)
	switch m.State {
	case apitypes.StateIdle:
		if age > policy.IdleDrop {
			return m, false
		}
	case apitypes.StateDone:
		if age > policy.DoneStale {
			m.State = apitypes.StateIdle
		}
	case apitypes.StateWorking:
		limit := policy.WorkingStale
		if m.CrossBoundary && policy.CrossBoundaryWorking > 0 {
			limit = policy.CrossBoundaryWorking
		}
		if age > limit {
			m.State = apitypes.StateIdle
		}
	case apitypes.StateConfirm:
		if age > policy.ConfirmStale {
			m.State = apitypes.StateIdle
			m.AttentionReason = ""
		}
	}
	if m.State != apitypes.StateConfirm {
		m.AttentionReason = ""
	}
	return m, true
}

func markerToSession(m MarkerEntry) apitypes.Session {
	src := m.Source
	if src == "" {
		src = m.Agent + "-hook"
	}
	conf := m.Confidence
	if conf == "" {
		conf = apitypes.ConfidenceExact
	}
	return apitypes.Session{
		Agent:                m.Agent,
		SessionID:            m.SessionID,
		ParentSessionID:      m.ParentSessionID,
		DisplayName:          m.DisplayName,
		State:                m.State,
		Confidence:           conf,
		AttentionReason:      m.AttentionReason,
		Message:              m.Message,
		Cwd:                  m.Cwd,
		LastAssistantMessage: m.LastAssistantMessage,
		Source:               src,
		UpdatedAt:            m.UpdatedAt,
	}
}

// fuseCodexSignals reconciles Codex v0.122+ hook markers with Codex rollout log snapshots.
// Crucially, Codex emits PermissionRequest via hook but has NO PermissionResolved hook:
// when the rollout emits a newer tool output / completion timestamp, confirm immediately flips back!
func fuseCodexSignals(markers []MarkerEntry, rollouts []CodexSessionMeta, now time.Time) []apitypes.Session {
	matchedMarkers := make([]bool, len(markers))
	out := make([]apitypes.Session, 0, len(rollouts)+len(markers))

	for _, r := range rollouts {
		sess := r.Session
		if sess.Confidence == "" {
			sess.Confidence = apitypes.ConfidenceExact
		}
		idx := findMatchingCodexMarker(markers, matchedMarkers, r)
		if idx < 0 {
			out = append(out, sess)
			continue
		}
		matchedMarkers[idx] = true
		m := markers[idx]
		ms := markerToSession(m)

		// PermissionRequest resolution override: rollout tool output / completion newer than confirm marker.
		if m.State == apitypes.StateConfirm && r.LastToolOutputAt.After(m.UpdatedAt) {
			sess = mergeSessionMeta(sess, ms)
			if sess.State == apitypes.StateConfirm {
				sess.State = apitypes.StateWorking
				sess.AttentionReason = ""
			}
			out = append(out, sess)
			continue
		}

		// Otherwise prefer whichever exact signal is newer, preserving rollout's canonical SessionID & hierarchy.
		if !m.UpdatedAt.Before(sess.UpdatedAt) {
			fused := ms
			fused.SessionID = sess.SessionID
			if fused.ParentSessionID == "" {
				fused.ParentSessionID = sess.ParentSessionID
			}
			fused = mergeSessionMeta(fused, sess)
			out = append(out, fused)
		} else {
			out = append(out, mergeSessionMeta(sess, ms))
		}
	}

	// Keep unmatched hook markers (e.g. brand-new Codex session before rollout flush).
	for i, m := range markers {
		if matchedMarkers[i] {
			continue
		}
		out = append(out, markerToSession(m))
	}
	_ = now
	return out
}

func findMatchingCodexMarker(markers []MarkerEntry, used []bool, r CodexSessionMeta) int {
	for i, m := range markers {
		if used[i] {
			continue
		}
		if m.SessionID == r.Session.SessionID {
			return i
		}
		if r.ThreadID != "" && m.SessionID == r.ThreadID {
			return i
		}
		if len(m.SessionID) >= 8 && strings.HasSuffix(r.Session.SessionID, m.SessionID) {
			return i
		}
	}
	return -1
}

func mergeSessionMeta(primary, secondary apitypes.Session) apitypes.Session {
	if strings.TrimSpace(primary.DisplayName) == "" {
		primary.DisplayName = secondary.DisplayName
	}
	if strings.TrimSpace(primary.Cwd) == "" {
		primary.Cwd = secondary.Cwd
	}
	if strings.TrimSpace(primary.Message) == "" {
		primary.Message = secondary.Message
	}
	if strings.TrimSpace(primary.LastAssistantMessage) == "" {
		primary.LastAssistantMessage = secondary.LastAssistantMessage
	}
	if strings.TrimSpace(primary.ParentSessionID) == "" {
		primary.ParentSessionID = secondary.ParentSessionID
	}
	return primary
}

func enforceInferredSemantics(s apitypes.Session) apitypes.Session {
	s.Confidence = apitypes.ConfidenceInferred
	s.AttentionReason = ""
	if s.State != apitypes.StateWorking {
		s.State = apitypes.StateIdle
	}
	return s
}

func hasExactMarkerForAgentCwd(byKey map[string]apitypes.Session, agent, cwd string, now time.Time) bool {
	cwd = strings.TrimSpace(cwd)
	if cwd == "" {
		return false
	}
	for _, s := range byKey {
		if s.Agent != agent || s.Confidence != apitypes.ConfidenceExact {
			continue
		}
		if strings.TrimSpace(s.Cwd) == cwd && now.Sub(s.UpdatedAt) <= 15*time.Minute {
			return true
		}
	}
	return false
}

// enrichAntigravitySessions attaches parent_session_id, real title, cwd, subagent role name,
// and live background-task run state from Antigravity's local conversation_summaries.db.
func enrichAntigravitySessions(sessions []apitypes.Session, roots []string, markerByKey map[string]MarkerEntry, now time.Time) {
	if len(sessions) == 0 || len(roots) == 0 {
		return
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	hasAgy := false
	for i := range sessions {
		if sessions[i].Agent == "antigravity" {
			hasAgy = true
			break
		}
	}
	if !hasAgy {
		return
	}
	meta := loadAntigravityMeta(roots)
	if len(meta) == 0 {
		return
	}
	for i := range sessions {
		s := &sessions[i]
		if s.Agent != "antigravity" {
			continue
		}
		m, ok := meta[s.SessionID]
		if !ok {
			continue
		}
		if strings.TrimSpace(s.ParentSessionID) == "" && m.ParentSessionID != "" {
			s.ParentSessionID = m.ParentSessionID
		}
		if strings.TrimSpace(s.Cwd) == "" && m.Cwd != "" {
			s.Cwd = m.Cwd
		}
		if strings.TrimSpace(s.ParentSessionID) != "" {
			// 子代理优先展示角色名（如 image-generator / research），避免在详情树里重复显示项目目录名。
			if m.AgentName != "" {
				s.DisplayName = m.AgentName
			} else if m.Title != "" {
				s.DisplayName = ShortSummary(m.Title, defaultSummaryRunes)
			}
			if strings.TrimSpace(s.Message) == "" && m.Title != "" {
				s.Message = ShortSummary(m.Title, defaultSummaryRunes)
			}
		} else {
			if m.Title != "" {
				s.Message = choosePreferredSessionTitle(s.Message, m.Title, defaultSummaryRunes)
			}
			if strings.TrimSpace(s.DisplayName) == "" || strings.HasPrefix(s.DisplayName, "agy-") {
				if strings.TrimSpace(s.Cwd) != "" {
					s.DisplayName = filepath.Base(s.Cwd)
				} else if m.Title != "" {
					s.DisplayName = ShortSummary(m.Title, defaultSummaryRunes)
				}
			}
		}

		// 结合本地摘要库的 not_fully_idle / status / killed 纠正后台任务运行期间的会话状态。
		marker, hasMarker := markerByKey["antigravity\x00"+s.SessionID]
		dbFresh := m.LastModifiedAt.IsZero() || now.Sub(m.LastModifiedAt) <= defaultExactStale.WorkingStale
		sessFresh := s.UpdatedAt.IsZero() || now.Sub(s.UpdatedAt) <= defaultExactStale.WorkingStale
		dbActive := !m.Killed && (m.NotFullyIdle || isAntigravityRunningStatus(m.Status))

		if s.Confidence == apitypes.ConfidenceInferred {
			if m.Killed {
				s.State = apitypes.StateIdle
			} else if dbActive && dbFresh {
				s.State = apitypes.StateWorking
				if m.LastModifiedAt.After(s.UpdatedAt) {
					s.UpdatedAt = m.LastModifiedAt
				}
			}
		} else {
			switch s.State {
			case apitypes.StateDone:
				// 当 Stop 钩子未显式确认 fullyIdle=true（例如 protojson 省略默认 false）且本地摘要库仍标记存在后台任务时，保持运行态。
				if (!hasMarker || !marker.StopFullyIdle) && dbActive && dbFresh && sessFresh {
					s.State = apitypes.StateWorking
					if m.LastModifiedAt.After(s.UpdatedAt) {
						s.UpdatedAt = m.LastModifiedAt
					}
				}
			case apitypes.StateWorking:
				if m.Killed && !m.LastModifiedAt.IsZero() && m.LastModifiedAt.After(s.UpdatedAt) {
					s.State = apitypes.StateIdle
					s.UpdatedAt = m.LastModifiedAt
				} else if hasMarker && marker.WaitingBackground && m.HasNotFullyIdleCol && !m.NotFullyIdle &&
					isAntigravityIdleStatus(m.Status) && !m.LastModifiedAt.IsZero() && m.LastModifiedAt.After(s.UpdatedAt) {
					// 后台任务静默结束且未再次唤醒模型时，按摘要库收敛为完成态。
					s.State = apitypes.StateDone
					s.UpdatedAt = m.LastModifiedAt
				}
			}
		}
	}
}

func isAntigravityRunningStatus(status string) bool {
	u := strings.ToUpper(strings.TrimSpace(status))
	return u != "" && (strings.Contains(u, "RUNNING") || strings.Contains(u, "ACTIVE") || strings.Contains(u, "EXECUTING"))
}

func isAntigravityIdleStatus(status string) bool {
	u := strings.ToUpper(strings.TrimSpace(status))
	return u == "" || strings.Contains(u, "IDLE") || strings.Contains(u, "COMPLETED") || strings.Contains(u, "STOPPED")
}
