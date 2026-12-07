package store

import (
	"database/sql"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// initHourlyRollupSchema 创建按小时预聚合表与索引，加速总览、热力图与趋势/维度统计。
func (s *SQLiteStore) initHourlyRollupSchema() error {
	_, err := s.db.Exec(`
CREATE INDEX IF NOT EXISTS idx_usage_occurred_at ON usage_events(occurred_at);
CREATE TABLE IF NOT EXISTS usage_hourly_rollups (
  hour_utc              TEXT NOT NULL,
  machine_id            TEXT NOT NULL,
  agent                 TEXT NOT NULL,
  model                 TEXT NOT NULL,
  prompt_tier           INTEGER NOT NULL DEFAULT 0,
  has_rep               INTEGER NOT NULL DEFAULT 0,
  reported_cost_usd     REAL NOT NULL DEFAULT 0,
  cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
  input_tokens          INTEGER NOT NULL DEFAULT 0,
  output_tokens         INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens      INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens    INTEGER NOT NULL DEFAULT 0,
  cache_hit_tokens      INTEGER NOT NULL DEFAULT 0,
  event_count           INTEGER NOT NULL DEFAULT 0,
  ttft_sum_ms           INTEGER NOT NULL DEFAULT 0,
  ttft_count            INTEGER NOT NULL DEFAULT 0,
  stream_out_tokens     INTEGER NOT NULL DEFAULT 0,
  stream_ms             INTEGER NOT NULL DEFAULT 0,
  stream_count          INTEGER NOT NULL DEFAULT 0,
  whole_out_tokens      INTEGER NOT NULL DEFAULT 0,
  whole_ms              INTEGER NOT NULL DEFAULT 0,
  whole_count           INTEGER NOT NULL DEFAULT 0,
  duration_ms_sum       INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (hour_utc, machine_id, agent, model, prompt_tier, has_rep)
);
CREATE INDEX IF NOT EXISTS idx_hourly_hour         ON usage_hourly_rollups(hour_utc);
CREATE INDEX IF NOT EXISTS idx_hourly_machine_hour ON usage_hourly_rollups(machine_id, hour_utc);
CREATE INDEX IF NOT EXISTS idx_hourly_agent_hour   ON usage_hourly_rollups(agent, hour_utc);
`)
	if err != nil {
		return err
	}
	// 老库平滑升级：补齐小时物化表的计时累加列并标记触发一次性重建。
	if _, aerr := s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN ttft_sum_ms INTEGER NOT NULL DEFAULT 0`); aerr == nil {
		s.hourlyRollupsNeedRebuild = true
	}
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN ttft_count INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN stream_out_tokens INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN stream_ms INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN stream_count INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN whole_out_tokens INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN whole_ms INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN whole_count INTEGER NOT NULL DEFAULT 0`)
	_, _ = s.db.Exec(`ALTER TABLE usage_hourly_rollups ADD COLUMN duration_ms_sum INTEGER NOT NULL DEFAULT 0`)
	return nil
}

