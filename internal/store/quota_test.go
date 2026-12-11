package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func floatPtr(v float64) *float64 { return &v }

func TestQuotaStoreRoundTripAndPreserveOnError(t *testing.T) {
	run := func(t *testing.T, st Store) {
		t1 := time.Date(2026, 12, 6, 10, 0, 0, 0, time.UTC)
		reset := t1.Add(4 * time.Hour)

		updated := st.ApplyQuotaReport(apitypes.QuotaReportRequest{
			MachineID:    "dev-linux",
			MachineName:  "DevLinux",
			Platform:     "linux",
			ReportedAt:   t1,
			FullSnapshot: true,
			Snapshots: []apitypes.AgentQuotaSnapshot{
				{
					Agent:        "antigravity",
					AccountKey:   "al***@example.com",
					AccountLabel: "al***@example.com",
					PlanTier:     "Pro",
					Source:       "cli",
					Status:       apitypes.QuotaStatusOK,
					CapturedAt:   t1,
					Buckets: []apitypes.QuotaBucket{
						{
							ID:            "gemini-5h",
							Group:         "Gemini Models",
							Label:         "5h Limit",
							Window:        apitypes.QuotaWindow5h,
							WindowMinutes: 300,
							RemainingPct:  floatPtr(88.5),
							UsedPct:       floatPtr(11.5),
							ResetsAt:      &reset,
						},
					},
				},
				{
					Agent:      "codex",
					AccountKey: "default",
					PlanTier:   "plus",
					Source:     "log",
					Status:     apitypes.QuotaStatusOK,
					CapturedAt: t1,
					Buckets: []apitypes.QuotaBucket{
						{
							ID:            "codex-5h",
							Label:         "5h Limit",
							Window:        apitypes.QuotaWindow5h,
							WindowMinutes: 300,
							RemainingPct:  floatPtr(62),
							UsedPct:       floatPtr(38),
						},
					},
				},
			},
			Diagnostics: []apitypes.QuotaDiagnostic{
				{Agent: "antigravity", Installed: true, LoggedIn: true, Status: "ok"},
				{Agent: "claude", Installed: true, LoggedIn: false, Status: "not_logged_in", Message: "未检测到登录凭证"},
			},
		})
		if updated != 2 {
			t.Fatalf("expected 2 updated, got %d", updated)
		}

		res := st.ListQuotas(apitypes.QuotaQuery{})
		if len(res.Quotas) != 2 {
			t.Fatalf("expected 2 quotas, got %d", len(res.Quotas))
		}
		if res.Quotas[0].Agent != "antigravity" || len(res.Quotas[0].Buckets) != 1 || *res.Quotas[0].Buckets[0].RemainingPct != 88.5 {
			t.Fatalf("unexpected antigravity quota: %+v", res.Quotas[0])
		}
		if len(res.Diagnostics["dev-linux"]) != 2 {
			t.Fatalf("expected 2 diagnostics, got %+v", res.Diagnostics)
		}

		// 第二次上报：antigravity 遇到限流且 buckets 为空，应保留旧的 buckets 数据；codex 退出登录应被 FullSnapshot 清除。
		t2 := t1.Add(5 * time.Minute)
		st.ApplyQuotaReport(apitypes.QuotaReportRequest{
			MachineID:    "dev-linux",
			MachineName:  "DevLinux",
			Platform:     "linux",
			ReportedAt:   t2,
			FullSnapshot: true,
			Snapshots: []apitypes.AgentQuotaSnapshot{
				{
					Agent:       "antigravity",
					AccountKey:  "al***@example.com",
					Status:      apitypes.QuotaStatusRateLimited,
					ErrorReason: "触发接口限流，稍后重试",
				},
			},
		})

		after := st.ListQuotas(apitypes.QuotaQuery{MachineID: "dev-linux"})
		if len(after.Quotas) != 1 {
			t.Fatalf("expected logged-out codex pruned, got %d quotas", len(after.Quotas))
		}
		q := after.Quotas[0]
		if q.Status != apitypes.QuotaStatusRateLimited {
			t.Fatalf("expected rate_limited status, got %s", q.Status)
		}
		if len(q.Buckets) != 1 || *q.Buckets[0].RemainingPct != 88.5 {
			t.Fatalf("expected previous buckets preserved on rate limit, got %+v", q.Buckets)
		}
		if q.PlanTier != "Pro" {
			t.Fatalf("expected previous plan_tier preserved, got %q", q.PlanTier)
		}
	}

	t.Run("memory", func(t *testing.T) {
		st := NewMemory(50)
		run(t, st)
	})
	t.Run("sqlite", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "test.db")
		st, err := NewSQLite(dbPath)
		if err != nil {
			t.Fatalf("NewSQLite: %v", err)
		}
		defer st.Close()
		run(t, st)
	})
}

