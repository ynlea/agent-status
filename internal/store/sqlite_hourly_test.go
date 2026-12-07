package store

import (
	"database/sql"
	"fmt"
	"math"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestHourlyRollupExactnessAndConcurrentReads(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "hourly.db")
	st, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if st.readDB == nil {
		t.Fatalf("expected separate readDB pool for file-backed SQLite")
	}

	// 覆盖跨日、跨时区（UTC+8）、整点毫秒边界（:00:00.123456Z）、多设备/多代理/多模型。
	events := []apitypes.UsageEvent{
		{
			DedupeKey: "e1", Agent: "claude", Model: "claude-sonnet-4-5", SessionID: "s1",
			OccurredAt: time.Date(2026, 12, 1, 15, 30, 0, 0, time.UTC), // UTC+8 -> 12-01 23:30
			InputTokens: 1000, OutputTokens: 200, CacheHitTokens: 4000,
		},
		{
			DedupeKey: "e2", Agent: "claude", Model: "claude-sonnet-4-5", SessionID: "s1",
			OccurredAt: time.Date(2026, 12, 1, 16, 0, 0, 123456000, time.UTC), // UTC+8 -> 12-02 00:00.123
			InputTokens: 1500, OutputTokens: 300, CacheHitTokens: 6000,
		},
		{
			DedupeKey: "e3", Agent: "codex", Model: "gpt-5", SessionID: "s2",
			OccurredAt: time.Date(2026, 12, 2, 10, 45, 0, 0, time.UTC), // UTC+8 -> 12-02 18:45
			InputTokens: 2000, OutputTokens: 500,
		},
		{
			DedupeKey: "e4", Agent: "antigravity", Model: "gemini-2.5-pro", SessionID: "s3",
			OccurredAt: time.Date(2026, 12, 3, 2, 15, 30, 0, time.UTC), // UTC+8 -> 12-03 10:15
			InputTokens: 3000, OutputTokens: 600,
		},
	}
	acc, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "笔记本#家", Platform: "linux",
		ReportedAt: time.Now().UTC(),
		Events:     events,
	})
	if acc != len(events) {
		t.Fatalf("accepted=%d want %d", acc, len(events))
	}

	// 非整点起止窗口（同时触发首尾边缘明细 + 中间整点物化表）。
	q := apitypes.UsageQuery{
		From:        time.Date(2026, 12, 1, 15, 15, 0, 0, time.UTC),
		To:          time.Date(2026, 12, 3, 2, 30, 0, 0, time.UTC),
		TZOffsetMin: 480,
	}
	fastSum := st.UsageSummary(q)
	rawSum := finalizeSummaryFromCostMap(st.LookupModelPrice, q, st.aggregateCostBucketsRaw(q))
	if fastSum.RealUsage != rawSum.RealUsage || fastSum.EventCount != rawSum.EventCount || fastSum.InputTokens != rawSum.InputTokens {
		t.Fatalf("summary mismatch: fast=%+v raw=%+v", fastSum, rawSum)
	}
	if fastSum.EventCount != 4 {
		t.Fatalf("expected 4 events, got %d", fastSum.EventCount)
	}

	// 验证精确整点起点不会因 RFC3339Nano '.' < 'Z' 漏掉 :00:00.123456Z 事件。
	exactFrom := apitypes.UsageQuery{
		From:        time.Date(2026, 12, 1, 16, 0, 0, 0, time.UTC),
		To:          time.Date(2026, 12, 3, 3, 0, 0, 0, time.UTC),
		TZOffsetMin: 480,
	}
	exactSum := st.UsageSummary(exactFrom)
	if exactSum.EventCount != 3 {
		t.Fatalf("exact hour boundary missed sub-second event: got %d want 3", exactSum.EventCount)
	}

	// 验证全部 breakdown 维度与时区偏移（UTC+8 应分到 12-01、12-02、12-03 三天）。
	byDay := st.UsageBreakdown(apitypes.UsageQuery{
		From: q.From, To: q.To, GroupBy: "day", TZOffsetMin: 480,
	})
	if len(byDay.Groups) != 3 || byDay.Groups[0].Key != "2026-12-01" || byDay.Groups[1].Key != "2026-12-02" || byDay.Groups[2].Key != "2026-12-03" {
		t.Fatalf("unexpected day groups: %+v", byDay.Groups)
	}
	byMachine := st.UsageBreakdown(apitypes.UsageQuery{
		From: q.From, To: q.To, GroupBy: "machine", TZOffsetMin: 480,
	})
	if len(byMachine.Groups) != 1 || byMachine.Groups[0].Key != "笔记本#家" || byMachine.Groups[0].RealUsage != fastSum.RealUsage {
		t.Fatalf("unexpected machine groups: %+v", byMachine.Groups)
	}

	// 并发读写压测（验证 readDB 多连接 + 写连接无竞态/无锁死）。
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 10; j++ {
				_ = st.UsageSummary(q)
				_ = st.UsageBreakdown(apitypes.UsageQuery{From: q.From, To: q.To, GroupBy: "day", TZOffsetMin: 480})
				_ = st.UsageBreakdown(apitypes.UsageQuery{From: q.From, To: q.To, GroupBy: "agent", TZOffsetMin: 480})
				_ = st.UsageBreakdown(apitypes.UsageQuery{From: q.From, To: q.To, GroupBy: "session", TZOffsetMin: 480})
			}
		}()
	}
	wg.Wait()
}