// ensureHourlyRollupsPopulated 在老库升级或空汇总表时执行一次单遍 SQL 全量物化。
func (s *SQLiteStore) ensureHourlyRollupsPopulated() {
	var evCnt, hCnt int64
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM usage_events LIMIT 1`).Scan(&evCnt); err != nil || evCnt == 0 {
		return
	}
	if !s.hourlyRollupsNeedRebuild {
		if err := s.db.QueryRow(`SELECT COUNT(*) FROM usage_hourly_rollups LIMIT 1`).Scan(&hCnt); err == nil && hCnt > 0 {
			return
		}
	}
	if err := s.RebuildHourlyRollups(); err == nil {
		s.hourlyRollupsNeedRebuild = false
	}
}

const hourlyInsertPrefix = `
INSERT INTO usage_hourly_rollups(
  hour_utc, machine_id, agent, model, prompt_tier, has_rep,
  reported_cost_usd, cache_write_1h_tokens, input_tokens, output_tokens,
  reasoning_tokens, cache_write_tokens, cache_hit_tokens, event_count,
  ttft_sum_ms, ttft_count, stream_out_tokens, stream_ms, stream_count,
  whole_out_tokens, whole_ms, whole_count, duration_ms_sum
)`

// RebuildHourlyRollups 单条 SQL 扫描 usage_events 重建全量按小时物化汇总表。
func (s *SQLiteStore) RebuildHourlyRollups() error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(`DELETE FROM usage_hourly_rollups`); err != nil {
		return err
	}
	_, err = tx.Exec(hourlyInsertPrefix + `
WITH norm AS (
  SELECT
    substr(occurred_at, 1, 13) AS hour_utc,
    machine_id, agent, model, prompt_tier,
    CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
    reported_cost_usd, cache_write_1h_tokens,
    input_tokens, output_tokens, reasoning_tokens,
    cache_write_tokens, cache_hit_tokens,
    (CASE WHEN output_tokens > 0 THEN output_tokens ELSE 0 END +
     CASE WHEN reasoning_tokens > 0 THEN reasoning_tokens ELSE 0 END) AS eff_out,
    CASE WHEN ttft_ms > 0 AND ttft_ms <= 3600000 THEN ttft_ms ELSE 0 END AS ttft,
    CASE
      WHEN duration_ms > 0 AND duration_ms <= 3600000 THEN duration_ms
      WHEN ttft_ms > 0 AND streaming_ms > 0 AND (ttft_ms + streaming_ms) <= 3600000 THEN ttft_ms + streaming_ms
      ELSE 0
    END AS dur,
    CASE
      WHEN streaming_ms > 0 AND streaming_ms <= 3600000 THEN streaming_ms
      WHEN duration_ms > ttft_ms AND ttft_ms > 0 AND duration_ms <= 3600000 THEN duration_ms - ttft_ms
      ELSE 0
    END AS strm
  FROM usage_events
  WHERE length(occurred_at) >= 13
),
cls AS (
  SELECT *,
    CASE WHEN dur > 0 AND strm > 0 AND strm < 1500 AND strm * 100 < dur * 6 AND eff_out >= 500 THEN 1 ELSE 0 END AS is_buf
  FROM norm
)
SELECT hour_utc, machine_id, agent, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN ttft ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN strm ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN dur ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(dur),0)
FROM cls
GROUP BY hour_utc, machine_id, agent, model, prompt_tier, has_rep`)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// refreshHourlyRollupsTx 在同一写事务内增量刷新受影响的 UTC 小时桶，确保明细与预聚合表原子一致。
func (s *SQLiteStore) refreshHourlyRollupsTx(tx *sql.Tx, hours map[string]struct{}) error {
	for h := range hours {
		if len(h) != 13 {
			continue
		}
		if _, err := tx.Exec(`DELETE FROM usage_hourly_rollups WHERE hour_utc = ?`, h); err != nil {
			return err
		}
		// ASCII ':' (58) 与 ';' (59) 精确框住同一小时内的所有 RFC3339 / RFC3339Nano 时间戳，避免 '.' < 'Z' 边界漏算。
		startPrefix := h + ":"
		endPrefix := h + ";"
		if _, err := tx.Exec(hourlyInsertPrefix+`
