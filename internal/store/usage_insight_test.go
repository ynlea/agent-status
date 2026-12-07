package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func seedInsightFixture(t *testing.T, st Store, now time.Time) {
	t.Helper()
	st.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m-work",
		MachineName: "MacBook-Pro",
		Platform:    "darwin",
		Arch:        "arm64",
		Version:     "0.7.5",
		ReportedAt:  now,
		Sessions: []apitypes.Session{
			{
				MachineID:   "m-work",
				MachineName: "MacBook-Pro",
				Agent:       "claude",
				SessionID:   "sess-root",
				DisplayName: "重构用量抽屉",
				State:       apitypes.StateWorking,
				Cwd:         "/work/agent-status",
				UpdatedAt:   now,
			},
		},
	})

	// 构造 2026-12-06 10:00Z (UTC+8 18:00, 周日) 与前一日对比数据，覆盖长上下文、子代理与缓存跳变。
	curT1 := time.Date(2026, 12, 6, 10, 5, 0, 0, time.UTC)  // local +8: 2026-12-06 18:05 (Sun)
	curT2 := time.Date(2026, 12, 6, 10, 6, 0, 0, time.UTC)  // 1m later: cache anomaly drop
	curT3 := time.Date(2026, 12, 6, 11, 10, 0, 0, time.UTC) // local +8: 2026-12-06 19:10
	prevT := time.Date(2026, 12, 5, 10, 5, 0, 0, time.UTC)  // local +8: 2026-12-05 18:05 (Sat)

	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m-work",
		MachineName: "MacBook-Pro",
		Platform:    "darwin",
		ReportedAt:  now,
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:        "e-cur-1",
				Agent:            "claude",
				Model:            "claude-sonnet-4-6",
				SessionID:        "sess-root",
				SessionTitle:     "重构用量抽屉",
				Cwd:              "/work/agent-status",
				OccurredAt:       curT1,
				InputTokens:      10_000,
				OutputTokens:     2_000,
				CacheHitTokens:   40_000,
				CacheWriteTokens: 5_000,
				TTFTMs:           900,
				StreamingMs:      4_000,
				DurationMs:       4_900,
				IsTurnStart:      true,
			},
			{
				// 1 分钟内缓存命中骤降且新输入激增 -> 触发缓存异常 + >200k 阶梯
				DedupeKey:        "e-cur-2",
				Agent:            "claude",
				Model:            "claude-sonnet-4-6",
				SessionID:        "sess-root",
				SessionTitle:     "重构用量抽屉",
				Cwd:              "/work/agent-status",
				OccurredAt:       curT2,
				InputTokens:      180_000,
				OutputTokens:     3_000,
				CacheHitTokens:   10_000,
				CacheWriteTokens: 30_000,
				TTFTMs:           1_400,
				StreamingMs:      6_000,
				DurationMs:       7_400,
				IsTurnStart:      true,
			},
			{
				// 子代理消耗
				DedupeKey:       "e-cur-sub",
				Agent:           "claude",
				Model:           "claude-haiku-4-5",
				SessionID:       "sess-sub-1",
				ParentSessionID: "sess-root",
				SessionTitle:    "代码检索",
				Cwd:             "/work/agent-status",
				OccurredAt:      curT3,
				InputTokens:     5_000,
				OutputTokens:    1_000,
				CacheHitTokens:  15_000,
				TTFTMs:          400,
				StreamingMs:     2_000,
				DurationMs:      2_400,
				IsTurnStart:     true,
			},
			{
				// 另一渠道 codex
				DedupeKey:      "e-cur-codex",
				Agent:          "codex",
				Model:          "gpt-5-4",
				SessionID:      "sess-codex",
				SessionTitle:   "文档校对",
				Cwd:            "/work/docs",
				OccurredAt:     curT3,
				InputTokens:    8_000,
				OutputTokens:   1_500,
				CacheHitTokens: 12_000,
				TTFTMs:         700,
				StreamingMs:    3_000,
				DurationMs:     3_700,
				IsTurnStart:    true,
			},
			{
				// 前一天对比（上期）
				DedupeKey:      "e-prev-1",
				Agent:          "claude",
				Model:          "claude-sonnet-4-6",
				SessionID:      "sess-prev",
				SessionTitle:   "昨日调研",
				Cwd:            "/work/agent-status",
				OccurredAt:     prevT,
				InputTokens:    6_000,
				OutputTokens:   1_000,
				CacheHitTokens: 20_000,
				TTFTMs:         800,
				StreamingMs:    2_000,
				DurationMs:     2_800,
				IsTurnStart:    true,
			},
		},
	})
}

