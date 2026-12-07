package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestContextBreakdownStoreRoundtrip(t *testing.T) {
	runCase := func(t *testing.T, st Store) {
		t.Helper()
		t1 := time.Date(2026, 12, 7, 10, 0, 0, 0, time.UTC)
		t2 := t1.Add(2 * time.Minute)

		// 1. 首次上报事件 + 原生上下文快照（不带 context_limit，由模型价表补齐）
		acc, dup := st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   "m1",
			MachineName: "dev-box",
			Platform:    "linux",
			ReportedAt:  t1,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:      "antigravity:s1:step:1",
					Agent:          "antigravity",
					Model:          "claude-sonnet-4-6",
					SessionID:      "s1",
					OccurredAt:     t1,
					InputTokens:    1200,
					OutputTokens:   400,
					CacheHitTokens: 18000,
				},
			},
			ContextSnapshots: []apitypes.SessionContextBreakdown{
				{
					Agent:             "antigravity",
					SessionID:         "s1",
					Model:             "claude-sonnet-4-6",
					ContextUsed:       19200,
					RequestBudget:     256000,
					Source:            apitypes.ContextBreakdownExact,
					UpdatedAt:         t1,
					ToolResults:       8000,
					AssistantReplies:  4000,
					SubagentNotices:   1200,
					SystemTools:       1500,
					UserRules:         1000,
					SystemPrompt:      1200,
					CompactionSummary: 800,
					Skills:            600,
					MCPTools:          500,
					UserMessages:      400,
				},
			},
		})
		if acc != 2 || dup != 0 {
			t.Fatalf("first report got accepted=%d dup=%d, want 2/0", acc, dup)
		}

		got := st.SessionUsage(apitypes.SessionUsageQuery{
			MachineID: "m1",
			Agent:     "antigravity",
			SessionID: "s1",
		})
		if got.ContextBreakdown == nil {
			t.Fatalf("expected non-nil ContextBreakdown")
		}
		cb := got.ContextBreakdown
		if cb.Source != apitypes.ContextBreakdownExact || cb.ContextUsed != 19200 || cb.ToolResults != 8000 || cb.MCPTools != 500 {
			t.Fatalf("unexpected breakdown: %+v", cb)
		}
		if cb.ContextLimit != 1_000_000 {
			t.Fatalf("expected context_limit enriched to 1000000 from price table, got %d", cb.ContextLimit)
		}

		// 2. 相同内容重发应幂等跳过（accepted=0）
		acc2, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:  "m1",
			ReportedAt: t1,
			ContextSnapshots: []apitypes.SessionContextBreakdown{
				{
					Agent:             "antigravity",
					SessionID:         "s1",
					Model:             "claude-sonnet-4-6",
					ContextUsed:       19200,
					RequestBudget:     256000,
					Source:            apitypes.ContextBreakdownExact,
					UpdatedAt:         t1,
					ToolResults:       8000,
					AssistantReplies:  4000,
					SubagentNotices:   1200,
					SystemTools:       1500,
					UserRules:         1000,
					SystemPrompt:      1200,
					CompactionSummary: 800,
					Skills:            600,
					MCPTools:          500,
					UserMessages:      400,
				},
			},
		})
		if acc2 != 0 {
			t.Fatalf("duplicate identical snapshot should not increment accepted, got %d", acc2)
		}

		// 3. 更新新快照应覆盖旧值
		acc3, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:  "m1",
			ReportedAt: t2,
			ContextSnapshots: []apitypes.SessionContextBreakdown{
				{
					Agent:            "antigravity",
					SessionID:        "s1",
					Model:            "claude-sonnet-4-6",
					ContextUsed:      24500,
					ContextLimit:     512000,
					Source:           apitypes.ContextBreakdownExact,
					UpdatedAt:        t2,
					ToolResults:      12000,
					AssistantReplies: 6500,
					SystemPrompt:     3000,
					UserMessages:     3000,
				},
			},
		})
		if acc3 != 1 {
			t.Fatalf("updated snapshot expected accepted=1, got %d", acc3)
		}
		got2 := st.SessionUsage(apitypes.SessionUsageQuery{
			MachineID: "m1",
			Agent:     "antigravity",
			SessionID: "s1",
		})
		if got2.ContextBreakdown == nil || got2.ContextBreakdown.ContextUsed != 24500 || got2.ContextBreakdown.ContextLimit != 512000 {
			t.Fatalf("updated breakdown mismatch: %+v", got2.ContextBreakdown)
		}

		// 4. 删除设备应同步清理上下文快照
		if err := st.DeleteMachine("m1"); err != nil {
			t.Fatalf("DeleteMachine failed: %v", err)
		}
		got3 := st.SessionUsage(apitypes.SessionUsageQuery{
			MachineID: "m1",
			Agent:     "antigravity",
			SessionID: "s1",
		})
		if got3.ContextBreakdown != nil {
			t.Fatalf("expected nil ContextBreakdown after DeleteMachine, got %+v", got3.ContextBreakdown)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "test.db")
		st, err := NewSQLite(dbPath)
		if err != nil {
			t.Fatalf("NewSQLite: %v", err)
		}
		defer st.Close()
		runCase(t, st)
	})
	t.Run("memory", func(t *testing.T) {
		st := NewMemory(50)
		defer st.Close()
		runCase(t, st)
	})
}

