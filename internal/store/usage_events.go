package store

import (
	"encoding/base64"
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultUsageEventsLimit = 50
	maxUsageEventsLimit     = 200
)

// ErrInvalidUsageCursor marks a malformed cursor passed to ListUsageEvents.
var ErrInvalidUsageCursor = errors.New("invalid usage events cursor")

type usageEventCursor struct {
	OccurredAtRaw string
	DedupeKey     string
}

// encodeUsageEventCursor 将最后一行原始时间戳与去重键编码为不透明游标，确保与 SQLite 文本排序严格一致。
func encodeUsageEventCursor(occurredAtRaw, dedupeKey string) string {
	return base64.RawURLEncoding.EncodeToString([]byte(occurredAtRaw + "\n" + dedupeKey))
}

func decodeUsageEventCursor(raw string) (*usageEventCursor, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil
	}
	decoded, err := base64.RawURLEncoding.DecodeString(trimmed)
	if err != nil {
		return nil, ErrInvalidUsageCursor
	}
	atRaw, key, ok := strings.Cut(string(decoded), "\n")
	if !ok || strings.TrimSpace(atRaw) == "" || strings.TrimSpace(key) == "" {
		return nil, ErrInvalidUsageCursor
	}
	if _, err := time.Parse(time.RFC3339Nano, atRaw); err != nil {
		if _, err2 := time.Parse(time.RFC3339, atRaw); err2 != nil {
			return nil, ErrInvalidUsageCursor
		}
	}
	return &usageEventCursor{OccurredAtRaw: atRaw, DedupeKey: key}, nil
}

func normalizeUsageEventsLimit(limit int) int {
	if limit <= 0 {
		return defaultUsageEventsLimit
	}
	if limit > maxUsageEventsLimit {
		return maxUsageEventsLimit
	}
	return limit
}

// buildUsageEventItem 计算单次调用的真实用量、缓存命中率、缓存节省、阶梯费用与速度指标，保证口径与聚合统计完全一致。
func buildUsageEventItem(
	lookup PriceLookup,
	dedupeKey, machineID, machineName, agent, model, responseModel, sessionID, parentSessionID, sessionTitle, cwd string,
	occurredAt time.Time,
	in, out, reason, cw, cw1h, ch int64,
	reportedCost float64,
	promptTier int,
	durationMs, ttftMs, streamingMs int64,
	isTurnStart bool,
) apitypes.UsageEventItem {
	m := metricsFromParts(in, out, reason, cw, ch, 1)
	if promptTier <= 0 {
		promptTier = PromptContextTier(in, ch, cw)
	}
	hasRep := reportedCost > 0
	cost, priced := EstimateBucketCostUSD(lookup, model, promptTier, cw1h, hasRep, reportedCost, m)
	var costPtr *float64
	costSource := "unpriced"
	if priced {
		v := cost
		costPtr = &v
		if hasRep {
			costSource = "reported"
		} else {
			costSource = "estimated"
		}
	}
	var savedPtr *float64
	if sv, sok := EstimateBucketCacheSavedUSD(lookup, model, promptTier, ch); sok && sv > 0 {
		v := sv
		savedPtr = &v
	}
	sp := ResolveCallSpeed(out, reason, durationMs, ttftMs, streamingMs)
	if machineName == "" {
		machineName = machineID
	}
	return apitypes.UsageEventItem{
		DedupeKey:          dedupeKey,
		MachineID:          machineID,
		MachineName:        machineName,
		Agent:              agent,
		Model:              model,
		ResponseModel:      strings.TrimSpace(responseModel),
		SessionID:          sessionID,
		ParentSessionID:    parentSessionID,
		SessionTitle:       fallbackEventTitle(sessionTitle, cwd),
		Cwd:                cwd,
		OccurredAt:         occurredAt,
		InputTokens:        in,
		OutputTokens:       out,
		ReasoningTokens:    reason,
		CacheWriteTokens:   cw,
		CacheWrite1hTokens: cw1h,
		CacheHitTokens:     ch,
		RealUsage:          m.RealUsage,
		ContextTokens:      in + ch + cw,
		EffectiveOutput:    sp.EffectiveOutput,
		CacheHitRate:       m.CacheHitRate,
		EstimatedCostUSD:   costPtr,
		CacheSavedUSD:      savedPtr,
		CostSource:         costSource,
		Priced:             priced,
		PromptTier:         promptTier,
		DurationMs:         sp.DurationMs,
		TTFTMs:             sp.TTFTMs,
		StreamingMs:        sp.StreamingMs,
		TPS:                sp.TPS,
		TPSMode:            sp.TPSMode,
		BufferedTail:       sp.BufferedTail,
		IsTurnStart:        isTurnStart,
	}
}