func TestQuotaStoreReplacesDefaultPlaceholderOnNamedAccount(t *testing.T) {
	run := func(t *testing.T, st Store) {
		t1 := time.Date(2026, 12, 11, 10, 0, 0, 0, time.UTC)
		st.ApplyQuotaReport(apitypes.QuotaReportRequest{
			MachineID:    "m1",
			MachineName:  "Laptop",
			Platform:     "windows",
			ReportedAt:   t1,
			FullSnapshot: true,
			Snapshots: []apitypes.AgentQuotaSnapshot{
				{
					Agent:      "copilot",
					AccountKey: "default",
					PlanTier:   "individual",
					Source:     "api",
					Status:     apitypes.QuotaStatusOK,
					CapturedAt: t1,
					Buckets: []apitypes.QuotaBucket{
						{ID: "copilot-premium", Label: "Premium", Window: apitypes.QuotaWindowMonthly, RemainingPct: floatPtr(50)},
					},
				},
			},
		})

		// 非全量刷新（例如单代理立即刷新）解析出真实账号后，应自动清除旧的 default 占位行。
		t2 := t1.Add(time.Minute)
		st.ApplyQuotaReport(apitypes.QuotaReportRequest{
			MachineID:    "m1",
			MachineName:  "Laptop",
			Platform:     "windows",
			ReportedAt:   t2,
			FullSnapshot: false,
			Snapshots: []apitypes.AgentQuotaSnapshot{
				{
					Agent:        "copilot",
					AccountKey:   "user:ynlea",
					AccountLabel: "ynlea",
					PlanTier:     "individual",
					Source:       "api",
					Status:       apitypes.QuotaStatusOK,
					CapturedAt:   t2,
					Buckets: []apitypes.QuotaBucket{
						{ID: "copilot-premium", Label: "Premium", Window: apitypes.QuotaWindowMonthly, RemainingPct: floatPtr(40)},
					},
				},
			},
		})

		res := st.ListQuotas(apitypes.QuotaQuery{MachineID: "m1"})
		if len(res.Quotas) != 1 || res.Quotas[0].AccountKey != "user:ynlea" || res.Quotas[0].AccountLabel != "ynlea" {
			t.Fatalf("expected default row replaced by user:ynlea, got %+v", res.Quotas)
		}
	}

	t.Run("memory", func(t *testing.T) {
		run(t, NewMemory(50))
	})
	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "test.db"))
		if err != nil {
			t.Fatalf("NewSQLite: %v", err)
		}
		defer st.Close()
		run(t, st)
	})
}