func TestContextSnapshotSameSecondUpsertOrdering(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "ctx_subsec.db")
	sq, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()

	baseSec := time.Date(2026, 12, 7, 16, 0, 0, 0, time.UTC)
	t100ms := baseSec.Add(100 * time.Millisecond)
	t120ms := baseSec.Add(120 * time.Millisecond)
	t500ms := baseSec.Add(500 * time.Millisecond)

	// 1. 直接写入一条历史遗留无小数格式 "2026-12-07T16:00:00Z"，模拟老库/混合格式数据。
	if _, err := sq.db.Exec(`
INSERT INTO session_context_snapshots(
  machine_id, agent, session_id, model, context_used, context_limit, request_budget, source, updated_at, user_messages
) VALUES('m1', 'claude', 's-same-sec', 'claude-sonnet-4-6', 1000, 200000, 0, 'estimated', '2026-12-07T16:00:00Z', 1000)`); err != nil {
		t.Fatal(err)
	}

	// 2. 同秒更晚的 .100Z 快照必须覆盖 "16:00:00Z"（修复 '.' < 'Z' 错判）。
	acc, _ := sq.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:  "m1",
		ReportedAt: t100ms,
		ContextSnapshots: []apitypes.SessionContextBreakdown{{
			Agent:        "claude",
			SessionID:    "s-same-sec",
			Model:        "claude-sonnet-4-6",
			ContextUsed:  2000,
			Source:       apitypes.ContextBreakdownEstimated,
			UpdatedAt:    t100ms,
			UserMessages: 2000,
		}},
	})
	if acc != 1 {
		t.Fatalf("expected .100Z to update whole-second legacy snapshot, got acc=%d", acc)
	}

	// 3. .120Z 必须覆盖 .100Z（修复 RFC3339Nano 去尾零导致 ".1Z" > ".12Z"）。
	acc2, _ := sq.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:  "m1",
		ReportedAt: t120ms,
		ContextSnapshots: []apitypes.SessionContextBreakdown{{
			Agent:        "claude",
			SessionID:    "s-same-sec",
			Model:        "claude-sonnet-4-6",
			ContextUsed:  3000,
			Source:       apitypes.ContextBreakdownEstimated,
			UpdatedAt:    t120ms,
			UserMessages: 3000,
		}},
	})
	if acc2 != 1 {
		t.Fatalf("expected .120Z to update .100Z snapshot, got acc=%d", acc2)
	}

	// 4. .500Z 覆盖 .120Z，随后陈旧的整秒 16:00:00Z 绝不能回写覆盖 .500Z！
	acc3, _ := sq.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:  "m1",
		ReportedAt: t500ms,
		ContextSnapshots: []apitypes.SessionContextBreakdown{{
			Agent:        "claude",
			SessionID:    "s-same-sec",
			Model:        "claude-sonnet-4-6",
			ContextUsed:  5000,
			Source:       apitypes.ContextBreakdownExact,
			UpdatedAt:    t500ms,
			UserMessages: 5000,
		}},
	})
	if acc3 != 1 {
		t.Fatalf("expected .500Z to update snapshot, got acc=%d", acc3)
	}

	accStale, _ := sq.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:  "m1",
		ReportedAt: baseSec,
		ContextSnapshots: []apitypes.SessionContextBreakdown{{
			Agent:        "claude",
			SessionID:    "s-same-sec",
			Model:        "claude-sonnet-4-6",
			ContextUsed:  999,
			Source:       apitypes.ContextBreakdownEstimated,
			UpdatedAt:    baseSec,
			UserMessages: 999,
		}},
	})
	if accStale != 0 {
		t.Fatalf("stale whole-second snapshot must NOT overwrite .500Z, got acc=%d", accStale)
	}
	got := sq.SessionUsage(apitypes.SessionUsageQuery{MachineID: "m1", Agent: "claude", SessionID: "s-same-sec"})
	if got.ContextBreakdown == nil || got.ContextBreakdown.ContextUsed != 5000 || got.ContextBreakdown.Source != apitypes.ContextBreakdownExact {
		t.Fatalf("unexpected final snapshot: %+v", got.ContextBreakdown)
	}
}
