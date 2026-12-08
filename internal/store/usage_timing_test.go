package store

import (
	"math"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestResolveCallSpeedAndBufferedTail(t *testing.T) {
	// 1. 正常流式回复：思考词元计入分子，按 streaming_ms 算纯解码 TPS。
	sp := ResolveCallSpeed(200, 300, 6000, 1000, 5000)
	if sp.EffectiveOutput != 500 || sp.TPSMode != "stream" || sp.BufferedTail {
		t.Fatalf("unexpected stream result: %+v", sp)
	}
	if sp.TPS == nil || math.Abs(*sp.TPS-100.0) > 0.1 {
		t.Fatalf("want TPS=100.0, got %v", sp.TPS)
	}

	// 2. 仅有总耗时：退化为 whole 口径（含等待）。
	spWhole := ResolveCallSpeed(150, 50, 4000, 0, 0)
	if spWhole.TPSMode != "whole" || spWhole.TPS == nil || math.Abs(*spWhole.TPS-50.0) > 0.1 {
		t.Fatalf("want whole TPS=50.0, got %+v", spWhole)
	}

	// 3. 缓冲瞬发毛刺：总耗时 20s，最后 400ms 刷出 800 tokens → 退化 whole 且标记 BufferedTail。
	spBuf := ResolveCallSpeed(800, 0, 20000, 19600, 400)
	if !spBuf.BufferedTail || spBuf.TPSMode != "whole" {
		t.Fatalf("expected buffered tail fallback to whole, got %+v", spBuf)
	}
	if spBuf.TPS == nil || math.Abs(*spBuf.TPS-40.0) > 0.1 {
		t.Fatalf("want whole TPS=40.0 on buffered flush, got %v", spBuf.TPS)
	}

	// 4. 自动互补：只给 ttft_ms + streaming_ms 可推出 duration_ms。
	spDerived := ResolveCallSpeed(100, 0, 0, 800, 2000)
	if spDerived.DurationMs != 2800 || spDerived.TPSMode != "stream" || spDerived.TPS == nil || math.Abs(*spDerived.TPS-50.0) > 0.1 {
		t.Fatalf("derived duration failed: %+v", spDerived)
	}

	// 5. 无耗时：TPS 为 nil。
	spNone := ResolveCallSpeed(100, 0, 0, 0, 0)
	if spNone.TPS != nil || spNone.TPSMode != "" {
		t.Fatalf("expected nil TPS when duration missing, got %+v", spNone)
	}
}

func TestTimingAggregatorQuantilesAndRobustPeak(t *testing.T) {
	agg := &TimingAggregator{}
	// 5 个稳定长流式样本（40, 45, 50, 55, 60 TPS），外加 1 个异常尖刺 500 TPS（wholeTPS 很低）。
	samples := []struct {
		out, dur, ttft, stream int64
	}{
		{200, 5800, 800, 5000},   // 40 TPS, ttft 800
		{225, 6000, 1000, 5000},  // 45 TPS, ttft 1000
		{250, 6200, 1200, 5000},  // 50 TPS, ttft 1200
		{275, 6500, 1500, 5000},  // 55 TPS, ttft 1500
		{300, 7000, 2000, 5000},  // 60 TPS, ttft 2000
		{1500, 35000, 32000, 3000}, // 500 TPS stream vs 42.9 whole → IQR 应剔除
	}
	for _, s := range samples {
		agg.Add(s.out, 0, s.dur, s.ttft, s.stream)
	}
	// 再加一个缓冲瞬发样本，其 TTFT 不应混入真实 TTFT 统计。
	agg.Add(1000, 0, 30000, 29500, 500)

	var m apitypes.UsageMetrics
	agg.ApplyTo(&m)

	if m.AvgTTFTMs == nil || m.P50TTFTMs == nil || m.P90TTFTMs == nil {
		t.Fatalf("expected TTFT quantiles, got %+v", m)
	}
	if m.TTFTCount != 6 {
		t.Fatalf("expected 6 genuine TTFT samples (excluding buffered), got %d", m.TTFTCount)
	}
	if m.TPSMode != "stream" || m.AvgTPS == nil {
		t.Fatalf("expected stream avg TPS, got %+v", m)
	}
	if m.PeakTPS == nil || *m.PeakTPS > 100 {
		t.Fatalf("expected IQR to reject 500 TPS outlier spike, got peak=%v", m.PeakTPS)
	}
	if math.Abs(*m.PeakTPS-60.0) > 0.1 {
		t.Fatalf("expected peak=60.0, got %v", *m.PeakTPS)
	}
}

func TestBuildSessionContextTraceAnomalyDetection(t *testing.T) {
	base := time.Date(2026, 12, 7, 10, 0, 0, 0, time.UTC)
	events := []apitypes.UsageEvent{
		{
			SessionID: "s1", Model: "claude-sonnet-4-5", OccurredAt: base,
			InputTokens: 2000, CacheHitTokens: 48000, OutputTokens: 200, DurationMs: 4000, TTFTMs: 800, StreamingMs: 3200,
		},
		// 1 分钟后同模型同会话：缓存突然只命中 2000，新增未命中暴涨 48000 → 应标记缓存异常。
		{
			SessionID: "s1", Model: "claude-sonnet-4-5", OccurredAt: base.Add(60 * time.Second),
			InputTokens: 48000, CacheHitTokens: 2000, OutputTokens: 300, DurationMs: 5000, TTFTMs: 1200, StreamingMs: 3800,
		},
		// 子代理插入不应干扰主会话状态。
		{
			SessionID: "sub-1", ParentSessionID: "s1", Model: "claude-sonnet-4-5", OccurredAt: base.Add(90 * time.Second),
			InputTokens: 20000, CacheHitTokens: 0, OutputTokens: 100,
		},
	}
	trace, count := BuildSessionContextTrace(events)
	if len(trace) != 3 || count != 1 {
		t.Fatalf("want 3 trace points and 1 anomaly, got len=%d count=%d", len(trace), count)
	}
	if !trace[1].CacheAnomaly || trace[1].PrevCacheRate == nil || trace[1].AnomalyReason == "" {
		t.Fatalf("expected trace[1] anomaly details, got %+v", trace[1])
	}
	if trace[2].CacheAnomaly {
		t.Fatalf("subagent first call should not trigger cache anomaly")
	}
}

func TestSessionUsageContextTraceExcludesSubagents(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "subagent_trace.db")
	sqlStore, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer sqlStore.Close()
	memStore := NewMemory(100)

	t0 := time.Date(2026, 12, 8, 5, 24, 0, 0, time.UTC)
	report := apitypes.UsageReportRequest{
		MachineID:   "m1",
		MachineName: "DevBox",
		Events: []apitypes.UsageEvent{
			{
				DedupeKey: "ag:main:1", Agent: "antigravity", Model: "gemini-4-carbon-high",
				SessionID: "main-sess", OccurredAt: t0,
				InputTokens: 20000, CacheHitTokens: 275000, OutputTokens: 600,
			},
			// 并行子代理在同一时刻从 23k 独立上下文起步，不应混入主会话上下文轨迹。
			{
				DedupeKey: "ag:sub1:1", Agent: "antigravity", Model: "gemini-4-carbon-high",
				SessionID: "sub-1", ParentSessionID: "main-sess", OccurredAt: t0.Add(5 * time.Second),
				InputTokens: 23000, CacheHitTokens: 0, OutputTokens: 400,
			},
			{
				DedupeKey: "ag:sub2:1", Agent: "antigravity", Model: "gemini-4-carbon-high",
				SessionID: "sub-2", ParentSessionID: "main-sess", OccurredAt: t0.Add(6 * time.Second),
				InputTokens: 24000, CacheHitTokens: 0, OutputTokens: 500,
			},
			{
				DedupeKey: "ag:main:2", Agent: "antigravity", Model: "gemini-4-carbon-high",
				SessionID: "main-sess", OccurredAt: t0.Add(12 * time.Second),
				InputTokens: 4000, CacheHitTokens: 295000, OutputTokens: 300,
			},
			{
				DedupeKey: "ag:sub1:2", Agent: "antigravity", Model: "gemini-4-carbon-high",
				SessionID: "sub-1", ParentSessionID: "main-sess", OccurredAt: t0.Add(15 * time.Second),
				InputTokens: 25000, CacheHitTokens: 23000, OutputTokens: 350,
			},
		},
	}

	for _, tc := range []struct {
		name string
		st   Store
	}{
		{"sqlite", sqlStore},
		{"memory", memStore},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tc.st.ApplyUsageReport(report)

			mainResp := tc.st.SessionUsage(apitypes.SessionUsageQuery{
				MachineID: "m1", Agent: "antigravity", SessionID: "main-sess",
			})
			// 汇总统计仍包含主会话与子代理，并拆出 2 个子会话。
			if mainResp.Summary.EventCount != 5 || len(mainResp.Subagents) != 2 {
				t.Fatalf("want 5 merged events & 2 subagents, got events=%d subs=%d",
					mainResp.Summary.EventCount, len(mainResp.Subagents))
			}
			// 主会话上下文轨迹仅含主会话自身 2 次调用，单调增长无子代理锯齿。
			if len(mainResp.ContextTrace) != 2 {
				t.Fatalf("want 2 main context trace points, got %d: %+v", len(mainResp.ContextTrace), mainResp.ContextTrace)
			}
			if mainResp.ContextTrace[0].ContextTokens != 295000 || mainResp.ContextTrace[1].ContextTokens != 299000 {
				t.Fatalf("unexpected main context trace values: %+v", mainResp.ContextTrace)
			}

			// 单独查看子会话时，应展示该子会话自身的独立上下文轨迹。
			subResp := tc.st.SessionUsage(apitypes.SessionUsageQuery{
				MachineID: "m1", Agent: "antigravity", SessionID: "sub-1",
			})
			if len(subResp.ContextTrace) != 2 {
				t.Fatalf("want 2 subagent trace points, got %d", len(subResp.ContextTrace))
			}
			if subResp.ContextTrace[0].ContextTokens != 23000 || subResp.ContextTrace[1].ContextTokens != 48000 {
				t.Fatalf("unexpected subagent context trace values: %+v", subResp.ContextTrace)
			}
		})
	}
}