WITH norm AS (
  SELECT
    machine_id, agent, model, prompt_tier,
    CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
    reported_cost_usd, cache_write_1h_tokens,
    input_tokens, output_tokens, reasoning_tokens,
    cache_write_tokens, cache_hit_tokens,
    (CASE WHEN output_tokens > 0 THEN output_tokens ELSE 0 END +
     CASE WHEN reasoning_tokens > 0 THEN reasoning_tokens ELSE 0 END) AS eff_out,
    CASE WHEN ttft_ms > 0 AND ttft_ms <= 3600000 THEN ttft_ms ELSE 0 END AS ttft,
    CASE
      WHEN duration_ms > 0 AND duration_ms <= 3600000 THEN duration_ms
      WHEN ttft_ms > 0 AND streaming_ms > 0 AND (ttft_ms + streaming_ms) <= 3600000 THEN ttft_ms + streaming_ms
      ELSE 0
    END AS dur,
    CASE
      WHEN streaming_ms > 0 AND streaming_ms <= 3600000 THEN streaming_ms
      WHEN duration_ms > ttft_ms AND ttft_ms > 0 AND duration_ms <= 3600000 THEN duration_ms - ttft_ms
      ELSE 0
    END AS strm
  FROM usage_events
  WHERE occurred_at >= ? AND occurred_at < ?
),
cls AS (
  SELECT *,
    CASE WHEN dur > 0 AND strm > 0 AND strm < 1500 AND strm * 100 < dur * 6 AND eff_out >= 500 THEN 1 ELSE 0 END AS is_buf
  FROM norm
)
SELECT ?, machine_id, agent, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN ttft ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN strm ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN dur ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(dur),0)
FROM cls
GROUP BY machine_id, agent, model, prompt_tier, has_rep`, startPrefix, endPrefix, h); err != nil {
			return err
		}
	}
	return nil
}

type hourlyWindowPlan struct {
	useRollup      bool
	hasFrom        bool
	hasTo          bool
	fullStartHour  string // inclusive 'YYYY-MM-DDTHH'
	fullEndHour    string // exclusive 'YYYY-MM-DDTHH'
	hasStartEdge   bool
	startEdgeFrom  string
	startEdgeLt    string
	hasEndEdge     bool
	endEdgeGte     string
	endEdgeTo      string
}

func planHourlyWindow(from, to time.Time) hourlyWindowPlan {
	p := hourlyWindowPlan{
		hasFrom: !from.IsZero(),
		hasTo:   !to.IsZero(),
	}
	if !p.hasFrom && !p.hasTo {
		p.useRollup = true
		return p
	}
	var fullStart, fullEnd time.Time
	if p.hasFrom {
		fu := from.UTC()
		fFloor := fu.Truncate(time.Hour)
		if fu.Equal(fFloor) {
			fullStart = fFloor
		} else {
			fullStart = fFloor.Add(time.Hour)
			p.hasStartEdge = true
			p.startEdgeFrom = fu.Format(time.RFC3339Nano)
			p.startEdgeLt = fullStart.Format("2006-01-02T15") + ":"
		}
		p.fullStartHour = fullStart.Format("2006-01-02T15")
	}
	if p.hasTo {
		tu := to.UTC()
		tFloor := tu.Truncate(time.Hour)
		fullEnd = tFloor
		p.fullEndHour = fullEnd.Format("2006-01-02T15")
		p.hasEndEdge = true
		p.endEdgeGte = p.fullEndHour + ":"
		p.endEdgeTo = tu.Format(time.RFC3339Nano)
	}
	if p.hasFrom && p.hasTo && !fullStart.Before(fullEnd) {
		// 查询窗口跨度不足一个完整整点小时，直接走 occurred_at 索引查明细更快且无重叠。
		return hourlyWindowPlan{useRollup: false}
	}
	p.useRollup = true
	return p
}

func appendCommonUsageFilters(where []string, args []interface{}, q apitypes.UsageQuery) ([]string, []interface{}) {
	if q.MachineID != "" {
		where = append(where, "machine_id = ?")
		args = append(args, q.MachineID)
	}
	if q.Agent != "" {
		where = append(where, "agent = ?")
		args = append(args, strings.ToLower(q.Agent))
	}
	if q.Model != "" {
		where = append(where, "model = ?")
		args = append(args, q.Model)
	}
	return where, args
}

// aggregateCostBucketsFast 使用 usage_hourly_rollups（整点区间）+ 索引边缘明细实现毫秒级精确汇总。
func (s *SQLiteStore) aggregateCostBucketsFast(q apitypes.UsageQuery) map[usageCostKey]usageCostBucket {
	plan := planHourlyWindow(q.From, q.To)
	if !plan.useRollup {
		return s.aggregateCostBucketsRaw(q)
	}

	out := map[usageCostKey]usageCostBucket{}

	// 1) 完整整点小时查物化小表 usage_hourly_rollups。
	var where []string
	var args []interface{}
	if plan.hasFrom {
		where = append(where, "hour_utc >= ?")
		args = append(args, plan.fullStartHour)
	}
	if plan.hasTo {
		where = append(where, "hour_utc < ?")
		args = append(args, plan.fullEndHour)
	}
	where, args = appendCommonUsageFilters(where, args, q)
	clause := ""
	if len(where) > 0 {
		clause = " WHERE " + strings.Join(where, " AND ")
	}
	rows, err := s.rdb().Query(`
