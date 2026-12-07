package store

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type insightEventRow struct {
	Event        apitypes.UsageEvent
	MachineName  string
	Cwd          string
	SessionTitle string
	RootSID      string
	ProjectKey   string
}

func normalizeInsightKind(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "model", "agent", "project", "machine", "day", "rhythm", "mover":
		return strings.ToLower(strings.TrimSpace(raw))
	default:
		return "model"
	}
}

func normalizeMoverDim(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "model", "agent", "project", "machine":
		return strings.ToLower(strings.TrimSpace(raw))
	default:
		return "model"
	}
}

// resolveInsightWindow 规范化各洞察类型的时间范围（含单日切分、14 天节律窗口与异动上期窗口）。
func resolveInsightWindow(q apitypes.UsageInsightQuery) (from, to, prevFrom, prevTo time.Time) {
	now := time.Now().UTC()
	tzOff := time.Duration(clampTZOffsetMin(q.TZOffsetMin)) * time.Minute
	kind := normalizeInsightKind(q.Kind)

	if kind == "day" {
		dayStr := strings.TrimSpace(q.Key)
		if d, err := time.Parse("2006-01-02", dayStr); err == nil && d.Format("2006-01-02") == dayStr {
			localStart := time.Date(d.Year(), d.Month(), d.Day(), 0, 0, 0, 0, time.UTC)
			from = localStart.Add(-tzOff)
			to = from.Add(24*time.Hour - time.Nanosecond)
			prevFrom = from.Add(-24 * time.Hour)
			prevTo = from.Add(-time.Nanosecond)
			return from, to, prevFrom, prevTo
		}
		// 非法日期兜底为有界 24 小时窗口，避免直接调用时 prevFrom/prevTo 为零值触发全表扫描。
		to = now
		from = now.Add(-24 * time.Hour)
		prevFrom = from.Add(-24 * time.Hour)
		prevTo = from.Add(-time.Nanosecond)
		return from, to, prevFrom, prevTo
	}

	from = q.From.UTC()
	to = q.To.UTC()
	if kind == "rhythm" && from.IsZero() && to.IsZero() {
		to = now
		from = now.Add(-14 * 24 * time.Hour)
	} else if from.IsZero() && to.IsZero() {
		to = now
		from = now.Add(-24 * time.Hour)
	} else if to.IsZero() {
		to = now
	} else if from.IsZero() {
		from = to.Add(-24 * time.Hour)
	}

	if kind == "mover" {
		prevFrom = q.PrevFrom.UTC()
		prevTo = q.PrevTo.UTC()
		if prevFrom.IsZero() || prevTo.IsZero() {
			span := to.Sub(from)
			if span <= 0 {
				span = 24 * time.Hour
			}
			prevTo = from.Add(-time.Nanosecond)
			if to.Nanosecond() == 999_999_999 && from.Nanosecond() == 0 {
				prevFrom = prevTo.Add(-span)
			} else {
				prevFrom = from.Add(-span)
			}
		} else if prevTo.Equal(from) && prevFrom.Before(from) {
			// 调用方传入紧邻边界 prev_to == from 时收敛 1ns，避免边界事件在两期重复计入。
			prevTo = from.Add(-time.Nanosecond)
		}
	}
	return from, to, prevFrom, prevTo
}

// resolveMachineTargets 确定性解析设备筛选目标：优先精确匹配 machine_id，其次匹配全部同名 machine_name（不漏掉重名设备）。
func resolveMachineTargets(key string, machines []apitypes.Machine) (targetIDs []string, primaryID string, matched *apitypes.Machine) {
	k := strings.TrimSpace(key)
	if k == "" {
		return nil, "", nil
	}
	sorted := make([]apitypes.Machine, len(machines))
	copy(sorted, machines)
	sort.Slice(sorted, func(i, j int) bool {
		return sorted[i].MachineID < sorted[j].MachineID
	})

	collect := func(pred func(apitypes.Machine) bool) []apitypes.Machine {
		var out []apitypes.Machine
		for _, mc := range sorted {
			if pred(mc) {
				out = append(out, mc)
			}
		}
		return out
	}

	passes := []func(apitypes.Machine) bool{
		func(mc apitypes.Machine) bool { return mc.MachineID == k },
		func(mc apitypes.Machine) bool { return mc.MachineName == k },
		func(mc apitypes.Machine) bool { return strings.EqualFold(mc.MachineID, k) },
		func(mc apitypes.Machine) bool { return strings.EqualFold(mc.MachineName, k) },
	}
	for _, pred := range passes {
		hits := collect(pred)
		if len(hits) == 0 {
			continue
		}
		ids := make([]string, len(hits))
		for i, mc := range hits {
			ids[i] = mc.MachineID
		}
		if len(hits) == 1 {
			mc := hits[0]
			return ids, mc.MachineID, &mc
		}
		return ids, "", nil
	}
	return nil, "", nil
}

func splitProjectKey(key string) (host, path string, hasHost bool) {
	if i := strings.Index(key, projectKeySep); i >= 0 {
		return strings.TrimSpace(key[:i]), strings.TrimSpace(key[i+1:]), true
	}
	return "", strings.TrimSpace(key), false
}

func shortPathBase(raw string) string {
	norm := strings.ReplaceAll(strings.TrimSpace(raw), "\\", "/")
	parts := strings.Split(strings.Trim(norm, "/"), "/")
	for i := len(parts) - 1; i >= 0; i-- {
		if parts[i] != "" {
			return parts[i]
		}
	}
	return strings.TrimSpace(raw)
}

func insightEntityMatch(row insightEventRow, dim, key string, targetMachineIDs []string) bool {
	k := strings.TrimSpace(key)
	switch dim {
	case "model":
		if row.Event.Model == k {
			return true
		}
		nk := NormalizeModelID(k)
		return nk != "" && NormalizeModelID(row.Event.Model) == nk
	case "agent":
		return strings.EqualFold(row.Event.Agent, k)
	case "machine":
		if len(targetMachineIDs) > 0 {
			for _, id := range targetMachineIDs {
				if row.Event.MachineID == id {
					return true
				}
			}
			return false
		}
		return row.Event.MachineID == k || strings.EqualFold(row.Event.MachineID, k) ||
			row.MachineName == k || strings.EqualFold(row.MachineName, k)
	case "project":
		if row.ProjectKey == k {
			return true
		}
		host, path, hasHost := splitProjectKey(k)
		if !hasHost {
			return strings.TrimSpace(row.Cwd) == path
		}
		rowHost, rowPath, _ := splitProjectKey(row.ProjectKey)
		if rowPath != path {
			return false
		}
		if strings.EqualFold(rowHost, host) || strings.EqualFold(row.Event.MachineID, host) {
			return true
		}
		for _, id := range targetMachineIDs {
			if row.Event.MachineID == id {
				return true
			}
		}
		return false
	default:
		return true
	}
}

