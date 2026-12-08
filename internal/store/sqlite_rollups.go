package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	metaKeySessionRollups = "session_rollups_version"
	metaValSessionRollups = "2"
)

type rollupTargetKey struct {
	machineID string
	agent     string
	sessionID string
}

// initSessionRollupSchema 创建会话物化汇总表、常用排序索引及 FTS5 全文检索表。
func (s *SQLiteStore) initSessionRollupSchema() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS session_rollups (
  rollup_kind        INTEGER NOT NULL, -- 0=单会话独立行, 1=主会话归并子代理行
  machine_id         TEXT NOT NULL,
  machine_name       TEXT NOT NULL DEFAULT '',
  agent              TEXT NOT NULL,
  session_id         TEXT NOT NULL,
  parent_session_id  TEXT NOT NULL DEFAULT '',
  title              TEXT NOT NULL DEFAULT '',
  cwd                TEXT NOT NULL DEFAULT '',
  models_json        TEXT NOT NULL DEFAULT '[]',
  models_text        TEXT NOT NULL DEFAULT '',
  first_at           TEXT NOT NULL DEFAULT '',
  last_at            TEXT NOT NULL DEFAULT '',
  duration_sec       INTEGER NOT NULL DEFAULT 0,
  turn_count         INTEGER NOT NULL DEFAULT 0,
  subagent_count     INTEGER NOT NULL DEFAULT 0,
  input_tokens       INTEGER NOT NULL DEFAULT 0,
  output_tokens      INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens   INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
  cache_hit_tokens   INTEGER NOT NULL DEFAULT 0,
  real_usage         INTEGER NOT NULL DEFAULT 0,
  cache_hit_rate     REAL,
  estimated_cost_usd REAL,
  cache_saved_usd    REAL,
  priced             INTEGER NOT NULL DEFAULT 0,
  event_count        INTEGER NOT NULL DEFAULT 0,
  avg_ttft_ms        INTEGER,
  p50_ttft_ms        INTEGER,
  p90_ttft_ms        INTEGER,
  ttft_count         INTEGER NOT NULL DEFAULT 0,
  avg_tps            REAL,
  peak_tps           REAL,
  tps_mode           TEXT NOT NULL DEFAULT '',
  tps_count          INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (rollup_kind, machine_id, agent, session_id)
);
CREATE INDEX IF NOT EXISTS idx_rollups_last_at ON session_rollups(rollup_kind, last_at DESC);
CREATE INDEX IF NOT EXISTS idx_rollups_usage   ON session_rollups(rollup_kind, real_usage DESC);
CREATE INDEX IF NOT EXISTS idx_rollups_cost    ON session_rollups(rollup_kind, estimated_cost_usd DESC);
CREATE INDEX IF NOT EXISTS idx_rollups_dur     ON session_rollups(rollup_kind, duration_sec DESC);
CREATE INDEX IF NOT EXISTS idx_rollups_filter  ON session_rollups(rollup_kind, machine_id, agent, last_at DESC);
`)
	if err != nil {
		return err
	}
	// 老库平滑升级：补齐会话性能与缓存节省列（仅忽略 duplicate column name，其余错误上抛）。
	cols := []string{
		"cache_saved_usd REAL",
		"avg_ttft_ms INTEGER",
		"p50_ttft_ms INTEGER",
		"p90_ttft_ms INTEGER",
		"ttft_count INTEGER NOT NULL DEFAULT 0",
		"avg_tps REAL",
		"peak_tps REAL",
		"tps_mode TEXT NOT NULL DEFAULT ''",
		"tps_count INTEGER NOT NULL DEFAULT 0",
	}
	for _, colDef := range cols {
		added, aerr := s.execAddColumn("session_rollups", colDef)
		if aerr != nil {
			return aerr
		}
		if added {
			s.sessionRollupsNeedRebuild = true
		}
	}
	if _, err := s.db.Exec(`CREATE INDEX IF NOT EXISTS idx_rollups_tps ON session_rollups(rollup_kind, avg_tps DESC)`); err != nil {
		return err
	}
	// FTS5 trigram 支持英文与中文字串子串检索；仅在当前 SQLite 构建缺少模块/分词器时优雅退化到 LIKE。
	if _, ftsErr := s.db.Exec(`