SELECT model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(SUM(event_count),0)
FROM usage_hourly_rollups`+clause+`
GROUP BY model, prompt_tier, has_rep`, args...)
	if err != nil {
		return s.aggregateCostBucketsRaw(q)
	}
	for rows.Next() {
		var model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		if rows.Scan(&model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n) == nil {
			addRowToCostMap(out, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
		}
	}
	_ = rows.Close()

	// 2) 首尾不足整点的边缘小时按 idx_usage_occurred_at 精确补齐；若边缘查询失败则回退明细表避免返回少算的半成品汇总。
	scanEdge := func(lowerOp, lowerVal, upperOp, upperVal string) error {
		ew := []string{"occurred_at " + lowerOp + " ?", "occurred_at " + upperOp + " ?"}
		ea := []interface{}{lowerVal, upperVal}
		ew, ea = appendCommonUsageFilters(ew, ea, q)
		edgeRows, edgeErr := s.rdb().Query(`
SELECT model, prompt_tier, CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events
WHERE `+strings.Join(ew, " AND ")+`
GROUP BY model, prompt_tier, has_rep`, ea...)
		if edgeErr != nil {
			return edgeErr
		}
		for edgeRows.Next() {
			var model string
			var tier, hasRep int
			var repCost float64
			var cw1h, in, outn, reason, cw, ch, n int64
			if edgeRows.Scan(&model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n) == nil {
				addRowToCostMap(out, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
			}
		}
		_ = edgeRows.Close()
		return nil
	}
	if plan.hasStartEdge {
		if err := scanEdge(">=", plan.startEdgeFrom, "<", plan.startEdgeLt); err != nil {
			return s.aggregateCostBucketsRaw(q)
		}
	}
	if plan.hasEndEdge {
		if err := scanEdge(">=", plan.endEdgeGte, "<=", plan.endEdgeTo); err != nil {
			return s.aggregateCostBucketsRaw(q)
		}
	}
	return out
}

func shiftUTCHourKey(hourUTC string, tzOffsetMin int, byHour bool) string {
	t, err := time.Parse("2006-01-02T15", hourUTC)
	if err != nil {
		if byHour && len(hourUTC) >= 13 {
			return hourUTC[:13]
		}
		if len(hourUTC) >= 10 {
			return hourUTC[:10]
		}
		return hourUTC
	}
	if tzOffsetMin != 0 {
		t = t.Add(time.Duration(tzOffsetMin) * time.Minute)
	}
	if byHour {
		return t.Format("2006-01-02T15")
	}
	return t.Format("2006-01-02")
}

// usageBreakdownFast 使用按小时物化汇总表毫秒级计算 model/agent/machine/day/hour/day_agent/hour_agent。
func (s *SQLiteStore) usageBreakdownFast(q apitypes.UsageQuery, groupBy string) (apitypes.UsageBreakdownResponse, bool) {
	tzOffset := clampTZOffsetMin(q.TZOffsetMin)
	needsTimeShift := groupBy == "day" || groupBy == "hour" || groupBy == "day_agent" || groupBy == "hour_agent"
	if needsTimeShift && tzOffset%60 != 0 {
		return apitypes.UsageBreakdownResponse{}, false
	}
	plan := planHourlyWindow(q.From, q.To)
	if !plan.useRollup {
		return apitypes.UsageBreakdownResponse{}, false
	}

	var machineNames map[string]string
	if groupBy == "machine" {
		machineNames = s.loadMachineNameMap()
	}

	var selectKey, groupCols string
	switch groupBy {
	case "agent":
		selectKey = "agent"
		groupCols = "agent, model, prompt_tier, has_rep"
	case "machine":
		selectKey = "machine_id"
		groupCols = "machine_id, model, prompt_tier, has_rep"
	case "day", "hour":
		selectKey = "hour_utc"
		groupCols = "hour_utc, model, prompt_tier, has_rep"
	case "day_agent", "hour_agent":
		selectKey = "hour_utc || '|' || agent"
		groupCols = "hour_utc, agent, model, prompt_tier, has_rep"
	default: // model
		selectKey = "model"
		groupCols = "model, prompt_tier, has_rep"
	}

	resolveGroupKey := func(rawKey string) string {
		switch groupBy {
		case "machine":
			if name := machineNames[rawKey]; name != "" {
				return name
			}
			if rawKey == "" {
				return "unknown"
			}
			return rawKey
		case "day":
			return shiftUTCHourKey(rawKey, tzOffset, false)
		case "hour":
			return shiftUTCHourKey(rawKey, tzOffset, true)
		case "day_agent":
			parts := strings.SplitN(rawKey, "|", 2)
			if len(parts) == 2 {
				return shiftUTCHourKey(parts[0], tzOffset, false) + "|" + parts[1]
			}
			return rawKey
		case "hour_agent":
			parts := strings.SplitN(rawKey, "|", 2)
			if len(parts) == 2 {
				return shiftUTCHourKey(parts[0], tzOffset, true) + "|" + parts[1]
			}
			return rawKey
		default:
			if rawKey == "" {
				return "unknown"
			}
			return rawKey
		}
	}

	groups := map[string]map[usageCostKey]usageCostBucket{}
	timingByGroup := map[string]hourlyTimingSums{}
	addBucket := func(gkey, model string, tier, hasRep int, repCost float64, cw1h, in, outn, reason, cw, ch, n int64, ts hourlyTimingSums) {
		if gkey == "" {
			gkey = "unknown"
		}
		if groups[gkey] == nil {
			groups[gkey] = map[usageCostKey]usageCostBucket{}
		}
		addRowToCostMap(groups[gkey], model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
		cur := timingByGroup[gkey]
		cur.add(ts)
		timingByGroup[gkey] = cur
	}

	// 1) 查整点物化表 usage_hourly_rollups。
	var where []string
	var args []interface{}
	if plan.hasFrom {
		where = append(where, "hour_utc >= ?")
		args = append(args, plan.fullStartHour)
	}
	if plan.hasTo {
		where = append(where, "hour_utc < ?")
		args = append(args, plan.fullEndHour)
	}
	where, args = appendCommonUsageFilters(where, args, q)
	clause := ""
	if len(where) > 0 {
		clause = " WHERE " + strings.Join(where, " AND ")
	}
	rows, err := s.rdb().Query(`
