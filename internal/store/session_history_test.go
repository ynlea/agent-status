package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func seedSessionHistoryFixtures(t *testing.T, st Store) {
	t.Helper()
	t0 := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)

	// 先通过 Report 写入设备与会话标题/工作目录（模拟持久化 session_projects）。
	st.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m1",
		MachineName: "dev-box",
		Platform:    "linux",
		ReportedAt:  t0,
		Sessions: []apitypes.Session{
			{
				Agent:       "opencode",
				SessionID:   "root-1",
				DisplayName: "优化历史会话检索与归并",
				Cwd:         "/home/dev/agent-status",
				State:       apitypes.StateDone,
				UpdatedAt:   t0.Add(10 * time.Minute),
			},
			{
				Agent:           "opencode",
				SessionID:       "sub-1",
				ParentSessionID: "root-1",
				DisplayName:     "子代理-索引调研",
				Cwd:             "/home/dev/agent-status",
				State:           apitypes.StateDone,
				UpdatedAt:       t0.Add(8 * time.Minute),
			},
			{
				Agent:       "claude",
				SessionID:   "cl-1",
				DisplayName: "Refactor pricing calculator",
				Cwd:         "/home/dev/billing",
				State:       apitypes.StateDone,
				UpdatedAt:   t0.Add(2 * time.Hour),
			},
		},
	})
	st.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m2",
		MachineName: "win-desktop",
		Platform:    "windows",
		ReportedAt:  t0.Add(3 * time.Hour),
		Sessions: []apitypes.Session{
			{
				Agent:       "codex",
				SessionID:   "cx-1",
				DisplayName: "排查构建流水线问题",
				Cwd:         `C:\work\infra`,
				State:       apitypes.StateDone,
				UpdatedAt:   t0.Add(3 * time.Hour),
			},
		},
	})

	f64 := func(v float64) *float64 { return &v }

	// 上报多条用量事件（含主子归并、工具实报费用、多模型）。
	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m1",
		MachineName: "dev-box",
		Platform:    "linux",
		ReportedAt:  t0.Add(2 * time.Hour),
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:       "e1",
				Agent:           "opencode",
				Model:           "claude-sonnet-4-5",
				SessionID:       "root-1",
				OccurredAt:      t0,
				InputTokens:     1000,
				OutputTokens:    500,
				CacheHitTokens:  200,
				ReportedCostUSD: f64(0.12),
				DurationMs:      60_000,
				IsTurnStart:     true,
			},
			{
				DedupeKey:       "e2",
				Agent:           "opencode",
				Model:           "claude-opus-4-5",
				SessionID:       "root-1",
				OccurredAt:      t0.Add(10 * time.Minute),
				InputTokens:     2000,
				OutputTokens:    1000,
				ReportedCostUSD: f64(0.48),
				DurationMs:      120_000,
				IsTurnStart:     true,
			},
			{
				DedupeKey:       "e3",
				Agent:           "opencode",
				Model:           "claude-haiku-4-5",
				SessionID:       "sub-1",
				ParentSessionID: "root-1",
				OccurredAt:      t0.Add(5 * time.Minute),
				InputTokens:     4000,
				OutputTokens:    1000,
				ReportedCostUSD: f64(0.05),
				DurationMs:      30_000,
				IsTurnStart:     true,
			},
			{
				DedupeKey:       "e4",
				Agent:           "claude",
				Model:           "claude-opus-4-5",
				SessionID:       "cl-1",
				OccurredAt:      t0.Add(2 * time.Hour),
				InputTokens:     500,
				OutputTokens:    200,
				ReportedCostUSD: f64(0.90),
				DurationMs:      20_000,
				IsTurnStart:     true,
			},
		},
	})
	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m2",
		MachineName: "win-desktop",
		Platform:    "windows",
		ReportedAt:  t0.Add(3 * time.Hour),
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:       "e5",
				Agent:           "codex",
				Model:           "gpt-5-codex",
				SessionID:       "cx-1",
				OccurredAt:      t0.Add(3 * time.Hour),
				InputTokens:     300,
				OutputTokens:    100,
				ReportedCostUSD: f64(0.02),
				DurationMs:      5_000,
				IsTurnStart:     true,
			},
		},
	})
}