CREATE VIRTUAL TABLE IF NOT EXISTS session_rollups_fts USING fts5(
  title, cwd, models_text, machine_name, session_id,
  content='session_rollups', content_rowid='rowid',
  tokenize='trigram'
)`); ftsErr == nil {
		s.ftsEnabled = true
	} else {
		low := strings.ToLower(ftsErr.Error())
		if !strings.Contains(low, "no such module") && !strings.Contains(low, "no such tokenizer") {
			return fmt.Errorf("init session_rollups_fts: %w", ftsErr)
		}
	}
	return nil
}

// ensureRollupsPopulated 在升级已有数据库、上次重建中断或汇总表为空时执行全量物化，并持久化完成版本标记。
func (s *SQLiteStore) ensureRollupsPopulated() error {
	var hasEvents int
	if err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM usage_events)`).Scan(&hasEvents); err != nil {
		return fmt.Errorf("check usage_events existence: %w", err)
	}
	ver, err := s.getSchemaMeta(metaKeySessionRollups)
	if err != nil {
		return fmt.Errorf("read %s: %w", metaKeySessionRollups, err)
	}
	if hasEvents == 0 {
		if ver != metaValSessionRollups {
			if err := s.setSchemaMeta(metaKeySessionRollups, metaValSessionRollups); err != nil {
				return fmt.Errorf("write %s: %w", metaKeySessionRollups, err)
			}
		}
		s.sessionRollupsNeedRebuild = false
		return nil
	}
	needRebuild := s.sessionRollupsNeedRebuild || ver != metaValSessionRollups
	if !needRebuild {
		var hasRollups int
		if err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM session_rollups)`).Scan(&hasRollups); err != nil {
			return fmt.Errorf("check session_rollups existence: %w", err)
		}
		needRebuild = hasRollups == 0
	}
	if !needRebuild {
		return nil
	}
	if err := s.RebuildSessionRollups(); err != nil {
		return fmt.Errorf("rebuild session rollups: %w", err)
	}
	s.sessionRollupsNeedRebuild = false
	return nil
}

type rollupAccumulator struct {
	buckets   map[usageCostKey]usageCostBucket
	models    map[string]struct{}
	subIDs    map[string]struct{}
	parentSID string
	minAt     time.Time
	maxAt     time.Time
	durMsSum  int64
	turnSum   int64
	eventSum  int64
	timing    *TimingAggregator
}

func newRollupAccumulator() *rollupAccumulator {
	return &rollupAccumulator{
		buckets: map[usageCostKey]usageCostBucket{},
		models:  map[string]struct{}{},
		subIDs:  map[string]struct{}{},
		timing:  &TimingAggregator{},
	}
}

func (a *rollupAccumulator) add(model string, tier int, hasRep bool, repCost float64, cw1h, in, outn, reason, cw, ch, n int64, minS, maxS string, durMs, turns int64) {
	if model != "" && !isUnknownUsageModel(model) {
		a.models[model] = struct{}{}
	}
	if t1, perr := time.Parse(time.RFC3339Nano, minS); perr == nil {
		if a.minAt.IsZero() || t1.Before(a.minAt) {
			a.minAt = t1.UTC()
		}
	}
	if t2, perr := time.Parse(time.RFC3339Nano, maxS); perr == nil {
		if a.maxAt.IsZero() || t2.After(a.maxAt) {
			a.maxAt = t2.UTC()
		}
	}
	a.durMsSum += durMs
	a.turnSum += turns
	a.eventSum += n
	addRowToCostMap(a.buckets, model, tier, hasRep, repCost, cw1h, in, outn, reason, cw, ch, n)
}

type sessionMetaRow struct {
	machineName string
	title       string
	cwd         string
}

// RebuildSessionRollups 在单个 BEGIN IMMEDIATE 事务内原子扫描 usage_events 并全量重算 session_rollups 与 FTS5 索引，
// 防止重建期间并发用量上报导致的撕裂快照或增量刷新被陈旧快照覆盖。
func (s *SQLiteStore) RebuildSessionRollups() error {
	return s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		// 1) 在同一事务快照内预加载设备与会话元数据，避免逐会话 N+1 查询。
		machineNames := map[string]string{}
		mRows, err := conn.QueryContext(ctx, `SELECT machine_id, COALESCE(machine_name,'') FROM machines`)
		if err != nil {
			return err
		}
		for mRows.Next() {
			var mid, mname string
			if mRows.Scan(&mid, &mname) == nil && mid != "" && mname != "" {
				machineNames[mid] = mname
			}
		}
		_ = mRows.Close()

		projMeta := map[rollupTargetKey]sessionMetaRow{}
		pRows, err := conn.QueryContext(ctx, `SELECT machine_id, agent, session_id, COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(cwd,'') FROM session_projects`)
		if err != nil {
			return err
		}
		for pRows.Next() {
			var mid, ag, sid, mname, title, cwd string
			if pRows.Scan(&mid, &ag, &sid, &mname, &title, &cwd) == nil {
				projMeta[rollupTargetKey{mid, ag, sid}] = sessionMetaRow{machineName: mname, title: title, cwd: cwd}
			}
		}
		_ = pRows.Close()

		sessMeta := map[rollupTargetKey]sessionMetaRow{}
		sRows, err := conn.QueryContext(ctx, `SELECT machine_id, agent, session_id, COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(message,''), COALESCE(cwd,'') FROM sessions`)
		if err != nil {
			return err
		}
		for sRows.Next() {
			var mid, ag, sid, mname, display, msg, cwd string
			if sRows.Scan(&mid, &ag, &sid, &mname, &display, &msg, &cwd) == nil {
				best := pickBestSessionTitle(display, msg, cwd, sid)
				sessMeta[rollupTargetKey{mid, ag, sid}] = sessionMetaRow{machineName: mname, title: best, cwd: cwd}
			}
		}
		_ = sRows.Close()

		// 2) 单遍 GROUP BY 聚合所有 usage_events，同时构造 rollup_kind=0（独立会话）与 rollup_kind=1（主会话归并）。
		rows, err := conn.QueryContext(ctx, `
