package store

import (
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
  PRIMARY KEY (hour_utc, machine_id, agent, model, prompt_tier, has_rep)
);
CREATE INDEX IF NOT EXISTS idx_hourly_hour         ON usage_hourly_rollups(hour_utc);
CREATE INDEX IF NOT EXISTS idx_hourly_machine_hour ON usage_hourly_rollups(machine_id, hour_utc);
CREATE INDEX IF NOT EXISTS idx_hourly_agent_hour   ON usage_hourly_rollups(agent, hour_utc);
`)
	return err
}

// ensureHourlyRollupsPopulated 在老库升级或空汇总表时执行一次单遍 SQL 全量物化。
func (s *SQLiteStore) ensureHourlyRollupsPopulated() {
	var evCnt, hCnt int64
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM usage_events LIMIT 1`).Scan(&evCnt); err != nil || evCnt == 0 {
		return
	}
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM usage_hourly_rollups LIMIT 1`).Scan(&hCnt); err == nil && hCnt > 0 {
		return
	}
	_ = s.RebuildHourlyRollups()
}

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
	_, err = tx.Exec(`
INSERT INTO usage_hourly_rollups(
  hour_utc, machine_id, agent, model, prompt_tier, has_rep,
  reported_cost_usd, cache_write_1h_tokens, input_tokens, output_tokens,
  reasoning_tokens, cache_write_tokens, cache_hit_tokens, event_count
)
SELECT substr(occurred_at, 1, 13), machine_id, agent, model, prompt_tier,
       CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0),
       COALESCE(SUM(reasoning_tokens),0), COALESCE(SUM(cache_write_tokens),0),
       COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events
WHERE length(occurred_at) >= 13
GROUP BY substr(occurred_at, 1, 13), machine_id, agent, model, prompt_tier,
         CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END`)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// refreshHourlyRollups 增量刷新受影响的 UTC 小时桶（利用 occurred_at 索引前缀范围扫描，毫秒级完成）。
func (s *SQLiteStore) refreshHourlyRollups(hours map[string]struct{}) {
	if len(hours) == 0 {
		return
	}
	tx, err := s.db.Begin()
	if err != nil {
		return
	}
	defer func() { _ = tx.Rollback() }()
	for h := range hours {
		if len(h) != 13 {
			continue
		}
		if _, err := tx.Exec(`DELETE FROM usage_hourly_rollups WHERE hour_utc = ?`, h); err != nil {
			return
		}
		// ASCII ':' (58) 与 ';' (59) 精确框住同一小时内的所有 RFC3339 / RFC3339Nano 时间戳，避免 '.' < 'Z' 边界漏算。
		startPrefix := h + ":"
		endPrefix := h + ";"
		if _, err := tx.Exec(`
INSERT INTO usage_hourly_rollups(
  hour_utc, machine_id, agent, model, prompt_tier, has_rep,
  reported_cost_usd, cache_write_1h_tokens, input_tokens, output_tokens,
  reasoning_tokens, cache_write_tokens, cache_hit_tokens, event_count
)
SELECT ?, machine_id, agent, model, prompt_tier,
       CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0),
       COALESCE(SUM(reasoning_tokens),0), COALESCE(SUM(cache_write_tokens),0),
       COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events
WHERE occurred_at >= ? AND occurred_at < ?
GROUP BY machine_id, agent, model, prompt_tier,
         CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END`, h, startPrefix, endPrefix); err != nil {
			return
		}
	}
	_ = tx.Commit()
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
	if rows, err := s.rdb().Query(`
SELECT model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(SUM(event_count),0)
FROM usage_hourly_rollups`+clause+`
GROUP BY model, prompt_tier, has_rep`, args...); err == nil {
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
	}

	// 2) 首尾不足整点的边缘小时按 idx_usage_occurred_at 精确补齐。
	scanEdge := func(lowerOp, lowerVal, upperOp, upperVal string) {
		ew := []string{"occurred_at " + lowerOp + " ?", "occurred_at " + upperOp + " ?"}
		ea := []interface{}{lowerVal, upperVal}
		ew, ea = appendCommonUsageFilters(ew, ea, q)
		if rows, err := s.rdb().Query(`
SELECT model, prompt_tier, CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events
WHERE `+strings.Join(ew, " AND ")+`
GROUP BY model, prompt_tier, has_rep`, ea...); err == nil {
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
		}
	}
	if plan.hasStartEdge {
		scanEdge(">=", plan.startEdgeFrom, "<", plan.startEdgeLt)
	}
	if plan.hasEndEdge {
		scanEdge(">=", plan.endEdgeGte, "<=", plan.endEdgeTo)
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
	addBucket := func(gkey, model string, tier, hasRep int, repCost float64, cw1h, in, outn, reason, cw, ch, n int64) {
		if gkey == "" {
			gkey = "unknown"
		}
		if groups[gkey] == nil {
			groups[gkey] = map[usageCostKey]usageCostBucket{}
		}
		addRowToCostMap(groups[gkey], model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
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
	if rows, err := s.rdb().Query(`
SELECT `+selectKey+` AS gkey, model, prompt_tier, has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(SUM(event_count),0)
FROM usage_hourly_rollups`+clause+`
GROUP BY `+groupCols, args...); err == nil {
		for rows.Next() {
			var rawKey, model string
			var tier, hasRep int
			var repCost float64
			var cw1h, in, outn, reason, cw, ch, n int64
			if rows.Scan(&rawKey, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n) == nil {
				addBucket(resolveGroupKey(rawKey), model, tier, hasRep, repCost, cw1h, in, outn, reason, cw, ch, n)
			}
		}
		_ = rows.Close()
	}

	// 2) 补齐首尾不足整点的边缘小时明细。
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
	scanEdge := func(lowerOp, lowerVal, upperOp, upperVal string) {
		ew := []string{"occurred_at " + lowerOp + " ?", "occurred_at " + upperOp + " ?"}
		ea := []interface{}{lowerVal, upperVal}
		ew, ea = appendCommonUsageFilters(ew, ea, q)
		if rows, err := s.rdb().Query(`
SELECT `+edgeExpr+` AS gkey, model, prompt_tier,
       CASE WHEN reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(reported_cost_usd),0), COALESCE(SUM(cache_write_1h_tokens),0),
       COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0), COALESCE(SUM(reasoning_tokens),0),
       COALESCE(SUM(cache_write_tokens),0), COALESCE(SUM(cache_hit_tokens),0), COALESCE(COUNT(*),0)
FROM usage_events
WHERE `+strings.Join(ew, " AND ")+`
GROUP BY gkey, model, prompt_tier, has_rep`, ea...); err == nil {
			for rows.Next() {
				var rawKey, model string
				var tier, hasRep int
				var repCost float64
				var cw1h, in, outn, reason, cw, ch, n int64
				if rows.Scan(&rawKey, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n) == nil {
					addBucket(resolveGroupKey(rawKey), model, tier, hasRep, repCost, cw1h, in, outn, reason, cw, ch, n)
				}
			}
			_ = rows.Close()
		}
	}
	if plan.hasStartEdge {
		scanEdge(">=", plan.startEdgeFrom, "<", plan.startEdgeLt)
	}
	if plan.hasEndEdge {
		scanEdge(">=", plan.endEdgeGte, "<=", plan.endEdgeTo)
	}

	return finalizeBreakdownFromCostMap(s.LookupModelPrice, q, groupBy, groups, nil), true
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