// UsageInsight 聚合单个点击维度（模型/渠道/项目/设备/单日/节律/异动）的详细统计与图表数据。
func (s *SQLiteStore) UsageInsight(q apitypes.UsageInsightQuery) apitypes.UsageInsightResponse {
	kind := normalizeInsightKind(q.Kind)
	from, to, prevFrom, prevTo := resolveInsightWindow(q)
	machines := s.ListMachines()
	allPrices := s.ListModelPrices()

	entityDim := kind
	if kind == "mover" {
		entityDim = normalizeMoverDim(q.MoverDim)
	}

	var targetMachineIDs []string
	targetMachineID := ""
	var matchedMachine *apitypes.Machine
	if entityDim == "machine" {
		targetMachineIDs, targetMachineID, matchedMachine = resolveMachineTargets(q.Key, machines)
	} else if entityDim == "project" {
		if host, _, hasHost := splitProjectKey(q.Key); hasHost && host != "" {
			targetMachineIDs, targetMachineID, matchedMachine = resolveMachineTargets(host, machines)
		}
	}

	// 构造 SQL 预过滤条件，保持与 Memory 实现口径完全一致：
	// - model 维度不在 SQL 层做精确 model=? 过滤，确保按 NormalizeModelID 命中所有规范等价变体；
	// - machine/project 维度仅在唯一确定单个 machine_id 时下推 machine_id=?，避免重名设备或显示名回退漏行。
	baseFilter := apitypes.UsageQuery{
		From:        from,
		To:          to,
		MachineID:   strings.TrimSpace(q.MachineID),
		Agent:       strings.TrimSpace(q.Agent),
		TZOffsetMin: q.TZOffsetMin,
	}
	entityQuery := baseFilter
	switch entityDim {
	case "agent":
		entityQuery.Agent = strings.TrimSpace(q.Key)
	case "machine":
		if len(targetMachineIDs) == 1 {
			entityQuery.MachineID = targetMachineIDs[0]
		}
	case "project":
		if entityQuery.MachineID == "" && len(targetMachineIDs) == 1 {
			entityQuery.MachineID = targetMachineIDs[0]
		}
	}

	curRows := s.loadInsightEventRows(entityQuery)
	var prevRows []insightEventRow
	if kind == "mover" {
		prevQuery := entityQuery
		prevQuery.From = prevFrom
		prevQuery.To = prevTo
		prevRows = s.loadInsightEventRows(prevQuery)
	}

	// 计算同窗基准线，用于延时/速度对比或单日环比。
	var baseline *apitypes.UsageMetrics
	switch kind {
	case "model", "project", "rhythm":
		b := s.UsageSummary(baseFilter).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	case "agent":
		bq := baseFilter
		bq.Agent = ""
		b := s.UsageSummary(bq).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	case "machine":
		bq := baseFilter
		bq.MachineID = ""
		b := s.UsageSummary(bq).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	case "day":
		bq := baseFilter
		bq.From = prevFrom
		bq.To = prevTo
		b := s.UsageSummary(bq).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	}

	return buildUsageInsight(
		q, kind, entityDim,
		from, to, prevFrom, prevTo,
		targetMachineIDs, targetMachineID, matchedMachine,
		s.LookupModelPrice, allPrices,
		curRows, prevRows, baseline,
	)
}

func (s *SQLiteStore) loadInsightEventRows(q apitypes.UsageQuery) []insightEventRow {
	clause, args := s.usageWhere(q)
	rows, err := s.rdb().Query(`
SELECT
  dedupe_key, machine_id, agent, COALESCE(session_id,''), COALESCE(parent_session_id,''),
  model, occurred_at,
  input_tokens, output_tokens, reasoning_tokens,
  cache_write_tokens, cache_write_1h_tokens, cache_hit_tokens,
  reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
FROM usage_events`+clause, args...)
	if err != nil {
		return nil
	}
	defer rows.Close()

	machineNames, projMeta, liveMeta := s.loadProjectAndSessionMetaMaps()
	var out []insightEventRow
	for rows.Next() {
		var dk, mid, agent, sid, pid, model, atS string
		var in, outn, reason, cw, cw1h, ch int64
		var rep float64
		var dur, ttft, strm int64
		var isTurn int
		if err := rows.Scan(
			&dk, &mid, &agent, &sid, &pid, &model, &atS,
			&in, &outn, &reason, &cw, &cw1h, &ch,
			&rep, &dur, &ttft, &strm, &isTurn,
		); err != nil {
			continue
		}
		at, err := parseSQLiteTime(atS)
		if err != nil {
			continue
		}
		if pid == "" && sid != "" {
			if lm, ok := liveMeta[rollupTargetKey{mid, agent, sid}]; ok && lm.parentSessionID != "" {
				pid = lm.parentSessionID
			}
		}
		if pid == sid {
			pid = ""
		}
		rootSID := sid
		if pid != "" {
			rootSID = pid
		}
		rk := rollupTargetKey{mid, agent, sid}
		sp := projMeta[rk]
		ls := liveMeta[rk]
		cwd := sp.cwd
		if cwd == "" {
			cwd = ls.cwd
		}
		title := sp.title
		if title == "" {
			title = ls.title
		}
		// 子代理缺少 cwd/title 时继承主会话元信息。
		if rootSID != "" && rootSID != sid {
			rrk := rollupTargetKey{mid, agent, rootSID}
			if cwd == "" {
				if rsp := projMeta[rrk]; rsp.cwd != "" {
					cwd = rsp.cwd
				} else if rls := liveMeta[rrk]; rls.cwd != "" {
					cwd = rls.cwd
				}
			}
			if title == "" {
				if rsp := projMeta[rrk]; rsp.title != "" {
					title = rsp.title
				} else if rls := liveMeta[rrk]; rls.title != "" {
					title = rls.title
				}
			}
		}
		mname := machineNames[mid]
		if mname == "" {
			if sp.machineName != "" {
				mname = sp.machineName
			} else if ls.machineName != "" {
				mname = ls.machineName
			} else {
				mname = mid
			}
		}
		ev := apitypes.UsageEvent{
			DedupeKey:          dk,
			MachineID:          mid,
			Agent:              agent,
			Model:              model,
			SessionID:          sid,
			ParentSessionID:    pid,
			SessionTitle:       title,
			Cwd:                cwd,
			OccurredAt:         at.UTC(),
			InputTokens:        in,
			OutputTokens:       outn,
			ReasoningTokens:    reason,
			CacheWriteTokens:   cw,
			CacheWrite1hTokens: cw1h,
			CacheHitTokens:     ch,
			DurationMs:         dur,
			TTFTMs:             ttft,
			StreamingMs:        strm,
			IsTurnStart:        isTurn != 0,
		}
		if rep > 0 {
			r := rep
			ev.ReportedCostUSD = &r
		}
		out = append(out, insightEventRow{
			Event:        ev,
			MachineName:  mname,
			Cwd:          cwd,
			SessionTitle: title,
			RootSID:      rootSID,
			ProjectKey:   projectGroupKey(mid, mname, cwd, title, sid),
		})
	}
	return out
}