SELECT e.machine_id, e.agent, e.session_id, COALESCE(e.parent_session_id,''),
       e.model, e.prompt_tier,
       CASE WHEN e.reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(e.reported_cost_usd),0), COALESCE(SUM(e.cache_write_1h_tokens),0),
       COALESCE(SUM(e.input_tokens),0), COALESCE(SUM(e.output_tokens),0), COALESCE(SUM(e.reasoning_tokens),0),
       COALESCE(SUM(e.cache_write_tokens),0), COALESCE(SUM(e.cache_hit_tokens),0), COALESCE(COUNT(*),0),
       COALESCE(MIN(`+sqliteNormTSExpr("e.occurred_at")+`),''), COALESCE(MAX(`+sqliteNormTSExpr("e.occurred_at")+`),''),
       COALESCE(SUM(e.duration_ms),0), COALESCE(SUM(e.is_turn_start),0)
FROM usage_events e
WHERE e.session_id IS NOT NULL AND e.session_id != ''
GROUP BY e.machine_id, e.agent, e.session_id, COALESCE(e.parent_session_id,''), e.model, e.prompt_tier, has_rep`)
		if err != nil {
			return err
		}
		rawAcc := map[rollupTargetKey]*rollupAccumulator{}
		rootAcc := map[rollupTargetKey]*rollupAccumulator{}
		for rows.Next() {
			var mid, ag, sid, pid, model, minS, maxS string
			var tier, hasRep int
			var repCost float64
			var cw1h, in, outn, reason, cw, ch, n, durMs, turns int64
			if rows.Scan(&mid, &ag, &sid, &pid, &model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n, &minS, &maxS, &durMs, &turns) != nil {
				continue
			}
			if pid == sid {
				pid = ""
			}
			rk := rollupTargetKey{mid, ag, sid}
			ra := rawAcc[rk]
			if ra == nil {
				ra = newRollupAccumulator()
				rawAcc[rk] = ra
			}
			if pid != "" && ra.parentSID == "" {
				ra.parentSID = pid
			}
			ra.add(model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n, minS, maxS, durMs, turns)

			rootSID := sid
			if pid != "" {
				rootSID = pid
			}
			rootKey := rollupTargetKey{mid, ag, rootSID}
			rta := rootAcc[rootKey]
			if rta == nil {
				rta = newRollupAccumulator()
				rootAcc[rootKey] = rta
			}
			if pid != "" && sid != rootSID {
				rta.subIDs[sid] = struct{}{}
			}
			rta.add(model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n, minS, maxS, durMs, turns)
		}
		_ = rows.Close()

		// 2.5) 仅扫描稀疏局部索引命中的有计时行，计算每个会话精确的首字分位数与稳健峰值速度。
		tRows, tErr := conn.QueryContext(ctx, `
SELECT machine_id, agent, session_id, COALESCE(parent_session_id,''),
       output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE session_id IS NOT NULL AND session_id != '' AND `+timedRowsFilter)
		if tErr != nil {
			return tErr
		}
		for tRows.Next() {
			var mid, ag, sid, pid string
			var outn, reason, dur, ttft, stream int64
			if tRows.Scan(&mid, &ag, &sid, &pid, &outn, &reason, &dur, &ttft, &stream) != nil {
				continue
			}
			if pid == sid {
				pid = ""
			}
			if ra := rawAcc[rollupTargetKey{mid, ag, sid}]; ra != nil {
				ra.timing.Add(outn, reason, dur, ttft, stream)
			}
			rootSID := sid
			if pid != "" {
				rootSID = pid
			}
			if rta := rootAcc[rollupTargetKey{mid, ag, rootSID}]; rta != nil {
				rta.timing.Add(outn, reason, dur, ttft, stream)
			}
		}
		_ = tRows.Close()

		resolveMeta := func(k rollupTargetKey) (machineName, title, cwd string) {
			machineName = machineNames[k.machineID]
			sp := projMeta[k]
			ss := sessMeta[k]
			if machineName == "" {
				if sp.machineName != "" {
					machineName = sp.machineName
				} else if ss.machineName != "" {
					machineName = ss.machineName
				} else {
					machineName = k.machineID
				}
			}
			cwd = sp.cwd
			if cwd == "" {
				cwd = ss.cwd
			}
			title = pickBestSessionTitle(sp.title, ss.title, cwd, k.sessionID)
			title = fallbackSessionTitle(title, cwd, k.sessionID)
			return machineName, title, cwd
		}

		// 3) 在同一写事务内清空并批量写入 session_rollups、重建 FTS5 与落盘版本标记。
		if _, err := conn.ExecContext(ctx, `DELETE FROM session_rollups`); err != nil {
			return err
		}
		if s.ftsEnabled {
			if _, err := conn.ExecContext(ctx, `INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('delete-all')`); err != nil {
				return err
			}
		}
		stmt, err := conn.PrepareContext(ctx, `