func fallbackEventTitle(title, cwd string) string {
	if s := strings.TrimSpace(title); s != "" {
		return s
	}
	if c := strings.TrimSpace(cwd); c != "" {
		norm := strings.ReplaceAll(c, "\\", "/")
		parts := strings.Split(strings.Trim(norm, "/"), "/")
		if len(parts) > 0 && parts[len(parts)-1] != "" {
			return parts[len(parts)-1]
		}
	}
	return ""
}

// ListUsageEvents 按时间倒序游标分页查询单次调用明细，首页同时返回筛选范围内的汇总指标。
func (s *SQLiteStore) ListUsageEvents(q apitypes.UsageEventsQuery) (apitypes.UsageEventsResponse, error) {
	limit := normalizeUsageEventsLimit(q.Limit)
	cur, err := decodeUsageEventCursor(q.Cursor)
	if err != nil {
		return apitypes.UsageEventsResponse{}, err
	}

	var baseWhere []string
	var baseArgs []interface{}
	if !q.From.IsZero() {
		baseWhere, baseArgs = appendTimeBoundLower(baseWhere, baseArgs, "e.occurred_at", q.From)
	}
	if !q.To.IsZero() {
		baseWhere, baseArgs = appendTimeBoundUpper(baseWhere, baseArgs, "e.occurred_at", q.To)
	}
	if mid := strings.TrimSpace(q.MachineID); mid != "" {
		baseWhere = append(baseWhere, "e.machine_id = ?")
		baseArgs = append(baseArgs, mid)
	}
	if ag := strings.ToLower(strings.TrimSpace(q.Agent)); ag != "" {
		baseWhere = append(baseWhere, "e.agent = ?")
		baseArgs = append(baseArgs, ag)
	}
	if model := strings.TrimSpace(q.Model); model != "" {
		baseWhere = append(baseWhere, "e.model = ?")
		baseArgs = append(baseArgs, model)
	}
	if sid := strings.TrimSpace(q.SessionID); sid != "" {
		baseWhere = append(baseWhere, "(e.session_id = ? OR e.parent_session_id = ?)")
		baseArgs = append(baseArgs, sid, sid)
	}

	kw := strings.ToLower(strings.TrimSpace(q.Query))
	hasSearch := kw != ""
	if hasSearch {
		like := "%" + kw + "%"
		baseWhere = append(baseWhere, `(
  LOWER(e.model) LIKE ?
  OR LOWER(COALESCE(e.response_model,'')) LIKE ?
  OR LOWER(e.agent) LIKE ?
  OR LOWER(COALESCE(e.session_id,'')) LIKE ?
  OR LOWER(e.dedupe_key) LIKE ?
  OR LOWER(COALESCE(m.machine_name,'')) LIKE ?
  OR LOWER(COALESCE(sp.display_name,'')) LIKE ?
  OR LOWER(COALESCE(sp.cwd,'')) LIKE ?
  OR LOWER(COALESCE(ss.display_name,'')) LIKE ?
  OR LOWER(COALESCE(ss.cwd,'')) LIKE ?
)`)
		baseArgs = append(baseArgs, like, like, like, like, like, like, like, like, like, like)
	}

	joinClause := `
LEFT JOIN machines m ON m.machine_id = e.machine_id
LEFT JOIN session_projects sp ON sp.machine_id = e.machine_id AND sp.agent = e.agent AND sp.session_id = COALESCE(e.session_id,'')
LEFT JOIN sessions ss ON ss.machine_id = e.machine_id AND ss.agent = e.agent AND ss.session_id = COALESCE(e.session_id,'')`

	rdb := s.rdb()

	var totalPtr *int
	var summaryPtr *apitypes.UsageMetrics
	if cur == nil {
		var buckets map[usageCostKey]usageCostBucket
		var rollupTiming hourlyTimingSums
		var hasExactRollupTiming bool
		if !hasSearch && strings.TrimSpace(q.SessionID) == "" {
			// 无关键词和会话筛选时直接复用按小时物化汇总表，9 万+ 行全量首页压到毫秒级。
			buckets, rollupTiming, hasExactRollupTiming = s.aggregateCostBucketsFastWithTiming(apitypes.UsageQuery{
				From:      q.From,
				To:        q.To,
				MachineID: strings.TrimSpace(q.MachineID),
				Agent:     strings.ToLower(strings.TrimSpace(q.Agent)),
				Model:     strings.TrimSpace(q.Model),
			})
		} else {
			whereClause := ""
			if len(baseWhere) > 0 {
				whereClause = " WHERE " + strings.Join(baseWhere, " AND ")
			}
			fromSQL := "FROM usage_events e"
			if hasSearch {
				fromSQL += joinClause
			}
			sumSQL := `
SELECT e.model, e.prompt_tier,
       CASE WHEN e.reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(e.reported_cost_usd),0), COALESCE(SUM(e.cache_write_1h_tokens),0),
       COALESCE(SUM(e.input_tokens),0), COALESCE(SUM(e.output_tokens),0), COALESCE(SUM(e.reasoning_tokens),0),
       COALESCE(SUM(e.cache_write_tokens),0), COALESCE(SUM(e.cache_hit_tokens),0), COALESCE(COUNT(*),0)
` + fromSQL + whereClause + `
GROUP BY e.model, e.prompt_tier, has_rep`
			buckets = map[usageCostKey]usageCostBucket{}
			if srows, serr := rdb.Query(sumSQL, baseArgs...); serr == nil {
				for srows.Next() {
					var model string
					var tier, hasRep int
					var repCost float64
					var cw1h, in, outn, reason, cw, ch, n int64
					if srows.Scan(&model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n) != nil {
						continue
					}
					addRowToCostMap(buckets, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
				}
				_ = srows.Close()
			}
		}
		metrics, any := finalizeMetricsFromCostMap(s.LookupModelPrice, buckets)
		if !any {
			metrics = metricsFromParts(0, 0, 0, 0, 0, 0)
			zero := 0.0
			metrics.EstimatedCostUSD = &zero
			metrics.Priced = true
		} else {
			if hasExactRollupTiming {
				rollupTiming.applyAveragesTo(&metrics)
			}
			s.enrichEventsSummaryTiming(baseWhere, baseArgs, joinClause, hasSearch, &metrics, rollupTiming.totalTimedSamples(), hasExactRollupTiming)
		}
		total := int(metrics.EventCount)
		totalPtr = &total
		summaryPtr = &metrics
	}

	pageWhere := append([]string{}, baseWhere...)
	pageArgs := append([]interface{}{}, baseArgs...)
	if cur != nil {
		pageWhere = append(pageWhere, "(e.occurred_at < ? OR (e.occurred_at = ? AND e.dedupe_key < ?))")
		pageArgs = append(pageArgs, cur.OccurredAtRaw, cur.OccurredAtRaw, cur.DedupeKey)
	}
	pageWhereClause := ""
	if len(pageWhere) > 0 {
		pageWhereClause = " WHERE " + strings.Join(pageWhere, " AND ")
	}
	pageArgs = append(pageArgs, limit+1)

	var listSQL string
	if hasSearch {
		listSQL = `
SELECT e.dedupe_key, e.machine_id,
       COALESCE(NULLIF(m.machine_name,''), NULLIF(sp.machine_name,''), NULLIF(ss.machine_name,''), e.machine_id),
       e.agent, e.model, COALESCE(e.response_model,''), COALESCE(e.session_id,''), COALESCE(e.parent_session_id,''),
       COALESCE(NULLIF(sp.display_name,''), NULLIF(ss.display_name,''), ''),
       COALESCE(NULLIF(sp.cwd,''), NULLIF(ss.cwd,''), ''),
       e.occurred_at, e.input_tokens, e.output_tokens, e.reasoning_tokens,
       e.cache_write_tokens, e.cache_write_1h_tokens, e.cache_hit_tokens,
       e.reported_cost_usd, e.prompt_tier, e.duration_ms, e.ttft_ms, e.streaming_ms, e.is_turn_start
FROM usage_events e` + joinClause + pageWhereClause + `
ORDER BY e.occurred_at DESC, e.dedupe_key DESC
LIMIT ?`
	} else {
		// 非关键字路径先在单表完成索引定位与 LIMIT 截断，再对最多 limit+1 行补全设备与会话元信息。
		listSQL = `
SELECT e.dedupe_key, e.machine_id,
       COALESCE(NULLIF(m.machine_name,''), NULLIF(sp.machine_name,''), NULLIF(ss.machine_name,''), e.machine_id),
       e.agent, e.model, COALESCE(e.response_model,''), COALESCE(e.session_id,''), COALESCE(e.parent_session_id,''),
       COALESCE(NULLIF(sp.display_name,''), NULLIF(ss.display_name,''), ''),
       COALESCE(NULLIF(sp.cwd,''), NULLIF(ss.cwd,''), ''),
       e.occurred_at, e.input_tokens, e.output_tokens, e.reasoning_tokens,
       e.cache_write_tokens, e.cache_write_1h_tokens, e.cache_hit_tokens,
       e.reported_cost_usd, e.prompt_tier, e.duration_ms, e.ttft_ms, e.streaming_ms, e.is_turn_start
FROM (
  SELECT dedupe_key, machine_id, agent, model, response_model, session_id, parent_session_id,
         occurred_at, input_tokens, output_tokens, reasoning_tokens,
         cache_write_tokens, cache_write_1h_tokens, cache_hit_tokens,
         reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start
  FROM usage_events e` + pageWhereClause + `
  ORDER BY e.occurred_at DESC, e.dedupe_key DESC
  LIMIT ?
) e` + joinClause + `
ORDER BY e.occurred_at DESC, e.dedupe_key DESC`
	}

	rows, err := rdb.Query(listSQL, pageArgs...)
	if err != nil {
		return apitypes.UsageEventsResponse{
			Items:   []apitypes.UsageEventItem{},
			Limit:   limit,
			Total:   totalPtr,
			Summary: summaryPtr,
		}, nil
	}
	defer rows.Close()

	type scannedEvent struct {
		item          apitypes.UsageEventItem
		occurredAtRaw string
	}
	collected := make([]scannedEvent, 0, limit+1)
	for rows.Next() {
		var dedupeKey, machineID, machineName, agent, model, responseModel, sessionID, parentSID, title, cwd, atRaw string
		var in, outn, reason, cw, cw1h, ch, durMs, ttftMs, streamMs int64
		var repCost float64
		var promptTier, isTurn int
		if err := rows.Scan(
			&dedupeKey, &machineID, &machineName, &agent, &model, &responseModel,
			&sessionID, &parentSID, &title, &cwd, &atRaw,
			&in, &outn, &reason, &cw, &cw1h, &ch,
			&repCost, &promptTier, &durMs, &ttftMs, &streamMs, &isTurn,
		); err != nil {
			continue
		}
		at, perr := time.Parse(time.RFC3339Nano, atRaw)
		if perr != nil {
			at, _ = time.Parse(time.RFC3339, atRaw)
		}
		it := buildUsageEventItem(
			s.LookupModelPrice,
			dedupeKey, machineID, machineName, agent, model, responseModel, sessionID, parentSID, title, cwd,
			at.UTC(), in, outn, reason, cw, cw1h, ch, repCost, promptTier, durMs, ttftMs, streamMs, isTurn == 1,
		)
		collected = append(collected, scannedEvent{item: it, occurredAtRaw: atRaw})
	}

	hasMore := len(collected) > limit
	if hasMore {
		collected = collected[:limit]
	}
	items := make([]apitypes.UsageEventItem, len(collected))
	for i := range collected {
		items[i] = collected[i].item
	}
	nextCursor := ""
	if hasMore && len(collected) > 0 {
		last := collected[len(collected)-1]
		nextCursor = encodeUsageEventCursor(last.occurredAtRaw, last.item.DedupeKey)
	}
	return apitypes.UsageEventsResponse{
		Items:      items,
		Limit:      limit,
		HasMore:    hasMore,
		NextCursor: nextCursor,
		Total:      totalPtr,
		Summary:    summaryPtr,
	}, nil
}

// ListUsageEvents returns cursor-paginated per-call usage records from memory.
func (m *Memory) ListUsageEvents(q apitypes.UsageEventsQuery) (apitypes.UsageEventsResponse, error) {
	limit := normalizeUsageEventsLimit(q.Limit)
	cur, err := decodeUsageEventCursor(q.Cursor)
	if err != nil {
		return apitypes.UsageEventsResponse{}, err
	}

	m.mu.RLock()
	defer m.mu.RUnlock()

	midFilter := strings.TrimSpace(q.MachineID)
	agentFilter := strings.ToLower(strings.TrimSpace(q.Agent))
	modelFilter := strings.TrimSpace(q.Model)
	sidFilter := strings.TrimSpace(q.SessionID)
	kw := strings.ToLower(strings.TrimSpace(q.Query))

	type candidate struct {
		ev            apitypes.UsageEvent
		occurredAtRaw string
		machineName   string
		title         string
		cwd           string
	}

	matched := make([]candidate, 0, len(m.usage))
	buckets := map[usageCostKey]usageCostBucket{}
	timingAgg := &TimingAggregator{}

	for _, e := range m.usage {
		if !q.From.IsZero() && e.OccurredAt.Before(q.From) {
			continue
		}
		if !q.To.IsZero() && e.OccurredAt.After(q.To) {
			continue
		}
		if midFilter != "" && e.MachineID != midFilter {
			continue
		}
		if agentFilter != "" && !strings.EqualFold(e.Agent, agentFilter) {
			continue
		}
		if modelFilter != "" && e.Model != modelFilter {
			continue
		}
		if sidFilter != "" && e.SessionID != sidFilter && e.ParentSessionID != sidFilter {
			continue
		}

		machineName := e.MachineID
		if mac, ok := m.machines[e.MachineID]; ok && strings.TrimSpace(mac.MachineName) != "" {
			machineName = mac.MachineName
		}
		title := e.SessionTitle
		cwd := e.Cwd
		if e.SessionID != "" {
			sk := sessionKey{e.MachineID, e.Agent, e.SessionID}
			if p, ok := m.sessionProjects[sk]; ok {
				if machineName == e.MachineID && strings.TrimSpace(p.MachineName) != "" {
					machineName = p.MachineName
				}
				if title == "" {
					title = p.DisplayName
				}
				if cwd == "" {
					cwd = p.Cwd
				}
			}
			if ss, ok := m.sessions[sk]; ok {
				if machineName == e.MachineID && strings.TrimSpace(ss.MachineName) != "" {
					machineName = ss.MachineName
				}
				if title == "" {
					title = ss.DisplayName
				}
				if cwd == "" {
					cwd = ss.Cwd
				}
			}
		}

		if kw != "" {
			hay := strings.ToLower(
				e.Model + " " + e.ResponseModel + " " + e.Agent + " " + e.SessionID + " " + e.DedupeKey + " " +
					machineName + " " + title + " " + cwd,
			)
			if !strings.Contains(hay, kw) {
				continue
			}
		}

		if cur == nil {
			addEventToCostMap(buckets, e)
			timingAgg.AddEvent(e)
		}
		matched = append(matched, candidate{
			ev:            e,
			occurredAtRaw: formatSQLiteTime(e.OccurredAt),
			machineName:   machineName,
			title:         title,
			cwd:           cwd,
		})
	}

	sort.Slice(matched, func(i, j int) bool {
		if matched[i].occurredAtRaw != matched[j].occurredAtRaw {
			return matched[i].occurredAtRaw > matched[j].occurredAtRaw
		}
		return matched[i].ev.DedupeKey > matched[j].ev.DedupeKey
	})

	var totalPtr *int
	var summaryPtr *apitypes.UsageMetrics
	if cur == nil {
		metrics, any := finalizeMetricsFromCostMap(m.LookupModelPrice, buckets)
		if !any {
			metrics = metricsFromParts(0, 0, 0, 0, 0, 0)
			zero := 0.0
			metrics.EstimatedCostUSD = &zero
			metrics.Priced = true
		} else {
			timingAgg.ApplyTo(&metrics)
		}
		total := int(metrics.EventCount)
		totalPtr = &total
		summaryPtr = &metrics
	}

	filtered := matched
	if cur != nil {
		filtered = matched[:0]
		for _, c := range matched {
			if c.occurredAtRaw < cur.OccurredAtRaw || (c.occurredAtRaw == cur.OccurredAtRaw && c.ev.DedupeKey < cur.DedupeKey) {
				filtered = append(filtered, c)
			}
		}
	}

	hasMore := len(filtered) > limit
	if hasMore {
		filtered = filtered[:limit]
	}

	items := make([]apitypes.UsageEventItem, len(filtered))
	for i, c := range filtered {
		repCost := 0.0
		if c.ev.ReportedCostUSD != nil && *c.ev.ReportedCostUSD > 0 {
			repCost = *c.ev.ReportedCostUSD
		}
		tier := PromptContextTier(c.ev.InputTokens, c.ev.CacheHitTokens, c.ev.CacheWriteTokens)
		items[i] = buildUsageEventItem(
			m.LookupModelPrice,
			c.ev.DedupeKey, c.ev.MachineID, c.machineName, c.ev.Agent, c.ev.Model, c.ev.ResponseModel,
			c.ev.SessionID, c.ev.ParentSessionID, c.title, c.cwd,
			c.ev.OccurredAt.UTC(),
			c.ev.InputTokens, c.ev.OutputTokens, c.ev.ReasoningTokens,
			c.ev.CacheWriteTokens, c.ev.CacheWrite1hTokens, c.ev.CacheHitTokens,
			repCost, tier, c.ev.DurationMs, c.ev.TTFTMs, c.ev.StreamingMs, c.ev.IsTurnStart,
		)
	}

	nextCursor := ""
	if hasMore && len(filtered) > 0 {
		last := filtered[len(filtered)-1]
		nextCursor = encodeUsageEventCursor(last.occurredAtRaw, last.ev.DedupeKey)
	}
	return apitypes.UsageEventsResponse{
		Items:      items,
		Limit:      limit,
		HasMore:    hasMore,
		NextCursor: nextCursor,
		Total:      totalPtr,
		Summary:    summaryPtr,
	}, nil
}