// UsageInsight Memory 实现，复用同一套聚合引擎。
func (m *Memory) UsageInsight(q apitypes.UsageInsightQuery) apitypes.UsageInsightResponse {
	kind := normalizeInsightKind(q.Kind)
	from, to, prevFrom, prevTo := resolveInsightWindow(q)
	machines := m.ListMachines()
	allPrices := m.ListModelPrices()

	entityDim := kind
	if kind == "mover" {
		entityDim = normalizeMoverDim(q.MoverDim)
	}

	var targetMachineIDs []string
	targetMachineID := ""
	var matchedMachine *apitypes.Machine
	if entityDim == "machine" {
		targetMachineIDs, targetMachineID, matchedMachine = resolveMachineTargets(q.Key, machines)
	} else if entityDim == "project" {
		if host, _, hasHost := splitProjectKey(q.Key); hasHost && host != "" {
			targetMachineIDs, targetMachineID, matchedMachine = resolveMachineTargets(host, machines)
		}
	}

	baseFilter := apitypes.UsageQuery{
		From:        from,
		To:          to,
		MachineID:   strings.TrimSpace(q.MachineID),
		Agent:       strings.TrimSpace(q.Agent),
		TZOffsetMin: q.TZOffsetMin,
	}
	entityQuery := baseFilter
	switch entityDim {
	case "agent":
		entityQuery.Agent = strings.TrimSpace(q.Key)
	case "machine":
		if len(targetMachineIDs) == 1 {
			entityQuery.MachineID = targetMachineIDs[0]
		}
	case "project":
		if entityQuery.MachineID == "" && len(targetMachineIDs) == 1 {
			entityQuery.MachineID = targetMachineIDs[0]
		}
	}

	curRows := m.loadMemoryInsightRows(entityQuery)
	var prevRows []insightEventRow
	if kind == "mover" {
		prevQuery := entityQuery
		prevQuery.From = prevFrom
		prevQuery.To = prevTo
		prevRows = m.loadMemoryInsightRows(prevQuery)
	}

	var baseline *apitypes.UsageMetrics
	switch kind {
	case "model", "project", "rhythm":
		b := m.UsageSummary(baseFilter).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	case "agent":
		bq := baseFilter
		bq.Agent = ""
		b := m.UsageSummary(bq).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	case "machine":
		bq := baseFilter
		bq.MachineID = ""
		b := m.UsageSummary(bq).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	case "day":
		bq := baseFilter
		bq.From = prevFrom
		bq.To = prevTo
		b := m.UsageSummary(bq).UsageMetrics
		if b.EventCount > 0 {
			baseline = &b
		}
	}

	return buildUsageInsight(
		q, kind, entityDim,
		from, to, prevFrom, prevTo,
		targetMachineIDs, targetMachineID, matchedMachine,
		m.LookupModelPrice, allPrices,
		curRows, prevRows, baseline,
	)
}

func (m *Memory) loadMemoryInsightRows(q apitypes.UsageQuery) []insightEventRow {
	m.mu.RLock()
	defer m.mu.RUnlock()
	var out []insightEventRow
	for _, e := range m.usage {
		if !eventMatches(e, q) {
			continue
		}
		pid := e.ParentSessionID
		if pid == "" && e.SessionID != "" {
			if ss, ok := m.sessions[sessionKey{e.MachineID, e.Agent, e.SessionID}]; ok && ss.ParentSessionID != "" {
				pid = ss.ParentSessionID
			}
		}
		if pid == e.SessionID {
			pid = ""
		}
		rootSID := e.SessionID
		if pid != "" {
			rootSID = pid
		}
		mname := e.MachineID
		if mac, ok := m.machines[e.MachineID]; ok && strings.TrimSpace(mac.MachineName) != "" {
			mname = mac.MachineName
		}
		cwd := e.Cwd
		title := e.SessionTitle
		sk := sessionKey{e.MachineID, e.Agent, e.SessionID}
		if sp, ok := m.sessionProjects[sk]; ok {
			if cwd == "" {
				cwd = sp.Cwd
			}
			if title == "" {
				title = sp.DisplayName
			}
		}
		if ss, ok := m.sessions[sk]; ok {
			if cwd == "" {
				cwd = ss.Cwd
			}
			if title == "" {
				title = ss.DisplayName
			}
		}
		if rootSID != "" && rootSID != e.SessionID {
			rsk := sessionKey{e.MachineID, e.Agent, rootSID}
			if cwd == "" {
				if sp, ok := m.sessionProjects[rsk]; ok && sp.Cwd != "" {
					cwd = sp.Cwd
				} else if ss, ok := m.sessions[rsk]; ok && ss.Cwd != "" {
					cwd = ss.Cwd
				}
			}
			if title == "" {
				if sp, ok := m.sessionProjects[rsk]; ok && sp.DisplayName != "" {
					title = sp.DisplayName
				} else if ss, ok := m.sessions[rsk]; ok && ss.DisplayName != "" {
					title = ss.DisplayName
				}
			}
		}
		ev := e
		ev.ParentSessionID = pid
		out = append(out, insightEventRow{
			Event:        ev,
			MachineName:  mname,
			Cwd:          cwd,
			SessionTitle: title,
			RootSID:      rootSID,
			ProjectKey:   projectGroupKey(e.MachineID, mname, cwd, title, e.SessionID),
		})
	}
	return out
}