SELECT `+selectKey+` AS gkey, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(SUM(event_count),0),
       COALESCE(SUM(ttft_sum_ms),0), COALESCE(SUM(ttft_count),0),
       COALESCE(SUM(stream_out_tokens),0), COALESCE(SUM(stream_ms),0), COALESCE(SUM(stream_count),0),
       COALESCE(SUM(whole_out_tokens),0), COALESCE(SUM(whole_ms),0), COALESCE(SUM(whole_count),0),
       COALESCE(SUM(duration_ms_sum),0)
FROM usage_hourly_rollups`+clause+`
GROUP BY `+groupCols, args...)
	if err != nil {
		return apitypes.UsageBreakdownResponse{}, false
	}
	for rows.Next() {
		var rawKey, model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		var ts hourlyTimingSums
		if rows.Scan(
			&rawKey, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n,
			&ts.TTFTSumMs, &ts.TTFTCount, &ts.StreamOut, &ts.StreamMs, &ts.StreamCnt,
			&ts.WholeOut, &ts.WholeMs, &ts.WholeCnt, &ts.DurationMs,
		) == nil {
			addBucket(resolveGroupKey(rawKey), model, tier, hasRep, repCost, cw1h, in, outn, reason, cw, ch, n, ts)
		}
	}
	_ = rows.Close()

	// 2) 补齐首尾不足整点的边缘小时明细；若任一分段查询失败则返回 false 交由明细查询兜底。
	var edgeExpr string
	switch groupBy {
	case "agent":
		edgeExpr = "agent"
	case "machine":
		edgeExpr = "machine_id"
	case "day", "hour":
		edgeExpr = "substr(occurred_at, 1, 13)"
	case "day_agent", "hour_agent":
		edgeExpr = "substr(occurred_at, 1, 13) || '|' || agent"
	default:
		edgeExpr = "model"
	}
	scanEdge := func(lowerOp, lowerVal, upperOp, upperVal string) error {
		ew := []string{"occurred_at " + lowerOp + " ?", "occurred_at " + upperOp + " ?"}
		ea := []interface{}{lowerVal, upperVal}
		ew, ea = appendCommonUsageFilters(ew, ea, q)
		edgeRows, edgeErr := s.rdb().Query(`
