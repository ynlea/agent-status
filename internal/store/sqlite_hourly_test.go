package store

import (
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