func TestTimingBackfillAndEndToEndStoreMetrics(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "timing.db")
	sqlStore, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer sqlStore.Close()
	memStore := NewMemory(100)

	stores := []struct {
		name string
		st   Store
	}{
		{"sqlite", sqlStore},
		{"memory", memStore},
	}

	t0 := time.Date(2026, 12, 7, 10, 15, 0, 0, time.UTC)
	for _, tc := range stores {
		t.Run(tc.name, func(t *testing.T) {
			// 1) 首次上报：不带 ttft_ms / streaming_ms / duration_ms（模拟升级前老数据）。
			acc, dup := tc.st.ApplyUsageReport(apitypes.UsageReportRequest{
				MachineID:   "m1",
				MachineName: "DevBox",
				Events: []apitypes.UsageEvent{
					{
						DedupeKey: "dsh:1", Agent: "dsh", Model: "claude-sonnet-4-5", SessionID: "s-fast",
						OccurredAt: t0, InputTokens: 1000, CacheHitTokens: 100000, OutputTokens: 200, ReasoningTokens: 200, IsTurnStart: true,
					},
					{
						DedupeKey: "codex:1", Agent: "codex", Model: "gpt-5-2", SessionID: "s-notiming",
						OccurredAt: t0.Add(time.Minute), InputTokens: 500, OutputTokens: 100, IsTurnStart: true,
					},
				},
			})
			if acc != 2 || dup != 0 {
				t.Fatalf("initial insert: acc=%d dup=%d", acc, dup)
			}

			// 2) 同 dedupe_key 回填计时字段：应更新成功且不产生重复记录。
			acc2, dup2 := tc.st.ApplyUsageReport(apitypes.UsageReportRequest{
				MachineID:   "m1",
				MachineName: "DevBox",
				Events: []apitypes.UsageEvent{
					{
						DedupeKey: "dsh:1", Agent: "dsh", Model: "claude-sonnet-4-5", SessionID: "s-fast",
						OccurredAt: t0, InputTokens: 1000, CacheHitTokens: 100000, OutputTokens: 200, ReasoningTokens: 200,
						DurationMs: 5000, TTFTMs: 1000, StreamingMs: 4000, IsTurnStart: true,
					},
				},
			})
			if acc2 != 1 || dup2 != 0 {
				t.Fatalf("backfill upsert: acc=%d dup=%d", acc2, dup2)
			}

			// 3) 校验总览：包含首字均值/分位、纯解码速度 100 TPS（(200+200)/4s）、缓存节省金额（100k * (3-0.3)/1M = $0.27）。
			sum := tc.st.UsageSummary(apitypes.UsageQuery{From: t0.Add(-time.Hour), To: t0.Add(time.Hour)})
			if sum.EventCount != 2 {
				t.Fatalf("want 2 events, got %d", sum.EventCount)
			}
			if sum.AvgTTFTMs == nil || *sum.AvgTTFTMs != 1000 {
				t.Fatalf("want AvgTTFTMs=1000, got %v", sum.AvgTTFTMs)
			}
			if sum.AvgTPS == nil || math.Abs(*sum.AvgTPS-100.0) > 0.1 || sum.TPSMode != "stream" {
				t.Fatalf("want AvgTPS=100.0 stream, got %v (%s)", sum.AvgTPS, sum.TPSMode)
			}
			if sum.CacheSavedUSD == nil || math.Abs(*sum.CacheSavedUSD-0.27) > 0.001 {
				t.Fatalf("want CacheSavedUSD≈0.27, got %v", sum.CacheSavedUSD)
			}

			// 4) 校验调用记录明细：带上下文规模、缓存节省与单次 TPS；无耗时记录为 nil。
			evs, err := tc.st.ListUsageEvents(apitypes.UsageEventsQuery{Limit: 10})
			if err != nil || len(evs.Items) != 2 {
				t.Fatalf("list events: err=%v len=%d", err, len(evs.Items))
			}
			if evs.Summary == nil || evs.Summary.AvgTPS == nil || math.Abs(*evs.Summary.AvgTPS-100.0) > 0.1 {
				t.Fatalf("events summary missing timing: %+v", evs.Summary)
			}
			// 按时间倒序：items[0] 为 codex:1（无耗时），items[1] 为 dsh:1（有耗时）。
			if evs.Items[0].TPS != nil || evs.Items[0].TTFTMs != 0 {
				t.Fatalf("untimed item should have nil TPS: %+v", evs.Items[0])
			}
			if evs.Items[1].ContextTokens != 101000 || evs.Items[1].EffectiveOutput != 400 || evs.Items[1].TPS == nil || math.Abs(*evs.Items[1].TPS-100.0) > 0.1 {
				t.Fatalf("timed item mismatch: %+v", evs.Items[1])
			}

			// 5) 校验会话历史按速度排序：有速度的 s-fast 在前，无速度的 s-notiming 沉底。
			hist := tc.st.ListSessionHistory(apitypes.SessionHistoryQuery{Sort: "tps", RollupSubagents: true, Limit: 10})
			if len(hist.Items) != 2 || hist.Items[0].SessionID != "s-fast" || hist.Items[1].SessionID != "s-notiming" {
				t.Fatalf("tps sort order wrong: %+v", hist.Items)
			}
			if hist.Items[0].AvgTPS == nil || hist.Items[1].AvgTPS != nil {
				t.Fatalf("expected s-fast timed and s-notiming nil: %+v", hist.Items)
			}

			// 6) 校验会话详情：包含 ContextTrace 与速度指标。
			sess := tc.st.SessionUsage(apitypes.SessionUsageQuery{MachineID: "m1", Agent: "dsh", SessionID: "s-fast"})
			if len(sess.ContextTrace) != 1 || sess.Summary.AvgTPS == nil || sess.Summary.AvgTTFTMs == nil {
				t.Fatalf("session detail missing trace/timing: %+v", sess)
			}

			// 7) 校验分组排行（model + hour）：含计时指标。
			bdModel := tc.st.UsageBreakdown(apitypes.UsageQuery{From: t0.Add(-time.Hour), To: t0.Add(time.Hour), GroupBy: "model"})
			foundModel := false
			for _, g := range bdModel.Groups {
				if g.Key == "claude-sonnet-4-5" {
					foundModel = true
					if g.AvgTPS == nil || g.AvgTTFTMs == nil || g.CacheSavedUSD == nil {
						t.Fatalf("model breakdown missing new metrics: %+v", g)
					}
				}
			}
			if !foundModel {
				t.Fatalf("claude-sonnet-4-5 missing from model breakdown")
			}
		})
	}
}