INSERT INTO session_rollups(
  rollup_kind, machine_id, machine_name, agent, session_id, parent_session_id,
  title, cwd, models_json, models_text, first_at, last_at,
  duration_sec, turn_count, subagent_count,
  input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_hit_tokens,
  real_usage, cache_hit_rate, estimated_cost_usd, cache_saved_usd, priced, event_count,
  avg_ttft_ms, p50_ttft_ms, p90_ttft_ms, ttft_count, avg_tps, peak_tps, tps_mode, tps_count
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`)
		if err != nil {
			return err
		}
		defer stmt.Close()

		insertMap := func(kind int, m map[rollupTargetKey]*rollupAccumulator) error {
			for k, acc := range m {
				if acc.eventSum == 0 {
					continue
				}
				metrics, _ := finalizeMetricsFromCostMap(s.LookupModelPrice, acc.buckets)
				acc.timing.ApplyTo(&metrics)
				var durSec int64
				if acc.durMsSum > 0 {
					durSec = (acc.durMsSum + 500) / 1000
				} else if !acc.minAt.IsZero() && !acc.maxAt.IsZero() && acc.maxAt.After(acc.minAt) {
					durSec = int64(acc.maxAt.Sub(acc.minAt).Seconds())
				}
				turns := acc.turnSum
				if turns == 0 {
					turns = acc.eventSum
				}
				var subCount int64
				var parentSID string
				if kind == 1 {
					subCount = int64(len(acc.subIDs))
				} else {
					parentSID = acc.parentSID
				}
				machineName, title, cwd := resolveMeta(k)
				models := make([]string, 0, len(acc.models))
				for mn := range acc.models {
					models = append(models, mn)
				}
				sort.Strings(models)
				modelsJSONBytes, _ := json.Marshal(models)
				modelsText := strings.Join(models, " ")

				var cacheRate, costVal, savedVal, avgTPS, peakTPS interface{}
				var avgTTFT, p50TTFT, p90TTFT interface{}
				if metrics.CacheHitRate != nil {
					cacheRate = *metrics.CacheHitRate
				}
				if metrics.EstimatedCostUSD != nil {
					costVal = *metrics.EstimatedCostUSD
				}
				if metrics.CacheSavedUSD != nil {
					savedVal = *metrics.CacheSavedUSD
				}
				if metrics.AvgTTFTMs != nil {
					avgTTFT = *metrics.AvgTTFTMs
				}
				if metrics.P50TTFTMs != nil {
					p50TTFT = *metrics.P50TTFTMs
				}
				if metrics.P90TTFTMs != nil {
					p90TTFT = *metrics.P90TTFTMs
				}
				if metrics.AvgTPS != nil {
					avgTPS = *metrics.AvgTPS
				}
				if metrics.PeakTPS != nil {
					peakTPS = *metrics.PeakTPS
				}
				pricedInt := 0
				if metrics.Priced {
					pricedInt = 1
				}
				if _, err := stmt.ExecContext(ctx,
					kind, k.machineID, machineName, k.agent, k.sessionID, parentSID,
					title, cwd, string(modelsJSONBytes), modelsText,
					formatSQLiteTime(acc.minAt), formatSQLiteTime(acc.maxAt),
					durSec, turns, subCount,
					metrics.InputTokens, metrics.OutputTokens, metrics.ReasoningTokens,
					metrics.CacheWriteTokens, metrics.CacheHitTokens,
					metrics.RealUsage, cacheRate, costVal, savedVal, pricedInt, metrics.EventCount,
					avgTTFT, p50TTFT, p90TTFT, metrics.TTFTCount, avgTPS, peakTPS, metrics.TPSMode, metrics.TPSCount,
				); err != nil {
					return err
				}
			}
			return nil
		}
		if err := insertMap(0, rawAcc); err != nil {
			return err
		}
		if err := insertMap(1, rootAcc); err != nil {
			return err
		}
		if s.ftsEnabled {
			if _, err := conn.ExecContext(ctx, `INSERT INTO session_rollups_fts(session_rollups_fts) VALUES('rebuild')`); err != nil {
				return err
			}
		}
		return setSchemaMetaConn(ctx, conn, metaKeySessionRollups, metaValSessionRollups)
	})
}

// refreshSessionRollups 增量刷新受影响的独立会话（rollup_kind=0）与主会话归并行（rollup_kind=1）。
func (s *SQLiteStore) refreshSessionRollups(rawTargets, rootTargets map[rollupTargetKey]struct{}) {
	if len(rawTargets) == 0 && len(rootTargets) == 0 {
		return
	}
	tx, err := s.db.Begin()
	if err != nil {
		return
	}
	defer func() { _ = tx.Rollback() }()
	if err := s.recomputeRollupsTx(tx, rawTargets, rootTargets); err != nil {
		return
	}
	_ = tx.Commit()
}

func (s *SQLiteStore) recomputeRollupsTx(tx *sql.Tx, rawTargets, rootTargets map[rollupTargetKey]struct{}) error {
	for k := range rawTargets {
		if err := s.recomputeOneRollupTx(tx, 0, k); err != nil {
			return err
		}
	}
	for k := range rootTargets {
		if err := s.recomputeOneRollupTx(tx, 1, k); err != nil {
			return err
		}
	}
	return nil
}

func (s *SQLiteStore) recomputeOneRollupTx(tx *sql.Tx, kind int, k rollupTargetKey) error {
	var query string
	var args []interface{}
	if kind == 1 {
		// 使用 UNION ALL 分别命中 idx_usage_session_at 与 idx_usage_parent_sid，避免 OR 退化为全表扫描。
		query = `
SELECT e.model, e.prompt_tier,
       CASE WHEN e.reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(e.reported_cost_usd),0), COALESCE(SUM(e.cache_write_1h_tokens),0),
       COALESCE(SUM(e.input_tokens),0), COALESCE(SUM(e.output_tokens),0), COALESCE(SUM(e.reasoning_tokens),0),
       COALESCE(SUM(e.cache_write_tokens),0), COALESCE(SUM(e.cache_hit_tokens),0), COALESCE(COUNT(*),0),
       COALESCE(MIN(e.occurred_at),''), COALESCE(MAX(e.occurred_at),''),
       COALESCE(SUM(e.duration_ms),0), COALESCE(SUM(e.is_turn_start),0)
