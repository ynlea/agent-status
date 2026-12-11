package store

import (
	"math"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func clampTZOffsetMin(min int) int {
	if min < -720 {
		return -720
	}
	if min > 840 {
		return 840
	}
	return min
}

func globalDedupeKey(machineID, key string) string {
	key = strings.TrimSpace(key)
	if key == "" {
		return ""
	}
	if strings.HasPrefix(key, machineID+":") {
		return key
	}
	return machineID + ":" + key
}

// isValidUsageAgent 校验规范化后的渠道标识，放开新代理上报并拒绝异常字符。
func isValidUsageAgent(agent string) bool {
	if len(agent) == 0 || len(agent) > 32 {
		return false
	}
	for i := 0; i < len(agent); i++ {
		c := agent[i]
		isLower := c >= 'a' && c <= 'z'
		isDigit := c >= '0' && c <= '9'
		if i == 0 {
			if !isLower && !isDigit {
				return false
			}
			continue
		}
		if !isLower && !isDigit && c != '-' && c != '_' {
			return false
		}
	}
	return true
}

func sanitizeUsageEvent(machineID string, e apitypes.UsageEvent) (apitypes.UsageEvent, bool) {
	e.DedupeKey = globalDedupeKey(machineID, e.DedupeKey)
	if e.DedupeKey == "" {
		return e, false
	}
	e.MachineID = machineID
	e.Agent = strings.ToLower(strings.TrimSpace(e.Agent))
	if !isValidUsageAgent(e.Agent) {
		return e, false
	}
	e.AccountKey = sanitizeUsageAccountKey(e.AccountKey)
	e.SessionID = strings.TrimSpace(e.SessionID)
	e.ParentSessionID = strings.TrimSpace(e.ParentSessionID)
	if e.ParentSessionID == e.SessionID {
		e.ParentSessionID = ""
	}
	e.SessionTitle = strings.TrimSpace(e.SessionTitle)
	if len([]rune(e.SessionTitle)) > 120 {
		e.SessionTitle = string([]rune(e.SessionTitle)[:120])
	}
	e.Cwd = strings.TrimSpace(e.Cwd)
	if len([]rune(e.Cwd)) > 1024 {
		e.Cwd = string([]rune(e.Cwd)[:1024])
	}
	if e.OccurredAt.IsZero() {
		return e, false
	}
	if e.InputTokens < 0 || e.OutputTokens < 0 || e.ReasoningTokens < 0 || e.CacheWriteTokens < 0 || e.CacheHitTokens < 0 {
		return e, false
	}
	if e.CacheWrite1hTokens < 0 {
		e.CacheWrite1hTokens = 0
	}
	if e.CacheWrite1hTokens > e.CacheWriteTokens {
		e.CacheWrite1hTokens = e.CacheWriteTokens
	}
	e.DurationMs, e.TTFTMs, e.StreamingMs = normalizeTimingTriple(e.DurationMs, e.TTFTMs, e.StreamingMs)
	if e.ReportedCostUSD != nil {
		v := *e.ReportedCostUSD
		if math.IsNaN(v) || math.IsInf(v, 0) || v <= 0 {
			e.ReportedCostUSD = nil
		}
	}
	// skip empty zero events that carry no signal
	if e.InputTokens == 0 && e.OutputTokens == 0 && e.ReasoningTokens == 0 && e.CacheWriteTokens == 0 && e.CacheHitTokens == 0 {
		// still accept for bookkeeping of "seen" turns? design said token counts — skip pure zeros
		return e, false
	}
	if e.Model == "" {
		e.Model = "unknown"
	}
	e.ResponseModel = sanitizeResponseModel(e.ResponseModel)
	return e, true
}

func sanitizeResponseModel(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || isUnknownUsageModel(s) || strings.EqualFold(s, "<synthetic>") {
		return ""
	}
	if runes := []rune(s); len(runes) > 160 {
		s = string(runes[:160])
	}
	return s
}

func sanitizeUsageAccountKey(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || strings.EqualFold(s, "default") {
		return ""
	}
	if len(s) > 128 {
		s = s[:128]
	}
	return s
}

func metricsFromParts(in, out, reason, cw, ch, n int64) apitypes.UsageMetrics {
	m := apitypes.UsageMetrics{
		InputTokens:      in,
		OutputTokens:     out,
		ReasoningTokens:  reason,
		CacheWriteTokens: cw,
		CacheHitTokens:   ch,
		EventCount:       n,
	}
	m.FillDerived()
	return m
}

func emptySummary(q apitypes.UsageQuery) apitypes.UsageSummaryResponse {
	m := metricsFromParts(0, 0, 0, 0, 0, 0)
	cost := 0.0
	m.EstimatedCostUSD = &cost
	m.Priced = true
	return apitypes.UsageSummaryResponse{From: q.From, To: q.To, UsageMetrics: m}
}

// usageCostKey 按 (模型, 长上下文档位, 是否自带实报费用) 聚合，兼顾 SQL 聚合性能与单次调用阶梯计费精度。
type usageCostKey struct {
	Model       string
	PromptTier  int
	HasReported bool
}

type usageCostBucket struct {
	Model        string
	PromptTier   int
	HasReported  bool
	ReportedCost float64
	CacheWrite1h int64
	Metrics      apitypes.UsageMetrics
}

func addEventToCostMap(dst map[usageCostKey]usageCostBucket, e apitypes.UsageEvent) {
	model := e.Model
	if model == "" {
		model = "unknown"
	}
	tier := PromptContextTier(e.InputTokens, e.CacheHitTokens, e.CacheWriteTokens)
	hasRep := e.ReportedCostUSD != nil && *e.ReportedCostUSD > 0
	rep := 0.0
	if hasRep {
		rep = *e.ReportedCostUSD
	}
	addRowToCostMap(dst, model, tier, hasRep, rep, e.CacheWrite1hTokens,
		e.InputTokens, e.OutputTokens, e.ReasoningTokens, e.CacheWriteTokens, e.CacheHitTokens, 1)
}

func addRowToCostMap(dst map[usageCostKey]usageCostBucket, model string, promptTier int, hasRep bool, repCost float64, cw1h, in, out, reason, cw, ch, n int64) {
	if model == "" {
		model = "unknown"
	}
	k := usageCostKey{Model: model, PromptTier: promptTier, HasReported: hasRep}
	b := dst[k]
	b.Model = model
	b.PromptTier = promptTier
	b.HasReported = hasRep
	b.ReportedCost += repCost
	b.CacheWrite1h += cw1h
	b.Metrics.InputTokens += in
	b.Metrics.OutputTokens += out
	b.Metrics.ReasoningTokens += reason
	b.Metrics.CacheWriteTokens += cw
	b.Metrics.CacheHitTokens += ch
	b.Metrics.EventCount += n
	dst[k] = b
}

func finalizeMetricsFromCostMap(lookup PriceLookup, buckets map[usageCostKey]usageCostBucket) (apitypes.UsageMetrics, bool) {
	var total apitypes.UsageMetrics
	var costSum, savedSum float64
	allPriced := true
	anySaved := false
	any := false
	for _, b := range buckets {
		any = true
		total.Add(b.Metrics)
		c, ok := EstimateBucketCostUSD(lookup, b.Model, b.PromptTier, b.CacheWrite1h, b.HasReported, b.ReportedCost, b.Metrics)
		if ok {
			costSum += c
		} else {
			allPriced = false
		}
		if sv, sok := EstimateBucketCacheSavedUSD(lookup, b.Model, b.PromptTier, b.Metrics.CacheHitTokens); sok && sv > 0 {
			savedSum += sv
			anySaved = true
		}
	}
	if !any {
		return total, false
	}
	total.FillDerived()
	if allPriced && total.EventCount > 0 {
		total.EstimatedCostUSD = &costSum
		total.Priced = true
	} else if costSum > 0 {
		total.EstimatedCostUSD = &costSum
		total.Priced = false
	} else {
		total.EstimatedCostUSD = nil
		total.Priced = false
	}
	if anySaved && savedSum > 0 {
		sv := savedSum
		total.CacheSavedUSD = &sv
	}
	return total, true
}

func finalizeSummaryFromCostMap(lookup PriceLookup, q apitypes.UsageQuery, buckets map[usageCostKey]usageCostBucket) apitypes.UsageSummaryResponse {
	total, any := finalizeMetricsFromCostMap(lookup, buckets)
	if !any {
		return emptySummary(q)
	}
	return apitypes.UsageSummaryResponse{From: q.From, To: q.To, UsageMetrics: total}
}

func finalizeBreakdownFromCostMap(
	lookup PriceLookup,
	q apitypes.UsageQuery,
	groupBy string,
	groups map[string]map[usageCostKey]usageCostBucket,
	metaByKey map[string]*apitypes.UsageSessionMeta,
) apitypes.UsageBreakdownResponse {
	out := make([]apitypes.UsageBreakdownGroup, 0, len(groups))
	for key, buckets := range groups {
		total, _ := finalizeMetricsFromCostMap(lookup, buckets)
		row := apitypes.UsageBreakdownGroup{Key: key, UsageMetrics: total}
		if metaByKey != nil {
			row.SessionMeta = metaByKey[key]
		}
		out = append(out, row)
	}
	sort.Slice(out, func(i, j int) bool {
		if isTimeBucketGroupBy(groupBy) {
			return out[i].Key < out[j].Key
		}
		if out[i].RealUsage == out[j].RealUsage {
			return out[i].Key < out[j].Key
		}
		return out[i].RealUsage > out[j].RealUsage
	})
	if groupBy == "session" && len(out) > 100 {
		out = out[:100]
	}
	if out == nil {
		out = []apitypes.UsageBreakdownGroup{}
	}
	return apitypes.UsageBreakdownResponse{
		From:    q.From,
		To:      q.To,
		GroupBy: groupBy,
		Groups:  out,
	}
}

func sessionBreakdownKey(machineName, agent, rootSID, title string) string {
	host := strings.TrimSpace(machineName)
	if host == "" {
		host = "unknown"
	}
	ag := strings.TrimSpace(agent)
	if ag == "" {
		ag = "unknown"
	}
	sid := strings.TrimSpace(rootSID)
	if sid == "" {
		sid = "unknown"
	}
	label := strings.TrimSpace(title)
	if label == "" {
		label = shortSessionLabel(sid)
	}
	return host + projectKeySep + ag + projectKeySep + sid + projectKeySep + label
}

func shortSessionLabel(sid string) string {
	sid = strings.TrimSpace(sid)
	if len(sid) <= 16 {
		return sid
	}
	return sid[:8] + "…" + sid[len(sid)-4:]
}

func finalizeSummaryFromModelMap(lookup PriceLookup, q apitypes.UsageQuery, byModel map[string]apitypes.UsageMetrics) apitypes.UsageSummaryResponse {
	var total apitypes.UsageMetrics
	var costSum float64
	allPriced := true
	any := false
	for model, m := range byModel {
		any = true
		total.Add(m)
		c, ok := EstimateCostUSDLookup(lookup, model, m)
		if ok {
			costSum += c
		} else {
			allPriced = false
		}
	}
	if !any {
		return emptySummary(q)
	}
	total.FillDerived()
	if allPriced {
		total.EstimatedCostUSD = &costSum
		total.Priced = true
	} else if costSum > 0 {
		total.EstimatedCostUSD = &costSum
		total.Priced = false
	} else {
		total.EstimatedCostUSD = nil
		total.Priced = false
	}
	return apitypes.UsageSummaryResponse{From: q.From, To: q.To, UsageMetrics: total}
}

func groupKey(e apitypes.UsageEvent, groupBy string) string {
	return groupKeyWithOffset(e, groupBy, 0)
}

func isTimeBucketGroupBy(groupBy string) bool {
	switch groupBy {
	case "day", "hour",
		"day_agent", "hour_agent",
		"day_model", "hour_model",
		"day_project", "hour_project",
		"day_machine", "hour_machine":
		return true
	default:
		return false
	}
}

func nonEmptyGroupPart(v string) string {
	v = strings.TrimSpace(v)
	if v == "" {
		return "unknown"
	}
	return v
}

func groupKeyWithOffset(e apitypes.UsageEvent, groupBy string, tzOffsetMin int) string {
	local := e.OccurredAt.UTC().Add(time.Duration(clampTZOffsetMin(tzOffsetMin)) * time.Minute)
	switch strings.ToLower(groupBy) {
	case "agent":
		return nonEmptyGroupPart(e.Agent)
	case "machine":
		return nonEmptyGroupPart(e.MachineID)
	case "day":
		return local.Format("2006-01-02")
	case "hour":
		return local.Format("2006-01-02T15")
	case "day_agent":
		return local.Format("2006-01-02") + "|" + nonEmptyGroupPart(e.Agent)
	case "hour_agent":
		return local.Format("2006-01-02T15") + "|" + nonEmptyGroupPart(e.Agent)
	case "day_model":
		return local.Format("2006-01-02") + "|" + nonEmptyGroupPart(e.Model)
	case "hour_model":
		return local.Format("2006-01-02T15") + "|" + nonEmptyGroupPart(e.Model)
	case "day_machine":
		return local.Format("2006-01-02") + "|" + nonEmptyGroupPart(e.MachineID)
	case "hour_machine":
		return local.Format("2006-01-02T15") + "|" + nonEmptyGroupPart(e.MachineID)
	case "day_project":
		return local.Format("2006-01-02") + "|" + projectGroupKey(e.MachineID, "", "", "", "")
	case "hour_project":
		return local.Format("2006-01-02T15") + "|" + projectGroupKey(e.MachineID, "", "", "", "")
	case "project":
		// Without session lookup; Memory overrides with cwd-aware key.
		return projectGroupKey(e.MachineID, "", "", "", "")
	default: // model
		return nonEmptyGroupPart(e.Model)
	}
}

// projectKeySep separates device name and project path for mobile two-line UI.
const projectKeySep = "\x1f"

// projectGroupKey builds "machineName\x1fpath". Empty cwd → 未知项目 (never raw session id).
func projectGroupKey(machineID, machineName, cwd, displayName, sessionID string) string {
	_ = displayName
	_ = sessionID
	host := strings.TrimSpace(machineName)
	if host == "" {
		host = strings.TrimSpace(machineID)
	}
	if host == "" {
		host = "unknown"
	}
	path := strings.TrimSpace(cwd)
	if path == "" {
		path = "未知项目"
	}
	return host + projectKeySep + path
}

func finalizeBreakdown(lookup PriceLookup, q apitypes.UsageQuery, groupBy string, groups map[string]map[string]apitypes.UsageMetrics) apitypes.UsageBreakdownResponse {
	// groups[groupKey][model]metrics — cost always by model then sum
	out := make([]apitypes.UsageBreakdownGroup, 0, len(groups))
	for key, byModel := range groups {
		var total apitypes.UsageMetrics
		var costSum float64
		allPriced := true
		for model, m := range byModel {
			total.Add(m)
			c, ok := EstimateCostUSDLookup(lookup, model, m)
			if ok {
				costSum += c
			} else {
				allPriced = false
			}
		}
		total.FillDerived()
		if allPriced && total.EventCount > 0 {
			total.EstimatedCostUSD = &costSum
			total.Priced = true
		} else if costSum > 0 {
			total.EstimatedCostUSD = &costSum
			total.Priced = false
		}
		// when groupBy is model, single model key — ApplyCost for clearer priced flag
		if groupBy == "model" {
			ApplyCostLookup(lookup, key, &total)
		}
		out = append(out, apitypes.UsageBreakdownGroup{Key: key, UsageMetrics: total})
	}
	sort.Slice(out, func(i, j int) bool {
		// time buckets keep chronological order for charts
		if isTimeBucketGroupBy(groupBy) {
			return out[i].Key < out[j].Key
		}
		if out[i].RealUsage == out[j].RealUsage {
			return out[i].Key < out[j].Key
		}
		return out[i].RealUsage > out[j].RealUsage
	})
	if out == nil {
		out = []apitypes.UsageBreakdownGroup{}
	}
	return apitypes.UsageBreakdownResponse{
		From:    q.From,
		To:      q.To,
		GroupBy: groupBy,
		Groups:  out,
	}
}

func eventMatches(e apitypes.UsageEvent, q apitypes.UsageQuery) bool {
	if !q.From.IsZero() && e.OccurredAt.Before(q.From) {
		return false
	}
	if !q.To.IsZero() && e.OccurredAt.After(q.To) {
		return false
	}
	if q.MachineID != "" && e.MachineID != q.MachineID {
		return false
	}
	if q.Agent != "" && !strings.EqualFold(e.Agent, q.Agent) {
		return false
	}
	if q.Model != "" && e.Model != q.Model {
		nk := NormalizeModelID(q.Model)
		if nk == "" || NormalizeModelID(e.Model) != nk {
			return false
		}
	}
	return true
}

func addEventToModelMap(byModel map[string]apitypes.UsageMetrics, e apitypes.UsageEvent) {
	m := byModel[e.Model]
	m.InputTokens += e.InputTokens
	m.OutputTokens += e.OutputTokens
	m.ReasoningTokens += e.ReasoningTokens
	m.CacheWriteTokens += e.CacheWriteTokens
	m.CacheHitTokens += e.CacheHitTokens
	m.EventCount++
	byModel[e.Model] = m
}

func validateGroupBy(g string) string {
	clean := strings.ToLower(strings.TrimSpace(g))
	switch clean {
	case "agent", "model", "machine", "day", "hour", "project", "session",
		"day_agent", "hour_agent",
		"day_model", "hour_model",
		"day_project", "hour_project",
		"day_machine", "hour_machine":
		return clean
	default:
		return "model"
	}
}

// buildSessionUsageResponse aggregates one session's events into summary, model breakdown, subagent list, and bucketed timeline.
func buildSessionUsageResponse(lookup PriceLookup, q apitypes.SessionUsageQuery, events []apitypes.UsageEvent) apitypes.SessionUsageResponse {
	offset := time.Duration(clampTZOffsetMin(q.TZOffsetMin)) * time.Minute
	resp := apitypes.SessionUsageResponse{
		MachineID: q.MachineID,
		Agent:     strings.ToLower(strings.TrimSpace(q.Agent)),
		SessionID: q.SessionID,
		Models:    []apitypes.UsageBreakdownGroup{},
		Subagents: []apitypes.SessionSubagentUsage{},
		Series:    []apitypes.SessionUsagePoint{},
	}
	if len(events) == 0 {
		cost := 0.0
		resp.Summary.EstimatedCostUSD = &cost
		resp.Summary.Priced = true
		resp.BucketMinutes = 5
		return resp
	}

	sort.SliceStable(events, func(i, j int) bool {
		return events[i].OccurredAt.Before(events[j].OccurredAt)
	})

	span := events[len(events)-1].OccurredAt.Sub(events[0].OccurredAt)
	bucketMin := 5
	switch {
	case span > 48*time.Hour:
		bucketMin = 1440
	case span > 12*time.Hour:
		bucketMin = 60
	case span > 2*time.Hour:
		bucketMin = 15
	default:
		bucketMin = 5
	}
	resp.BucketMinutes = bucketMin
	bucketDur := time.Duration(bucketMin) * time.Minute

	byCost := map[usageCostKey]usageCostBucket{}
	summaryTiming := &TimingAggregator{}
	modelGroups := map[string]map[usageCostKey]usageCostBucket{}
	modelTiming := map[string]*TimingAggregator{}
	type bucketAgg struct {
		at     time.Time
		label  string
		byCost map[usageCostKey]usageCostBucket
		timing *TimingAggregator
	}
	buckets := map[int64]*bucketAgg{}

	type subAgg struct {
		sid     string
		title   string
		firstAt time.Time
		lastAt  time.Time
		durMs   int64
		turns   int64
		events  int64
		models  map[string]struct{}
		byCost  map[usageCostKey]usageCostBucket
		timing  *TimingAggregator
	}
	subs := map[string]*subAgg{}
	var totalDurMs, totalTurns int64
	var rootParentSID string
	resolvedAgent := resp.Agent

	for _, e := range events {
		if resolvedAgent == "" && e.Agent != "" {
			resolvedAgent = e.Agent
		}
		if e.SessionID == q.SessionID && rootParentSID == "" && e.ParentSessionID != "" && e.ParentSessionID != q.SessionID {
			rootParentSID = e.ParentSessionID
		}
		sp := ResolveCallSpeed(e.OutputTokens, e.ReasoningTokens, e.DurationMs, e.TTFTMs, e.StreamingMs)
		totalDurMs += sp.DurationMs
		if e.IsTurnStart {
			totalTurns++
		}
		addEventToCostMap(byCost, e)
		summaryTiming.AddEvent(e)
		if modelGroups[e.Model] == nil {
			modelGroups[e.Model] = map[usageCostKey]usageCostBucket{}
			modelTiming[e.Model] = &TimingAggregator{}
		}
		addEventToCostMap(modelGroups[e.Model], e)
		modelTiming[e.Model].AddEvent(e)

		// 若该事件来自归并进来的子代理，单独统计到 Subagents 拆解列表中。
		if e.SessionID != "" && e.SessionID != q.SessionID {
			sa := subs[e.SessionID]
			if sa == nil {
				sa = &subAgg{
					sid:    e.SessionID,
					title:  strings.TrimSpace(e.SessionTitle),
					models: map[string]struct{}{},
					byCost: map[usageCostKey]usageCostBucket{},
					timing: &TimingAggregator{},
				}
				subs[e.SessionID] = sa
			}
			if sa.title == "" && strings.TrimSpace(e.SessionTitle) != "" {
				sa.title = strings.TrimSpace(e.SessionTitle)
			}
			if sa.firstAt.IsZero() || e.OccurredAt.Before(sa.firstAt) {
				sa.firstAt = e.OccurredAt.UTC()
			}
			if sa.lastAt.IsZero() || e.OccurredAt.After(sa.lastAt) {
				sa.lastAt = e.OccurredAt.UTC()
			}
			sa.durMs += sp.DurationMs
			if e.IsTurnStart {
				sa.turns++
			}
			sa.events++
			if e.Model != "" && !isUnknownUsageModel(e.Model) {
				sa.models[e.Model] = struct{}{}
			}
			addEventToCostMap(sa.byCost, e)
			sa.timing.AddEvent(e)
		}

		local := e.OccurredAt.UTC().Add(offset)
		var slotLocal time.Time
		if bucketMin == 1440 {
			slotLocal = time.Date(local.Year(), local.Month(), local.Day(), 0, 0, 0, 0, time.UTC)
		} else {
			slotLocal = local.Truncate(bucketDur)
		}
		slotUTC := slotLocal.Add(-offset)
		key := slotUTC.Unix()
		b := buckets[key]
		if b == nil {
			var label string
			switch {
			case bucketMin >= 1440:
				label = slotLocal.Format("01-02")
			case bucketMin >= 60:
				label = slotLocal.Format("01-02 15:00")
			default:
				label = slotLocal.Format("15:04")
			}
			b = &bucketAgg{
				at:     slotUTC,
				label:  label,
				byCost: map[usageCostKey]usageCostBucket{},
				timing: &TimingAggregator{},
			}
			buckets[key] = b
		}
		addEventToCostMap(b.byCost, e)
		b.timing.AddEvent(e)
	}

	sumResp := finalizeSummaryFromCostMap(lookup, apitypes.UsageQuery{}, byCost)
	summaryTiming.ApplyTo(&sumResp.UsageMetrics)
	resp.Summary = sumResp.UsageMetrics

	bd := finalizeBreakdownFromCostMap(lookup, apitypes.UsageQuery{}, "model", modelGroups, nil)
	for i := range bd.Groups {
		if ta := modelTiming[bd.Groups[i].Key]; ta != nil {
			ta.ApplyTo(&bd.Groups[i].UsageMetrics)
		}
	}
	resp.Models = bd.Groups

	var modelNames []string
	for _, mg := range resp.Models {
		if mg.Key != "" && !isUnknownUsageModel(mg.Key) {
			modelNames = append(modelNames, mg.Key)
		}
	}

	subList := make([]apitypes.SessionSubagentUsage, 0, len(subs))
	for _, sa := range subs {
		sm := finalizeSummaryFromCostMap(lookup, apitypes.UsageQuery{}, sa.byCost).UsageMetrics
		sa.timing.ApplyTo(&sm)
		var durSec int64
		if sa.durMs > 0 {
			durSec = (sa.durMs + 500) / 1000
		} else if !sa.firstAt.IsZero() && !sa.lastAt.IsZero() && sa.lastAt.After(sa.firstAt) {
			durSec = int64(sa.lastAt.Sub(sa.firstAt).Seconds())
		}
		turns := sa.turns
		if turns == 0 {
			turns = sa.events
		}
		ms := make([]string, 0, len(sa.models))
		for mn := range sa.models {
			ms = append(ms, mn)
		}
		sort.Strings(ms)
		subList = append(subList, apitypes.SessionSubagentUsage{
			SessionID:    sa.sid,
			Title:        sa.title,
			Models:       ms,
			FirstAt:      sa.firstAt,
			LastAt:       sa.lastAt,
			DurationSec:  durSec,
			TurnCount:    turns,
			UsageMetrics: sm,
		})
	}
	sort.Slice(subList, func(i, j int) bool {
		if subList[i].RealUsage == subList[j].RealUsage {
			return subList[i].SessionID < subList[j].SessionID
		}
		return subList[i].RealUsage > subList[j].RealUsage
	})
	resp.Subagents = subList

	var durSec int64
	if totalDurMs > 0 {
		durSec = (totalDurMs + 500) / 1000
	} else if len(events) >= 2 && events[len(events)-1].OccurredAt.After(events[0].OccurredAt) {
		durSec = int64(events[len(events)-1].OccurredAt.Sub(events[0].OccurredAt).Seconds())
	}
	if totalTurns == 0 {
		totalTurns = int64(len(events))
	}
	resp.Meta = &apitypes.UsageSessionMeta{
		MachineID:       q.MachineID,
		Agent:           resolvedAgent,
		SessionID:       q.SessionID,
		ParentSessionID: rootParentSID,
		Models:          modelNames,
		FirstAt:         events[0].OccurredAt.UTC(),
		LastAt:          events[len(events)-1].OccurredAt.UTC(),
		DurationSec:     durSec,
		TurnCount:       totalTurns,
		SubagentCount:   int64(len(subList)),
	}

	keys := make([]int64, 0, len(buckets))
	for k := range buckets {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool { return keys[i] < keys[j] })

	series := make([]apitypes.SessionUsagePoint, 0, len(keys))
	for _, k := range keys {
		b := buckets[k]
		bm := finalizeSummaryFromCostMap(lookup, apitypes.UsageQuery{}, b.byCost).UsageMetrics
		b.timing.ApplyTo(&bm)
		series = append(series, apitypes.SessionUsagePoint{
			Bucket:       b.label,
			At:           b.at,
			UsageMetrics: bm,
		})
	}
	resp.Series = series
	// 上下文轨迹仅统计当前查询会话自身的调用，避免主会话与并行子代理各自独立的上下文窗口交错产生锯齿跳变。
	targetSID := strings.TrimSpace(q.SessionID)
	traceEvents := events
	if targetSID != "" {
		ownEvents := make([]apitypes.UsageEvent, 0, len(events))
		for _, e := range events {
			if strings.TrimSpace(e.SessionID) == targetSID {
				ownEvents = append(ownEvents, e)
			}
		}
		traceEvents = ownEvents
	}
	resp.ContextTrace, resp.CacheAnomalyCount = BuildSessionContextTrace(traceEvents)
	return resp
}

func normalizeHistorySort(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "real_usage", "usage", "tokens":
		return "real_usage"
	case "cost", "estimated_cost_usd":
		return "cost"
	case "duration", "duration_sec":
		return "duration"
	case "tps", "speed", "avg_tps":
		return "tps"
	default:
		return "last_at"
	}
}

func fallbackSessionTitle(title, cwd, sessionID string) string {
	if t := strings.TrimSpace(title); t != "" {
		return t
	}
	if c := strings.TrimSpace(cwd); c != "" {
		norm := strings.ReplaceAll(c, "\\", "/")
		parts := strings.Split(strings.Trim(norm, "/"), "/")
		if len(parts) > 0 && parts[len(parts)-1] != "" {
			return parts[len(parts)-1]
		}
	}
	return shortSessionLabel(sessionID)
}

func isUnknownUsageModel(m string) bool {
	m = strings.TrimSpace(m)
	return m == "" || strings.EqualFold(m, "unknown")
}
