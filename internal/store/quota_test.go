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