func TestUsageInsightAllKinds(t *testing.T) {
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	curFrom := time.Date(2026, 12, 6, 0, 0, 0, 0, time.UTC)
	curTo := time.Date(2026, 12, 6, 23, 59, 59, 0, time.UTC)
	prevFrom := time.Date(2026, 12, 5, 0, 0, 0, 0, time.UTC)
	prevTo := time.Date(2026, 12, 5, 23, 59, 59, 0, time.UTC)

	stores := []struct {
		name string
		make func(t *testing.T) Store
	}{
		{
			name: "sqlite",
			make: func(t *testing.T) Store {
				st, err := NewSQLite(filepath.Join(t.TempDir(), "insight.db"))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = st.Close() })
				return st
			},
		},
		{
			name: "memory",
			make: func(t *testing.T) Store {
				return NewMemory(50)
			},
		},
	}

	for _, tc := range stores {
		t.Run(tc.name, func(t *testing.T) {
			st := tc.make(t)
			seedInsightFixture(t, st, now)

			// 1. model
			mResp := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "model",
				Key:         "claude-sonnet-4-6",
				From:        curFrom,
				To:          curTo,
				TZOffsetMin: 480,
			})
			if mResp.ModelInfo == nil || mResp.ModelInfo.ReleasedAt == "" || mResp.ModelInfo.ContextWindow <= 0 {
				t.Fatalf("expected rich model_info, got %+v", mResp.ModelInfo)
			}
			if len(mResp.CompareModels) < 5 {
				t.Fatalf("expected compare_models >= 5, got %d", len(mResp.CompareModels))
			}
			if len(mResp.PromptTiers) != 2 {
				t.Fatalf("expected 2 prompt tiers (regular + >200k), got %+v", mResp.PromptTiers)
			}
			if mResp.BaselineSummary == nil || mResp.BaselineSummary.EventCount != 4 {
				t.Fatalf("expected baseline over all 4 cur events, got %+v", mResp.BaselineSummary)
			}
			if len(mResp.ByAgent) != 1 || len(mResp.TopSessions) != 1 {
				t.Fatalf("unexpected model breakdowns agents=%d sessions=%d", len(mResp.ByAgent), len(mResp.TopSessions))
			}

			// 2. agent
			aResp := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "agent",
				Key:         "claude",
				From:        curFrom,
				To:          curTo,
				TZOffsetMin: 480,
			})
			if aResp.Summary.EventCount != 3 || len(aResp.ByModel) != 2 {
				t.Fatalf("unexpected agent summary=%+v models=%+v", aResp.Summary, aResp.ByModel)
			}
			if aResp.Extra == nil || aResp.Extra.SubagentTokens <= 0 || aResp.Extra.CacheAnomalyCount < 1 {
				t.Fatalf("expected subagent tokens & cache anomaly on agent insight, got %+v", aResp.Extra)
			}

			// 3. project
			pKey := projectGroupKey("m-work", "MacBook-Pro", "/work/agent-status", "", "")
			pResp := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "project",
				Key:         pKey,
				From:        curFrom,
				To:          curTo,
				TZOffsetMin: 480,
			})
			if pResp.Title != "agent-status" || pResp.Extra == nil || pResp.Extra.MaxContextTokens != 220_000 {
				t.Fatalf("unexpected project insight title=%q extra=%+v", pResp.Title, pResp.Extra)
			}
			if len(pResp.TopSessions) != 1 || pResp.TopSessions[0].SessionID != "sess-root" {
				t.Fatalf("unexpected project top sessions: %+v", pResp.TopSessions)
			}

			// 4. machine
			macResp := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "machine",
				Key:         "MacBook-Pro",
				From:        curFrom,
				To:          curTo,
				TZOffsetMin: 480,
			})
			if len(macResp.HourProfile) != 24 || macResp.Extra == nil || macResp.Extra.MachineID != "m-work" || macResp.Extra.Online == nil || !*macResp.Extra.Online {
				t.Fatalf("unexpected machine insight hours=%d extra=%+v", len(macResp.HourProfile), macResp.Extra)
			}
			if macResp.HourProfile[18].EventCount != 2 || macResp.HourProfile[19].EventCount != 2 {
				t.Fatalf("expected local hour 18 & 19 counts (2,2), got (%d,%d)", macResp.HourProfile[18].EventCount, macResp.HourProfile[19].EventCount)
			}

			// 5. day (2026-12-06 local +8)
			dResp := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "day",
				Key:         "2026-12-06",
				TZOffsetMin: 480,
			})
			if dResp.Summary.EventCount != 4 || len(dResp.HourProfile) != 24 {
				t.Fatalf("unexpected day insight summary=%+v hours=%d", dResp.Summary, len(dResp.HourProfile))
			}
			if dResp.BaselineSummary == nil || dResp.BaselineSummary.EventCount != 1 {
				t.Fatalf("expected previous day baseline=1 event, got %+v", dResp.BaselineSummary)
			}

			// 6. rhythm (cell Sun=6, hour=18; row Sun=6; col hour=18)
			rCell := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "rhythm",
				Weekday:     6,
				Hour:        18,
				From:        prevFrom,
				To:          curTo,
				TZOffsetMin: 480,
			})
			if rCell.Summary.EventCount != 2 || rCell.BaselineSummary == nil || rCell.BaselineSummary.EventCount != 5 {
				t.Fatalf("unexpected rhythm cell summary=%+v base=%+v", rCell.Summary, rCell.BaselineSummary)
			}
			rCol := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "rhythm",
				Weekday:     -1,
				Hour:        18,
				From:        prevFrom,
				To:          curTo,
				TZOffsetMin: 480,
			})
			if len(rCol.WeekdayProfile) != 7 || rCol.WeekdayProfile[5].EventCount != 1 || rCol.WeekdayProfile[6].EventCount != 2 {
				t.Fatalf("unexpected rhythm col weekday profile: %+v", rCol.WeekdayProfile)
			}

			// 7. mover (model claude-sonnet-4-6)
			mvResp := st.UsageInsight(apitypes.UsageInsightQuery{
				Kind:        "mover",
				MoverDim:    "model",
				Key:         "claude-sonnet-4-6",
				From:        curFrom,
				To:          curTo,
				PrevFrom:    prevFrom,
				PrevTo:      prevTo,
				TZOffsetMin: 480,
			})
			if mvResp.BaselineSummary == nil || mvResp.BaselineSummary.EventCount != 1 || mvResp.Summary.EventCount != 2 {
				t.Fatalf("unexpected mover curr/prev: curr=%+v prev=%+v", mvResp.Summary, mvResp.BaselineSummary)
			}
			if mvResp.Extra == nil || mvResp.Extra.MoverFactors == nil || mvResp.Extra.MoverFactors.PrimaryDriver == "" {
				t.Fatalf("expected mover factors, got %+v", mvResp.Extra)
			}
			if len(mvResp.Trend) == 0 || len(mvResp.PreviousTrend) == 0 {
				t.Fatalf("expected current & previous trend for mover, got cur=%d prev=%d", len(mvResp.Trend), len(mvResp.PreviousTrend))
			}
		})
	}
}