FROM (
  SELECT model, prompt_tier, reported_cost_usd, cache_write_1h_tokens,
         input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_hit_tokens,
         occurred_at, duration_ms, is_turn_start
  FROM usage_events
  WHERE machine_id = ? AND session_id = ? AND +agent = ?
  UNION ALL
  SELECT model, prompt_tier, reported_cost_usd, cache_write_1h_tokens,
         input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_hit_tokens,
         occurred_at, duration_ms, is_turn_start
  FROM usage_events
  WHERE machine_id = ? AND agent = ? AND parent_session_id = ? AND session_id != ?
) e
GROUP BY e.model, e.prompt_tier, has_rep`
		args = []interface{}{k.machineID, k.sessionID, k.agent, k.machineID, k.agent, k.sessionID, k.sessionID}
	} else {
		query = `
SELECT e.model, e.prompt_tier,
       CASE WHEN e.reported_cost_usd > 0 THEN 1 ELSE 0 END AS has_rep,
       COALESCE(SUM(e.reported_cost_usd),0), COALESCE(SUM(e.cache_write_1h_tokens),0),
       COALESCE(SUM(e.input_tokens),0), COALESCE(SUM(e.output_tokens),0), COALESCE(SUM(e.reasoning_tokens),0),
       COALESCE(SUM(e.cache_write_tokens),0), COALESCE(SUM(e.cache_hit_tokens),0), COALESCE(COUNT(*),0),
       COALESCE(MIN(e.occurred_at),''), COALESCE(MAX(e.occurred_at),''),
       COALESCE(SUM(e.duration_ms),0), COALESCE(SUM(e.is_turn_start),0)
FROM usage_events e
WHERE e.machine_id = ? AND e.session_id = ? AND +e.agent = ?
GROUP BY e.model, e.prompt_tier, has_rep`
		args = []interface{}{k.machineID, k.sessionID, k.agent}
	}

	rows, err := tx.Query(query, args...)
	if err != nil {
		return err
	}
	defer rows.Close()

	buckets := map[usageCostKey]usageCostBucket{}
	modelSet := map[string]struct{}{}
	var minAt, maxAt time.Time
	var durMsSum, turnSum, eventSum int64
	for rows.Next() {
		var model, minS, maxS string
		var tier, hasRep int
		var repCost float64
		var cw1h, in, outn, reason, cw, ch, n, durMs, turns int64
		if rows.Scan(&model, &tier, &hasRep, &repCost, &cw1h, &in, &outn, &reason, &cw, &ch, &n, &minS, &maxS, &durMs, &turns) != nil {
			continue
		}
		if model != "" && !isUnknownUsageModel(model) {
			modelSet[model] = struct{}{}
		}
		if t1, perr := time.Parse(time.RFC3339Nano, minS); perr == nil {
			if minAt.IsZero() || t1.Before(minAt) {
				minAt = t1.UTC()
			}
		}
		if t2, perr := time.Parse(time.RFC3339Nano, maxS); perr == nil {
			if maxAt.IsZero() || t2.After(maxAt) {
				maxAt = t2.UTC()
			}
		}
		durMsSum += durMs
		turnSum += turns
		eventSum += n
		addRowToCostMap(buckets, model, tier, hasRep == 1, repCost, cw1h, in, outn, reason, cw, ch, n)
	}
	_ = rows.Close()

	// 删除旧 FTS 行（如存在）再写入新汇总行。
	if err := s.deleteRollupRowTx(tx, kind, k); err != nil {
		return err
	}
	if eventSum == 0 {
		return nil
	}

	metrics, _ := finalizeMetricsFromCostMap(s.LookupModelPrice, buckets)
	// 按索引点查当前会话（含归并子代理）的有计时行，计算精确首字分位数与稳健峰值。
	timingAgg := &TimingAggregator{}
	var tSQL string
	var tArgs []interface{}
	if kind == 1 {
		tSQL = `
SELECT output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE machine_id = ? AND session_id = ? AND +agent = ? AND ` + timedRowsFilter + `
UNION ALL
SELECT output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE machine_id = ? AND agent = ? AND parent_session_id = ? AND session_id != ? AND ` + timedRowsFilter
		tArgs = []interface{}{k.machineID, k.sessionID, k.agent, k.machineID, k.agent, k.sessionID, k.sessionID}
	} else {
		tSQL = `