func TestLegacyMigrationAndInterruptedRebuildRecovery(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "legacy.db")

	// 1. 构造早期版本 SQLite 数据库：没有 schema_meta、session_rollups 缺少 cache_saved_usd 与计时列、
	// usage_hourly_rollups 缺少计时列，且已有旧数据行和混格式 RFC3339Nano 时间戳。
	rawDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	legacySchema := `
CREATE TABLE machines (
  machine_id   TEXT PRIMARY KEY,
  machine_name TEXT NOT NULL,
  platform     TEXT NOT NULL,
  online       INTEGER NOT NULL,
  last_seen_at TEXT NOT NULL
);
CREATE TABLE sessions (
  machine_id   TEXT NOT NULL,
  agent        TEXT NOT NULL,
  session_id   TEXT NOT NULL,
  machine_name TEXT,
  display_name TEXT,
  state        TEXT NOT NULL,
  message      TEXT,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (machine_id, agent, session_id)
);
CREATE TABLE history (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  machine_id   TEXT NOT NULL,
  machine_name TEXT,
  agent        TEXT NOT NULL,
  session_id   TEXT NOT NULL,
  display_name TEXT,
  from_state   TEXT,
  to_state     TEXT NOT NULL,
  message      TEXT,
  at           TEXT NOT NULL
);
CREATE TABLE usage_events (
  dedupe_key          TEXT PRIMARY KEY,
  machine_id          TEXT NOT NULL,
  agent               TEXT NOT NULL,
  model               TEXT NOT NULL,
  session_id          TEXT,
  occurred_at         TEXT NOT NULL,
  input_tokens        INTEGER NOT NULL DEFAULT 0,
  output_tokens       INTEGER NOT NULL DEFAULT 0,
  reasoning_tokens    INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens  INTEGER NOT NULL DEFAULT 0,
  cache_hit_tokens    INTEGER NOT NULL DEFAULT 0,
  created_at          TEXT NOT NULL,
  duration_ms         INTEGER NOT NULL DEFAULT 0,
  ttft_ms             INTEGER NOT NULL DEFAULT 0,
  streaming_ms        INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE model_prices (
  model_id             TEXT PRIMARY KEY,
  input_per_mtok       REAL NOT NULL,
  output_per_mtok      REAL NOT NULL,
  cache_read_per_mtok  REAL NOT NULL,
  cache_write_per_mtok REAL NOT NULL,
  currency             TEXT NOT NULL DEFAULT 'USD',
  source               TEXT NOT NULL DEFAULT 'bundled',
  updated_at           TEXT NOT NULL
);
CREATE TABLE machine_commands (
  id            TEXT PRIMARY KEY,
  machine_id    TEXT NOT NULL,
  app           TEXT NOT NULL,
  type          TEXT NOT NULL,
  payload_json  TEXT NOT NULL,
  status        TEXT NOT NULL,
  error_message TEXT NOT NULL DEFAULT '',
  created_at    TEXT NOT NULL,
  started_at    TEXT,
  finished_at   TEXT,
  lease_until   TEXT
);
CREATE TABLE session_rollups (
  rollup_kind        INTEGER NOT NULL,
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
  priced             INTEGER NOT NULL DEFAULT 0,
  event_count        INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (rollup_kind, machine_id, agent, session_id)
);
CREATE TABLE usage_hourly_rollups (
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
INSERT INTO usage_events(
  dedupe_key, machine_id, agent, model, session_id, occurred_at,
  input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_hit_tokens,
  created_at, duration_ms, ttft_ms, streaming_ms
) VALUES
  ('m1:old1', 'm1', 'claude', 'claude-sonnet-4-6', 's-old', '2026-12-01T16:00:00Z', 1000, 400, 0, 0, 100000, '2026-12-01T16:00:00Z', 5000, 1000, 4000),
  ('m1:old2', 'm1', 'claude', 'claude-sonnet-4-6', 's-old', '2026-12-01T16:00:00.25Z', 1000, 400, 0, 0, 100000, '2026-12-01T16:00:00.25Z', 5000, 1000, 4000);
INSERT INTO session_rollups(
  rollup_kind, machine_id, agent, session_id, first_at, last_at, real_usage, event_count
) VALUES(1, 'm1', 'claude', 's-old', '2026-12-01T16:00:00Z', '2026-12-01T16:00:00.25Z', 202800, 2);
INSERT INTO usage_hourly_rollups(
  hour_utc, machine_id, agent, model, input_tokens, output_tokens, cache_hit_tokens, event_count
) VALUES('2026-12-01T16', 'm1', 'claude', 'claude-sonnet-4-6', 2000, 800, 200000, 2);
`
	if _, err := rawDB.Exec(legacySchema); err != nil {
		t.Fatalf("seed legacy db: %v", err)
	}
	_ = rawDB.Close()

	// 2. 首次用 NewSQLite 打开：自动补列、归一化历史时间戳并重建两张汇总表。
	st, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("NewSQLite on legacy db failed: %v", err)
	}
	hist := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Limit: 10})
	if len(hist.Items) != 1 || hist.Items[0].CacheSavedUSD == nil || *hist.Items[0].CacheSavedUSD <= 0 || hist.Items[0].AvgTTFTMs == nil || *hist.Items[0].AvgTTFTMs != 1000 {
		t.Fatalf("expected rebuilt legacy session rollup with cache_saved_usd & timing, got %+v", hist.Items)
	}
	// 验证时间戳已规整且整秒上界 16:00:00Z 仅命中 old1、不误含 old2 (.25Z)！
	tWhole := time.Date(2026, 12, 1, 16, 0, 0, 0, time.UTC)
	wholeOnly := st.UsageSummary(apitypes.UsageQuery{From: tWhole.Add(-time.Hour), To: tWhole})
	if wholeOnly.EventCount != 1 {
		t.Fatalf("expected To=16:00:00Z to exclude 16:00:00.25Z, got EventCount=%d", wholeOnly.EventCount)
	}
	_ = st.Close()

	// 3. 模拟中断恢复：列已存在（重启时 ALTER TABLE 会遇到 duplicate column name），
	// 但汇总行仍残缺且 schema_meta 版本未写入/过期——下次启动必须自动重试完成重建！
	rawDB2, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := rawDB2.Exec(`
UPDATE session_rollups SET cache_saved_usd = NULL, avg_ttft_ms = NULL, avg_tps = NULL;
UPDATE usage_hourly_rollups SET ttft_sum_ms = 0, ttft_count = 0, stream_out_tokens = 0, stream_ms = 0, stream_count = 0;
DELETE FROM schema_meta WHERE key IN ('session_rollups_version', 'hourly_rollups_version');
`); err != nil {
		t.Fatal(err)
	}
	_ = rawDB2.Close()

	st2, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("NewSQLite recovery restart failed: %v", err)
	}
	defer st2.Close()
	hist2 := st2.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Limit: 10})
	if len(hist2.Items) != 1 || hist2.Items[0].CacheSavedUSD == nil || *hist2.Items[0].CacheSavedUSD <= 0 || hist2.Items[0].AvgTTFTMs == nil || *hist2.Items[0].AvgTTFTMs != 1000 {
		t.Fatalf("expected interrupted session_rollups rebuild to recover on restart, got %+v", hist2.Items)
	}
	var ttftSum, ttftCnt int64
	if err := st2.db.QueryRow(`SELECT ttft_sum_ms, ttft_count FROM usage_hourly_rollups WHERE hour_utc='2026-12-01T16'`).Scan(&ttftSum, &ttftCnt); err != nil {
		t.Fatal(err)
	}
	if ttftSum != 2000 || ttftCnt != 2 {
		t.Fatalf("expected interrupted usage_hourly_rollups rebuild to recover, got ttftSum=%d ttftCnt=%d", ttftSum, ttftCnt)
	}
}

