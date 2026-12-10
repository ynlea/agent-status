package store

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	metaKeyHourlyRollups = "hourly_rollups_version"
	metaValHourlyRollups = "2"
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
  buf_ttft_sum_ms       INTEGER NOT NULL DEFAULT 0,
  buf_ttft_count        INTEGER NOT NULL DEFAULT 0,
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
	// 老库平滑升级：补齐小时物化表的计时累加列（仅忽略 duplicate column name，其余错误上抛）。
	cols := []string{
		"ttft_sum_ms INTEGER NOT NULL DEFAULT 0",
		"ttft_count INTEGER NOT NULL DEFAULT 0",
		"buf_ttft_sum_ms INTEGER NOT NULL DEFAULT 0",
		"buf_ttft_count INTEGER NOT NULL DEFAULT 0",
		"stream_out_tokens INTEGER NOT NULL DEFAULT 0",
		"stream_ms INTEGER NOT NULL DEFAULT 0",
		"stream_count INTEGER NOT NULL DEFAULT 0",
		"whole_out_tokens INTEGER NOT NULL DEFAULT 0",
		"whole_ms INTEGER NOT NULL DEFAULT 0",
		"whole_count INTEGER NOT NULL DEFAULT 0",
		"duration_ms_sum INTEGER NOT NULL DEFAULT 0",
	}
	for _, colDef := range cols {
		added, aerr := s.execAddColumn("usage_hourly_rollups", colDef)
		if aerr != nil {
			return aerr
		}
		if added {
			s.hourlyRollupsNeedRebuild = true
		}
	}
	return nil
}

// ensureHourlyRollupsPopulated 在老库升级、上次重建中断或空汇总表时执行单遍 SQL 全量物化，并持久化版本标记。
func (s *SQLiteStore) ensureHourlyRollupsPopulated() error {
	var hasEvents int
	if err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM usage_events)`).Scan(&hasEvents); err != nil {
		return fmt.Errorf("check usage_events existence: %w", err)
	}
	ver, err := s.getSchemaMeta(metaKeyHourlyRollups)
	if err != nil {
		return fmt.Errorf("read %s: %w", metaKeyHourlyRollups, err)
	}
	if hasEvents == 0 {
		if ver != metaValHourlyRollups {
			if err := s.setSchemaMeta(metaKeyHourlyRollups, metaValHourlyRollups); err != nil {
				return fmt.Errorf("write %s: %w", metaKeyHourlyRollups, err)
			}
		}
		s.hourlyRollupsNeedRebuild = false
		return nil
	}
	needRebuild := s.hourlyRollupsNeedRebuild || ver != metaValHourlyRollups
	if !needRebuild {
		var hasHourly int
		if err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM usage_hourly_rollups)`).Scan(&hasHourly); err != nil {
			return fmt.Errorf("check usage_hourly_rollups existence: %w", err)
		}
		needRebuild = hasHourly == 0
	}
	if !needRebuild {
		return nil
	}
	if err := s.RebuildHourlyRollups(); err != nil {
		return fmt.Errorf("rebuild hourly rollups: %w", err)
	}
	s.hourlyRollupsNeedRebuild = false
	return nil
}

const hourlyInsertPrefix = `
INSERT INTO usage_hourly_rollups(
  hour_utc, machine_id, agent, model, prompt_tier, has_rep,
  reported_cost_usd, cache_write_1h_tokens, input_tokens, output_tokens,
  reasoning_tokens, cache_write_tokens, cache_hit_tokens, event_count,
  ttft_sum_ms, ttft_count, buf_ttft_sum_ms, buf_ttft_count,
  stream_out_tokens, stream_ms, stream_count,
  whole_out_tokens, whole_ms, whole_count, duration_ms_sum
)`