SELECT output_tokens, reasoning_tokens, duration_ms, ttft_ms, streaming_ms
FROM usage_events
WHERE machine_id = ? AND session_id = ? AND +agent = ? AND ` + timedRowsFilter
		tArgs = []interface{}{k.machineID, k.sessionID, k.agent}
	}
	if tRows, tErr := tx.Query(tSQL, tArgs...); tErr == nil {
		for tRows.Next() {
			var outn, reason, dur, ttft, stream int64
			if tRows.Scan(&outn, &reason, &dur, &ttft, &stream) == nil {
				timingAgg.Add(outn, reason, dur, ttft, stream)
			}
		}
		_ = tRows.Close()
	}
	timingAgg.ApplyTo(&metrics)

	var durSec int64
	if durMsSum > 0 {
		durSec = (durMsSum + 500) / 1000
	} else if !minAt.IsZero() && !maxAt.IsZero() && maxAt.After(minAt) {
		durSec = int64(maxAt.Sub(minAt).Seconds())
	}
	if turnSum == 0 {
		turnSum = eventSum
	}

	var subCount int64
	var parentSID string
	if kind == 1 {
		_ = tx.QueryRow(`
SELECT COUNT(DISTINCT session_id)
FROM usage_events
WHERE machine_id=? AND agent=? AND parent_session_id=? AND session_id != ?`,
			k.machineID, k.agent, k.sessionID, k.sessionID).Scan(&subCount)
	} else {
		_ = tx.QueryRow(`
SELECT COALESCE(MAX(NULLIF(parent_session_id,'')), '')
FROM usage_events
WHERE machine_id=? AND agent=? AND session_id=?`,
			k.machineID, k.agent, k.sessionID).Scan(&parentSID)
		if parentSID == k.sessionID {
			parentSID = ""
		}
	}

	machineName, title, cwd := s.lookupSessionMetaTx(tx, k.machineID, k.agent, k.sessionID)
	title = fallbackSessionTitle(title, cwd, k.sessionID)

	models := make([]string, 0, len(modelSet))
	for mn := range modelSet {
		models = append(models, mn)
	}
	sort.Strings(models)
	modelsJSONBytes, _ := json.Marshal(models)
	modelsText := strings.Join(models, " ")

	var cacheRate, costVal, savedVal, avgTPS, peakTPS interface{}
	var avgTTFT, p50TTFT, p90TTFT interface{}
	if metrics.CacheHitRate != nil {
		cacheRate = *metrics.CacheHitRate
	}
	if metrics.EstimatedCostUSD != nil {
		costVal = *metrics.EstimatedCostUSD
	}
	if metrics.CacheSavedUSD != nil {
		savedVal = *metrics.CacheSavedUSD
	}
	if metrics.AvgTTFTMs != nil {
		avgTTFT = *metrics.AvgTTFTMs
	}
	if metrics.P50TTFTMs != nil {
		p50TTFT = *metrics.P50TTFTMs
	}
	if metrics.P90TTFTMs != nil {
		p90TTFT = *metrics.P90TTFTMs
	}
	if metrics.AvgTPS != nil {
		avgTPS = *metrics.AvgTPS
	}
	if metrics.PeakTPS != nil {
		peakTPS = *metrics.PeakTPS
	}
	pricedInt := 0
	if metrics.Priced {
		pricedInt = 1
	}

	res, err := tx.Exec(`
INSERT INTO session_rollups(
  rollup_kind, machine_id, machine_name, agent, session_id, parent_session_id,
  title, cwd, models_json, models_text, first_at, last_at,
  duration_sec, turn_count, subagent_count,
  input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_hit_tokens,
  real_usage, cache_hit_rate, estimated_cost_usd, cache_saved_usd, priced, event_count,
  avg_ttft_ms, p50_ttft_ms, p90_ttft_ms, ttft_count, avg_tps, peak_tps, tps_mode, tps_count
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		kind, k.machineID, machineName, k.agent, k.sessionID, parentSID,
		title, cwd, string(modelsJSONBytes), modelsText,
		formatSQLiteTime(minAt), formatSQLiteTime(maxAt),
		durSec, turnSum, subCount,
		metrics.InputTokens, metrics.OutputTokens, metrics.ReasoningTokens,
		metrics.CacheWriteTokens, metrics.CacheHitTokens,
		metrics.RealUsage, cacheRate, costVal, savedVal, pricedInt, metrics.EventCount,
		avgTTFT, p50TTFT, p90TTFT, metrics.TTFTCount, avgTPS, peakTPS, metrics.TPSMode, metrics.TPSCount,
	)
	if err != nil {
		return err
	}
	if s.ftsEnabled {
		if rowID, lErr := res.LastInsertId(); lErr == nil && rowID > 0 {
			_, _ = tx.Exec(`
INSERT INTO session_rollups_fts(rowid, title, cwd, models_text, machine_name, session_id)
VALUES(?,?,?,?,?,?)`, rowID, title, cwd, modelsText, machineName, k.sessionID)
		}
	}
	return nil
}

