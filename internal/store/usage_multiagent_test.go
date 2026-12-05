package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestUsageMultiAgentAndCwdProjectGrouping(t *testing.T) {
	now := time.Date(2026, 12, 5, 10, 0, 0, 0, time.UTC)

	checkStore := func(t *testing.T, st Store) {
		t.Helper()
		req := apitypes.UsageReportRequest{
			MachineID:   "m1",
			MachineName: "workstation",
			Platform:    "linux",
			ReportedAt:  now,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:   "opencode:msg_1",
					Agent:       "opencode",
					Model:       "deepseek-v4-pro",
					SessionID:   "ses_oc_1",
					Cwd:         "/home/u/proj-a",
					OccurredAt:  now,
					InputTokens: 500, OutputTokens: 200, CacheHitTokens: 1000,
				},
				{
					DedupeKey:   "dsh:msg_1",
					Agent:       "dsh",
					Model:       "deepseek-v4-flash",
					SessionID:   "ses_dsh_1",
					Cwd:         "/home/u/proj-b",
					OccurredAt:  now.Add(time.Minute),
					InputTokens: 300, OutputTokens: 100, ReasoningTokens: 50,
				},
				{
					// 非法渠道名应被过滤
					DedupeKey:   "bad:1",
					Agent:       "../bad agent",
					Model:       "gpt-5",
					OccurredAt:  now,
					InputTokens: 10, OutputTokens: 10,
				},
			},
		}
		acc, dup := st.ApplyUsageReport(req)
		if acc != 2 || dup != 0 {
			t.Fatalf("acc=%d dup=%d want 2/0", acc, dup)
		}

		// 按渠道分组应包含 opencode 与 dsh
		bdAgent := st.UsageBreakdown(apitypes.UsageQuery{
			From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "agent",
		})
		if len(bdAgent.Groups) != 2 {
			t.Fatalf("expected 2 agent groups, got %+v", bdAgent.Groups)
		}

		// 纯统计渠道带 cwd 上报后，按项目分组应直接解析到具体目录而非未知项目
		bdProj := st.UsageBreakdown(apitypes.UsageQuery{
			From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "project",
		})
		if len(bdProj.Groups) != 2 {
			t.Fatalf("expected 2 project groups, got %+v", bdProj.Groups)
		}
		got := map[string]bool{}
		for _, g := range bdProj.Groups {
			got[g.Key] = true
		}
		if !got["workstation\x1f/home/u/proj-a"] || !got["workstation\x1f/home/u/proj-b"] {
			t.Fatalf("unexpected project keys: %+v", got)
		}

		// 过滤单一新渠道
		sumOC := st.UsageSummary(apitypes.UsageQuery{
			From: now.Add(-time.Hour), To: now.Add(time.Hour), Agent: "opencode",
		})
		if sumOC.InputTokens != 500 || sumOC.EstimatedCostUSD == nil || *sumOC.EstimatedCostUSD <= 0 {
			t.Fatalf("opencode summary=%+v", sumOC.UsageMetrics)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "u.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		checkStore(t, st)
	})
	t.Run("memory", func(t *testing.T) {
		checkStore(t, NewMemory(20))
	})
}