// hourlyTimingNormCTE 构造与 ResolveCallSpeed / normalizeTimingTriple 完全对齐的扁平两层 SQL 计时归一化 CTE
// （保持 2 层深度避免 SQLite 链式 CTE 展开导致 prepare_v2 表达式指数膨胀）。
func hourlyTimingNormCTE(extraCols, whereClause string) string {
	return `
WITH norm AS (
  SELECT
    ` + extraCols + `,
    (CASE WHEN output_tokens > 0 THEN output_tokens ELSE 0 END +
     CASE WHEN reasoning_tokens > 0 THEN reasoning_tokens ELSE 0 END) AS eff_out,
    CASE WHEN ttft_ms > 0 AND ttft_ms <= 3600000 THEN ttft_ms ELSE 0 END AS ttft,
    CASE
      WHEN duration_ms > 0 AND duration_ms <= 3600000 THEN
        CASE
          WHEN ttft_ms > 0 AND ttft_ms <= 3600000 AND ttft_ms > duration_ms THEN ttft_ms
          WHEN streaming_ms > 0 AND streaming_ms <= 3600000 AND streaming_ms > duration_ms THEN
            CASE
              WHEN ttft_ms > 0 AND ttft_ms <= 3600000 AND (ttft_ms + streaming_ms) <= 3600000 THEN ttft_ms + streaming_ms
              WHEN ttft_ms <= 0 OR ttft_ms > 3600000 THEN streaming_ms
              ELSE duration_ms
            END
          ELSE duration_ms
        END
      WHEN ttft_ms > 0 AND ttft_ms <= 3600000 AND streaming_ms > 0 AND streaming_ms <= 3600000 AND (ttft_ms + streaming_ms) <= 3600000 THEN ttft_ms + streaming_ms
      ELSE 0
    END AS dur,
    CASE
      WHEN duration_ms > 0 AND duration_ms <= 3600000 AND ttft_ms > 0 AND ttft_ms <= 3600000 AND ttft_ms > duration_ms THEN 0
      WHEN streaming_ms > 0 AND streaming_ms <= 3600000 THEN
        CASE
          WHEN duration_ms > 0 AND duration_ms <= 3600000 AND ttft_ms > 0 AND ttft_ms <= 3600000 AND streaming_ms <= duration_ms AND (ttft_ms + streaming_ms) > duration_ms THEN duration_ms - ttft_ms
          WHEN duration_ms > 0 AND duration_ms <= 3600000 AND ttft_ms > 0 AND ttft_ms <= 3600000 AND streaming_ms > duration_ms AND (ttft_ms + streaming_ms) > 3600000 THEN duration_ms - ttft_ms
          ELSE streaming_ms
        END
      WHEN duration_ms > 0 AND duration_ms <= 3600000 AND ttft_ms > 0 AND ttft_ms <= 3600000 AND duration_ms > ttft_ms THEN duration_ms - ttft_ms
      ELSE 0
    END AS strm
  FROM usage_events
  WHERE ` + whereClause + `
),
cls AS (
  SELECT *,
    CASE WHEN dur > 0 AND strm > 0 AND strm < 1500 AND strm * 100 < dur * 6 AND eff_out >= 500 THEN 1 ELSE 0 END AS is_buf,
    CASE WHEN dur > 0 AND strm > 0 AND strm < 1500 AND strm * 100 < dur * 6 AND eff_out >= 500 THEN 0 WHEN strm >= 500 AND eff_out >= 20 THEN 1 ELSE 0 END AS is_stream
  FROM norm
)
`
}

const hourlyTimingAggSelect = `
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN ttft ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 1 THEN ttft ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN ttft > 0 AND is_buf = 1 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN is_stream = 1 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN is_stream = 1 THEN strm ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN is_stream = 1 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN is_stream = 0 AND dur > 0 AND eff_out > 0 THEN eff_out ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN is_stream = 0 AND dur > 0 AND eff_out > 0 THEN dur ELSE 0 END),0),
       COALESCE(SUM(CASE WHEN is_stream = 0 AND dur > 0 AND eff_out > 0 THEN 1 ELSE 0 END),0),
       COALESCE(SUM(dur),0)`

// RebuildHourlyRollups 在单个 BEGIN IMMEDIATE 事务内原子重建全量按小时物化汇总表并落盘完成版本标记。
func (s *SQLiteStore) RebuildHourlyRollups() error {
	return s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, `DELETE FROM usage_hourly_rollups`); err != nil {
			return err
		}
		extraCols := `substr(occurred_at, 1, 13) AS hour_utc,
    machine_id, agent, model, prompt_tier,
    CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
    reported_cost_usd, cache_write_1h_tokens,
    input_tokens, output_tokens, reasoning_tokens,
    cache_write_tokens, cache_hit_tokens`
		_, err := conn.ExecContext(ctx, hourlyInsertPrefix+hourlyTimingNormCTE(extraCols, `length(occurred_at) >= 13`)+`
SELECT hour_utc, machine_id, agent, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0),`+hourlyTimingAggSelect+`
FROM cls
GROUP BY hour_utc, machine_id, agent, model, prompt_tier, has_rep`)
		if err != nil {
			return err
		}
		return setSchemaMetaConn(ctx, conn, metaKeyHourlyRollups, metaValHourlyRollups)
	})
}