func (s *SQLiteStore) deleteRollupRowTx(tx *sql.Tx, kind int, k rollupTargetKey) error {
	if s.ftsEnabled {
		var rowID int64
		var title, cwd, modelsText, machineName, sid string
		err := tx.QueryRow(`
SELECT rowid, title, cwd, models_text, machine_name, session_id
FROM session_rollups
WHERE rollup_kind=? AND machine_id=? AND agent=? AND session_id=?`,
			kind, k.machineID, k.agent, k.sessionID).Scan(&rowID, &title, &cwd, &modelsText, &machineName, &sid)
		if err == nil && rowID > 0 {
			_, _ = tx.Exec(`
INSERT INTO session_rollups_fts(session_rollups_fts, rowid, title, cwd, models_text, machine_name, session_id)
VALUES('delete',?,?,?,?,?,?)`, rowID, title, cwd, modelsText, machineName, sid)
		}
	}
	_, err := tx.Exec(`
DELETE FROM session_rollups
WHERE rollup_kind=? AND machine_id=? AND agent=? AND session_id=?`,
		kind, k.machineID, k.agent, k.sessionID)
	return err
}

func (s *SQLiteStore) lookupSessionMetaTx(tx *sql.Tx, machineID, agent, sessionID string) (machineName, title, cwd string) {
	_ = tx.QueryRow(`SELECT COALESCE(machine_name,'') FROM machines WHERE machine_id=?`, machineID).Scan(&machineName)
	var spName, spTitle, spCwd string
	_ = tx.QueryRow(`SELECT COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(cwd,'') FROM session_projects WHERE machine_id=? AND agent=? AND session_id=?`,
		machineID, agent, sessionID).Scan(&spName, &spTitle, &spCwd)
	var ssName, ssTitle, ssMsg, ssCwd string
	_ = tx.QueryRow(`SELECT COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(message,''), COALESCE(cwd,'') FROM sessions WHERE machine_id=? AND agent=? AND session_id=?`,
		machineID, agent, sessionID).Scan(&ssName, &ssTitle, &ssMsg, &ssCwd)
	if machineName == "" {
		if spName != "" {
			machineName = spName
		} else if ssName != "" {
			machineName = ssName
		} else {
			machineName = machineID
		}
	}
	cwd = spCwd
	if cwd == "" {
		cwd = ssCwd
	}
	title = pickBestSessionTitle(spTitle, ssMsg, cwd, sessionID)
	title = pickBestSessionTitle(title, ssTitle, cwd, sessionID)
	return machineName, title, cwd
}

func (s *SQLiteStore) lookupSessionMetaDB(machineID, agent, sessionID string) (machineName, title, cwd string) {
	rdb := s.rdb()
	_ = rdb.QueryRow(`SELECT COALESCE(machine_name,'') FROM machines WHERE machine_id=?`, machineID).Scan(&machineName)
	var spName, spTitle, spCwd string
	_ = rdb.QueryRow(`SELECT COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(cwd,'') FROM session_projects WHERE machine_id=? AND agent=? AND session_id=?`,
		machineID, agent, sessionID).Scan(&spName, &spTitle, &spCwd)
	var ssName, ssTitle, ssMsg, ssCwd string
	_ = rdb.QueryRow(`SELECT COALESCE(machine_name,''), COALESCE(display_name,''), COALESCE(message,''), COALESCE(cwd,'') FROM sessions WHERE machine_id=? AND agent=? AND session_id=?`,
		machineID, agent, sessionID).Scan(&ssName, &ssTitle, &ssMsg, &ssCwd)
	if machineName == "" {
		if spName != "" {
			machineName = spName
		} else if ssName != "" {
			machineName = ssName
		} else {
			machineName = machineID
		}
	}
	cwd = spCwd
	if cwd == "" {
		cwd = ssCwd
	}
	title = pickBestSessionTitle(spTitle, ssMsg, cwd, sessionID)
	title = pickBestSessionTitle(title, ssTitle, cwd, sessionID)
	return machineName, title, cwd
}