func TestUsageSessionRankingSubagentRollupAndCostAccuracy(t *testing.T) {
	now := time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC)
	repCost := 0.77

	checkStore := func(t *testing.T, st Store) {
		t.Helper()
		req := apitypes.UsageReportRequest{
			MachineID:   "m1",
			MachineName: "dev-box",
			Platform:    "linux",
			ReportedAt:  now,
			Events: []apitypes.UsageEvent{
				// 1. 主会话第一轮：Claude Sonnet 4.5，含 1h 缓存写与 5m 缓存写，未超 200k 长上下文。
				//    input=1M ($3), output=0.1M ($1.5), cw5m=0.5M ($1.875), cw1h=0.5M ($3.0) => $9.375
				{
					DedupeKey:          "claude:main-1",
					Agent:              "claude",
					Model:              "claude-sonnet-4-5",
					SessionID:          "root-1",
					SessionTitle:       "Refactor billing engine",
					Cwd:                "/home/u/app",
					OccurredAt:         now,
					InputTokens:        100_000,
					OutputTokens:       10_000,
					CacheWriteTokens:   100_000, // 50k 5m + 50k 1h
					CacheWrite1hTokens: 50_000,
					DurationMs:         3500,
					IsTurnStart:        true,
				},
				// 2. 子代理 A（归并到 root-1）：触发 >200k 长上下文阶梯价
				//    prompt = 10k + 220k = 230k > 200k => input=$6/M, output=$22.5/M, cache_read=$0.6/M
				{
					DedupeKey:       "claude:sub-a-1",
					Agent:           "claude",
					Model:           "claude-sonnet-4-5",
					SessionID:       "agent-sub-a",
					ParentSessionID: "root-1",
					OccurredAt:      now.Add(10 * time.Second),
					InputTokens:     10_000,
					OutputTokens:    10_000,
					CacheHitTokens:  220_000,
					DurationMs:      2000,
					IsTurnStart:     true,
				},
				// 3. 子代理 B（不同模型 + 权威上报费用 $0.77，应优先采用上报费用）
				{
					DedupeKey:       "claude:sub-b-1",
					Agent:           "claude",
					Model:           "claude-haiku-4-5",
					SessionID:       "agent-sub-b",
					ParentSessionID: "root-1",
					OccurredAt:      now.Add(20 * time.Second),
					InputTokens:     5_000,
					OutputTokens:    1_000,
					ReportedCostUSD: &repCost,
					DurationMs:      1500,
				},
				// 4. 另一个较小会话，验证按消耗降序排列
				{
					DedupeKey:    "opencode:small-1",
					Agent:        "opencode",
					Model:        "deepseek-v4-flash",
					SessionID:    "small-1",
					SessionTitle: "Quick lint check",
					OccurredAt:   now.Add(time.Minute),
					InputTokens:  1_000,
					OutputTokens: 200,
					IsTurnStart:  true,
				},
			},
		}
		acc, dup := st.ApplyUsageReport(req)
		if acc != 4 || dup != 0 {
			t.Fatalf("acc=%d dup=%d want 4/0", acc, dup)
		}

		// 验证 group_by=session：两个主会话，root-1 排名第一且归并了 2 个子代理。
		bd := st.UsageBreakdown(apitypes.UsageQuery{
			From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "session",
		})
		if len(bd.Groups) != 2 {
			t.Fatalf("expected 2 root sessions, got %d: %+v", len(bd.Groups), bd.Groups)
		}
		top := bd.Groups[0]
		if top.SessionMeta == nil {
			t.Fatalf("expected SessionMeta on group_by=session")
		}
		if top.SessionMeta.SessionID != "root-1" || top.SessionMeta.Title != "Refactor billing engine" {
			t.Fatalf("unexpected top session meta: %+v", top.SessionMeta)
		}
		if top.SessionMeta.SubagentCount != 2 {
			t.Fatalf("subagent_count=%d want 2", top.SessionMeta.SubagentCount)
		}
		if top.SessionMeta.TurnCount != 2 {
			t.Fatalf("turn_count=%d want 2", top.SessionMeta.TurnCount)
		}
		// 3500 + 2000 + 1500 = 7000ms => 7s
		if top.SessionMeta.DurationSec != 7 {
			t.Fatalf("duration_sec=%d want 7", top.SessionMeta.DurationSec)
		}
		// 校验总费用：
		// ev1: 0.1M*$3 + 0.01M*$15 + 0.05M*$3.75 + 0.05M*$6.0 = 0.30 + 0.15 + 0.1875 + 0.30 = 0.9375
		// ev2 (>200k): 0.01M*$6 + 0.01M*$22.5 + 0.22M*$0.6 = 0.06 + 0.225 + 0.132 = 0.417
		// ev3 (reported): 0.77
		// sum = 2.1245
		wantTopCost := 0.9375 + 0.417 + 0.77
		if top.EstimatedCostUSD == nil {
			t.Fatalf("expected priced top session")
		}
		if diff := *top.EstimatedCostUSD - wantTopCost; diff < -1e-6 || diff > 1e-6 {
			t.Fatalf("top session cost=%.6f want %.6f", *top.EstimatedCostUSD, wantTopCost)
		}

		// 验证 SessionUsage(root-1) 也归并了子代理且费用与排行一致。
		su := st.SessionUsage(apitypes.SessionUsageQuery{
			MachineID: "m1", Agent: "claude", SessionID: "root-1",
		})
		if su.Summary.EventCount != 3 || su.Summary.EstimatedCostUSD == nil {
			t.Fatalf("SessionUsage=%+v", su)
		}
		if diff := *su.Summary.EstimatedCostUSD - wantTopCost; diff < -1e-6 || diff > 1e-6 {
			t.Fatalf("SessionUsage cost=%.6f want %.6f", *su.Summary.EstimatedCostUSD, wantTopCost)
		}

		// 验证 summary 与 machine/project breakdown 费用口径一致。
		sumClaude := st.UsageSummary(apitypes.UsageQuery{
			From: now.Add(-time.Hour), To: now.Add(time.Hour), Agent: "claude",
		})
		if sumClaude.EstimatedCostUSD == nil {
			t.Fatalf("expected summary cost")
		}
		if diff := *sumClaude.EstimatedCostUSD - wantTopCost; diff < -1e-6 || diff > 1e-6 {
			t.Fatalf("summary cost=%.6f want %.6f", *sumClaude.EstimatedCostUSD, wantTopCost)
		}
		bdMac := st.UsageBreakdown(apitypes.UsageQuery{
			From: now.Add(-time.Hour), To: now.Add(time.Hour), Agent: "claude", GroupBy: "machine",
		})
		if len(bdMac.Groups) != 1 || bdMac.Groups[0].EstimatedCostUSD == nil {
			t.Fatalf("machine breakdown=%+v", bdMac.Groups)
		}
		if diff := *bdMac.Groups[0].EstimatedCostUSD - wantTopCost; diff < -1e-6 || diff > 1e-6 {
			t.Fatalf("machine breakdown cost=%.6f want %.6f", *bdMac.Groups[0].EstimatedCostUSD, wantTopCost)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "s.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		checkStore(t, st)
	})
	t.Run("memory", func(t *testing.T) {
		checkStore(t, NewMemory(20))
	})
}