// refreshHourlyRollupsTx 在同一写事务内增量刷新受影响的 UTC 小时桶，确保明细与预聚合表原子一致。
func (s *SQLiteStore) refreshHourlyRollupsTx(tx *sql.Tx, hours map[string]struct{}) error {
	extraCols := `machine_id, agent, model, prompt_tier,
    CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
    reported_cost_usd, cache_write_1h_tokens,
    input_tokens, output_tokens, reasoning_tokens,
    cache_write_tokens, cache_hit_tokens`
	query := hourlyInsertPrefix + hourlyTimingNormCTE(extraCols, `occurred_at >= ? AND occurred_at < ?`) + `
SELECT ?, machine_id, agent, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0),` + hourlyTimingAggSelect + `
FROM cls
GROUP BY machine_id, agent, model, prompt_tier, has_rep`
	for h := range hours {
		if len(h) != 13 {
			continue
		}
		if _, err := tx.Exec(`DELETE FROM usage_hourly_rollups WHERE hour_utc = ?`, h); err != nil {
			return err
		}
		// ASCII ':' (58) 与 ';' (59) 精确框住同一小时内的所有 RFC3339 / RFC3339Nano / 30 字符定长时间戳。
		startPrefix := h + ":"
		endPrefix := h + ";"
		if _, err := tx.Exec(query, startPrefix, endPrefix, h); err != nil {
			return err
		}
	}
	return nil
}

type hourlyWindowPlan struct {
	useRollup     bool
	hasFrom       bool
	hasTo         bool
	fullStartHour string // inclusive 'YYYY-MM-DDTHH'
	fullEndHour   string // exclusive 'YYYY-MM-DDTHH'
	hasStartEdge  bool
	startEdgeFrom time.Time
	startEdgeLt   string
	hasEndEdge    bool
	endEdgeGte    string
	endEdgeTo     time.Time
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
			p.startEdgeFrom = fu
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
		p.endEdgeTo = tu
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
	out, _, _ := s.aggregateCostBucketsFastWithTiming(q)
	return out
}