type insightAgg struct {
	buckets         map[usageCostKey]usageCostBucket
	timing          *TimingAggregator
	trendBuckets    map[string]map[usageCostKey]usageCostBucket
	trendTiming     map[string]*TimingAggregator
	hourBuckets     map[string]map[usageCostKey]usageCostBucket
	hourTiming      map[string]*TimingAggregator
	weekdayBuckets  map[string]map[usageCostKey]usageCostBucket
	weekdayTiming   map[string]*TimingAggregator
	modelBuckets    map[string]map[usageCostKey]usageCostBucket
	modelTiming     map[string]*TimingAggregator
	agentBuckets    map[string]map[usageCostKey]usageCostBucket
	agentTiming     map[string]*TimingAggregator
	projectBuckets  map[string]map[usageCostKey]usageCostBucket
	projectTiming   map[string]*TimingAggregator
	machineBuckets  map[string]map[usageCostKey]usageCostBucket
	machineTiming   map[string]*TimingAggregator
	tierBuckets     map[int]map[usageCostKey]usageCostBucket
	tierEventCounts map[int]int64
	tierCW1h        map[int]int64
	activeDays      map[string]struct{}
	sessEvents      map[string][]apitypes.UsageEvent
	sessions        map[string]*insightSessionAgg
	maxContext      int64
	subagentTokens  int64
	cw1hTotal       int64
}

type insightSessionAgg struct {
	machineID   string
	machineName string
	agent       string
	rootSID     string
	title       string
	cwd         string
	firstAt     time.Time
	lastAt      time.Time
	durMs       int64
	turns       int64
	events      int64
	models      map[string]struct{}
	subIDs      map[string]struct{}
	buckets     map[usageCostKey]usageCostBucket
	timing      *TimingAggregator
}

func newInsightAgg() *insightAgg {
	return &insightAgg{
		buckets:         map[usageCostKey]usageCostBucket{},
		timing:          &TimingAggregator{},
		trendBuckets:    map[string]map[usageCostKey]usageCostBucket{},
		trendTiming:     map[string]*TimingAggregator{},
		hourBuckets:     map[string]map[usageCostKey]usageCostBucket{},
		hourTiming:      map[string]*TimingAggregator{},
		weekdayBuckets:  map[string]map[usageCostKey]usageCostBucket{},
		weekdayTiming:   map[string]*TimingAggregator{},
		modelBuckets:    map[string]map[usageCostKey]usageCostBucket{},
		modelTiming:     map[string]*TimingAggregator{},
		agentBuckets:    map[string]map[usageCostKey]usageCostBucket{},
		agentTiming:     map[string]*TimingAggregator{},
		projectBuckets:  map[string]map[usageCostKey]usageCostBucket{},
		projectTiming:   map[string]*TimingAggregator{},
		machineBuckets:  map[string]map[usageCostKey]usageCostBucket{},
		machineTiming:   map[string]*TimingAggregator{},
		tierBuckets:     map[int]map[usageCostKey]usageCostBucket{},
		tierEventCounts: map[int]int64{},
		tierCW1h:        map[int]int64{},
		activeDays:      map[string]struct{}{},
		sessEvents:      map[string][]apitypes.UsageEvent{},
		sessions:        map[string]*insightSessionAgg{},
	}
}

func addGroupedInsight(
	groups map[string]map[usageCostKey]usageCostBucket,
	timings map[string]*TimingAggregator,
	key string,
	e apitypes.UsageEvent,
) {
	if key == "" {
		key = "unknown"
	}
	if groups[key] == nil {
		groups[key] = map[usageCostKey]usageCostBucket{}
		timings[key] = &TimingAggregator{}
	}
	addEventToCostMap(groups[key], e)
	timings[key].AddEvent(e)
}

func (a *insightAgg) add(r insightEventRow, tzOff time.Duration, trendByHour bool) {
	e := r.Event
	addEventToCostMap(a.buckets, e)
	a.timing.AddEvent(e)

	local := e.OccurredAt.UTC().Add(tzOff)
	dayKey := local.Format("2006-01-02")
	hourKey := local.Format("2006-01-02T15")
	a.activeDays[dayKey] = struct{}{}

	if trendByHour {
		addGroupedInsight(a.trendBuckets, a.trendTiming, hourKey, e)
	} else {
		addGroupedInsight(a.trendBuckets, a.trendTiming, dayKey, e)
	}

	hBucket := fmt.Sprintf("%02d", local.Hour())
	addGroupedInsight(a.hourBuckets, a.hourTiming, hBucket, e)

	wdIdx := (int(local.Weekday()) + 6) % 7 // Mon=0..Sun=6
	wdKey := fmt.Sprintf("%d", wdIdx)
	addGroupedInsight(a.weekdayBuckets, a.weekdayTiming, wdKey, e)

	addGroupedInsight(a.modelBuckets, a.modelTiming, e.Model, e)
	addGroupedInsight(a.agentBuckets, a.agentTiming, e.Agent, e)
	addGroupedInsight(a.projectBuckets, a.projectTiming, r.ProjectKey, e)
	addGroupedInsight(a.machineBuckets, a.machineTiming, r.MachineName, e)

	tier := PromptContextTier(e.InputTokens, e.CacheHitTokens, e.CacheWriteTokens)
	if a.tierBuckets[tier] == nil {
		a.tierBuckets[tier] = map[usageCostKey]usageCostBucket{}
	}
	addEventToCostMap(a.tierBuckets[tier], e)
	a.tierEventCounts[tier]++
	a.tierCW1h[tier] += e.CacheWrite1hTokens
	a.cw1hTotal += e.CacheWrite1hTokens

	ctxTok := e.InputTokens + e.CacheHitTokens + e.CacheWriteTokens
	if ctxTok > a.maxContext {
		a.maxContext = ctxTok
	}
	if e.ParentSessionID != "" && e.SessionID != "" && e.SessionID != e.ParentSessionID {
		a.subagentTokens += e.InputTokens + e.OutputTokens + e.CacheWriteTokens + e.CacheHitTokens
	}

	rootSID := r.RootSID
	if rootSID == "" {
		rootSID = e.SessionID
	}
	if rootSID != "" {
		sKey := e.MachineID + "\x00" + e.Agent + "\x00" + rootSID
		sa := a.sessions[sKey]
		if sa == nil {
			sa = &insightSessionAgg{
				machineID:   e.MachineID,
				machineName: r.MachineName,
				agent:       e.Agent,
				rootSID:     rootSID,
				title:       r.SessionTitle,
				cwd:         r.Cwd,
				models:      map[string]struct{}{},
				subIDs:      map[string]struct{}{},
				buckets:     map[usageCostKey]usageCostBucket{},
				timing:      &TimingAggregator{},
			}
			a.sessions[sKey] = sa
		}
		if sa.title == "" && r.SessionTitle != "" {
			sa.title = r.SessionTitle
		}
		if sa.cwd == "" && r.Cwd != "" {
			sa.cwd = r.Cwd
		}
		if sa.firstAt.IsZero() || e.OccurredAt.Before(sa.firstAt) {
			sa.firstAt = e.OccurredAt
		}
		if sa.lastAt.IsZero() || e.OccurredAt.After(sa.lastAt) {
			sa.lastAt = e.OccurredAt
		}
		sp := ResolveCallSpeed(e.OutputTokens, e.ReasoningTokens, e.DurationMs, e.TTFTMs, e.StreamingMs)
		sa.durMs += sp.DurationMs
		if e.IsTurnStart {
			sa.turns++
		}
		sa.events++
		if e.Model != "" && !isUnknownUsageModel(e.Model) {
			sa.models[e.Model] = struct{}{}
		}
		if e.SessionID != "" && e.SessionID != rootSID {
			sa.subIDs[e.SessionID] = struct{}{}
		}
		addEventToCostMap(sa.buckets, e)
		sa.timing.AddEvent(e)

		// 按独立子会话或主会话追踪缓存异常跳变（限制上限防止极端全量查询占用过多内存）。
		evKey := e.MachineID + "\x00" + e.Agent + "\x00" + e.SessionID
		if len(a.sessEvents[evKey]) < 600 {
			a.sessEvents[evKey] = append(a.sessEvents[evKey], e)
		}
	}
}