func TestTimingPatchesAntiDoubleCountBothStores(t *testing.T) {
	base := time.Date(2026, 4, 2, 9, 0, 0, 0, time.UTC)
	for _, kind := range []string{"memory", "sqlite"} {
		t.Run(kind, func(t *testing.T) {
			var st Store
			if kind == "memory" {
				st = NewMemory(100)
			} else {
				sq, err := NewSQLite(filepath.Join(t.TempDir(), "patch.db"))
				if err != nil {
					t.Fatalf("NewSQLite failed: %v", err)
				}
				defer sq.Close()
				st = sq
			}

			// Insert 1 untimed event
			acc, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
				MachineID:   "m1",
				MachineName: "Box",
				ReportedAt:  base,
				Events: []apitypes.UsageEvent{
					{
						DedupeKey:    "m1:qwen:e1",
						Agent:        "qwen",
						Model:        "qwen3-coder-plus",
						SessionID:    "s1",
						OccurredAt:   base,
						InputTokens:  10000,
						OutputTokens: 500,
					},
				},
			})
			if acc != 1 {
				t.Fatalf("expected 1 accepted event, got %d", acc)
			}

			// Apply 2 patches: 1 matching, 1 unmatched (wrong output_tokens) -> MUST NOT insert any row!
			pAcc, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
				MachineID:  "m1",
				ReportedAt: base.Add(3 * time.Second),
				TimingPatches: []apitypes.UsageTimingPatch{
					{
						Agent:        "qwen",
						Model:        "qwen3-coder-plus",
						SessionID:    "s1",
						OccurredAt:   base.Add(2 * time.Second),
						OutputTokens: 500,
						DurationMs:   6000,
						TTFTMs:       1000,
						StreamingMs:  5000,
					},
					{
						Agent:        "qwen",
						Model:        "qwen3-coder-plus",
						OccurredAt:   base.Add(4 * time.Second),
						OutputTokens: 9999,
						DurationMs:   9000,
						TTFTMs:       2000,
					},
				},
			})
			if pAcc != 1 {
				t.Fatalf("expected 1 timing patch accepted, got %d", pAcc)
			}

			sum := st.UsageSummary(apitypes.UsageQuery{MachineID: "m1"})
			if sum.EventCount != 1 {
				t.Fatalf("expected EventCount=1, got %d", sum.EventCount)
			}
			if sum.AvgTTFTMs == nil || *sum.AvgTTFTMs != 1000 {
				t.Fatalf("expected AvgTTFTMs=1000, got %v", sum.AvgTTFTMs)
			}
			if sum.AvgTPS == nil || *sum.AvgTPS < 99.9 || *sum.AvgTPS > 100.1 || sum.TPSMode != "stream" {
				t.Fatalf("expected AvgTPS=100 stream, got %v (%s)", sum.AvgTPS, sum.TPSMode)
			}
		})
	}
}

