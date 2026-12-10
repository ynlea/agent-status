package store

import (
	"fmt"
	"strings"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	timedRowsFilter          = "(ttft_ms > 0 OR duration_ms > 0 OR streaming_ms > 0)"
	timedRowsFilterPrefixed  = "(e.ttft_ms > 0 OR e.duration_ms > 0 OR e.streaming_ms > 0)"
	maxExactTimingScanRows   = 2000
	boundedTimingSampleLimit = 400
)

// enrichSummaryTiming 借助局部稀疏索引补齐精准的首字分位数（P50/P90）、加权平均速度与稳健峰值速度。
// 当窗口内含计时行数超过阈值且已由小时物化表算出精确全量均值时，仅用近期有界样本估算分位数与峰值，避免全表扫描。
func (s *SQLiteStore) enrichSummaryTiming(q apitypes.UsageQuery, m *apitypes.UsageMetrics, knownTimedSamples int64, hasExactAverages bool) {
	if m == nil {
		return
	}
	var where []string
	var args []interface{}
	where = append(where, timedRowsFilter)
	if !q.From.IsZero() {
		where, args = appendTimeBoundLower(where, args, "occurred_at", q.From)
	}
	if !q.To.IsZero() {
		where, args = appendTimeBoundUpper(where, args, "occurred_at", q.To)
	}
	where, args = appendCommonUsageFilters(where, args, q)

	boundedQuantilesOnly := hasExactAverages && knownTimedSamples > maxExactTimingScanRows
	sqlStr := `
SELECT output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE ` + strings.Join(where, " AND ")
	if boundedQuantilesOnly {
		sqlStr += fmt.Sprintf(" ORDER BY occurred_at DESC LIMIT %d", boundedTimingSampleLimit)
	}
	rows, err := s.rdb().Query(sqlStr, args...)
	if err != nil {
		return
	}
	defer rows.Close()
	agg := &TimingAggregator{}
	for rows.Next() {
		var outn, reason, dur, ttft, stream int64
		if rows.Scan(&outn, &reason, &dur, &ttft, &stream) == nil {
			agg.Add(outn, reason, dur, ttft, stream)
		}
	}
	if boundedQuantilesOnly {
		agg.ApplyQuantilesAndPeakOnly(m)
		return
	}
	agg.ApplyTo(m)
}

// enrichEventsSummaryTiming 为调用记录列表首页筛选汇总补齐首字与速度指标，并在超大表场景严格限制扫描行数。
func (s *SQLiteStore) enrichEventsSummaryTiming(baseWhere []string, baseArgs []interface{}, joinClause string, hasSearch bool, m *apitypes.UsageMetrics, knownTimedSamples int64, hasExactAverages bool) {
	if m == nil {
		return
	}
	where := make([]string, 0, len(baseWhere)+1)
	where = append(where, timedRowsFilterPrefixed)
	where = append(where, baseWhere...)
	fromSQL := "FROM usage_events e"
	if hasSearch {
		fromSQL += joinClause
	}
	boundedQuantilesOnly := hasExactAverages && knownTimedSamples > maxExactTimingScanRows
	sqlStr := `
SELECT e.output_tokens, e.reasoning_tokens, e.duration_ms, e.ttft_ms, e.streaming_ms
` + fromSQL + ` WHERE ` + strings.Join(where, " AND ")
	if boundedQuantilesOnly {
		sqlStr += fmt.Sprintf(" ORDER BY e.occurred_at DESC LIMIT %d", boundedTimingSampleLimit)
	} else if !hasExactAverages && m.EventCount > maxExactTimingScanRows {
		sqlStr += fmt.Sprintf(" ORDER BY e.occurred_at DESC LIMIT %d", maxExactTimingScanRows)
	}
	rows, err := s.rdb().Query(sqlStr, baseArgs...)
	if err != nil {
		return
	}
	defer rows.Close()
	agg := &TimingAggregator{}
	for rows.Next() {
		var outn, reason, dur, ttft, stream int64
		if rows.Scan(&outn, &reason, &dur, &ttft, &stream) == nil {
			agg.Add(outn, reason, dur, ttft, stream)
		}
	}
	if boundedQuantilesOnly {
		agg.ApplyQuantilesAndPeakOnly(m)
		return
	}
	agg.ApplyTo(m)
}