func finalizeInsightGroups(
	lookup PriceLookup,
	q apitypes.UsageQuery,
	groupBy string,
	groups map[string]map[usageCostKey]usageCostBucket,
	timings map[string]*TimingAggregator,
	limit int,
) []apitypes.UsageBreakdownGroup {
	resp := finalizeBreakdownFromCostMap(lookup, q, groupBy, groups, nil)
	for i := range resp.Groups {
		if ta := timings[resp.Groups[i].Key]; ta != nil {
			ta.ApplyTo(&resp.Groups[i].UsageMetrics)
		}
	}
	if limit > 0 && len(resp.Groups) > limit {
		return resp.Groups[:limit]
	}
	return resp.Groups
}

func finalizeFixedBuckets(
	lookup PriceLookup,
	keys []string,
	groups map[string]map[usageCostKey]usageCostBucket,
	timings map[string]*TimingAggregator,
) []apitypes.UsageBreakdownGroup {
	out := make([]apitypes.UsageBreakdownGroup, 0, len(keys))
	for _, k := range keys {
		b := groups[k]
		var m apitypes.UsageMetrics
		if len(b) > 0 {
			m, _ = finalizeMetricsFromCostMap(lookup, b)
			if ta := timings[k]; ta != nil {
				ta.ApplyTo(&m)
			}
		} else {
			cost := 0.0
			m.EstimatedCostUSD = &cost
			m.Priced = true
		}
		out = append(out, apitypes.UsageBreakdownGroup{Key: k, UsageMetrics: m})
	}
	return out
}

func buildInsightTopSessions(lookup PriceLookup, sessions map[string]*insightSessionAgg, limit int) (items []apitypes.SessionHistoryItem, avgTurns float64, avgDurSec int64) {
	if len(sessions) == 0 {
		return nil, 0, 0
	}
	list := make([]apitypes.SessionHistoryItem, 0, len(sessions))
	var turnSum, durSum int64
	for _, sa := range sessions {
		sm, _ := finalizeMetricsFromCostMap(lookup, sa.buckets)
		sa.timing.ApplyTo(&sm)
		turns := sa.turns
		if turns == 0 {
			turns = sa.events
		}
		var durSec int64
		if sa.durMs > 0 {
			durSec = (sa.durMs + 500) / 1000
		} else if !sa.firstAt.IsZero() && !sa.lastAt.IsZero() && sa.lastAt.After(sa.firstAt) {
			durSec = int64(sa.lastAt.Sub(sa.firstAt).Seconds())
		}
		turnSum += turns
		durSum += durSec
		models := make([]string, 0, len(sa.models))
		for mn := range sa.models {
			models = append(models, mn)
		}
		sort.Strings(models)
		list = append(list, apitypes.SessionHistoryItem{
			MachineID:     sa.machineID,
			MachineName:   sa.machineName,
			Agent:         sa.agent,
			SessionID:     sa.rootSID,
			Title:         fallbackSessionTitle(sa.title, sa.cwd, sa.rootSID),
			Cwd:           sa.cwd,
			Models:        models,
			FirstAt:       sa.firstAt,
			LastAt:        sa.lastAt,
			DurationSec:   durSec,
			TurnCount:     turns,
			SubagentCount: int64(len(sa.subIDs)),
			UsageMetrics:  sm,
		})
	}
	avgTurns = math.Round(float64(turnSum)/float64(len(list))*10) / 10
	avgDurSec = durSum / int64(len(list))

	sort.Slice(list, func(i, j int) bool {
		ci, cj := 0.0, 0.0
		if list[i].EstimatedCostUSD != nil {
			ci = *list[i].EstimatedCostUSD
		}
		if list[j].EstimatedCostUSD != nil {
			cj = *list[j].EstimatedCostUSD
		}
		if math.Abs(ci-cj) > 1e-6 {
			return ci > cj
		}
		if list[i].RealUsage != list[j].RealUsage {
			return list[i].RealUsage > list[j].RealUsage
		}
		return list[i].LastAt.After(list[j].LastAt)
	})
	if limit > 0 && len(list) > limit {
		list = list[:limit]
	}
	return list, avgTurns, avgDurSec
}

func countCacheAnomalies(sessEvents map[string][]apitypes.UsageEvent) int {
	total := 0
	for _, evs := range sessEvents {
		if len(evs) < 2 {
			continue
		}
		sort.Slice(evs, func(i, j int) bool {
			if !evs[i].OccurredAt.Equal(evs[j].OccurredAt) {
				return evs[i].OccurredAt.Before(evs[j].OccurredAt)
			}
			return evs[i].DedupeKey < evs[j].DedupeKey
		})
		_, cnt := BuildSessionContextTrace(evs)
		total += cnt
	}
	return total
}

