package monitor

import (
	"encoding/json"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type fileCursor struct {
	Offset       int64              `json:"offset"`
	Size         int64              `json:"size"`
	ModUnixNs    int64              `json:"mod_unix_ns,omitempty"`
	WalSize      int64              `json:"wal_size,omitempty"`
	WalModNs     int64              `json:"wal_mod_ns,omitempty"`
	Watermark    int64              `json:"watermark,omitempty"`
	Kind         string             `json:"kind,omitempty"`
	LastModel    string             `json:"last_model,omitempty"`
	LastCwd      string             `json:"last_cwd,omitempty"`
	LastParent   string             `json:"last_parent,omitempty"`
	LastTotal    codexTotalBaseline `json:"last_total,omitempty"`
	CodexTurn    codexTurnState     `json:"codex_turn,omitempty"`
	ContextModNs int64              `json:"context_mod_ns,omitempty"`
	ContextSize  int64              `json:"context_size,omitempty"`
}

const (
	currentTimingBackfillVersion        = 1
	currentContextBackfillVersion       = 1
	currentResponseModelBackfillVersion = 1
)

type usageState struct {
	ServerURL                    string                    `json:"server_url,omitempty"`
	BackfillDone                 bool                      `json:"backfill_done"`
	LastDiscoverUnix             int64                     `json:"last_discover_unix,omitempty"`
	CodexModelHealDone           bool                      `json:"codex_model_heal_done,omitempty"`
	TimingBackfillVersion        int                       `json:"timing_backfill_version,omitempty"`
	ContextBackfillVersion       int                       `json:"context_backfill_version,omitempty"`
	ResponseModelBackfillVersion int                       `json:"response_model_backfill_version,omitempty"`
	Files                  map[string]fileCursor     `json:"files"`
	HermesTotals           map[string]hermesBaseline `json:"hermes_totals,omitempty"`
	CumulativeTotals       map[string]hermesBaseline `json:"cumulative_totals,omitempty"`
}

// UsageSyncer scans local Claude/Codex logs and reports usage events.
// Designed for frequent ticks (e.g. 1 minute):
//   - known files: Stat only; open/parse only when size > cursor
//   - directory discovery: slower cadence (default 10 minutes)
//   - cursor persistence only when something actually changed
type UsageSyncer struct {
	Cfg    *Config
	Rep    *Reporter
	Logger *slog.Logger
	// AccountResolver 按代理返回当前活跃登录账号键（通常由 QuotaSyncer.CurrentAccountKey 注入）。
	AccountResolver func(agent string) string

	mu    sync.Mutex
	state usageState
	path  string
	// codexRootIndex maps root thread id → rollout path; rebuilt each SyncOnce tick.
	codexRootIndex map[string]string

	// notifyCh receives real-time activity hints (hook/plugin/file change) to trigger debounced incremental sync.
	notifyCh chan struct{}
	// LiveDebounce coalesces bursty live activity before syncing (default 1.2s).
	LiveDebounce time.Duration
	// LiveDiscoverCooldown bounds how often live events trigger directory discovery (default 15s).
	LiveDiscoverCooldown time.Duration
	// FastCheckInterval checks known files via cheap Stat between periodic ticks (default 5s).
	FastCheckInterval time.Duration
	lastLiveDiscover  time.Time
}

func NewUsageSyncer(cfg *Config, rep *Reporter, logger *slog.Logger) *UsageSyncer {
	if logger == nil {
		logger = slog.Default()
	}
	path := cfg.UsageStateFile
	if path == "" {
		home, _ := os.UserHomeDir()
		path = filepath.Join(home, ".agent-status", "usage-cursors.json")
	}
	u := &UsageSyncer{
		Cfg:                  cfg,
		Rep:                  rep,
		Logger:               logger,
		path:                 path,
		notifyCh:             make(chan struct{}, 1),
		LiveDebounce:         1200 * time.Millisecond,
		LiveDiscoverCooldown: 15 * time.Second,
		FastCheckInterval:    5 * time.Second,
	}
	u.state.Files = map[string]fileCursor{}
	u.state.HermesTotals = map[string]hermesBaseline{}
	u.state.CumulativeTotals = map[string]hermesBaseline{}
	_ = u.load()
	u.rebindServerIfNeeded()
	// Force a directory discovery on the first tick after startup so new
	// agent sources (e.g. a freshly added pi sessions dir) are picked up
	// immediately instead of waiting out the periodic discover interval.
	u.state.LastDiscoverUnix = 0
	return u
}

func normalizeServerURL(raw string) string {
	s := strings.TrimSpace(raw)
	for strings.HasSuffix(s, "/") {
		s = strings.TrimSuffix(s, "/")
	}
	return s
}

// rebindServerIfNeeded resets local cursors when the configured server changes,
// so a fresh/empty server receives a full historical backfill.
func (u *UsageSyncer) rebindServerIfNeeded() {
	target := ""
	if u.Cfg != nil {
		target = normalizeServerURL(u.Cfg.ServerURL)
	}
	if target == "" {
		return
	}
	if normalizeServerURL(u.state.ServerURL) == target {
		return
	}
	u.Logger.Info("用量游标绑定服务端已变化，将全量重传",
		"原服务地址", u.state.ServerURL,
		"新服务地址", target,
		"原文件数", len(u.state.Files),
	)
	u.state = usageState{
		ServerURL:             target,
		BackfillDone:          false,
		TimingBackfillVersion:        currentTimingBackfillVersion,
		ResponseModelBackfillVersion: currentResponseModelBackfillVersion,
		Files:                 map[string]fileCursor{},
		HermesTotals:          map[string]hermesBaseline{},
		CumulativeTotals:      map[string]hermesBaseline{},
	}
}

func (u *UsageSyncer) load() error {
	data, err := os.ReadFile(u.path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	var st usageState
	if err := json.Unmarshal(data, &st); err != nil {
		return err
	}
	if st.Files == nil {
		st.Files = map[string]fileCursor{}
	}
	if st.HermesTotals == nil {
		st.HermesTotals = map[string]hermesBaseline{}
	}
	if st.CumulativeTotals == nil {
		st.CumulativeTotals = map[string]hermesBaseline{}
	}
	for path, cur := range st.Files {
		if cur.Kind == "" {
			cur.Kind = inferUsageKind(path)
			st.Files[path] = cur
		}
	}
	u.state = st
	return nil
}

func (u *UsageSyncer) save() error {
	if err := os.MkdirAll(filepath.Dir(u.path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(u.state, "", "  ")
	if err != nil {
		return err
	}
	tmp := u.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, u.path)
}

func (u *UsageSyncer) discoverInterval() time.Duration {
	sec := 0
	if u.Cfg != nil {
		sec = u.Cfg.UsageDiscoverSec
	}
	if sec <= 0 {
		sec = 600
	}
	return time.Duration(sec) * time.Second
}

func (u *UsageSyncer) shouldDiscover(now time.Time) bool {
	if !u.state.BackfillDone {
		return true
	}
	if u.state.LastDiscoverUnix <= 0 {
		return true
	}
	last := time.Unix(u.state.LastDiscoverUnix, 0)
	return now.Sub(last) >= u.discoverInterval()
}

// SyncOnce reconciles usage events once.
// Hot path avoids re-reading unchanged files so a 1-minute tick stays cheap.
func (u *UsageSyncer) SyncOnce() error {
	u.mu.Lock()
	defer u.mu.Unlock()

	u.rebindServerIfNeeded()
	u.codexRootIndex = nil // rebuild lazily for this tick

	now := time.Now().UTC()
	dirty := false
	if u.healCodexUnknownModels() {
		dirty = true
	}
	if u.healTimingBackfill() {
		dirty = true
	}
	if u.healContextBackfill() {
		dirty = true
	}
	if u.healResponseModelBackfill() {
		dirty = true
	}
	doDiscover := u.shouldDiscover(now)

	if doDiscover {
		if u.discoverFiles() {
			dirty = true
		}
		u.state.LastDiscoverUnix = now.Unix()
		dirty = true
	}

	var batch []apitypes.UsageEvent
	var patchBatch []apitypes.UsageTimingPatch
	var ctxBatch []apitypes.SessionContextBreakdown
	ctxCutoff := now.Add(-contextSnapshotActiveWindow)
	// 本轮各代理当前活跃账号键缓存，避免同一轮扫描反复读本地凭证文件。
	tickAccounts := map[string]string{}
	resolveLiveAccount := func(agent string) string {
		ag := strings.ToLower(strings.TrimSpace(agent))
		if ag == "" {
			return ""
		}
		if cached, ok := tickAccounts[ag]; ok {
			return cached
		}
		accKey := ""
		if u.AccountResolver != nil {
			accKey = strings.TrimSpace(u.AccountResolver(ag))
		}
		if accKey == "" || accKey == "default" {
			accKey = ResolveLocalAgentAccountKey(QuotaFetchEnv{Cfg: u.Cfg, Now: now}, ag, "")
		}
		if accKey == "default" {
			accKey = ""
		}
		tickAccounts[ag] = accKey
		return accKey
	}
	// stampAccountKeys 为新采集的事件补齐所属账号键：
	// 1) 多账号隔离目录下的事件直接按槽位自身凭证归属（含历史回扫）；
	// 2) 常规目录仅对稳态增量或 30 分钟内的近期事件打上当前活跃账号键，避免旧历史误归到当前号。
	stampAccountKeys := func(srcPath string, evs []apitypes.UsageEvent) {
		if len(evs) == 0 {
			return
		}
		isoChecked := false
		isoKey := ""
		for i := range evs {
			if strings.TrimSpace(evs[i].AccountKey) != "" {
				continue
			}
			ag := strings.ToLower(strings.TrimSpace(evs[i].Agent))
			if ag == "" {
				continue
			}
			if !isoChecked {
				isoKey = resolveIsolatedAccountKeyFromPath(ag, srcPath)
				isoChecked = true
			}
			if isoKey != "" {
				evs[i].AccountKey = isoKey
				continue
			}
			if !u.state.BackfillDone && !evs[i].OccurredAt.IsZero() && now.Sub(evs[i].OccurredAt) > 30*time.Minute {
				continue
			}
			if k := resolveLiveAccount(ag); k != "" {
				evs[i].AccountKey = k
			}
		}
	}
	// pending holds file advances that must not stick if their events fail to upload.
	type pendingAdvance struct {
		path   string
		cur    fileCursor
		hermes map[string]hermesBaseline
		cum    map[string]hermesBaseline
	}
	var pending []pendingAdvance

	commitPending := func() {
		if u.state.HermesTotals == nil {
			u.state.HermesTotals = map[string]hermesBaseline{}
		}
		if u.state.CumulativeTotals == nil {
			u.state.CumulativeTotals = map[string]hermesBaseline{}
		}
		for _, p := range pending {
			u.state.Files[p.path] = p.cur
			for k, v := range p.hermes {
				u.state.HermesTotals[k] = v
			}
			for k, v := range p.cum {
				u.state.CumulativeTotals[k] = v
			}
			dirty = true
		}
		pending = pending[:0]
	}

	flush := func(force bool) error {
		if len(batch) == 0 && len(patchBatch) == 0 && len(ctxBatch) == 0 {
			return nil
		}
		if !force && len(batch) < 400 && len(patchBatch) < 400 && len(ctxBatch) < 200 {
			return nil
		}
		if len(batch) > 0 && len(patchBatch) > 0 {
			patchBatch = bindTimingPatchesToEvents(batch, patchBatch)
		}
		if len(ctxBatch) > 1 {
			ctxBatch = dedupeContextSnapshots(ctxBatch)
		}
		for len(batch) > 0 {
			n := 500
			if n > len(batch) {
				n = len(batch)
			}
			chunk := batch[:n]
			batch = batch[n:]
			if err := u.Rep.ReportUsage(chunk); err != nil {
				batch = append(chunk, batch...)
				return err
			}
		}
		for len(patchBatch) > 0 {
			n := 500
			if n > len(patchBatch) {
				n = len(patchBatch)
			}
			pchunk := patchBatch[:n]
			patchBatch = patchBatch[n:]
			if err := u.Rep.ReportUsageWithPatches(nil, pchunk); err != nil {
				patchBatch = append(pchunk, patchBatch...)
				return err
			}
		}
		for len(ctxBatch) > 0 {
			n := 500
			if n > len(ctxBatch) {
				n = len(ctxBatch)
			}
			cchunk := ctxBatch[:n]
			ctxBatch = ctxBatch[n:]
			if err := u.Rep.ReportUsageFull(nil, nil, cchunk); err != nil {
				ctxBatch = append(cchunk, ctxBatch...)
				return err
			}
		}
		// Only advance file cursors after the related batches uploaded successfully.
		commitPending()
		return nil
	}

	// 固定遍历顺序：让 copilot-state 先于 copilot-db 处理，以便跨源时间戳去重生效。
	paths := make([]string, 0, len(u.state.Files))
	for p := range u.state.Files {
		paths = append(paths, p)
	}
	sort.Slice(paths, func(i, j int) bool {
		ki := usageKindOrInfer(u.state.Files[paths[i]].Kind, paths[i])
		kj := usageKindOrInfer(u.state.Files[paths[j]].Kind, paths[j])
		pi, pj := usageKindPriority(ki), usageKindPriority(kj)
		if pi != pj {
			return pi < pj
		}
		return paths[i] < paths[j]
	})

	var agMeta map[string]antigravitySessionMeta
	var agMetaLoaded bool
	var copilotTurns *copilotTurnIndex

	for _, path := range paths {
		cur, exists := u.state.Files[path]
		if !exists {
			continue
		}
		kind := usageKindOrInfer(cur.Kind, path)
		if agentSlug := usageKindAgent(kind); agentSlug != "" && u.Cfg != nil && u.Cfg.UsageAgentDisabled(agentSlug) {
			delete(u.state.Files, path)
			dirty = true
			continue
		}

		if isSQLiteUsageKind(kind) {
			size, modNs, walSize, walModNs, ok := statWithWAL(path)
			if !ok {
				delete(u.state.Files, path)
				dirty = true
				continue
			}
			dbSigMod := maxInt64(modNs, walModNs)
			dbSigSize := size + walSize
			usageUnchanged := cur.Size == size && cur.ModUnixNs == modNs && cur.WalSize == walSize && cur.WalModNs == walModNs && cur.ModUnixNs != 0
			needCtx := supportsContextBreakdownKind(kind) && (cur.ContextModNs != dbSigMod || cur.ContextSize != dbSigSize)
			if usageUnchanged && !needCtx {
				continue
			}
			var events []apitypes.UsageEvent
			var newWM = cur.Watermark
			var hermesDelta map[string]hermesBaseline
			var cumDelta map[string]hermesBaseline
			var parseErr error
			if !usageUnchanged {
				switch kind {
				case "opencode-db":
					events, newWM, parseErr = ParseOpenCodeSQLite(path, cur.Watermark)
				case "kilo-db":
					events, newWM, parseErr = ParseOpenCodeSchemaSQLite(path, "kilo", cur.Watermark)
				case "zcode-db":
					events, newWM, parseErr = ParseOpenCodeSchemaSQLite(path, "zcode", cur.Watermark)
				case "copilot-db":
					if copilotTurns == nil {
						copilotTurns = u.buildCopilotTurnIndexFromState()
					}
					events, newWM, parseErr = ParseCopilotSessionStoreDB(path, cur.Watermark, copilotTurns)
				case "openclaw-db":
					events, newWM, parseErr = ParseOpenClawSQLite(path, cur.Watermark)
				case "hermes-db":
					events, hermesDelta, parseErr = ParseHermesSQLite(path, u.state.HermesTotals)
				case "goose-db":
					events, newWM, cumDelta, parseErr = ParseGooseSQLite(path, cur.Watermark, u.state.CumulativeTotals)
				case "zed-db":
					events, cumDelta, parseErr = ParseZedSQLite(path, u.state.CumulativeTotals)
				case "kiro-db":
					events, parseErr = ParseKiroSQLite(path)
				}
				if parseErr != nil {
					u.Logger.Warn("解析数据库用量日志失败", "类型", kind, "路径", path, "错误", parseErr)
					continue
				}
			}
			var ctxSnaps []apitypes.SessionContextBreakdown
			ctxModNext, ctxSizeNext := cur.ContextModNs, cur.ContextSize
			var ctxErr error
			if needCtx {
				ctxSnaps, ctxErr = extractContextSnapshotsForPath(kind, path, ctxCutoff)
				if ctxErr != nil {
					u.Logger.Warn("提取上下文快照失败，稍后重试", "类型", kind, "路径", path, "错误", ctxErr)
				} else {
					ctxModNext, ctxSizeNext = dbSigMod, dbSigSize
				}
			}
			if usageUnchanged && ctxErr != nil {
				continue
			}
			next := fileCursor{
				Size:         size,
				ModUnixNs:    modNs,
				WalSize:      walSize,
				WalModNs:     walModNs,
				Watermark:    newWM,
				Kind:         kind,
				ContextModNs: ctxModNext,
				ContextSize:  ctxSizeNext,
			}
			if len(events) > 0 || len(ctxSnaps) > 0 {
				stampAccountKeys(path, events)
				batch = append(batch, events...)
				ctxBatch = append(ctxBatch, ctxSnaps...)
				pending = append(pending, pendingAdvance{path: path, cur: next, hermes: hermesDelta, cum: cumDelta})
				if err := flush(false); err != nil {
					u.state.BackfillDone = false
					if dirty {
						if saveErr := u.save(); saveErr != nil {
							u.Logger.Warn("保存用量游标失败", "错误", saveErr)
						}
					}
					return err
				}
			} else if next != cur {
				u.state.Files[path] = next
				dirty = true
			}
			continue
		}

		info, err := os.Stat(path)
		if err != nil {
			if os.IsNotExist(err) {
				delete(u.state.Files, path)
				dirty = true
			}
			continue
		}

		if isFullRescanUsageKind(kind) {
			modNs := info.ModTime().UnixNano()
			usageUnchanged := cur.Size == info.Size() && cur.ModUnixNs == modNs && cur.ModUnixNs != 0
			isRecent := info.ModTime().UTC().After(ctxCutoff)
			needCtx := supportsContextBreakdownKind(kind) && isRecent && (cur.ContextModNs != modNs || cur.ContextSize != info.Size())
			if usageUnchanged && !needCtx {
				continue
			}
			var events []apitypes.UsageEvent
			var cumDelta map[string]hermesBaseline
			var parseErr error
			if !usageUnchanged {
				switch kind {
				case "opencode-json":
					events, parseErr = ParseOpenCodeLegacyJSON(path)
				case "gemini-json":
					events, parseErr = ParseGeminiSessionJSON(path)
				case "dsh":
					events, parseErr = ParseDSHUsageFile(path)
				case "copilot-state":
					events, parseErr = ParseCopilotSessionStateFile(path)
					if parseErr == nil && len(events) > 0 {
						if copilotTurns == nil {
							copilotTurns = newCopilotTurnIndex()
						}
						for _, ev := range events {
							copilotTurns.add(ev.SessionID, ev.OccurredAt.UnixMilli())
						}
					}
				case "cline-ui":
					events, parseErr = ParseClineVSCodeUIMessages(path, "cline")
				case "roo-ui":
					events, parseErr = ParseClineVSCodeUIMessages(path, "roo")
				case "kilo-ui":
					events, parseErr = ParseClineVSCodeUIMessages(path, "kilo")
				case "cline-cli":
					events, parseErr = ParseClineCLIMessages(path)
				case "amp":
					events, parseErr = ParseAmpThreadFile(path)
				case "droid":
					events, cumDelta, parseErr = ParseDroidSettingsFile(path, u.state.CumulativeTotals)
				case "kiro-cli":
					events, parseErr = ParseKiroCLISessionJSON(path)
				case "grok-updates":
					events, parseErr = ParseGrokUpdatesFile(path)
				}
				if parseErr != nil {
					u.Logger.Warn("解析用量日志失败", "类型", kind, "路径", path, "错误", parseErr)
					continue
				}
			}
			var ctxSnaps []apitypes.SessionContextBreakdown
			ctxModNext, ctxSizeNext := cur.ContextModNs, cur.ContextSize
			var ctxErr error
			if supportsContextBreakdownKind(kind) && isRecent && (needCtx || !usageUnchanged) {
				ctxSnaps, ctxErr = extractContextSnapshotsForPath(kind, path, ctxCutoff)
				if ctxErr != nil {
					u.Logger.Warn("提取上下文快照失败，稍后重试", "类型", kind, "路径", path, "错误", ctxErr)
				} else {
					ctxModNext, ctxSizeNext = modNs, info.Size()
				}
			}
			if usageUnchanged && ctxErr != nil {
				continue
			}
			next := fileCursor{
				Size:         info.Size(),
				ModUnixNs:    modNs,
				Kind:         kind,
				ContextModNs: ctxModNext,
				ContextSize:  ctxSizeNext,
			}
			if len(events) > 0 || len(ctxSnaps) > 0 {
				stampAccountKeys(path, events)
				batch = append(batch, events...)
				ctxBatch = append(ctxBatch, ctxSnaps...)
				pending = append(pending, pendingAdvance{path: path, cur: next, cum: cumDelta})
				if err := flush(false); err != nil {
					u.state.BackfillDone = false
					if dirty {
						if saveErr := u.save(); saveErr != nil {
							u.Logger.Warn("保存用量游标失败", "错误", saveErr)
						}
					}
					return err
				}
			} else if next != cur {
				u.state.Files[path] = next
				dirty = true
			}
			continue
		}

		// 追加型 JSONL 字节偏移模式：被截断或替换时从 0 重读。
		if cur.Size > info.Size() || cur.Offset > info.Size() {
			cur = fileCursor{Kind: kind, LastModel: cur.LastModel, LastCwd: cur.LastCwd, LastParent: cur.LastParent}
			dirty = true
		}

		ctxSigMod, ctxSigSize := contextSignatureForFile(kind, path, info)
		isRecentFile := time.Unix(0, ctxSigMod).UTC().After(ctxCutoff)
		needCtxOnly := supportsContextBreakdownKind(kind) && isRecentFile && (cur.ContextModNs != ctxSigMod || cur.ContextSize != ctxSigSize)

		// Fully caught up and size stable: no open, no parse (unless context snapshot needs refresh).
		if info.Size() == cur.Offset {
			updated := false
			if needCtxOnly {
				snaps, ctxErr := extractContextSnapshotsForPath(kind, path, ctxCutoff)
				if ctxErr != nil {
					u.Logger.Warn("提取上下文快照失败，稍后重试", "类型", kind, "路径", path, "错误", ctxErr)
				} else if len(snaps) > 0 {
					cur.Size = info.Size()
					cur.Kind = kind
					cur.ContextModNs = ctxSigMod
					cur.ContextSize = ctxSigSize
					ctxBatch = append(ctxBatch, snaps...)
					pending = append(pending, pendingAdvance{path: path, cur: cur})
					if err := flush(false); err != nil {
						u.state.BackfillDone = false
						if dirty {
							if saveErr := u.save(); saveErr != nil {
								u.Logger.Warn("保存用量游标失败", "错误", saveErr)
							}
						}
						return err
					}
					continue
				} else {
					cur.ContextModNs = ctxSigMod
					cur.ContextSize = ctxSigSize
					updated = true
				}
			}
			if cur.Size != info.Size() || cur.Kind == "" {
				cur.Size = info.Size()
				cur.Kind = kind
				updated = true
			}
			if updated {
				u.state.Files[path] = cur
				dirty = true
			}
			continue
		}

		// 可选本地 OTel 遥测导出文件：只抽取计时补丁，绑定到既有调用事件，严防双计。
		if strings.HasPrefix(kind, "otel-") {
			otelAgent := usageKindAgent(kind)
			patches, newOff, pErr := ParseOtelTimingFile(path, otelAgent, cur.Offset)
			if pErr != nil {
				u.Logger.Warn("解析本地遥测日志失败", "类型", kind, "路径", path, "错误", pErr)
				continue
			}
			next := fileCursor{
				Offset: newOff,
				Size:   info.Size(),
				Kind:   kind,
			}
			if len(patches) > 0 {
				patchBatch = append(patchBatch, patches...)
				pending = append(pending, pendingAdvance{path: path, cur: next})
				if err := flush(false); err != nil {
					u.state.BackfillDone = false
					if dirty {
						if saveErr := u.save(); saveErr != nil {
							u.Logger.Warn("保存用量游标失败", "错误", saveErr)
						}
					}
					return err
				}
			} else if next != cur {
				u.state.Files[path] = next
				dirty = true
			}
			continue
		}

		var events []apitypes.UsageEvent
		var newOff int64
		lastModel := cur.LastModel
		lastCwd := cur.LastCwd
		lastParent := cur.LastParent
		lastTotal := cur.LastTotal
		codexTurn := cur.CodexTurn
		switch kind {
		case "claude":
			events, newOff, err = ParseClaudeUsageFile(path, cur.Offset)
		case "codebuddy", "workbuddy":
			events, newOff, err = ParseClaudeFamilyUsageFile(path, kind, cur.Offset)
		case "zcode-jsonl":
			events, newOff, err = ParseClaudeFamilyUsageFile(path, "zcode", cur.Offset)
		case "pi", "omp", "omo", "openclaw-jsonl":
			agent := kind
			if kind == "openclaw-jsonl" {
				agent = "openclaw"
			}
			events, newOff, lastModel, lastCwd, err = ParsePiFamilyUsageFile(path, agent, cur.Offset, cur.LastModel, cur.LastCwd)
		case "gemini-jsonl":
			events, newOff, lastModel, lastCwd, err = ParseGeminiUsageJSONL(path, cur.Offset, cur.LastModel, cur.LastCwd)
		case "antigravity":
			if !agMetaLoaded {
				agMetaLoaded = true
				agMeta = loadAntigravityMeta(u.Cfg.UsageRoots("antigravity"))
			}
			convID := antigravityConvIDFromPath(path)
			meta := agMeta[convID]
			if meta.Cwd == "" {
				meta.Cwd = cur.LastCwd
			}
			if meta.ParentSessionID == "" {
				meta.ParentSessionID = cur.LastParent
			}
			lastCwd = meta.Cwd
			lastParent = meta.ParentSessionID
			events, newOff, err = ParseAntigravityUsageFileWithMeta(path, cur.Offset, meta)
		case "copilot-otel":
			events, newOff, err = ParseCopilotOTELFile(path, cur.Offset)
		case "kimi":
			events, newOff, lastModel, lastCwd, err = ParseKimiUsageFile(path, cur.Offset, cur.LastModel, cur.LastCwd)
		case "qwen":
			events, newOff, lastCwd, err = ParseQwenUsageFile(path, cur.Offset, cur.LastCwd)
		case "grok-unified":
			events, newOff, lastModel, err = ParseGrokUnifiedLogFile(path, cur.Offset, cur.LastModel)
		default: // codex
			skip := 0
			if cur.Offset == 0 {
				// Build root index lazily once per tick for replay dedupe & parent mapping.
				u.ensureCodexRootIndex()
				skip = codexReplaySkipCount(path, u.codexRootIndex)
			}
			events, newOff, lastModel, lastTotal, codexTurn, err = ParseCodexUsageFileWithState(path, cur.Offset, cur.LastModel, cur.LastTotal, cur.CodexTurn, skip)
			if err == nil && len(events) > 0 {
				for i := range events {
					p := events[i].ParentSessionID
					if p == "" {
						p = lastParent
					}
					if p != "" {
						u.ensureCodexRootIndex()
						if rootPath, ok := u.codexRootIndex[p]; ok {
							p = strings.TrimSuffix(strings.TrimPrefix(filepath.Base(rootPath), "rollout-"), ".jsonl")
						}
						if p != events[i].SessionID {
							events[i].ParentSessionID = p
							lastParent = p
						}
					}
					if codexTurn.DedupeKey != "" && events[i].DedupeKey == codexTurn.DedupeKey {
						codexTurn.ParentSessionID = events[i].ParentSessionID
					}
				}
			}
		}
		if err != nil {
			u.Logger.Warn("解析用量日志失败", "类型", kind, "路径", path, "错误", err)
			continue
		}
		var ctxSnaps []apitypes.SessionContextBreakdown
		ctxModNext, ctxSizeNext := cur.ContextModNs, cur.ContextSize
		if supportsContextBreakdownKind(kind) && isRecentFile {
			var ctxErr error
			ctxSnaps, ctxErr = extractContextSnapshotsForPath(kind, path, ctxCutoff)
			if ctxErr != nil {
				u.Logger.Warn("提取上下文快照失败，稍后重试", "类型", kind, "路径", path, "错误", ctxErr)
			} else {
				ctxModNext, ctxSizeNext = ctxSigMod, ctxSigSize
			}
		}
		next := fileCursor{
			Offset:       newOff,
			Size:         info.Size(),
			Kind:         kind,
			LastModel:    lastModel,
			LastCwd:      lastCwd,
			LastParent:   lastParent,
			LastTotal:    lastTotal,
			CodexTurn:    codexTurn,
			ContextModNs: ctxModNext,
			ContextSize:  ctxSizeNext,
		}
		if len(events) > 0 || len(ctxSnaps) > 0 {
			stampAccountKeys(path, events)
			batch = append(batch, events...)
			ctxBatch = append(ctxBatch, ctxSnaps...)
			pending = append(pending, pendingAdvance{path: path, cur: next})
			if err := flush(false); err != nil {
				// Keep successful progress; never mark backfill complete on failure.
				u.state.BackfillDone = false
				if dirty {
					if saveErr := u.save(); saveErr != nil {
						u.Logger.Warn("保存用量游标失败", "错误", saveErr)
					}
				}
				return err
			}
		} else if next != cur {
			// No events: advancing offset is local-only and safe.
			u.state.Files[path] = next
			dirty = true
		}
	}

	if err := flush(true); err != nil {
		u.state.BackfillDone = false
		if dirty {
			if saveErr := u.save(); saveErr != nil {
				u.Logger.Warn("保存用量游标失败", "错误", saveErr)
			}
		}
		return err
	}
	if !u.state.BackfillDone {
		u.state.BackfillDone = true
		dirty = true
	}
	if u.Cfg != nil {
		if norm := normalizeServerURL(u.Cfg.ServerURL); norm != "" && u.state.ServerURL != norm {
			u.state.ServerURL = norm
			dirty = true
		}
	}
	if dirty {
		if err := u.save(); err != nil {
			u.Logger.Warn("保存用量游标失败", "错误", err)
		}
	}
	return nil
}

// healCodexUnknownModels once resets Codex cursors so events previously
// stored as model=unknown can be re-reported (server fills model on conflict).
func (u *UsageSyncer) healCodexUnknownModels() bool {
	if u.state.CodexModelHealDone {
		return false
	}
	changed := false
	for path, cur := range u.state.Files {
		kind := usageKindOrInfer(cur.Kind, path)
		if kind != "codex" {
			continue
		}
		// Force a full re-read; LastModel is rebuilt during parse.
		_ = cur
		u.state.Files[path] = fileCursor{Kind: kind}
		changed = true
	}
	u.state.CodexModelHealDone = true
	if changed {
		u.Logger.Info("用量修复：重扫 Codex 日志以回填模型名", "文件数", len(u.state.Files))
	}
	return true
}

// healTimingBackfill 在版本升级后自动一次性重扫支持首字延时与流式耗时的渠道文件，回填老记录。
func (u *UsageSyncer) healTimingBackfill() bool {
	if u.state.TimingBackfillVersion >= currentTimingBackfillVersion {
		return false
	}
	resetCount := 0
	for path, cur := range u.state.Files {
		kind := usageKindOrInfer(cur.Kind, path)
		switch kind {
		case "antigravity", "dsh", "kiro-db", "kiro-cli", "omp", "omo", "codex", "copilot-otel":
			u.state.Files[path] = fileCursor{Kind: kind}
			resetCount++
		}
	}
	u.state.TimingBackfillVersion = currentTimingBackfillVersion
	if resetCount > 0 && u.Logger != nil {
		u.Logger.Info("用量回填：升级计时解析能力，自动一次性重扫相关渠道日志", "文件数", resetCount)
	}
	return true
}

// healContextBackfill 在版本升级后为近期活跃会话一次性生成上下文窗口构成快照，不重扫历史用量事件。
func (u *UsageSyncer) healContextBackfill() bool {
	if u.state.ContextBackfillVersion >= currentContextBackfillVersion {
		return false
	}
	for path, cur := range u.state.Files {
		cur.ContextModNs = 0
		cur.ContextSize = 0
		u.state.Files[path] = cur
	}
	u.state.ContextBackfillVersion = currentContextBackfillVersion
	return true
}

// healResponseModelBackfill 在版本升级后自动一次性重扫支持上游返回模型字段的渠道文件，回填历史调用记录。
func (u *UsageSyncer) healResponseModelBackfill() bool {
	if u.state.ResponseModelBackfillVersion >= currentResponseModelBackfillVersion {
		return false
	}
	resetCount := 0
	for path, cur := range u.state.Files {
		kind := usageKindOrInfer(cur.Kind, path)
		switch {
		case kind == "antigravity" || kind == "copilot-db" || kind == "copilot-state" || kind == "copilot-otel" ||
			kind == "claude" || kind == "gemini-json" || kind == "gemini-jsonl" ||
			kind == "openclaw-db" || kind == "openclaw-jsonl" || strings.HasPrefix(kind, "otel-"):
			u.state.Files[path] = fileCursor{Kind: kind}
			resetCount++
		}
	}
	u.state.ResponseModelBackfillVersion = currentResponseModelBackfillVersion
	if resetCount > 0 && u.Logger != nil {
		u.Logger.Info("用量回填：升级上游返回模型解析，自动一次性重扫相关渠道日志", "文件数", resetCount)
	}
	return true
}

func maxInt64(a, b int64) int64 {
	if b > a {
		return b
	}
	return a
}

// contextSignatureForFile 计算单文件上下文快照变更签名；Antigravity 同时纳入同级 conversations/<id>.db 及其 WAL。
func contextSignatureForFile(kind, path string, info os.FileInfo) (modNs, size int64) {
	modNs = info.ModTime().UnixNano()
	size = info.Size()
	if kind == "antigravity" {
		if dbPath := antigravityConvDBPath(path); dbPath != "" {
			if ds, dm, ws, wm, ok := statWithWAL(dbPath); ok {
				modNs = maxInt64(modNs, maxInt64(dm, wm))
				size += ds + ws
			}
		}
	}
	return modNs, size
}

// dedupeContextSnapshots 按 (agent, session_id) 合并同批次快照，保留时间最新一条。
func dedupeContextSnapshots(in []apitypes.SessionContextBreakdown) []apitypes.SessionContextBreakdown {
	idxByKey := make(map[string]int, len(in))
	out := make([]apitypes.SessionContextBreakdown, 0, len(in))
	for _, snap := range in {
		k := snap.Agent + "\x00" + snap.SessionID
		if idx, exists := idxByKey[k]; exists {
			if !snap.UpdatedAt.Before(out[idx].UpdatedAt) {
				out[idx] = snap
			}
			continue
		}
		idxByKey[k] = len(out)
		out = append(out, snap)
	}
	return out
}

// discoverFiles walks roots and registers new jsonl paths. Returns true if the map changed.
func (u *UsageSyncer) discoverFiles() bool {
	changed := false
	found := make(map[string]struct{})

	add := func(path, kind string) {
		found[path] = struct{}{}
		if cur, ok := u.state.Files[path]; ok {
			if cur.Kind == "" || (cur.Kind == "copilot-otel" && kind == "otel-copilot") {
				cur.Kind = kind
				u.state.Files[path] = cur
				changed = true
			}
			return
		}
		u.state.Files[path] = fileCursor{Kind: kind}
		changed = true
	}

	for _, root := range u.Cfg.UsageRoots("claude") {
		claudeFiles, _ := CollectClaudeUsageFiles(root)
		for _, p := range claudeFiles {
			add(p, "claude")
		}
	}
	for _, root := range u.Cfg.UsageRoots("codex") {
		codexFiles, _ := CollectCodexUsageFiles(root)
		for _, p := range codexFiles {
			add(p, "codex")
		}
	}
	for _, p := range collectJSONLFilesUnder(u.Cfg.UsageRoots("pi")) {
		add(p, "pi")
	}
	for _, p := range collectJSONLFilesUnder(u.Cfg.UsageRoots("omp")) {
		add(p, "omp")
	}
	for _, p := range collectJSONLFilesUnder(u.Cfg.UsageRoots("omo")) {
		add(p, "omo")
	}
	ocDBs, ocJSONs := CollectOpenCodeUsageFiles(u.Cfg.UsageRoots("opencode"))
	for _, p := range ocDBs {
		add(p, "opencode-db")
	}
	for _, p := range ocJSONs {
		add(p, "opencode-json")
	}
	gemJSONs, gemJSONLs := CollectGeminiUsageFiles(u.Cfg.UsageRoots("gemini"))
	for _, p := range gemJSONs {
		add(p, "gemini-json")
	}
	for _, p := range gemJSONLs {
		add(p, "gemini-jsonl")
	}
	for _, p := range CollectDSHUsageFiles(u.Cfg.UsageRoots("dsh")) {
		add(p, "dsh")
	}
	for _, p := range CollectAntigravityUsageFiles(u.Cfg.UsageRoots("antigravity")) {
		add(p, "antigravity")
	}
	cpStates, cpDBs, cpOTELs := CollectCopilotUsageFiles(u.Cfg.UsageRoots("copilot"))
	for _, p := range cpStates {
		add(p, "copilot-state")
	}
	for _, p := range cpDBs {
		add(p, "copilot-db")
	}
	copilotHasPrimary := len(cpStates) > 0 || len(cpDBs) > 0
	for _, p := range cpOTELs {
		if copilotHasPrimary {
			// 已存在默认会话记录源时，Copilot OTel 仅做计时补丁，严防 Token 双计。
			add(p, "otel-copilot")
		} else {
			add(p, "copilot-otel")
		}
	}
	for _, p := range CollectKimiUsageFiles(u.Cfg.UsageRoots("kimi")) {
		add(p, "kimi")
	}
	for _, p := range CollectQwenUsageFiles(u.Cfg.UsageRoots("qwen")) {
		add(p, "qwen")
	}
	clawDBs, clawJSONLs := CollectOpenClawUsageFiles(u.Cfg.UsageRoots("openclaw"))
	for _, p := range clawDBs {
		add(p, "openclaw-db")
	}
	for _, p := range clawJSONLs {
		add(p, "openclaw-jsonl")
	}
	for _, p := range CollectHermesUsageDBs(u.Cfg.UsageRoots("hermes")) {
		add(p, "hermes-db")
	}
	// Tier-2 本地代理日志源发现
	clineUIs, clineCLIs, _ := CollectClineFamilyFiles(u.Cfg.UsageRoots("cline"), "cline")
	for _, p := range clineUIs {
		add(p, "cline-ui")
	}
	for _, p := range clineCLIs {
		add(p, "cline-cli")
	}
	rooUIs, _, _ := CollectClineFamilyFiles(u.Cfg.UsageRoots("roo"), "roo")
	for _, p := range rooUIs {
		add(p, "roo-ui")
	}
	kiloUIs, _, kiloDBs := CollectClineFamilyFiles(u.Cfg.UsageRoots("kilo"), "kilo")
	for _, p := range kiloUIs {
		add(p, "kilo-ui")
	}
	for _, p := range kiloDBs {
		add(p, "kilo-db")
	}
	for _, p := range CollectAmpUsageFiles(u.Cfg.UsageRoots("amp")) {
		add(p, "amp")
	}
	for _, p := range CollectDroidUsageFiles(u.Cfg.UsageRoots("droid")) {
		add(p, "droid")
	}
	for _, p := range CollectGooseUsageDBs(u.Cfg.UsageRoots("goose")) {
		add(p, "goose-db")
	}
	for _, p := range CollectZedUsageDBs(u.Cfg.UsageRoots("zed")) {
		add(p, "zed-db")
	}
	kiroCLIs, kiroDBs := CollectKiroUsageFiles(u.Cfg.UsageRoots("kiro"))
	for _, p := range kiroCLIs {
		add(p, "kiro-cli")
	}
	for _, p := range kiroDBs {
		add(p, "kiro-db")
	}
	grokUps, grokUnis := CollectGrokUsageFiles(u.Cfg.UsageRoots("grok"))
	for _, p := range grokUps {
		add(p, "grok-updates")
	}
	for _, p := range grokUnis {
		add(p, "grok-unified")
	}
	zcodeDBs, zcodeJSONLs := CollectZCodeUsageFiles(u.Cfg.UsageRoots("zcode"))
	for _, p := range zcodeDBs {
		add(p, "zcode-db")
	}
	for _, p := range zcodeJSONLs {
		add(p, "zcode-jsonl")
	}
	for _, root := range u.Cfg.UsageRoots("codebuddy") {
		files, _ := CollectClaudeUsageFiles(root)
		for _, p := range files {
			add(p, "codebuddy")
		}
	}
	for _, root := range u.Cfg.UsageRoots("workbuddy") {
		files, _ := CollectClaudeUsageFiles(root)
		for _, p := range files {
			add(p, "workbuddy")
		}
	}
	// 可选本地 OTel 导出文件（自动探测各工具配置 + monitor.json 手动覆盖），仅做计时绑定
	for otelAgent, otelPaths := range DiscoverLocalOtelFiles(u.Cfg) {
		kind := "otel-" + otelAgent
		for _, p := range otelPaths {
			if _, exists := found[p]; exists {
				continue
			}
			add(p, kind)
		}
	}

	// Drop files that disappeared (only when we have a full inventory).
	for path := range u.state.Files {
		if _, ok := found[path]; !ok {
			delete(u.state.Files, path)
			changed = true
		}
	}
	return changed
}

// NotifyActivity wakes RunLoop to perform a debounced real-time incremental usage sync.
// Non-blocking and safe for high-frequency calls from StateEngine.
func (u *UsageSyncer) NotifyActivity() {
	if u == nil || u.notifyCh == nil {
		return
	}
	select {
	case u.notifyCh <- struct{}{}:
	default:
	}
}

// markLiveDiscoverIfDue allows directory discovery on live activity at most once per cooldown
// so newly created session log files appear within seconds without walking trees on every hook.
func (u *UsageSyncer) markLiveDiscoverIfDue(now time.Time) {
	cooldown := u.LiveDiscoverCooldown
	if cooldown <= 0 {
		cooldown = 15 * time.Second
	}
	u.mu.Lock()
	if u.lastLiveDiscover.IsZero() || now.Sub(u.lastLiveDiscover) >= cooldown {
		u.lastLiveDiscover = now
		u.state.LastDiscoverUnix = 0
	}
	u.mu.Unlock()
}

// RunLoop runs event-driven real-time usage sync + fast Stat checks + periodic fallback.
func (u *UsageSyncer) RunLoop(stop <-chan struct{}) {
	interval := time.Duration(u.Cfg.UsageIntervalSec) * time.Second
	if interval <= 0 {
		interval = time.Minute
	}
	fastInterval := u.FastCheckInterval
	if fastInterval <= 0 {
		fastInterval = 5 * time.Second
	}
	if fastInterval > interval {
		fastInterval = interval
	}
	debounce := u.LiveDebounce
	if debounce <= 0 {
		debounce = 1200 * time.Millisecond
	}

	if err := u.SyncOnce(); err != nil {
		u.Logger.Warn("用量首次同步失败", "错误", err)
	} else {
		backfillDone, fileCount := u.statsSnapshot()
		u.Logger.Info("用量同步完成",
			"回填完成", backfillDone,
			"文件数", fileCount,
			"快速检测秒", int(fastInterval.Seconds()),
			"扫描间隔秒", int(interval.Seconds()),
			"发现间隔秒", int(u.discoverInterval().Seconds()),
		)
	}

	fastTicker := time.NewTicker(fastInterval)
	defer fastTicker.Stop()
	t := time.NewTicker(interval)
	defer t.Stop()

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

	for {
		select {
		case <-stop:
			return
		case <-u.notifyCh:
			// 合并连续的钩子/文件事件，在 1.2s 防抖后立刻增量上报。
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
			u.markLiveDiscoverIfDue(time.Now().UTC())
			if err := u.SyncOnce(); err != nil {
				u.Logger.Warn("用量实时同步失败", "错误", err)
			}
		case <-fastTicker.C:
			// 轻量级 Stat 快速巡检：无增长文件不打开也不写盘，有新增立即上报。
			if err := u.SyncOnce(); err != nil {
				u.Logger.Warn("用量快速同步失败", "错误", err)
			}
		case <-t.C:
			if err := u.SyncOnce(); err != nil {
				u.Logger.Warn("用量定时同步失败", "错误", err)
			}
		}
	}
}

func (u *UsageSyncer) buildCopilotTurnIndexFromState() *copilotTurnIndex {
	idx := newCopilotTurnIndex()
	for path, cur := range u.state.Files {
		if usageKindOrInfer(cur.Kind, path) != "copilot-state" {
			continue
		}
		events, err := ParseCopilotSessionStateFile(path)
		if err != nil {
			continue
		}
		for _, ev := range events {
			idx.add(ev.SessionID, ev.OccurredAt.UnixMilli())
		}
	}
	idx.finalize()
	return idx
}

func usageKindPriority(kind string) int {
	if kind == "copilot-state" {
		return 0
	}
	if kind == "copilot-db" {
		return 2
	}
	if strings.HasPrefix(kind, "otel-") {
		return 3
	}
	return 1
}

func (u *UsageSyncer) ensureCodexRootIndex() {
	if u.codexRootIndex != nil {
		return
	}
	var codexAll []string
	for _, root := range u.Cfg.UsageRoots("codex") {
		files, _ := CollectCodexUsageFiles(root)
		codexAll = append(codexAll, files...)
	}
	u.codexRootIndex = buildCodexRootRolloutIndex(codexAll)
}

func isSQLiteUsageKind(kind string) bool {
	switch kind {
	case "opencode-db", "copilot-db", "openclaw-db", "hermes-db",
		"kilo-db", "goose-db", "zed-db", "kiro-db", "zcode-db":
		return true
	default:
		return false
	}
}

func isFullRescanUsageKind(kind string) bool {
	switch kind {
	case "opencode-json", "gemini-json", "dsh", "copilot-state",
		"cline-ui", "cline-cli", "roo-ui", "kilo-ui",
		"amp", "droid", "kiro-cli", "grok-updates":
		return true
	default:
		return false
	}
}

func inferUsageKind(path string) string {
	base := filepath.Base(path)
	if strings.HasPrefix(base, "rollout-") && strings.HasSuffix(base, ".jsonl") {
		return "codex"
	}
	return "claude"
}

func (u *UsageSyncer) statsSnapshot() (backfillDone bool, fileCount int) {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.state.BackfillDone, len(u.state.Files)
}

// ForceDiscover marks file discovery stale and prunes disabled agent cursors so the next SyncOnce picks up config changes.
func (u *UsageSyncer) ForceDiscover() int {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.state.LastDiscoverUnix = 0
	for path, cur := range u.state.Files {
		kind := usageKindOrInfer(cur.Kind, path)
		if agentSlug := usageKindAgent(kind); agentSlug != "" && u.Cfg != nil && u.Cfg.UsageAgentDisabled(agentSlug) {
			delete(u.state.Files, path)
		}
	}
	u.discoverFiles()
	_ = u.save()
	return len(u.state.Files)
}

// ResetForRescan clears all local usage cursors and baselines, persists the cleared state,
// and rediscovers candidate log files ready for a full historical rescan.
func (u *UsageSyncer) ResetForRescan() (int, error) {
	u.mu.Lock()
	defer u.mu.Unlock()
	target := ""
	if u.Cfg != nil {
		target = normalizeServerURL(u.Cfg.ServerURL)
	}
	u.state = usageState{
		ServerURL:        target,
		BackfillDone:     false,
		LastDiscoverUnix: 0,
		Files:            map[string]fileCursor{},
		HermesTotals:     map[string]hermesBaseline{},
		CumulativeTotals: map[string]hermesBaseline{},
	}
	u.discoverFiles()
	if err := u.save(); err != nil {
		return len(u.state.Files), err
	}
	return len(u.state.Files), nil
}

// TriggerAsyncSync runs SyncOnce in a background goroutine (serialized by u.mu).
func (u *UsageSyncer) TriggerAsyncSync() {
	go func() {
		if err := u.SyncOnce(); err != nil {
			u.Logger.Warn("远程触发用量同步失败", "错误", err)
		}
	}()
}

func usageKindAgent(kind string) string {
	if kind == "" {
		return ""
	}
	if strings.HasPrefix(kind, "otel-") {
		return strings.TrimPrefix(kind, "otel-")
	}
	if i := strings.IndexByte(kind, '-'); i > 0 {
		return kind[:i]
	}
	return kind
}

func usageKindOrInfer(kind, path string) string {
	if strings.HasPrefix(kind, "otel-") && len(kind) > len("otel-") {
		return kind
	}
	switch kind {
	case "claude", "codex", "pi", "omp", "omo",
		"opencode-db", "opencode-json",
		"gemini-json", "gemini-jsonl",
		"dsh", "antigravity",
		"copilot-state", "copilot-db", "copilot-otel",
		"kimi", "qwen",
		"openclaw-db", "openclaw-jsonl",
		"hermes-db",
		"cline-ui", "cline-cli", "roo-ui", "kilo-ui", "kilo-db",
		"amp", "droid", "goose-db", "zed-db",
		"kiro-cli", "kiro-db",
		"grok-updates", "grok-unified",
		"zcode-db", "zcode-jsonl",
		"codebuddy", "workbuddy":
		return kind
	default:
		return inferUsageKind(path)
	}
}