WITH norm AS (
  SELECT `+edgeExpr+` AS gkey, model, prompt_tier,
         CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
         reported_cost_usd, cache_write_1h_tokens,
         input_tokens, output_tokens, reasoning_tokens,
         cache_write_tokens, cache_hit_tokens,
         (CASE WHEN output_tokens > 0 THEN output_tokens ELSE 0 END +
          CASE WHEN reasoning_tokens > 0 THEN reasoning_tokens ELSE 0 END) AS eff_out,
         CASE WHEN ttft_ms > 0 AND ttft_ms <= 3600000 THEN ttft_ms ELSE 0 END AS ttft,
         CASE
           WHEN duration_ms > 0 AND duration_ms <= 3600000 THEN duration_ms
           WHEN ttft_ms > 0 AND streaming_ms > 0 AND (ttft_ms + streaming_ms) <= 3600000 THEN ttft_ms + streaming_ms
           ELSE 0
         END AS dur,
         CASE
           WHEN streaming_ms > 0 AND streaming_ms <= 3600000 THEN streaming_ms
           WHEN duration_ms > ttft_ms AND ttft_ms > 0 AND duration_ms <= 3600000 THEN duration_ms - ttft_ms
           ELSE 0
         END AS strm
  FROM usage_events
  WHERE `+strings.Join(ew, " AND ")+`
),
cls AS (
  SELECT *,
    CASE WHEN dur > 0 AND strm > 0 AND strm < 1500 AND strm * 100 < dur * 6 AND eff_out >= 500 THEN 1 ELSE 0 END AS is_buf
  FROM norm
)
SELECT gkey, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN ttft ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN strm ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN strm >= 500 AND eff_out >= 20 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN dur ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN NOT (strm >= 500 AND eff_out >= 20 AND is_buf = 0) AND dur > 0 AND eff_out > 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(dur),0)
FROM cls
GROUP BY gkey, model, prompt_tier, has_rep`, ea...)
		if edgeErr != nil {
			return edgeErr
		}
		for edgeRows.Next() {
			var rawKey, model string
			var tier, hasRep int
			var repCost float64
			var cw1h, in, outn, reason, cw, ch, n int64
			var ts hourlyTimingSums
			if edgeRows.Scan(
				&rawKey, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n,
				&ts.TTFTSumMs, &ts.TTFTCount, &ts.StreamOut, &ts.StreamMs, &ts.StreamCnt,
				&ts.WholeOut, &ts.WholeMs, &ts.WholeCnt, &ts.DurationMs,
			) == nil {
				addBucket(resolveGroupKey(rawKey), model, tier, hasRep, repCost, cw1h, in, outn, reason, cw, ch, n, ts)
			}
		}
		_ = edgeRows.Close()
		return nil
	}
	if plan.hasStartEdge {
		if err := scanEdge(">=", plan.startEdgeFrom, "<", plan.startEdgeLt); err != nil {
			return apitypes.UsageBreakdownResponse{}, false
		}
	}
	if plan.hasEndEdge {
		if err := scanEdge(">=", plan.endEdgeGte, "<=", plan.endEdgeTo); err != nil {
			return apitypes.UsageBreakdownResponse{}, false
		}
	}

	resp := finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, groups, nil)
	for i := range resp.Groups {
		if ts, ok := timingByGroup[resp.Groups[i].Key]; ok {
			ts.applyAveragesTo(&resp.Groups[i].UsageMetrics)
		}
	}
	return resp, true
}

func (s *SQLiteStore) loadMachineNameMap() map[string]string {
	out := map[string]string{}
	rows, err := s.rdb().Query(`SELECT machine_id, COALESCE(machine_name,'') FROM machines`)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var id, name string
		if rows.Scan(&id, &name) == nil && id != "" && name != "" {
			out[id] = name
		}
	}
	return out
}

type liveSessionMeta struct {
	machineName     string
	title           string
	cwd             string
	parentSessionID string
}

func (s *SQLiteStore) loadProjectAndSessionMetaMaps() (
	machines map[string]string,
	projects map[rollupTargetKey]sessionMetaRow,
	sessions map[rollupTargetKey]liveSessionMeta,
) {
	machines = s.loadMachineNameMap()
	projects = map[rollupTargetKey]sessionMetaRow{}
	if rows, err := s.rdb().Query(`SELECT machine_id, agent, session_id, COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(cwd,'') FROM session_projects`); err == nil {
		for rows.Next() {
			var mid, ag, sid, mname, title, cwd string
			if rows.Scan(&mid, &ag, &sid, &mname, &title, &cwd) == nil {
				projects[rollupTargetKey{mid, ag, sid}] = sessionMetaRow{machineName: mname, title: title, cwd: cwd}
			}
		}
		_ = rows.Close()
	}
	sessions = map[rollupTargetKey]liveSessionMeta{}
	if rows, err := s.rdb().Query(`SELECT machine_id, agent, session_id, COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(cwd,''), COALESCE(parent_session_id,'') FROM sessions`); err == nil {
		for rows.Next() {
			var mid, ag, sid, mname, title, cwd, pid string
			if rows.Scan(&mid, &ag, &sid, &mname, &title, &cwd, &pid) == nil {
				sessions[rollupTargetKey{mid, ag, sid}] = liveSessionMeta{
					machineName:     mname,
					title:           title,
					cwd:             cwd,
					parentSessionID: pid,
				}
			}
		}
		_ = rows.Close()
	}
	return machines, projects, sessions
}

func sqliteReadOnlyDSN(path string) string {
	p := strings.TrimSpace(path)
	if p == "" || p == ":memory:" || strings.Contains(p, ":memory:") {
		return ""
	}
	// 仅对常规文件路径构造只读多连接 URI，内存库复用单连接保证行为一致。
	if strings.HasPrefix(p, "file:") {
		sep := "?"
		if strings.Contains(p, "?") {
			sep = "&"
		}
		return fmt.Sprintf("%s%s_pragma=busy_timeout(5000)&_pragma=query_only(1)&_pragma=temp_store(2)&_pragma=cache_size(-32000)", p, sep)
	}
	return fmt.Sprintf("file:%s?_pragma=busy_timeout(5000)&_pragma=query_only(1)&_pragma=temp_store(2)&_pragma=cache_size(-32000)", p)
}