func buildPromptTierStats(lookup PriceLookup, agg *insightAgg) []apitypes.UsagePromptTierStat {
	labels := map[int]string{
		0: "常规上下文",
		1: ">128k 阶梯",
		2: ">200k 阶梯",
	}
	var out []apitypes.UsagePromptTierStat
	for _, tier := range []int{0, 1, 2} {
		b := agg.tierBuckets[tier]
		if len(b) == 0 {
			continue
		}
		m, _ := finalizeMetricsFromCostMap(lookup, b)
		out = append(out, apitypes.UsagePromptTierStat{
			Tier:             tier,
			Label:            labels[tier],
			EventCount:       agg.tierEventCounts[tier],
			RealUsage:        m.RealUsage,
			InputTokens:      m.InputTokens,
			OutputTokens:     m.OutputTokens,
			ReasoningTokens:  m.ReasoningTokens,
			CacheWriteTokens: m.CacheWriteTokens,
			CacheWrite1h:     agg.tierCW1h[tier],
			CacheHitTokens:   m.CacheHitTokens,
			EstimatedCostUSD: m.EstimatedCostUSD,
		})
	}
	return out
}

func computeMoverFactors(curr, prev apitypes.UsageMetrics) *apitypes.UsageMoverFactors {
	f := &apitypes.UsageMoverFactors{
		EventsCurr:    curr.EventCount,
		EventsPrev:    prev.EventCount,
		CacheRateCurr: curr.CacheHitRate,
		CacheRatePrev: prev.CacheHitRate,
		CostCurr:      curr.EstimatedCostUSD,
		CostPrev:      prev.EstimatedCostUSD,
	}
	if curr.EventCount > 0 {
		f.TokensPerEventCurr = math.Round(float64(curr.RealUsage)/float64(curr.EventCount)*10) / 10
	}
	if prev.EventCount > 0 {
		f.TokensPerEventPrev = math.Round(float64(prev.RealUsage)/float64(prev.EventCount)*10) / 10
	}
	if prev.EventCount > 0 {
		pct := math.Round(float64(curr.EventCount-prev.EventCount)/float64(prev.EventCount)*1000) / 10
		f.EventsDeltaPct = &pct
	}
	if f.TokensPerEventPrev > 0 {
		pct := math.Round((f.TokensPerEventCurr-f.TokensPerEventPrev)/f.TokensPerEventPrev*1000) / 10
		f.TokensPerEventDeltaPt = &pct
	}
	if curr.CacheHitRate != nil && prev.CacheHitRate != nil {
		pp := math.Round((*curr.CacheHitRate-*prev.CacheHitRate)*1000) / 10
		f.CacheRateDeltaPP = &pp
	}
	if curr.EstimatedCostUSD != nil && prev.EstimatedCostUSD != nil {
		d := *curr.EstimatedCostUSD - *prev.EstimatedCostUSD
		f.CostDeltaUSD = &d
		if *prev.EstimatedCostUSD > 0 {
			pct := math.Round(d/(*prev.EstimatedCostUSD)*1000) / 10
			f.CostDeltaPct = &pct
		}
	}

	// 自动归因主驱动力，方便前端卡片顶部一眼读出变化根因。
	switch {
	case prev.EventCount == 0 && curr.EventCount > 0:
		f.PrimaryDriver = "本期新增活跃"
	case curr.EventCount == 0 && prev.EventCount > 0:
		f.PrimaryDriver = "本期暂停使用"
	default:
		evAbs := 0.0
		if f.EventsDeltaPct != nil {
			evAbs = math.Abs(*f.EventsDeltaPct)
		}
		tpeAbs := 0.0
		if f.TokensPerEventDeltaPt != nil {
			tpeAbs = math.Abs(*f.TokensPerEventDeltaPt)
		}
		crDrop := 0.0
		if f.CacheRateDeltaPP != nil {
			crDrop = -*f.CacheRateDeltaPP
		}
		rising := curr.RealUsage >= prev.RealUsage
		if crDrop >= 8 && f.CostDeltaUSD != nil && *f.CostDeltaUSD > 0 {
			f.PrimaryDriver = "缓存命中下滑推高成本"
		} else if evAbs >= tpeAbs {
			if rising {
				f.PrimaryDriver = "调用频次增长拉动"
			} else {
				f.PrimaryDriver = "调用频次减少回落"
			}
		} else {
			if rising {
				f.PrimaryDriver = "单次上下文变长拉动"
			} else {
				f.PrimaryDriver = "单次词元精简回落"
			}
		}
	}
	return f
}

var curatedCompareOrder = []string{
	"claude-opus-4-6",
	"claude-sonnet-4-6",
	"claude-sonnet-4-5",
	"claude-haiku-4-5",
	"gpt-5-4",
	"gpt-5-4-mini",
	"gpt-5-codex",
	"gemini-2-5-pro",
	"gemini-2-5-flash",
	"gemini-3-pro-preview",
	"deepseek-chat",
	"deepseek-reasoner",
	"kimi-k2-5",
	"qwen3-coder",
	"glm-5",
}

func selectCompareModels(all []ModelPrice, targetNorm string) []apitypes.ModelPriceInfo {
	byID := make(map[string]ModelPrice, len(all))
	for _, p := range all {
		if p.InputPerM <= 0 && p.OutputPerM <= 0 {
			continue
		}
		byID[NormalizeModelID(p.ModelID)] = p
	}
	var out []apitypes.ModelPriceInfo
	seen := map[string]struct{}{}
	if targetNorm != "" {
		seen[targetNorm] = struct{}{}
	}
	for _, id := range curatedCompareOrder {
		if _, dup := seen[id]; dup {
			continue
		}
		if p, ok := byID[id]; ok {
			out = append(out, p.ToAPI())
			seen[id] = struct{}{}
		}
	}
	if len(out) < 12 {
		extras := make([]ModelPrice, 0, len(byID))
		for id, p := range byID {
			if _, dup := seen[id]; dup {
				continue
			}
			extras = append(extras, p)
		}
		sort.Slice(extras, func(i, j int) bool { return extras[i].ModelID < extras[j].ModelID })
		for _, p := range extras {
			if len(out) >= 12 {
				break
			}
			out = append(out, p.ToAPI())
		}
	}
	return out
}

var zhWeekdays = []string{"周一", "周二", "周三", "周四", "周五", "周六", "周日"}

func sortInsightEventRowsDesc(rows []insightEventRow) {
	sort.Slice(rows, func(i, j int) bool {
		if !rows[i].Event.OccurredAt.Equal(rows[j].Event.OccurredAt) {
			return rows[i].Event.OccurredAt.After(rows[j].Event.OccurredAt)
		}
		if rows[i].Event.DedupeKey != rows[j].Event.DedupeKey {
			return rows[i].Event.DedupeKey > rows[j].Event.DedupeKey
		}
		if rows[i].Event.MachineID != rows[j].Event.MachineID {
			return rows[i].Event.MachineID < rows[j].Event.MachineID
		}
		return rows[i].Event.SessionID < rows[j].Event.SessionID
	})
}