// aggregateCostBucketsFastWithTiming 同遍读取按小时物化汇总表的用量、费用与精确计时总和，避免后续全表计时扫描。
func (s *SQLiteStore) aggregateCostBucketsFastWithTiming(q apitypes.UsageQuery) (map[usageCostKey]usageCostBucket, hourlyTimingSums, bool) {
	plan := planHourlyWindow(q.From, q.To)
	if !plan.useRollup {
		return s.aggregateCostBucketsRaw(q), hourlyTimingSums{}, false
	}

	out := map[usageCostKey]usageCostBucket{}
	var timingTotal hourlyTimingSums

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
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(SUM(event_count),0),
       COALESCE(SUM(ttft_sum_ms),0), COALESCE(SUM(ttft_count),0),
       COALESCE(SUM(buf_ttft_sum_ms),0), COALESCE(SUM(buf_ttft_count),0),
       COALESCE(SUM(stream_out_tokens),0), COALESCE(SUM(stream_ms),0), COALESCE(SUM(stream_count),0),
       COALESCE(SUM(whole_out_tokens),0), COALESCE(SUM(whole_ms),0), COALESCE(SUM(whole_count),0),
       COALESCE(SUM(duration_ms_sum),0)
FROM usage_hourly_rollups`+clause+`
GROUP BY model, prompt_tier, has_rep`, args...)
	if err != nil {
		return s.aggregateCostBucketsRaw(q), hourlyTimingSums{}, false
	}
	for rows.Next() {
		var model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		var ts hourlyTimingSums
		if rows.Scan(
			&model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n,
			&ts.TTFTSumMs, &ts.TTFTCount, &ts.BufTTFTSumMs, &ts.BufTTFTCount,
			&ts.StreamOut, &ts.StreamMs, &ts.StreamCnt,
			&ts.WholeOut, &ts.WholeMs, &ts.WholeCnt, &ts.DurationMs,
		) == nil {
			addRowToCostMap(out, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
			timingTotal.add(ts)
		}
	}
	_ = rows.Close()

	// 2) 首尾不足整点的边缘小时按 idx_usage_occurred_at 精确补齐；直接扫原始列走 Go ResolveCallSpeed，避免读路径编译大 CTE。
	scanEdge := func(ew []string, ea []interface{}) error {
		ew, ea = appendCommonUsageFilters(ew, ea, q)
		edgeRows, edgeErr := s.rdb().Query(`
SELECT model, prompt_tier, reported_cost_usd, cache_write_1h_tokens,
       input_tokens, output_tokens, reasoning_tokens,
       cache_write_tokens, cache_hit_tokens,
       duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE `+strings.Join(ew, " AND "), ea...)
		if edgeErr != nil {
			return edgeErr
		}
		for edgeRows.Next() {
			var model string
			var tier int
			var repCost float64
			var cw1h, in, outn, reason, cw, ch, dur, ttft, stream int64
			if edgeRows.Scan(
				&model, &tier, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch,
				&dur, &ttft, &stream,
			) == nil {
				addRowToCostMap(out, model, tier, repCost > 0, repCost, cw1h, in, outn, reason, cw, ch, 1)
				timingTotal.addCall(outn, reason, dur, ttft, stream)
			}
		}
		_ = edgeRows.Close()
		return nil
	}
	if plan.hasStartEdge {
		ew, ea := appendTimeBoundLower(nil, nil, "occurred_at", plan.startEdgeFrom)
		ew = append(ew, "occurred_at < ?")
		ea = append(ea, plan.startEdgeLt)
		if err := scanEdge(ew, ea); err != nil {
			return s.aggregateCostBucketsRaw(q), hourlyTimingSums{}, false
		}
	}
	if plan.hasEndEdge {
		ew := []string{"occurred_at >= ?"}
		ea := []interface{}{plan.endEdgeGte}
		ew, ea = appendTimeBoundUpper(ew, ea, "occurred_at", plan.endEdgeTo)
		if err := scanEdge(ew, ea); err != nil {
			return s.aggregateCostBucketsRaw(q), hourlyTimingSums{}, false
		}
	}
	return out, timingTotal, true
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

// usageBreakdownFast 使用按小时物化汇总表毫秒级计算 model/agent/machine/day/hour 及按日/按小时的 agent/model/machine 堆叠。
func (s *SQLiteStore) usageBreakdownFast(q apitypes.UsageQuery, groupBy string) (apitypes.UsageBreakdownResponse, int64, bool) {
	if groupBy == "project" || groupBy == "day_project" || groupBy == "hour_project" || groupBy == "session" {
		return apitypes.UsageBreakdownResponse{}, 0, false
	}
	tzOffset := clampTZOffsetMin(q.TZOffsetMin)
	needsTimeShift := isTimeBucketGroupBy(groupBy)
	if needsTimeShift && tzOffset%60 != 0 {
		return apitypes.UsageBreakdownResponse{}, 0, false
	}
	plan := planHourlyWindow(q.From, q.To)
	if !plan.useRollup {
		return apitypes.UsageBreakdownResponse{}, 0, false
	}

	var machineNames map[string]string
	if groupBy == "machine" || groupBy == "day_machine" || groupBy == "hour_machine" {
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
	case "day_model", "hour_model":
		selectKey = "hour_utc || '|' || model"
		groupCols = "hour_utc, model, prompt_tier, has_rep"
	case "day_machine", "hour_machine":
		selectKey = "hour_utc || '|' || machine_id"
		groupCols = "hour_utc, machine_id, model, prompt_tier, has_rep"
	default: // model
		selectKey = "model"
		groupCols = "model, prompt_tier, has_rep"
	}

	resolveMachineName := func(mid string) string {
		if name := strings.TrimSpace(machineNames[mid]); name != "" {
			return name
		}
		return nonEmptyGroupPart(mid)
	}

	resolveGroupKey := func(rawKey string) string {
		switch groupBy {
		case "machine":
			return resolveMachineName(rawKey)
		case "day":
			return shiftUTCHourKey(rawKey, tzOffset, false)
		case "hour":
			return shiftUTCHourKey(rawKey, tzOffset, true)
		case "day_agent", "day_model":
			parts := strings.SplitN(rawKey, "|", 2)
			if len(parts) == 2 {
				return shiftUTCHourKey(parts[0], tzOffset, false) + "|" + nonEmptyGroupPart(parts[1])
			}
			return rawKey
		case "hour_agent", "hour_model":
			parts := strings.SplitN(rawKey, "|", 2)
			if len(parts) == 2 {
				return shiftUTCHourKey(parts[0], tzOffset, true) + "|" + nonEmptyGroupPart(parts[1])
			}
			return rawKey
		case "day_machine":
			parts := strings.SplitN(rawKey, "|", 2)
			if len(parts) == 2 {
				return shiftUTCHourKey(parts[0], tzOffset, false) + "|" + resolveMachineName(parts[1])
			}
			return rawKey
		case "hour_machine":
			parts := strings.SplitN(rawKey, "|", 2)
			if len(parts) == 2 {
				return shiftUTCHourKey(parts[0], tzOffset, true) + "|" + resolveMachineName(parts[1])
			}
			return rawKey
		default:
			return nonEmptyGroupPart(rawKey)
		}
	}

	groups := map[string]map[usageCostKey]usageCostBucket{}
	timingByGroup := map[string]hourlyTimingSums{}
	var timingTotal hourlyTimingSums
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
		timingTotal.add(ts)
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
       COALESCE(SUM(buf_ttft_sum_ms),0), COALESCE(SUM(buf_ttft_count),0),
       COALESCE(SUM(stream_out_tokens),0), COALESCE(SUM(stream_ms),0), COALESCE(SUM(stream_count),0),
       COALESCE(SUM(whole_out_tokens),0), COALESCE(SUM(whole_ms),0), COALESCE(SUM(whole_count),0),
       COALESCE(SUM(duration_ms_sum),0)
FROM usage_hourly_rollups`+clause+`
GROUP BY `+groupCols, args...)
	if err != nil {
		return apitypes.UsageBreakdownResponse{}, 0, false
	}
	for rows.Next() {
		var rawKey, model string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n int64
		var ts hourlyTimingSums
		if rows.Scan(
			&rawKey, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n,
			&ts.TTFTSumMs, &ts.TTFTCount, &ts.BufTTFTSumMs, &ts.BufTTFTCount,
			&ts.StreamOut, &ts.StreamMs, &ts.StreamCnt,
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
	case "day_model", "hour_model":
		edgeExpr = "substr(occurred_at, 1, 13) || '|' || model"
	case "day_machine", "hour_machine":
		edgeExpr = "substr(occurred_at, 1, 13) || '|' || machine_id"
	default:
		edgeExpr = "model"
	}
	scanEdge := func(ew []string, ea []interface{}) error {
		ew, ea = appendCommonUsageFilters(ew, ea, q)
		edgeRows, edgeErr := s.rdb().Query(`
SELECT `+edgeExpr+` AS gkey, model, prompt_tier, reported_cost_usd, cache_write_1h_tokens,
       input_tokens, output_tokens, reasoning_tokens,
       cache_write_tokens, cache_hit_tokens,
       duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE `+strings.Join(ew, " AND "), ea...)
		if edgeErr != nil {
			return edgeErr
		}
		for edgeRows.Next() {
			var rawKey, model string
			var tier int
			var repCost float64
			var cw1h, in, outn, reason, cw, ch, dur, ttft, stream int64
			if edgeRows.Scan(
				&rawKey, &model, &tier, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch,
				&dur, &ttft, &stream,
			) == nil {
				var ts hourlyTimingSums
				ts.addCall(outn, reason, dur, ttft, stream)
				hasRep := 0
				if repCost > 0 {
					hasRep = 1
				}
				addBucket(resolveGroupKey(rawKey), model, tier, hasRep, repCost, cw1h, in, outn, reason, cw, ch, 1, ts)
			}
		}
		_ = edgeRows.Close()
		return nil
	}
	if plan.hasStartEdge {
		ew, ea := appendTimeBoundLower(nil, nil, "occurred_at", plan.startEdgeFrom)
		ew = append(ew, "occurred_at < ?")
		ea = append(ea, plan.startEdgeLt)
		if err := scanEdge(ew, ea); err != nil {
			return apitypes.UsageBreakdownResponse{}, 0, false
		}
	}
	if plan.hasEndEdge {
		ew := []string{"occurred_at >= ?"}
		ea := []interface{}{plan.endEdgeGte}
		ew, ea = appendTimeBoundUpper(ew, ea, "occurred_at", plan.endEdgeTo)
		if err := scanEdge(ew, ea); err != nil {
			return apitypes.UsageBreakdownResponse{}, 0, false
		}
	}

	resp := finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, groups, nil)
	for i := range resp.Groups {
		if ts, ok := timingByGroup[resp.Groups[i].Key]; ok {
			ts.applyAveragesTo(&resp.Groups[i].UsageMetrics)
		}
	}
	return resp, timingTotal.totalTimedSamples(), true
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