// ListSessionHistory 从物化表 session_rollups + FTS5 毫秒级分页检索全量历史会话。
func (s *SQLiteStore) ListSessionHistory(q apitypes.SessionHistoryQuery) apitypes.SessionHistoryResponse {
	limit := q.Limit
	if limit <= 0 {
		limit = 30
	}
	if limit > 100 {
		limit = 100
	}
	offset := q.Offset
	if offset < 0 {
		offset = 0
	}
	kind := 0
	if q.RollupSubagents {
		kind = 1
	}

	where := []string{"r.rollup_kind = ?"}
	args := []interface{}{kind}
	if mid := strings.TrimSpace(q.MachineID); mid != "" {
		where = append(where, "r.machine_id = ?")
		args = append(args, mid)
	}
	if ag := strings.ToLower(strings.TrimSpace(q.Agent)); ag != "" {
		where = append(where, "r.agent = ?")
		args = append(args, ag)
	}
	if !q.From.IsZero() {
		where, args = appendTimeBoundLower(where, args, "r.last_at", q.From)
	}
	if !q.To.IsZero() {
		where, args = appendTimeBoundUpper(where, args, "r.first_at", q.To)
	}

	kw := strings.TrimSpace(q.Query)
	if kw != "" {
		if s.ftsEnabled && utf8.RuneCountInString(kw) >= 3 {
			// FTS5 trigram 精确子串短语查询（引号转义防止语法报错）。
			ftsTerm := `"` + strings.ReplaceAll(kw, `"`, `""`) + `"`
			where = append(where, "r.rowid IN (SELECT rowid FROM session_rollups_fts WHERE session_rollups_fts MATCH ?)")
			args = append(args, ftsTerm)
		} else {
			like := "%" + strings.ToLower(kw) + "%"
			where = append(where, "(LOWER(r.title) LIKE ? OR LOWER(r.cwd) LIKE ? OR LOWER(r.models_text) LIKE ? OR LOWER(r.machine_name) LIKE ? OR LOWER(r.session_id) LIKE ?)")
			args = append(args, like, like, like, like, like)
		}
	}

	clause := " WHERE " + strings.Join(where, " AND ")
	rdb := s.rdb()
	var total int
	_ = rdb.QueryRow(`SELECT COUNT(*) FROM session_rollups r`+clause, args...).Scan(&total)

	orderBy := "r.last_at DESC, r.session_id ASC"
	switch normalizeHistorySort(q.Sort) {
	case "real_usage":
		orderBy = "r.real_usage DESC, r.last_at DESC"
	case "cost":
		orderBy = "COALESCE(r.estimated_cost_usd, -1) DESC, r.real_usage DESC"
	case "duration":
		orderBy = "r.duration_sec DESC, r.last_at DESC"
	case "tps":
		// 无速度数据（NULL）永远排在末尾，确保排序直观。
		orderBy = "CASE WHEN r.avg_tps IS NULL THEN 1 ELSE 0 END ASC, r.avg_tps DESC, r.last_at DESC"
	}

	queryArgs := append(append([]interface{}{}, args...), limit, offset)
	rows, err := rdb.Query(`
SELECT r.machine_id, COALESCE(NULLIF(mac.machine_name,''), r.machine_name, r.machine_id),
       r.agent, r.session_id, r.parent_session_id, r.title, r.cwd, r.models_json,
       r.first_at, r.last_at, r.duration_sec, r.turn_count, r.subagent_count,
       r.input_tokens, r.output_tokens, r.reasoning_tokens, r.cache_write_tokens, r.cache_hit_tokens,
       r.real_usage, r.cache_hit_rate, r.estimated_cost_usd, r.cache_saved_usd, r.priced, r.event_count,
       r.avg_ttft_ms, r.p50_ttft_ms, r.p90_ttft_ms, r.ttft_count, r.avg_tps, r.peak_tps, r.tps_mode, r.tps_count
FROM session_rollups r
LEFT JOIN machines mac ON mac.machine_id = r.machine_id`+clause+`
ORDER BY `+orderBy+`
LIMIT ? OFFSET ?`, queryArgs...)
	if err != nil {
		return apitypes.SessionHistoryResponse{
			Items:  []apitypes.SessionHistoryItem{},
			Total:  0,
			Limit:  limit,
			Offset: offset,
		}
	}
	defer rows.Close()

	items := make([]apitypes.SessionHistoryItem, 0, limit)
	for rows.Next() {
		var it apitypes.SessionHistoryItem
		var modelsJSON, firstS, lastS string
		var cacheRate, cost, saved, avgTPS, peakTPS sql.NullFloat64
		var avgTTFT, p50TTFT, p90TTFT sql.NullInt64
		var priced int
		if err := rows.Scan(
			&it.MachineID, &it.MachineName, &it.Agent, &it.SessionID, &it.ParentSessionID,
			&it.Title, &it.Cwd, &modelsJSON, &firstS, &lastS,
			&it.DurationSec, &it.TurnCount, &it.SubagentCount,
			&it.InputTokens, &it.OutputTokens, &it.ReasoningTokens,
			&it.CacheWriteTokens, &it.CacheHitTokens, &it.RealUsage,
			&cacheRate, &cost, &saved, &priced, &it.EventCount,
			&avgTTFT, &p50TTFT, &p90TTFT, &it.TTFTCount, &avgTPS, &peakTPS, &it.TPSMode, &it.TPSCount,
		); err != nil {
			continue
		}
		if modelsJSON != "" {
			_ = json.Unmarshal([]byte(modelsJSON), &it.Models)
		}
		if it.Models == nil {
			it.Models = []string{}
		}
		it.FirstAt, _ = time.Parse(time.RFC3339Nano, firstS)
		it.LastAt, _ = time.Parse(time.RFC3339Nano, lastS)
		if cacheRate.Valid {
			v := cacheRate.Float64
			it.CacheHitRate = &v
		}
		if cost.Valid {
			v := cost.Float64
			it.EstimatedCostUSD = &v
		}
		if saved.Valid && saved.Float64 > 0 {
			v := saved.Float64
			it.CacheSavedUSD = &v
		}
		if avgTTFT.Valid {
			v := avgTTFT.Int64
			it.AvgTTFTMs = &v
		}
		if p50TTFT.Valid {
			v := p50TTFT.Int64
			it.P50TTFTMs = &v
		}
		if p90TTFT.Valid {
			v := p90TTFT.Int64
			it.P90TTFTMs = &v
		}
		if avgTPS.Valid {
			v := avgTPS.Float64
			it.AvgTPS = &v
		}
		if peakTPS.Valid {
			v := peakTPS.Float64
			it.PeakTPS = &v
		}
		it.Priced = priced == 1
		items = append(items, it)
	}
	return apitypes.SessionHistoryResponse{
		Items:   items,
		Total:   total,
		Limit:   limit,
		Offset:  offset,
		HasMore: offset+len(items) < total,
	}
}