// enrichBreakdownTiming 为分组排行（model / agent / machine / project / session / day / hour）补齐精确首字与速度指标。
func (s *SQLiteStore) enrichBreakdownTiming(q apitypes.UsageQuery, groupBy string, resp *apitypes.UsageBreakdownResponse, knownTimedSamples int64, hasExactAverages bool) {
	if resp == nil || len(resp.Groups) == 0 {
		return
	}
	idxByKey := make(map[string]int, len(resp.Groups))
	for i, g := range resp.Groups {
		idxByKey[g.Key] = i
	}
	var where []string
	var args []interface{}
	where = append(where, timedRowsFilter)
	if !q.From.IsZero() {
		where, args = appendTimeBoundLower(where, args, "occurred_at", q.From)
	}
	if !q.To.IsZero() {
		where, args = appendTimeBoundUpper(where, args, "occurred_at", q.To)
	}
	where, args = appendCommonUsageFilters(where, args, q)
	boundedQuantilesOnly := hasExactAverages && knownTimedSamples > maxExactTimingScanRows
	whereClause := " WHERE " + strings.Join(where, " AND ")
	if boundedQuantilesOnly {
		whereClause += fmt.Sprintf(" ORDER BY occurred_at DESC LIMIT %d", boundedTimingSampleLimit)
	}

	aggs := map[string]*TimingAggregator{}
	addSample := func(gkey string, outn, reason, dur, ttft, stream int64) {
		if _, ok := idxByKey[gkey]; !ok {
			return
		}
		ta := aggs[gkey]
		if ta == nil {
			ta = &TimingAggregator{}
			aggs[gkey] = ta
		}
		ta.Add(outn, reason, dur, ttft, stream)
	}

	switch groupBy {
	case "project":
		machineNames, projMeta, liveMeta := s.loadProjectAndSessionMetaMaps()
		rows, err := s.rdb().Query(`
SELECT machine_id, agent, COALESCE(session_id,''), output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events`+whereClause, args...)
		if err != nil {
			return
		}
		defer rows.Close()
		for rows.Next() {
			var mid, agent, sid string
			var outn, reason, dur, ttft, stream int64
			if rows.Scan(&mid, &agent, &sid, &outn, &reason, &dur, &ttft, &stream) != nil {
				continue
			}
			rk := rollupTargetKey{mid, agent, sid}
			sp := projMeta[rk]
			ls := liveMeta[rk]
			mname := machineNames[mid]
			if mname == "" {
				if sp.machineName != "" {
					mname = sp.machineName
				} else if ls.machineName != "" {
					mname = ls.machineName
				} else if mid != "" {
					mname = mid
				} else {
					mname = "unknown"
				}
			}
			cwd := sp.cwd
			if cwd == "" {
				cwd = ls.cwd
			}
			if cwd == "" {
				cwd = "未知项目"
			}
			addSample(mname+"\x1f"+cwd, outn, reason, dur, ttft, stream)
		}
	case "session":
		rootKeyToGroup := make(map[string]string, len(resp.Groups))
		for _, g := range resp.Groups {
			if g.SessionMeta != nil {
				rk := g.SessionMeta.MachineID + "\x00" + g.SessionMeta.Agent + "\x00" + g.SessionMeta.SessionID
				rootKeyToGroup[rk] = g.Key
			}
		}
		_, _, liveMeta := s.loadProjectAndSessionMetaMaps()
		rows, err := s.rdb().Query(`
SELECT machine_id, agent, COALESCE(session_id,''), COALESCE(parent_session_id,''),
       output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events`+whereClause, args...)
		if err != nil {
			return
		}
		defer rows.Close()
		for rows.Next() {
			var mid, agent, sid, pid string
			var outn, reason, dur, ttft, stream int64
			if rows.Scan(&mid, &agent, &sid, &pid, &outn, &reason, &dur, &ttft, &stream) != nil {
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
			if rootSID == "" {
				rootSID = "unknown"
			}
			if gkey, ok := rootKeyToGroup[mid+"\x00"+agent+"\x00"+rootSID]; ok {
				addSample(gkey, outn, reason, dur, ttft, stream)
			}
		}
	case "machine":
		machineNames := s.loadMachineNameMap()
		rows, err := s.rdb().Query(`
SELECT machine_id, output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events`+whereClause, args...)
		if err != nil {
			return
		}
		defer rows.Close()
		for rows.Next() {
			var mid string
			var outn, reason, dur, ttft, stream int64
			if rows.Scan(&mid, &outn, &reason, &dur, &ttft, &stream) != nil {
				continue
			}
			gkey := machineNames[mid]
			if gkey == "" {
				gkey = mid
			}
			if gkey == "" {
				gkey = "unknown"
			}
			addSample(gkey, outn, reason, dur, ttft, stream)
		}
	default:
		tzOffset := clampTZOffsetMin(q.TZOffsetMin)
		dayExpr := "substr(occurred_at, 1, 10)"
		hourExpr := "substr(occurred_at, 1, 13)"
		if tzOffset != 0 {
			mod := fmt.Sprintf("%+d minutes", tzOffset)
			dayExpr = "strftime('%Y-%m-%d', substr(occurred_at, 1, 19), '" + mod + "')"
			hourExpr = "strftime('%Y-%m-%dT%H', substr(occurred_at, 1, 19), '" + mod + "')"
		}
		var machineNames map[string]string
		if groupBy == "day_machine" || groupBy == "hour_machine" {
			machineNames = s.loadMachineNameMap()
		}
		var groupExpr string
		switch groupBy {
		case "agent":
			groupExpr = "agent"
		case "day":
			groupExpr = dayExpr
		case "hour":
			groupExpr = hourExpr
		case "day_agent":
			groupExpr = dayExpr + " || '|' || agent"
		case "hour_agent":
			groupExpr = hourExpr + " || '|' || agent"
		case "day_model":
			groupExpr = dayExpr + " || '|' || model"
		case "hour_model":
			groupExpr = hourExpr + " || '|' || model"
		case "day_machine":
			groupExpr = dayExpr + " || '|' || machine_id"
		case "hour_machine":
			groupExpr = hourExpr + " || '|' || machine_id"
		default:
			groupExpr = "model"
		}
		rows, err := s.rdb().Query(`
SELECT `+groupExpr+` AS gkey, output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events`+whereClause, args...)
		if err != nil {
			return
		}
		defer rows.Close()
		for rows.Next() {
			var gkey string
			var outn, reason, dur, ttft, stream int64
			if rows.Scan(&gkey, &outn, &reason, &dur, &ttft, &stream) != nil {
				continue
			}
			if groupBy == "day_machine" || groupBy == "hour_machine" {
				if parts := strings.SplitN(gkey, "|", 2); len(parts) == 2 {
					mname := strings.TrimSpace(machineNames[parts[1]])
					if mname == "" {
						mname = nonEmptyGroupPart(parts[1])
					}
					gkey = parts[0] + "|" + mname
				}
			} else if groupBy == "day_agent" || groupBy == "hour_agent" || groupBy == "day_model" || groupBy == "hour_model" {
				if parts := strings.SplitN(gkey, "|", 2); len(parts) == 2 {
					gkey = parts[0] + "|" + nonEmptyGroupPart(parts[1])
				}
			}
			if gkey == "" {
				gkey = "unknown"
			}
			addSample(gkey, outn, reason, dur, ttft, stream)
		}
	}

	for gkey, ta := range aggs {
		if idx, ok := idxByKey[gkey]; ok {
			if boundedQuantilesOnly {
				ta.ApplyQuantilesAndPeakOnly(&resp.Groups[idx].UsageMetrics)
			} else {
				ta.ApplyTo(&resp.Groups[idx].UsageMetrics)
			}
		}
	}
}