func TestSubSecondTimestampBoundariesAndMixedLegacyRows(t *testing.T) {
	sq, err := NewSQLite(filepath.Join(t.TempDir(), "ts_bounds.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()

	tWhole := time.Date(2026, 12, 1, 16, 0, 0, 0, time.UTC)
	t123 := tWhole.Add(123 * time.Millisecond)
	t500 := tWhole.Add(500 * time.Millisecond)

	// 故意插入原始混格式行（"16:00:00Z"、"16:00:00.123Z"、30 位定长 .500000000Z）测试 SQL 比较对混存行的兼容性。
	_, err = sq.db.Exec(`
INSERT INTO usage_events(
  dedupe_key, machine_id, agent, model, session_id, occurred_at,
  input_tokens, output_tokens, duration_ms, ttft_ms, streaming_ms, created_at
) VALUES
  ('k0', 'm1', 'claude', 'claude-sonnet-4-6', 's1', '2026-12-01T16:00:00Z', 100, 50, 2000, 500, 1500, '2026-12-01T16:00:00Z'),
  ('k1', 'm1', 'claude', 'claude-sonnet-4-6', 's1', '2026-12-01T16:00:00.123Z', 200, 50, 2000, 600, 1400, '2026-12-01T16:00:00.123Z'),
  ('k2', 'm1', 'claude', 'claude-sonnet-4-6', 's1', '2026-12-01T16:00:00.500000000Z', 400, 50, 2000, 700, 1300, '2026-12-01T16:00:00.500000000Z')
`)
	if err != nil {
		t.Fatal(err)
	}
	if err := sq.RebuildHourlyRollups(); err != nil {
		t.Fatal(err)
	}

	// 1. From = 16:00:00Z（整秒）应命中全部 3 条。
	s1 := sq.UsageSummary(apitypes.UsageQuery{From: tWhole, To: tWhole.Add(2 * time.Hour)})
	if s1.EventCount != 3 || s1.InputTokens != 700 {
		t.Fatalf("From=wholeSec missed subsec rows: %+v", s1)
	}
	// 2. To = 16:00:00Z（整秒上界，触发 endEdgeTo！）必须只命中 k0，绝不能误含 .123Z 或 .500Z！
	s2 := sq.UsageSummary(apitypes.UsageQuery{From: tWhole.Add(-2 * time.Hour), To: tWhole})
	if s2.EventCount != 1 || s2.InputTokens != 100 || s2.AvgTTFTMs == nil || *s2.AvgTTFTMs != 500 {
		t.Fatalf("To=wholeSec leaked subsec rows: %+v", s2)
	}
	// 3. 精确亚秒区间 [16:00:00.100Z, 16:00:00.200Z] 只命中 k1 (.123Z)。
	s3 := sq.UsageSummary(apitypes.UsageQuery{From: tWhole.Add(100 * time.Millisecond), To: tWhole.Add(200 * time.Millisecond)})
	if s3.EventCount != 1 || s3.InputTokens != 200 {
		t.Fatalf("subsec window mismatch: %+v", s3)
	}
	// 4. ListUsageEvents & UsageInsight 同样精确遵守 To=16:00:00Z 上界。
	evRes, err := sq.ListUsageEvents(apitypes.UsageEventsQuery{From: tWhole.Add(-2 * time.Hour), To: tWhole, Limit: 10})
	if err != nil || len(evRes.Items) != 1 || evRes.Items[0].DedupeKey != "k0" {
		t.Fatalf("ListUsageEvents whole-sec upper bound mismatch: err=%v items=%+v", err, evRes.Items)
	}
	ins := sq.UsageInsight(apitypes.UsageInsightQuery{Kind: "model", Key: "claude-sonnet-4-6", From: tWhole.Add(-2 * time.Hour), To: t123})
	if ins.Summary.EventCount != 2 || ins.Summary.InputTokens != 300 {
		t.Fatalf("UsageInsight subsec upper bound mismatch: %+v", ins.Summary)
	}
	_ = t500
}

func TestTimingBackfillConsistencyAndHourlyResolveCallSpeedParity(t *testing.T) {
	t0 := time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)

	// 1. 回填三元组一致性：旧记录 duration_ms=2000，回填/补丁 ttft_ms=3000 绝不能写出 ttft_ms > duration_ms。
	runBackfill := func(t *testing.T, st Store) {
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:  "m1",
			ReportedAt: t0,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey: "bf-dedupe", Agent: "claude", Model: "claude-sonnet-4-6", SessionID: "s1",
					OccurredAt: t0, InputTokens: 1000, OutputTokens: 300, DurationMs: 2000,
				},
				{
					DedupeKey: "bf-patch", Agent: "claude", Model: "claude-sonnet-4-6", SessionID: "s1",
					OccurredAt: t0.Add(30 * time.Second), InputTokens: 1000, OutputTokens: 400, DurationMs: 1500,
				},
			},
		})
		// dedupe 回填（不带 duration，仅带更大 ttft=3000）+ OTel patch 回填（带 ttft=2500, streaming=2000, duration=4500）
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:  "m1",
			ReportedAt: t0.Add(time.Minute),
			Events: []apitypes.UsageEvent{{
				DedupeKey: "bf-dedupe", Agent: "claude", Model: "claude-sonnet-4-6", SessionID: "s1",
				OccurredAt: t0, InputTokens: 1000, OutputTokens: 300, TTFTMs: 3000,
			}},
			TimingPatches: []apitypes.UsageTimingPatch{{
				Agent: "claude", Model: "claude-sonnet-4-6", SessionID: "s1",
				OccurredAt: t0.Add(31 * time.Second), OutputTokens: 400, DurationMs: 4500, TTFTMs: 2500, StreamingMs: 2000,
			}},
		})
		evs, err := st.ListUsageEvents(apitypes.UsageEventsQuery{MachineID: "m1", Limit: 10})
		if err != nil || len(evs.Items) != 2 {
			t.Fatalf("list events err=%v len=%d", err, len(evs.Items))
		}
		for _, it := range evs.Items {
			if it.TTFTMs > it.DurationMs {
				t.Fatalf("invariant violated: ttft_ms (%d) > duration_ms (%d) on %s", it.TTFTMs, it.DurationMs, it.DedupeKey)
			}
			if it.TTFTMs+it.StreamingMs > it.DurationMs {
				t.Fatalf("invariant violated: ttft+stream (%d+%d) > duration (%d) on %s", it.TTFTMs, it.StreamingMs, it.DurationMs, it.DedupeKey)
			}
		}
	}
	t.Run("backfill-memory", func(t *testing.T) { runBackfill(t, NewMemory(50)) })
	t.Run("backfill-sqlite", func(t *testing.T) {
		sq, err := NewSQLite(filepath.Join(t.TempDir(), "bf.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer sq.Close()
		runBackfill(t, sq)
	})

	// 2. 小时物化表公式 vs ResolveCallSpeed / TimingAggregator 一致性：
	//    包含全缓冲瞬发小时（验证 bufferedTTFT 兜底）及异常 ttft > dur 行（验证 ttft>dur 保护）。
	sq, err := NewSQLite(filepath.Join(t.TempDir(), "hourly_parity.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()
	_, err = sq.db.Exec(`
INSERT INTO usage_events(
  dedupe_key, machine_id, agent, model, session_id, occurred_at,
  input_tokens, output_tokens, duration_ms, ttft_ms, streaming_ms, created_at
) VALUES
  ('buf1', 'm1', 'claude', 'claude-sonnet-4-6', 's-buf', '2026-12-02T10:15:00.000000000Z', 1000, 800, 20000, 19600, 400, '2026-12-02T10:15:00.000000000Z'),
  ('bad1', 'm1', 'codex',  'gpt-5-4',           's-bad', '2026-12-02T11:15:00.000000000Z', 1000, 500, 2000,  5000,  1000, '2026-12-02T11:15:00.000000000Z')
`)
	if err != nil {
		t.Fatal(err)
	}
	if err := sq.RebuildHourlyRollups(); err != nil {
		t.Fatal(err)
	}
	// 用 group_by=hour 走 usageBreakdownFast（仅使用小时物化表平均值，不走 enrichBreakdownTiming）。
	bd := sq.UsageBreakdown(apitypes.UsageQuery{
		From:    time.Date(2026, 12, 2, 9, 0, 0, 0, time.UTC),
		To:      time.Date(2026, 12, 2, 13, 0, 0, 0, time.UTC),
		GroupBy: "hour",
	})
	if len(bd.Groups) != 2 {
		t.Fatalf("expected 2 hour groups, got %+v", bd.Groups)
	}
	// 小时 10：唯一缓冲瞬发样本应回退 bufferedTTFT = 19600，TPS = whole 40.0。
	g10 := bd.Groups[0]
	if g10.AvgTTFTMs == nil || *g10.AvgTTFTMs != 19600 || g10.TPSMode != "whole" || g10.AvgTPS == nil || math.Abs(*g10.AvgTPS-40.0) > 0.1 {
		t.Fatalf("buffered-only hour diverged from ResolveCallSpeed: %+v", g10)
	}
	// 小时 11：异常 ttft=5000 > dur=2000 应触发保护 -> dur=5000, stream=0, whole TPS = 500 / 5s = 100.0。
	g11 := bd.Groups[1]
	if g11.AvgTTFTMs == nil || *g11.AvgTTFTMs != 5000 || g11.TPSMode != "whole" || g11.TotalDurationMs != 5000 || g11.AvgTPS == nil || math.Abs(*g11.AvgTPS-100.0) > 0.1 {
		t.Fatalf("ttft>dur hour diverged from ResolveCallSpeed: %+v", g11)
	}
}

func TestRebuildSessionRollupsConcurrentAtomicity(t *testing.T) {
	sq, err := NewSQLite(filepath.Join(t.TempDir(), "rollup_race.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()

	base := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	const totalSessions = 30
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < totalSessions; i++ {
			sq.ApplyUsageReport(apitypes.UsageReportRequest{
				MachineID:   "m1",
				MachineName: "Node1",
				Platform:    "linux",
				ReportedAt:  base.Add(time.Duration(i) * time.Second),
				Events: []apitypes.UsageEvent{{
					DedupeKey:    fmt.Sprintf("ev-%d", i),
					Agent:        "claude",
					Model:        "claude-sonnet-4-6",
					SessionID:    fmt.Sprintf("sess-%02d", i),
					OccurredAt:   base.Add(time.Duration(i) * time.Second),
					InputTokens:  1000,
					OutputTokens: 200,
				}},
			})
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 8; i++ {
			if err := sq.RebuildSessionRollups(); err != nil {
				t.Errorf("RebuildSessionRollups failed: %v", err)
			}
		}
	}()
	wg.Wait()

	hist := sq.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Limit: 100})
	if hist.Total != totalSessions || len(hist.Items) != totalSessions {
		t.Fatalf("torn snapshot lost sessions: got total=%d len=%d want %d", hist.Total, len(hist.Items), totalSessions)
	}
}