func buildUsageInsight(
	q apitypes.UsageInsightQuery,
	kind, entityDim string,
	from, to, prevFrom, prevTo time.Time,
	targetMachineIDs []string,
	targetMachineID string,
	matchedMachine *apitypes.Machine,
	lookup PriceLookup,
	allPrices []ModelPrice,
	curRows, prevRows []insightEventRow,
	baseline *apitypes.UsageMetrics,
) apitypes.UsageInsightResponse {
	tzOff := time.Duration(clampTZOffsetMin(q.TZOffsetMin)) * time.Minute
	span := to.Sub(from)
	trendByHour := kind == "day" || (span >= 0 && span <= 48*time.Hour)
	trendGroupBy := "day"
	if trendByHour {
		trendGroupBy = "hour"
	}

	// 先按时间倒序 + dedupe_key 确定性排序，确保单会话 600 条缓存异常采样上限在 SQLite 与 Memory 之间完全一致。
	sortInsightEventRowsDesc(curRows)
	curAgg := newInsightAgg()
	for _, r := range curRows {
		if kind == "model" || kind == "agent" || kind == "project" || kind == "machine" || kind == "mover" {
			if !insightEntityMatch(r, entityDim, q.Key, targetMachineIDs) {
				continue
			}
		}
		if kind == "rhythm" {
			local := r.Event.OccurredAt.UTC().Add(tzOff)
			wd := (int(local.Weekday()) + 6) % 7
			if q.Weekday >= 0 && q.Weekday <= 6 && wd != q.Weekday {
				continue
			}
			if q.Hour >= 0 && q.Hour <= 23 && local.Hour() != q.Hour {
				continue
			}
		}
		curAgg.add(r, tzOff, trendByHour)
	}

	sumResp := finalizeSummaryFromCostMap(lookup, apitypes.UsageQuery{From: from, To: to}, curAgg.buckets)
	curAgg.timing.ApplyTo(&sumResp.UsageMetrics)

	resp := apitypes.UsageInsightResponse{
		Kind:            kind,
		Key:             q.Key,
		From:            from,
		To:              to,
		Summary:         sumResp.UsageMetrics,
		BaselineSummary: baseline,
		TrendGroupBy:    trendGroupBy,
	}

	extra := &apitypes.UsageInsightExtra{
		SessionCount:       int64(len(curAgg.sessions)),
		ActiveDays:         int64(len(curAgg.activeDays)),
		MaxContextTokens:   curAgg.maxContext,
		SubagentTokens:     curAgg.subagentTokens,
		CacheWrite1hTokens: curAgg.cw1hTotal,
	}
	if sumResp.RealUsage > 0 && curAgg.subagentTokens > 0 {
		share := float64(curAgg.subagentTokens) / float64(sumResp.RealUsage)
		extra.SubagentShare = &share
	}

	topSessions, avgTurns, avgDurSec := buildInsightTopSessions(lookup, curAgg.sessions, 5)
	extra.AvgSessionTurns = avgTurns
	extra.AvgSessionDurationSec = avgDurSec
	resp.TopSessions = topSessions

	if kind == "agent" || kind == "project" || kind == "model" {
		extra.CacheAnomalyCount = countCacheAnomalies(curAgg.sessEvents)
	}

	usageQ := apitypes.UsageQuery{From: from, To: to, TZOffsetMin: q.TZOffsetMin}
	resp.Trend = finalizeInsightGroups(lookup, usageQ, trendGroupBy, curAgg.trendBuckets, curAgg.trendTiming, 0)

	hourKeys := make([]string, 24)
	for h := 0; h < 24; h++ {
		hourKeys[h] = fmt.Sprintf("%02d", h)
	}
	weekdayKeys := []string{"0", "1", "2", "3", "4", "5", "6"}

	switch kind {
	case "model":
		resp.Title = strings.TrimSpace(q.Key)
		if p, ok := lookup(q.Key); ok {
			info := p.ToAPI()
			resp.ModelInfo = &info
			if info.DisplayName != "" {
				resp.Title = info.DisplayName
				resp.Subtitle = strings.TrimSpace(q.Key)
			}
			resp.CompareModels = selectCompareModels(allPrices, NormalizeModelID(p.ModelID))
		} else {
			resp.CompareModels = selectCompareModels(allPrices, NormalizeModelID(q.Key))
		}
		resp.PromptTiers = buildPromptTierStats(lookup, curAgg)
		resp.ByAgent = finalizeInsightGroups(lookup, usageQ, "agent", curAgg.agentBuckets, curAgg.agentTiming, 8)
		resp.ByProject = finalizeInsightGroups(lookup, usageQ, "project", curAgg.projectBuckets, curAgg.projectTiming, 8)
		resp.ByMachine = finalizeInsightGroups(lookup, usageQ, "machine", curAgg.machineBuckets, curAgg.machineTiming, 6)

	case "agent":
		resp.Title = strings.TrimSpace(q.Key)
		resp.ByModel = finalizeInsightGroups(lookup, usageQ, "model", curAgg.modelBuckets, curAgg.modelTiming, 10)
		resp.ByProject = finalizeInsightGroups(lookup, usageQ, "project", curAgg.projectBuckets, curAgg.projectTiming, 8)
		resp.ByMachine = finalizeInsightGroups(lookup, usageQ, "machine", curAgg.machineBuckets, curAgg.machineTiming, 6)

	case "project":
		host, path, _ := splitProjectKey(q.Key)
		resp.Title = shortPathBase(path)
		if resp.Title == "" {
			resp.Title = strings.TrimSpace(q.Key)
		}
		resp.Subtitle = host
		extra.ProjectPath = path
		if matchedMachine != nil {
			extra.MachineID = matchedMachine.MachineID
			extra.MachineName = matchedMachine.MachineName
		} else {
			extra.MachineName = host
		}
		resp.PromptTiers = buildPromptTierStats(lookup, curAgg)
		resp.ByModel = finalizeInsightGroups(lookup, usageQ, "model", curAgg.modelBuckets, curAgg.modelTiming, 10)
		resp.ByAgent = finalizeInsightGroups(lookup, usageQ, "agent", curAgg.agentBuckets, curAgg.agentTiming, 8)

	case "machine":
		resp.Title = strings.TrimSpace(q.Key)
		extra.MachineID = targetMachineID
		if matchedMachine != nil {
			if matchedMachine.MachineName != "" {
				resp.Title = matchedMachine.MachineName
			}
			extra.MachineID = matchedMachine.MachineID
			extra.MachineName = matchedMachine.MachineName
			extra.Platform = matchedMachine.Platform
			extra.Arch = matchedMachine.Arch
			extra.Version = matchedMachine.Version
			online := matchedMachine.Online
			extra.Online = &online
			if !matchedMachine.LastSeenAt.IsZero() {
				ls := matchedMachine.LastSeenAt
				extra.LastSeen = &ls
			}
		} else if len(targetMachineIDs) > 1 {
			extra.MachineName = strings.TrimSpace(q.Key)
		}
		resp.HourProfile = finalizeFixedBuckets(lookup, hourKeys, curAgg.hourBuckets, curAgg.hourTiming)
		resp.ByAgent = finalizeInsightGroups(lookup, usageQ, "agent", curAgg.agentBuckets, curAgg.agentTiming, 8)
		resp.ByProject = finalizeInsightGroups(lookup, usageQ, "project", curAgg.projectBuckets, curAgg.projectTiming, 8)
		resp.ByModel = finalizeInsightGroups(lookup, usageQ, "model", curAgg.modelBuckets, curAgg.modelTiming, 8)

	case "day":
		resp.Title = strings.TrimSpace(q.Key)
		if d, err := time.Parse("2006-01-02", resp.Title); err == nil {
			wd := (int(d.Weekday()) + 6) % 7
			resp.Subtitle = zhWeekdays[wd] + " · 单日工作日报"
		}
		resp.HourProfile = finalizeFixedBuckets(lookup, hourKeys, curAgg.hourBuckets, curAgg.hourTiming)
		resp.ByProject = finalizeInsightGroups(lookup, usageQ, "project", curAgg.projectBuckets, curAgg.projectTiming, 8)
		resp.ByModel = finalizeInsightGroups(lookup, usageQ, "model", curAgg.modelBuckets, curAgg.modelTiming, 8)
		resp.ByAgent = finalizeInsightGroups(lookup, usageQ, "agent", curAgg.agentBuckets, curAgg.agentTiming, 8)
		resp.ByMachine = finalizeInsightGroups(lookup, usageQ, "machine", curAgg.machineBuckets, curAgg.machineTiming, 6)

	case "rhythm":
		hasWD := q.Weekday >= 0 && q.Weekday <= 6
		hasH := q.Hour >= 0 && q.Hour <= 23
		if hasWD {
			w := q.Weekday
			extra.Weekday = &w
		}
		if hasH {
			h := q.Hour
			extra.Hour = &h
		}
		switch {
		case hasWD && hasH:
			resp.Title = fmt.Sprintf("%s %02d:00", zhWeekdays[q.Weekday], q.Hour)
			resp.Subtitle = "近 14 天该时段习惯与响应速度"
		case hasWD:
			resp.Title = fmt.Sprintf("每%s 汇总", zhWeekdays[q.Weekday])
			resp.Subtitle = "近 14 天全天 24 小时分布"
			resp.HourProfile = finalizeFixedBuckets(lookup, hourKeys, curAgg.hourBuckets, curAgg.hourTiming)
		case hasH:
			resp.Title = fmt.Sprintf("每日 %02d:00 汇总", q.Hour)
			resp.Subtitle = "近 14 天周一至周日分布"
			resp.WeekdayProfile = finalizeFixedBuckets(lookup, weekdayKeys, curAgg.weekdayBuckets, curAgg.weekdayTiming)
		default:
			resp.Title = "工作节律汇总"
			resp.HourProfile = finalizeFixedBuckets(lookup, hourKeys, curAgg.hourBuckets, curAgg.hourTiming)
		}
		resp.ByProject = finalizeInsightGroups(lookup, usageQ, "project", curAgg.projectBuckets, curAgg.projectTiming, 8)
		resp.ByModel = finalizeInsightGroups(lookup, usageQ, "model", curAgg.modelBuckets, curAgg.modelTiming, 8)
		resp.ByAgent = finalizeInsightGroups(lookup, usageQ, "agent", curAgg.agentBuckets, curAgg.agentTiming, 8)

	case "mover":
		extra.MoverDim = entityDim
		switch entityDim {
		case "project":
			host, path, _ := splitProjectKey(q.Key)
			resp.Title = shortPathBase(path)
			resp.Subtitle = host
			extra.ProjectPath = path
			if matchedMachine != nil {
				extra.MachineID = matchedMachine.MachineID
				extra.MachineName = matchedMachine.MachineName
			}
		case "machine":
			resp.Title = strings.TrimSpace(q.Key)
			extra.MachineID = targetMachineID
			if matchedMachine != nil && matchedMachine.MachineName != "" {
				resp.Title = matchedMachine.MachineName
			}
		case "model":
			resp.Title = strings.TrimSpace(q.Key)
			if p, ok := lookup(q.Key); ok {
				info := p.ToAPI()
				resp.ModelInfo = &info
				if info.DisplayName != "" {
					resp.Title = info.DisplayName
					resp.Subtitle = strings.TrimSpace(q.Key)
				}
				resp.CompareModels = selectCompareModels(allPrices, NormalizeModelID(p.ModelID))
			}
		default:
			resp.Title = strings.TrimSpace(q.Key)
		}

		sortInsightEventRowsDesc(prevRows)
		prevAgg := newInsightAgg()
		for _, r := range prevRows {
			if !insightEntityMatch(r, entityDim, q.Key, targetMachineIDs) {
				continue
			}
			prevAgg.add(r, tzOff, trendByHour)
		}
		prevSum := finalizeSummaryFromCostMap(lookup, apitypes.UsageQuery{From: prevFrom, To: prevTo}, prevAgg.buckets)
		prevAgg.timing.ApplyTo(&prevSum.UsageMetrics)
		ps := prevSum.UsageMetrics
		resp.BaselineSummary = &ps
		resp.PreviousTrend = finalizeInsightGroups(lookup, apitypes.UsageQuery{From: prevFrom, To: prevTo, TZOffsetMin: q.TZOffsetMin}, trendGroupBy, prevAgg.trendBuckets, prevAgg.trendTiming, 0)
		extra.MoverFactors = computeMoverFactors(resp.Summary, ps)

		if entityDim != "project" {
			resp.ByProject = finalizeInsightGroups(lookup, usageQ, "project", curAgg.projectBuckets, curAgg.projectTiming, 6)
		}
		if entityDim != "model" {
			resp.ByModel = finalizeInsightGroups(lookup, usageQ, "model", curAgg.modelBuckets, curAgg.modelTiming, 6)
		}
		if entityDim != "agent" {
			resp.ByAgent = finalizeInsightGroups(lookup, usageQ, "agent", curAgg.agentBuckets, curAgg.agentTiming, 6)
		}
	}

	resp.Extra = extra
	return resp
}