func runSessionHistoryContractSuite(t *testing.T, st Store) {
	t.Helper()
	seedSessionHistoryFixtures(t, st)

	// 1. 默认按子代理归并：共 3 个顶层会话（root-1 吃进 sub-1，cl-1，cx-1）。
	res := st.ListSessionHistory(apitypes.SessionHistoryQuery{
		RollupSubagents: true,
		Limit:           30,
	})
	if res.Total != 3 || len(res.Items) != 3 {
		t.Fatalf("expected 3 rolled-up sessions, got total=%d len=%d items=%+v", res.Total, len(res.Items), res.Items)
	}
	// 默认按 last_at 倒序：cx-1 (3h) > cl-1 (2h) > root-1 (10m)
	if res.Items[0].SessionID != "cx-1" || res.Items[1].SessionID != "cl-1" || res.Items[2].SessionID != "root-1" {
		t.Fatalf("unexpected default sort order: %+v", res.Items)
	}
	root := res.Items[2]
	if root.SubagentCount != 1 {
		t.Fatalf("expected root-1 subagent_count=1, got %d", root.SubagentCount)
	}
	// root-1 real_usage = (1000+500+200) + (2000+1000) + (4000+1000) = 9700
	if root.RealUsage != 9700 {
		t.Fatalf("expected root-1 rolled-up real_usage=9700, got %d", root.RealUsage)
	}
	if root.TurnCount != 3 {
		t.Fatalf("expected root-1 turn_count=3, got %d", root.TurnCount)
	}

	// 2. 不归并子代理：共 4 条会话。
	rawRes := st.ListSessionHistory(apitypes.SessionHistoryQuery{
		RollupSubagents: false,
		Limit:           30,
	})
	if rawRes.Total != 4 || len(rawRes.Items) != 4 {
		t.Fatalf("expected 4 unrolled sessions, got total=%d len=%d", rawRes.Total, len(rawRes.Items))
	}

	// 3. 排序：real_usage、cost、duration。
	byUsage := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Sort: "real_usage"})
	if byUsage.Items[0].SessionID != "root-1" {
		t.Fatalf("sort real_usage top=%s want root-1", byUsage.Items[0].SessionID)
	}
	byCost := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Sort: "cost"})
	if byCost.Items[0].SessionID != "cl-1" {
		t.Fatalf("sort cost top=%s want cl-1 (0.90 vs 0.65)", byCost.Items[0].SessionID)
	}
	byDur := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Sort: "duration"})
	if byDur.Items[0].SessionID != "root-1" {
		t.Fatalf("sort duration top=%s want root-1", byDur.Items[0].SessionID)
	}

	// 4. 分页：limit=2, offset=0 -> has_more=true; offset=2 -> len=1, has_more=false。
	p1 := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Limit: 2, Offset: 0})
	if len(p1.Items) != 2 || !p1.HasMore || p1.Total != 3 {
		t.Fatalf("page1=%+v", p1)
	}
	p2 := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true, Limit: 2, Offset: 2})
	if len(p2.Items) != 1 || p2.HasMore || p2.Total != 3 {
		t.Fatalf("page2=%+v", p2)
	}

	// 5. 全文搜索：中文长词（FTS5 trigram）、中文短词（<3字 LIKE 兜底）、英文、路径、模型。
	for _, tc := range []struct {
		q    string
		want string
	}{
		{"优化历史会话", "root-1"},
		{"优化", "root-1"},
		{"Refactor", "cl-1"},
		{"billing", "cl-1"},
		{"gpt-5-codex", "cx-1"},
	} {
		found := st.ListSessionHistory(apitypes.SessionHistoryQuery{Query: tc.q, RollupSubagents: true})
		if found.Total < 1 || found.Items[0].SessionID != tc.want {
			t.Fatalf("search q=%q got total=%d items=%+v want %s", tc.q, found.Total, found.Items, tc.want)
		}
	}

	// 6. 单会话明细：包含 Meta 与子代理列表。
	detail := st.SessionUsage(apitypes.SessionUsageQuery{
		MachineID: "m1",
		Agent:     "opencode",
		SessionID: "root-1",
	})
	if detail.Meta == nil {
		t.Fatalf("expected non-nil SessionUsage.Meta")
	}
	if detail.Meta.Title != "优化历史会话检索与归并" || detail.Meta.MachineName != "dev-box" {
		t.Fatalf("unexpected detail meta=%+v", detail.Meta)
	}
	if len(detail.Subagents) != 1 || detail.Subagents[0].SessionID != "sub-1" || detail.Subagents[0].Title != "子代理-索引调研" {
		t.Fatalf("unexpected detail subagents=%+v", detail.Subagents)
	}
	if detail.Summary.RealUsage != 9700 {
		t.Fatalf("expected detail summary real_usage=9700, got %d", detail.Summary.RealUsage)
	}

	// 7. 设备改名后，历史会话列表与搜索同步反映新名称。
	if _, err := st.RenameMachine("m2", "书房工作站"); err != nil {
		t.Fatalf("RenameMachine: %v", err)
	}
	renamed := st.ListSessionHistory(apitypes.SessionHistoryQuery{Query: "书房工作站", RollupSubagents: true})
	if renamed.Total != 1 || renamed.Items[0].SessionID != "cx-1" || renamed.Items[0].MachineName != "书房工作站" {
		t.Fatalf("expected renamed machine searchable, got %+v", renamed)
	}

	// 8. 一次性配对令牌：单次消费有效，第二次必须拒绝。
	tok, exp, err := st.CreatePairingToken(10*time.Minute, "test-node")
	if err != nil || tok == "" || !exp.After(time.Now()) {
		t.Fatalf("CreatePairingToken tok=%q exp=%v err=%v", tok, exp, err)
	}
	ok, err := st.ConsumePairingToken(tok, "m-new")
	if err != nil || !ok {
		t.Fatalf("first ConsumePairingToken ok=%v err=%v", ok, err)
	}
	ok2, err := st.ConsumePairingToken(tok, "m-new")
	if err != nil || ok2 {
		t.Fatalf("second ConsumePairingToken must fail, got ok=%v err=%v", ok2, err)
	}
	bad, err := st.ConsumePairingToken("pt_nonexistent", "m-x")
	if err != nil || bad {
		t.Fatalf("unknown token must fail, got ok=%v err=%v", bad, err)
	}

	// 9. 监测端运维命令与 result_json 持久化。
	cmd, err := st.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeGetUsageConfig,
	})
	if err != nil {
		t.Fatalf("EnqueueCommand monitor: %v", err)
	}
	pulled, err := st.PullCommands("m1", 1)
	if err != nil || len(pulled) != 1 || pulled[0].ID != cmd.ID {
		t.Fatalf("PullCommands got %+v err=%v", pulled, err)
	}
	resJSON := `{"version":"v0.2.0","os":"linux","usage_disabled_agents":["pi"]}`
	if _, err := st.CompleteCommand(cmd.ID, apitypes.CommandResultRequest{
		MachineID:  "m1",
		Status:     apitypes.CommandStatusSucceeded,
		ResultJSON: resJSON,
	}); err != nil {
		t.Fatalf("CompleteCommand: %v", err)
	}
	gotCmd, err := st.GetCommand(cmd.ID)
	if err != nil || gotCmd.ResultJSON != resJSON || gotCmd.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("GetCommand got %+v err=%v", gotCmd, err)
	}
}

func TestSessionHistoryAndPairing_SQLite(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "history.db")
	st, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	// 验证 WAL 模式已开启。
	var mode string
	if err := st.db.QueryRow(`PRAGMA journal_mode`).Scan(&mode); err != nil {
		t.Fatal(err)
	}
	if mode != "wal" {
		t.Fatalf("expected journal_mode=wal, got %q", mode)
	}

	runSessionHistoryContractSuite(t, st)

	// 验证全量 RebuildSessionRollups 幂等性。
	if err := st.RebuildSessionRollups(); err != nil {
		t.Fatalf("RebuildSessionRollups: %v", err)
	}
	after := st.ListSessionHistory(apitypes.SessionHistoryQuery{RollupSubagents: true})
	if after.Total != 3 {
		t.Fatalf("after rebuild total=%d want 3", after.Total)
	}
}

func TestSessionHistoryAndPairing_Memory(t *testing.T) {
	st := NewMemory(50)
	runSessionHistoryContractSuite(t, st)
}