func TestUsageInsightSQLiteMemoryParityAndMoverBoundary(t *testing.T) {
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	curFrom := time.Date(2026, 12, 6, 0, 0, 0, 0, time.UTC)
	curTo := time.Date(2026, 12, 6, 23, 59, 59, 999_999_999, time.UTC)

	sq, err := NewSQLite(filepath.Join(t.TempDir(), "parity.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()
	mem := NewMemory(100)

	seed := func(st Store) {
		// 两台不同 machine_id 但同名 "WorkPC" 的设备。
		for _, mid := range []string{"m-dup-1", "m-dup-2"} {
			st.ApplyReport(apitypes.ReportRequest{
				MachineID:   mid,
				MachineName: "WorkPC",
				Platform:    "linux",
				ReportedAt:  now,
			})
		}
		// 1) 同模型不同变体（前缀 / 点号 / 日期后缀）+ 恰好落在 curFrom 边界的事件。
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   "m-dup-1",
			MachineName: "WorkPC",
			Platform:    "linux",
			ReportedAt:  now,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:      "v1",
					Agent:          "claude",
					Model:          "anthropic/claude-sonnet-4.6",
					SessionID:      "s1",
					Cwd:            "/repo/app",
					OccurredAt:     curFrom, // 精确落在 from 边界，mover 上期绝不能重复计入！
					InputTokens:    1000,
					OutputTokens:   200,
					CacheHitTokens: 4000,
					DurationMs:     3000,
					TTFTMs:         500,
					StreamingMs:    2500,
				},
				{
					DedupeKey:      "v2",
					Agent:          "claude",
					Model:          "claude-sonnet-4-6-20260217",
					SessionID:      "s1",
					Cwd:            "/repo/app",
					OccurredAt:     curFrom.Add(2 * time.Hour),
					InputTokens:    1500,
					OutputTokens:   300,
					CacheHitTokens: 6000,
					DurationMs:     4000,
					TTFTMs:         800,
					StreamingMs:    3200,
				},
				{
					// 上期事件（前一天）
					DedupeKey:      "prev-1",
					Agent:          "claude",
					Model:          "claude-sonnet-4-6",
					SessionID:      "s-prev",
					Cwd:            "/repo/app",
					OccurredAt:     curFrom.Add(-2 * time.Hour),
					InputTokens:    500,
					OutputTokens:   100,
					CacheHitTokens: 2000,
				},
			},
		})
		// 2) 第二台同名设备 m-dup-2 的事件。
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   "m-dup-2",
			MachineName: "WorkPC",
			Platform:    "linux",
			ReportedAt:  now,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:      "v3",
					Agent:          "claude",
					Model:          "claude-sonnet-4-6",
					SessionID:      "s2",
					Cwd:            "/repo/app",
					OccurredAt:     curFrom.Add(3 * time.Hour),
					InputTokens:    2000,
					OutputTokens:   400,
					CacheHitTokens: 8000,
				},
			},
		})
	}
	seed(sq)
	seed(mem)

	// A. Model 变体归一化一致性（SQLite == Memory == 3 条事件）。
	qModel := apitypes.UsageInsightQuery{Kind: "model", Key: "claude-sonnet-4-6", From: curFrom, To: curTo}
	sqModel := sq.UsageInsight(qModel)
	memModel := mem.UsageInsight(qModel)
	if sqModel.Summary.EventCount != 3 || memModel.Summary.EventCount != 3 || sqModel.Summary.RealUsage != memModel.Summary.RealUsage {
		t.Fatalf("model parity mismatch: sqlite=%+v memory=%+v", sqModel.Summary, memModel.Summary)
	}

	// B. 同名设备 "WorkPC" 必须聚合全部重名设备（3 条事件），按精确 machine_id "m-dup-2" 则只命中 1 条。
	qMacName := apitypes.UsageInsightQuery{Kind: "machine", Key: "WorkPC", From: curFrom, To: curTo}
	sqMac := sq.UsageInsight(qMacName)
	memMac := mem.UsageInsight(qMacName)
	if sqMac.Summary.EventCount != 3 || memMac.Summary.EventCount != 3 || sqMac.Summary.RealUsage != memMac.Summary.RealUsage {
		t.Fatalf("duplicate machine name parity mismatch: sqlite=%+v memory=%+v", sqMac.Summary, memMac.Summary)
	}
	qMacID := apitypes.UsageInsightQuery{Kind: "machine", Key: "m-dup-2", From: curFrom, To: curTo}
	if sq.UsageInsight(qMacID).Summary.EventCount != 1 || mem.UsageInsight(qMacID).Summary.EventCount != 1 {
		t.Fatalf("exact machine_id insight mismatch: sqlite=%d mem=%d", sq.UsageInsight(qMacID).Summary.EventCount, mem.UsageInsight(qMacID).Summary.EventCount)
	}

	// C. mover 自动上期窗口：精确落在 curFrom 的 v1 只能计入本期，绝不能被上期重复计入。
	qMover := apitypes.UsageInsightQuery{
		Kind:     "mover",
		MoverDim: "model",
		Key:      "claude-sonnet-4-6",
		From:     curFrom,
		To:       curTo,
	}
	sqMv := sq.UsageInsight(qMover)
	memMv := mem.UsageInsight(qMover)
	if sqMv.Summary.EventCount != 3 || sqMv.BaselineSummary == nil || sqMv.BaselineSummary.EventCount != 1 {
		t.Fatalf("sqlite mover boundary double-count: cur=%+v prev=%+v", sqMv.Summary, sqMv.BaselineSummary)
	}
	if memMv.Summary.EventCount != 3 || memMv.BaselineSummary == nil || memMv.BaselineSummary.EventCount != 1 {
		t.Fatalf("memory mover boundary double-count: cur=%+v prev=%+v", memMv.Summary, memMv.BaselineSummary)
	}
}
