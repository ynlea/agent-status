package store

import (
	"errors"
	"math"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func seedUsageEventsFixtures(t *testing.T, st Store) time.Time {
	t.Helper()
	base := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	repCost := 0.0425

	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m-work",
		MachineName: "工作站",
		Platform:    "linux",
		ReportedAt:  base.Add(10 * time.Minute),
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:          "e1",
				Agent:              "claude",
				Model:              "claude-sonnet-4-6",
				SessionID:          "s-main",
				SessionTitle:       "实现请求记录接口",
				Cwd:                "/home/dev/agent-status",
				OccurredAt:         base.Add(1 * time.Minute),
				InputTokens:        1000,
				OutputTokens:       500,
				CacheWriteTokens:   2000,
				CacheWrite1hTokens: 500,
				CacheHitTokens:     8000,
				DurationMs:         1850,
				IsTurnStart:        true,
			},
			{
				DedupeKey:       "e2",
				Agent:           "claude",
				Model:           "claude-sonnet-4-6",
				SessionID:       "s-sub",
				ParentSessionID: "s-main",
				SessionTitle:    "子代理检索",
				Cwd:             "/home/dev/agent-status",
				OccurredAt:      base.Add(2 * time.Minute),
				InputTokens:     400,
				OutputTokens:    200,
				CacheHitTokens:  1600,
				ReportedCostUSD: &repCost,
				DurationMs:      920,
			},
			{
				// 与 e2 相同秒级时间戳，检验游标不会漏行或重复。
				DedupeKey:       "e3",
				Agent:           "codex",
				Model:           "gpt-5-4",
				SessionID:       "s-codex",
				SessionTitle:    "排查缓存命中率",
				Cwd:             "/home/dev/other-repo",
				OccurredAt:      base.Add(2 * time.Minute),
				InputTokens:     3000,
				OutputTokens:    1200,
				ReasoningTokens: 800,
				CacheHitTokens:  12000,
				IsTurnStart:     true,
			},
		},
	})

	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m-laptop",
		MachineName: "笔记本",
		Platform:    "windows",
		ReportedAt:  base.Add(10 * time.Minute),
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:    "e4",
				Agent:        "pi",
				Model:        "custom-local-model",
				SessionID:    "s-pi",
				SessionTitle: "本地模型实验",
				Cwd:          "D:\\code\\lab",
				OccurredAt:   base.Add(3*time.Minute + 250*time.Millisecond),
				InputTokens:  500,
				OutputTokens: 300,
			},
		},
	})

	return base
}

func runUsageEventsSuite(t *testing.T, st Store) {
	t.Helper()
	base := seedUsageEventsFixtures(t, st)

	// 1. 全量首页与汇总核对
	p1, err := st.ListUsageEvents(apitypes.UsageEventsQuery{Limit: 2})
	if err != nil {
		t.Fatalf("page1 err=%v", err)
	}
	if p1.Total == nil || *p1.Total != 4 {
		t.Fatalf("expected total=4, got %v", p1.Total)
	}
	if p1.Summary == nil || p1.Summary.EventCount != 4 {
		t.Fatalf("expected summary event_count=4, got %+v", p1.Summary)
	}
	if !p1.HasMore || p1.NextCursor == "" || len(p1.Items) != 2 {
		t.Fatalf("unexpected page1 meta: len=%d hasMore=%v cursor=%q", len(p1.Items), p1.HasMore, p1.NextCursor)
	}
	// 最新一条为 m-laptop/pi (e4)
	if p1.Items[0].MachineID != "m-laptop" || p1.Items[0].MachineName != "笔记本" || p1.Items[0].CostSource != "unpriced" || p1.Items[0].Priced {
		t.Fatalf("unexpected newest item: %+v", p1.Items[0])
	}

	// 2. 游标续页（含相同时间戳行 e3 / e2）
	p2, err := st.ListUsageEvents(apitypes.UsageEventsQuery{Limit: 2, Cursor: p1.NextCursor})
	if err != nil {
		t.Fatalf("page2 err=%v", err)
	}
	if p2.Total != nil || p2.Summary != nil {
		t.Fatalf("cursor page should omit total/summary, got total=%v summary=%v", p2.Total, p2.Summary)
	}
	if p2.HasMore || len(p2.Items) != 2 {
		t.Fatalf("unexpected page2: len=%d hasMore=%v", len(p2.Items), p2.HasMore)
	}

	seen := map[string]bool{}
	for _, it := range append(p1.Items, p2.Items...) {
		if seen[it.DedupeKey] {
			t.Fatalf("duplicate key across pages: %s", it.DedupeKey)
		}
		seen[it.DedupeKey] = true
	}
	if len(seen) != 4 {
		t.Fatalf("expected 4 unique events across pages, got %d", len(seen))
	}

	// 3. 费用来源（reported vs estimated vs unpriced）与会话归属
	bySession, err := st.ListUsageEvents(apitypes.UsageEventsQuery{SessionID: "s-main"})
	if err != nil {
		t.Fatalf("session filter err=%v", err)
	}
	if bySession.Total == nil || *bySession.Total != 2 || len(bySession.Items) != 2 {
		t.Fatalf("expected 2 events (root+subagent) for s-main, got %+v", bySession)
	}
	// e2 newer than e1
	if bySession.Items[0].CostSource != "reported" || bySession.Items[0].EstimatedCostUSD == nil || math.Abs(*bySession.Items[0].EstimatedCostUSD-0.0425) > 1e-9 {
		t.Fatalf("expected reported cost on e2, got %+v", bySession.Items[0])
	}
	if bySession.Items[1].CostSource != "estimated" || !bySession.Items[1].Priced || bySession.Items[1].EstimatedCostUSD == nil || *bySession.Items[1].EstimatedCostUSD <= 0 {
		t.Fatalf("expected estimated cost on e1, got %+v", bySession.Items[1])
	}
	if bySession.Items[1].DurationMs != 1850 || !bySession.Items[1].IsTurnStart {
		t.Fatalf("expected duration/turn preserved on e1, got %+v", bySession.Items[1])
	}

	// 4. 多维筛选：设备 / 渠道 / 模型 / 时间窗 / 关键词
	byMachineAgent, err := st.ListUsageEvents(apitypes.UsageEventsQuery{
		MachineID: "m-work",
		Agent:     "codex",
		Model:     "gpt-5-4",
		From:      base.Add(90 * time.Second),
		To:        base.Add(150 * time.Second),
	})
	if err != nil {
		t.Fatalf("multi filter err=%v", err)
	}
	if byMachineAgent.Total == nil || *byMachineAgent.Total != 1 || len(byMachineAgent.Items) != 1 {
		t.Fatalf("expected 1 codex event, got %+v", byMachineAgent)
	}
	if byMachineAgent.Items[0].ReasoningTokens != 800 || byMachineAgent.Items[0].RealUsage != 16200 {
		t.Fatalf("unexpected codex metrics: %+v", byMachineAgent.Items[0])
	}

	// 关键字命中标题 / 项目目录 / 设备名
	for _, kw := range []string{"请求记录", "other-repo", "笔记本", "custom-local"} {
		res, err := st.ListUsageEvents(apitypes.UsageEventsQuery{Query: kw})
		if err != nil {
			t.Fatalf("search %q err=%v", kw, err)
		}
		if len(res.Items) != 1 || res.Total == nil || *res.Total != 1 {
			t.Fatalf("search %q expected 1 hit, got len=%d total=%v", kw, len(res.Items), res.Total)
		}
	}

	// 5. 非法游标返回 ErrInvalidUsageCursor
	if _, err := st.ListUsageEvents(apitypes.UsageEventsQuery{Cursor: "not-a-valid-cursor"}); !errors.Is(err, ErrInvalidUsageCursor) {
		t.Fatalf("expected ErrInvalidUsageCursor, got %v", err)
	}
}