func TestQuotaWindowUsageAggregation(t *testing.T) {
	run := func(t *testing.T, st Store) {
		now := time.Date(2026, 12, 11, 13, 0, 0, 0, time.UTC)
		reset5h := now.Add(2 * time.Hour)            // 窗口起于 now - 3h
		resetWeekly := now.Add(2 * 24 * time.Hour)   // 窗口起于 now - 5d

		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   "m1",
			MachineName: "Company",
			Platform:    "windows",
			ReportedAt:  now,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:    "e-g-recent",
					Agent:        "antigravity",
					AccountKey:   "email:acct1",
					Model:        "gemini-2.5-pro",
					OccurredAt:   now.Add(-90 * time.Minute),
					InputTokens:  10_000_000,
					OutputTokens: 1_000_000,
				},
				{
					DedupeKey:    "e-3p-recent",
					Agent:        "antigravity",
					AccountKey:   "email:acct1",
					Model:        "claude-sonnet-4-5",
					OccurredAt:   now.Add(-45 * time.Minute),
					InputTokens:  5_000_000,
					OutputTokens: 500_000,
				},
				{
					// 同设备但属于其他账号，必须排除。
					DedupeKey:    "e-other-acct",
					Agent:        "antigravity",
					AccountKey:   "email:other",
					Model:        "gemini-2.5-pro",
					OccurredAt:   now.Add(-30 * time.Minute),
					InputTokens:  99_000_000,
					OutputTokens: 1_000_000,
				},
				{
					// 超过 7 天窗口边界，必须排除。
					DedupeKey:    "e-too-old",
					Agent:        "antigravity",
					AccountKey:   "email:acct1",
					Model:        "gemini-2.5-pro",
					OccurredAt:   now.Add(-8 * 24 * time.Hour),
					InputTokens:  50_000_000,
					OutputTokens: 1_000_000,
				},
			},
		})

		// 第二台设备 m2 上存在未打账号标识的历史事件（2 天前），应按同账号设备兜底计入周限额但不计入 5 小时限额。
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   "m2",
			MachineName: "Home",
			Platform:    "windows",
			ReportedAt:  now,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:    "e-g-m2-fallback",
					Agent:        "antigravity",
					Model:        "gemini-2.5-pro",
					OccurredAt:   now.Add(-48 * time.Hour),
					InputTokens:  20_000_000,
					OutputTokens: 2_000_000,
				},
			},
		})

		resp := st.QuotaWindowUsage(apitypes.QuotaWindowUsageRequest{
			Agent:      "antigravity",
			AccountKey: "email:acct1",
			MachineIDs: []string{"m1", "m2"},
			Now:        &now,
			Buckets: []apitypes.QuotaWindowUsageBucketSpec{
				{ID: "gemini-weekly", Group: "Gemini Models", Window: apitypes.QuotaWindowWeekly, WindowMinutes: 10080, ResetsAt: &resetWeekly},
				{ID: "gemini-5h", Group: "Gemini Models", Window: apitypes.QuotaWindow5h, WindowMinutes: 300, ResetsAt: &reset5h},
				{ID: "3p-weekly", Group: "Claude and GPT models", Window: apitypes.QuotaWindowWeekly, WindowMinutes: 10080, ResetsAt: &resetWeekly},
				{ID: "3p-5h", Group: "Claude and GPT models", Window: apitypes.QuotaWindow5h, WindowMinutes: 300, ResetsAt: &reset5h},
			},
		})

		if len(resp.Buckets) != 4 {
			t.Fatalf("expected 4 bucket results, got %d", len(resp.Buckets))
		}
		byID := map[string]apitypes.QuotaWindowBucketUsage{}
		for _, b := range resp.Buckets {
			byID[b.BucketID] = b
		}
		// gemini-weekly = 11M (m1 exact) + 22M (m2 fallback) = 33M
		gw := byID["gemini-weekly"]
		if !gw.Supported || gw.RealUsage != 33_000_000 || gw.EventCount != 2 || !gw.AccountMatched || !gw.FallbackMatched {
			t.Fatalf("unexpected gemini-weekly: %+v", gw)
		}
		if gw.EstimatedCostUSD == nil || *gw.EstimatedCostUSD <= 0 {
			t.Fatalf("expected positive estimated cost for gemini-weekly, got %+v", gw.EstimatedCostUSD)
		}
		// gemini-5h = 11M (m1 exact only)
		g5 := byID["gemini-5h"]
		if !g5.Supported || g5.RealUsage != 11_000_000 || g5.EventCount != 1 || !g5.AccountMatched || g5.FallbackMatched {
			t.Fatalf("unexpected gemini-5h: %+v", g5)
		}
		// 3p-5h & 3p-weekly = 5.5M (claude-sonnet only)
		if byID["3p-5h"].RealUsage != 5_500_000 || byID["3p-weekly"].RealUsage != 5_500_000 {
			t.Fatalf("unexpected 3p buckets: 5h=%+v weekly=%+v", byID["3p-5h"], byID["3p-weekly"])
		}

		// ZCode MCP TIME_LIMIT 不应按 token 窗口统计。
		zResp := st.QuotaWindowUsage(apitypes.QuotaWindowUsageRequest{
			Agent:      "zcode",
			AccountKey: "key:abc",
			MachineIDs: []string{"m1"},
			Now:        &now,
			Buckets: []apitypes.QuotaWindowUsageBucketSpec{
				{ID: "zcode-time_limit-0", Label: "MCP Limit", Window: apitypes.QuotaWindowMonthly, WindowMinutes: 43200, ResetsAt: &resetWeekly},
			},
		})
		if len(zResp.Buckets) != 1 || zResp.Buckets[0].Supported {
			t.Fatalf("expected zcode MCP time_limit unsupported, got %+v", zResp.Buckets)
		}
	}

	t.Run("memory", func(t *testing.T) {
		run(t, NewMemory(50))
	})
	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "test.db"))
		if err != nil {
			t.Fatalf("NewSQLite: %v", err)
		}
		defer st.Close()
		run(t, st)
	})
}