func TestSQLiteLargeDatasetTimingPerformance(t *testing.T) {
	sq, err := NewSQLite(filepath.Join(t.TempDir(), "perf50k.db"))
	if err != nil {
		t.Fatalf("NewSQLite failed: %v", err)
	}
	defer sq.Close()

	// Insert 50,000 events directly into SQLite and rebuild rollups to test realistic large-DB query latency.
	tx, err := sq.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	stmt, err := tx.Prepare(`
INSERT INTO usage_events(
  dedupe_key, machine_id, agent, model, session_id, parent_session_id, occurred_at,
  input_tokens, output_tokens, reasoning_tokens, cache_write_tokens, cache_write_1h_tokens,
  cache_hit_tokens, reported_cost_usd, prompt_tier, duration_ms, ttft_ms, streaming_ms, is_turn_start, created_at
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`)
	if err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 3, 1, 0, 0, 0, 0, time.UTC)
	models := []string{"claude-sonnet-4-5", "gpt-5", "gemini-2.5-pro", "deepseek-v3"}
	agents := []string{"antigravity", "claude", "codex", "dsh"}
	const totalRows = 50000
	for i := 0; i < totalRows; i++ {
		at := base.Add(time.Duration(i) * 45 * time.Second).Format(time.RFC3339Nano)
		ag := agents[i%len(agents)]
		mod := models[i%len(models)]
		sid := "sess-" + string(rune('a'+(i%20))) + "-" + string(rune('0'+((i/20)%10)))
		var dur, ttft, stream int64
		if i%2 == 0 {
			ttft = 400 + int64(i%1200)
			stream = 3000 + int64(i%5000)
			dur = ttft + stream
		}
		if _, err := stmt.Exec(
			"k-"+time.Duration(i).String(), "m-perf", ag, mod, sid, "", at,
			1500, 450, 50, 200, 0, 18000, 0.0, 0, dur, ttft, stream, 0, at,
		); err != nil {
			t.Fatal(err)
		}
	}
	_ = stmt.Close()
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if err := sq.RebuildHourlyRollups(); err != nil {
		t.Fatalf("RebuildHourlyRollups failed: %v", err)
	}
	if err := sq.RebuildSessionRollups(); err != nil {
		t.Fatalf("RebuildSessionRollups failed: %v", err)
	}

	q := apitypes.UsageQuery{From: base.Add(-time.Hour), To: base.Add(30 * 24 * time.Hour)}

	t0 := time.Now()
	sum := sq.UsageSummary(q)
	dSum := time.Since(t0)
	if sum.EventCount != totalRows || sum.AvgTTFTMs == nil || sum.AvgTPS == nil {
		t.Fatalf("unexpected 50k summary: events=%d ttft=%v tps=%v", sum.EventCount, sum.AvgTTFTMs, sum.AvgTPS)
	}

	t1 := time.Now()
	bd := sq.UsageBreakdown(apitypes.UsageQuery{From: q.From, To: q.To, GroupBy: "model"})
	dBD := time.Since(t1)
	if len(bd.Groups) != 4 {
		t.Fatalf("expected 4 model groups, got %d", len(bd.Groups))
	}

	t2 := time.Now()
	evPage, err := sq.ListUsageEvents(apitypes.UsageEventsQuery{From: q.From, To: q.To, Limit: 50})
	dEv := time.Since(t2)
	if err != nil || len(evPage.Items) != 50 {
		t.Fatalf("expected 50 events, got %d (err=%v)", len(evPage.Items), err)
	}

	t3 := time.Now()
	hist := sq.ListSessionHistory(apitypes.SessionHistoryQuery{Sort: "tps", Limit: 20})
	dHist := time.Since(t3)
	if len(hist.Items) != 20 {
		t.Fatalf("expected 20 sessions, got %d", len(hist.Items))
	}

	t4 := time.Now()
	su := sq.SessionUsage(apitypes.SessionUsageQuery{
		MachineID: "m-perf",
		Agent:     "antigravity",
		SessionID: "sess-a-0",
	})
	dSess := time.Since(t4)
	if su.Summary.EventCount == 0 || len(su.ContextTrace) == 0 {
		t.Fatalf("expected session usage with context trace, got events=%d trace=%d", su.Summary.EventCount, len(su.ContextTrace))
	}

	t.Logf("50k SQLite latencies: summary=%v breakdown=%v events=%v history(sort=tps)=%v session=%v",
		dSum, dBD, dEv, dHist, dSess)
	for name, d := range map[string]time.Duration{
		"summary":   dSum,
		"breakdown": dBD,
		"events":    dEv,
		"history":   dHist,
		"session":   dSess,
	} {
		if d > 500*time.Millisecond {
			t.Errorf("query %s too slow on 50k rows: %v", name, d)
		}
	}
}