func TestListUsageEventsSQLiteAndMemory(t *testing.T) {
	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "usage_events.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		runUsageEventsSuite(t, st)
	})

	t.Run("memory", func(t *testing.T) {
		st := NewMemory(50)
		defer st.Close()
		runUsageEventsSuite(t, st)
	})
}

func runResponseModelStoreSuite(t *testing.T, st Store) {
	t.Helper()
	t0 := time.Date(2026, 12, 8, 5, 30, 0, 0, time.UTC)

	// 1. 首次写入仅带 model（模拟升级前的历史记录），随后同 dedupe_key 重报回填 response_model
	acc, dup := st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m-ag",
		MachineName: "主力机",
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:    "antigravity:c1:step:2",
				Agent:        "antigravity",
				Model:        "gemini-4-neon-high",
				SessionID:    "c1",
				OccurredAt:   t0,
				InputTokens:  1200,
				OutputTokens: 300,
			},
			{
				DedupeKey:    "gemini:g1:m1",
				Agent:        "gemini",
				Model:        "gemini-2.5-pro",
				SessionID:    "g1",
				OccurredAt:   t0.Add(2 * time.Minute),
				InputTokens:  800,
				OutputTokens: 150,
			},
		},
	})
	if acc != 2 || dup != 0 {
		t.Fatalf("first upsert acc=%d dup=%d", acc, dup)
	}

	// 同 dedupe_key 回填 response_model，同时用 TimingPatch 回填另一条记录的 response_model
	acc, dup = st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m-ag",
		MachineName: "主力机",
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:     "antigravity:c1:step:2",
				Agent:         "antigravity",
				Model:         "gemini-4-neon-high",
				ResponseModel: "neon-s",
				SessionID:     "c1",
				OccurredAt:    t0,
				InputTokens:   1200,
				OutputTokens:  300,
			},
		},
		TimingPatches: []apitypes.UsageTimingPatch{
			{
				Agent:         "gemini",
				Model:         "gemini-2.5-pro",
				ResponseModel: "gemini-2.5-pro-06-05",
				SessionID:     "g1",
				OccurredAt:    t0.Add(2*time.Minute + time.Second),
				OutputTokens:  150,
			},
		},
	})
	if acc != 2 || dup != 0 {
		t.Fatalf("backfill upsert acc=%d dup=%d", acc, dup)
	}

	all, err := st.ListUsageEvents(apitypes.UsageEventsQuery{Limit: 10})
	if err != nil || len(all.Items) != 2 {
		t.Fatalf("list err=%v items=%+v", err, all.Items)
	}
	if all.Items[0].ResponseModel != "gemini-2.5-pro-06-05" {
		t.Fatalf("expected gemini patched response_model, got %+v", all.Items[0])
	}
	if all.Items[1].ResponseModel != "neon-s" {
		t.Fatalf("expected antigravity backfilled response_model=neon-s, got %+v", all.Items[1])
	}

	// 关键字搜索可命中上游返回模型名
	found, err := st.ListUsageEvents(apitypes.UsageEventsQuery{Query: "neon-s"})
	if err != nil || len(found.Items) != 1 || found.Items[0].ResponseModel != "neon-s" {
		t.Fatalf("search neon-s err=%v items=%+v", err, found.Items)
	}
}

func TestResponseModelStoreAndPatchSQLiteAndMemory(t *testing.T) {
	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "resp_model.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		runResponseModelStoreSuite(t, st)
	})

	t.Run("memory", func(t *testing.T) {
		st := NewMemory(50)
		defer st.Close()
		runResponseModelStoreSuite(t, st)
	})
}
