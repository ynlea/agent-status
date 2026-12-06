package store

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSQLiteTwoMachinesAndCleanup(t *testing.T) {
	path := filepath.Join(t.TempDir(), "t.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	now := time.Now().UTC()
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "one", State: apitypes.StateWorking, UpdatedAt: now},
			{Agent: "codex", SessionID: "s2", DisplayName: "two", State: apitypes.StateConfirm, UpdatedAt: now},
		},
	})
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m2", MachineName: "b", Platform: "windows", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s9", DisplayName: "win", State: apitypes.StateDone, UpdatedAt: now},
		},
	})

	if len(s.ListMachines()) != 2 {
		t.Fatalf("machines=%d", len(s.ListMachines()))
	}
	if len(s.ListSessions("m1")) != 2 {
		t.Fatalf("m1 sessions=%d", len(s.ListSessions("m1")))
	}

	// force old history then cleanup
	_, err = s.db.Exec(`UPDATE history SET at = ?`, time.Now().UTC().Add(-48*time.Hour).Format(time.RFC3339Nano))
	if err != nil {
		t.Fatal(err)
	}
	del, _ := s.Cleanup(3600, 50, 1)
	if del == 0 {
		t.Fatal("expected history deleted by TTL")
	}
}

func TestSQLiteReportDropsMissingSessions(t *testing.T) {
	path := filepath.Join(t.TempDir(), "drop.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	now := time.Now().UTC()
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "keep", DisplayName: "k", State: apitypes.StateWorking, UpdatedAt: now},
			{Agent: "claude", SessionID: "test-sum", DisplayName: "x", State: apitypes.StateWorking, Message: "编译一份release的apk", UpdatedAt: now},
		},
	})
	if len(s.ListSessions("m1")) != 2 {
		t.Fatalf("want 2 sessions, got %d", len(s.ListSessions("m1")))
	}
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now.Add(time.Second),
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "keep", DisplayName: "k", State: apitypes.StateDone, UpdatedAt: now.Add(time.Second)},
		},
	})
	list := s.ListSessions("m1")
	if len(list) != 1 {
		t.Fatalf("want 1 session after drop, got %d", len(list))
	}
	if list[0].SessionID != "keep" {
		t.Fatalf("unexpected session %s", list[0].SessionID)
	}
}

// A partial report (full_snapshot=false, e.g. the pi extension's realtime
// single-session upsert) must not prune sessions absent from it.
func TestSQLitePartialReportDoesNotDrop(t *testing.T) {
	path := filepath.Join(t.TempDir(), "partial.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	now := time.Now().UTC()
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "c1", DisplayName: "c", State: apitypes.StateWorking, UpdatedAt: now},
			{Agent: "pi", SessionID: "p1", DisplayName: "p", State: apitypes.StateWorking, UpdatedAt: now},
		},
	})
	// Extension-style upsert: only the pi session, marked partial.
	full := false
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now.Add(time.Second),
		FullSnapshot: &full,
		Sessions: []apitypes.Session{
			{Agent: "pi", SessionID: "p1", DisplayName: "p", State: apitypes.StateIdle, UpdatedAt: now.Add(time.Second)},
		},
	})
	list := s.ListSessions("m1")
	if len(list) != 2 {
		t.Fatalf("partial report dropped sessions: want 2, got %d", len(list))
	}
}

func TestSQLiteStartedAtStableAndRealUsage(t *testing.T) {
	path := filepath.Join(t.TempDir(), "metrics.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	t0 := time.Date(2026, 7, 21, 10, 0, 0, 0, time.UTC)
	t1 := t0.Add(5 * time.Minute)
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "host-raw", Platform: "linux", ReportedAt: t0,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateWorking, UpdatedAt: t0},
		},
	})
	list := s.ListSessions("m1")
	if len(list) != 1 || list[0].StartedAt == nil {
		t.Fatalf("expected started_at, got %+v", list)
	}
	first := *list[0].StartedAt

	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "host-raw", Platform: "linux", ReportedAt: t1,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateWorking, Message: "still", UpdatedAt: t1},
		},
	})
	list = s.ListSessions("m1")
	if list[0].StartedAt == nil || !list[0].StartedAt.Equal(first) {
		t.Fatalf("started_at changed: first=%v now=%v", first, list[0].StartedAt)
	}

	acc, _ := s.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "host-raw", Platform: "linux", ReportedAt: t1,
		Events: []apitypes.UsageEvent{
			{
				DedupeKey: "d1", Agent: "claude", Model: "opus", SessionID: "s1",
				OccurredAt: t1, InputTokens: 100, OutputTokens: 50, ReasoningTokens: 10,
				CacheWriteTokens: 20, CacheHitTokens: 5,
			},
			{
				DedupeKey: "d2", Agent: "claude", Model: "opus", SessionID: "s1",
				OccurredAt: t1, InputTokens: 15, OutputTokens: 0,
			},
		},
	})
	if acc != 2 {
		t.Fatalf("accepted=%d", acc)
	}
	list = s.ListSessions("m1")
	// 100+50+20+5 + 15 = 190 (reasoning excluded from real_usage)
	if list[0].RealUsage != 190 {
		t.Fatalf("real_usage=%d want 190", list[0].RealUsage)
	}
}

func TestSQLiteRenameThenReportUsesLockedName(t *testing.T) {
	path := filepath.Join(t.TempDir(), "rename.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	now := time.Now().UTC()
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "raw-hostname", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateWorking, UpdatedAt: now},
		},
	})
	if _, err := s.RenameMachine("m1", "书房电脑"); err != nil {
		t.Fatal(err)
	}
	changed, _ := s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "raw-hostname", Platform: "linux", ReportedAt: now.Add(time.Second),
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateConfirm, UpdatedAt: now.Add(time.Second)},
		},
	})
	if len(changed) != 1 {
		t.Fatalf("changed=%d", len(changed))
	}
	if changed[0].MachineName != "书房电脑" {
		t.Fatalf("changed machine_name=%q", changed[0].MachineName)
	}
	list := s.ListSessions("m1")
	if len(list) != 1 || list[0].MachineName != "书房电脑" {
		t.Fatalf("list machine_name=%v", list)
	}
	hist := s.ListHistory(5)
	if len(hist) == 0 || hist[0].MachineName != "书房电脑" {
		t.Fatalf("history machine_name=%v", hist)
	}
}

func TestSQLiteParentSessionID(t *testing.T) {
	path := filepath.Join(t.TempDir(), "parent.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	now := time.Now().UTC()
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "codex", SessionID: "root", DisplayName: "main", State: apitypes.StateWorking, UpdatedAt: now},
			{Agent: "codex", SessionID: "child", DisplayName: "Raman", State: apitypes.StateWorking, ParentSessionID: "root", UpdatedAt: now},
		},
	})
	list := s.ListSessions("m1")
	if len(list) != 2 {
		t.Fatalf("len=%d", len(list))
	}
	byID := map[string]apitypes.Session{}
	for _, sess := range list {
		byID[sess.SessionID] = sess
	}
	if byID["root"].ParentSessionID != "" {
		t.Fatalf("root parent=%q", byID["root"].ParentSessionID)
	}
	if byID["child"].ParentSessionID != "root" {
		t.Fatalf("child parent=%q", byID["child"].ParentSessionID)
	}
}

func TestSQLiteConfidenceAndAttentionReason(t *testing.T) {
	path := filepath.Join(t.TempDir(), "conf.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	now := time.Now().UTC()
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "dev", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{
				Agent:           "claude",
				SessionID:       "s-confirm",
				DisplayName:     "proj",
				State:           apitypes.StateConfirm,
				Confidence:      apitypes.ConfidenceExact,
				AttentionReason: "等待命令审批",
				UpdatedAt:       now,
			},
			{
				Agent:       "zed",
				SessionID:   "s-inferred",
				DisplayName: "zed-proj",
				State:       apitypes.StateWorking,
				Confidence:  apitypes.ConfidenceInferred,
				UpdatedAt:   now,
			},
		},
	})
	list := s.ListSessions("m1")
	byID := map[string]apitypes.Session{}
	for _, sess := range list {
		byID[sess.SessionID] = sess
	}
	if byID["s-confirm"].Confidence != apitypes.ConfidenceExact || byID["s-confirm"].AttentionReason != "等待命令审批" {
		t.Fatalf("unexpected confirm session: %+v", byID["s-confirm"])
	}
	if byID["s-inferred"].Confidence != apitypes.ConfidenceInferred || byID["s-inferred"].AttentionReason != "" {
		t.Fatalf("unexpected inferred session: %+v", byID["s-inferred"])
	}

	// 退出 confirm 后 attention_reason 应被清空。
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "dev", Platform: "linux", ReportedAt: now.Add(time.Second),
		Sessions: []apitypes.Session{
			{
				Agent:       "claude",
				SessionID:   "s-confirm",
				DisplayName: "proj",
				State:       apitypes.StateWorking,
				Confidence:  apitypes.ConfidenceExact,
				UpdatedAt:   now.Add(time.Second),
			},
		},
	})
	list = s.ListSessions("m1")
	if len(list) != 1 || list[0].AttentionReason != "" || list[0].State != apitypes.StateWorking {
		t.Fatalf("expected attention_reason cleared: %+v", list)
	}
}

func TestSQLiteDeleteMachineCascadesAllTables(t *testing.T) {
	path := filepath.Join(t.TempDir(), "delete.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	now := time.Date(2026, 8, 2, 10, 30, 0, 0, time.UTC)
	for _, mid := range []string{"m1", "m2"} {
		_, _ = s.ApplyReport(apitypes.ReportRequest{
			MachineID: mid, MachineName: "主机-" + mid, Platform: "linux", ReportedAt: now,
			Sessions: []apitypes.Session{
				{Agent: "claude", SessionID: "sess-" + mid, DisplayName: "项目-" + mid, Cwd: "/repo/" + mid, State: apitypes.StateWorking, UpdatedAt: now},
			},
		})
		s.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID: mid, MachineName: "主机-" + mid, Platform: "linux", ReportedAt: now,
			Events: []apitypes.UsageEvent{
				{DedupeKey: "u-" + mid, Agent: "claude", Model: "claude-sonnet-4-6", SessionID: "sess-" + mid, OccurredAt: now, InputTokens: 200, OutputTokens: 80},
			},
		})
		_, _ = s.EnqueueCommand(mid, apitypes.EnqueueCommandRequest{Type: apitypes.CommandTypeRescanUsage})
		s.ApplyQuotaReport(apitypes.QuotaReportRequest{
			MachineID: mid, MachineName: "主机-" + mid, Platform: "linux", ReportedAt: now,
			Snapshots: []apitypes.AgentQuotaSnapshot{
				{Agent: "claude", AccountKey: "acct-" + mid, Status: "ok", CapturedAt: now},
			},
			Diagnostics: []apitypes.QuotaDiagnostic{
				{Agent: "claude", Status: "ok"},
			},
		})
	}

	if err := s.DeleteMachine("m1"); err != nil {
		t.Fatalf("DeleteMachine m1: %v", err)
	}
	if err := s.DeleteMachine("m1"); !errors.Is(err, ErrMachineNotFound) {
		t.Fatalf("second DeleteMachine err=%v, want ErrMachineNotFound", err)
	}

	machines := s.ListMachines()
	if len(machines) != 1 || machines[0].MachineID != "m2" {
		t.Fatalf("machines=%+v, want only m2", machines)
	}
	if got := s.ListSessions("m1"); len(got) != 0 {
		t.Fatalf("m1 sessions=%+v, want empty", got)
	}
	if got := s.ListSessions("m2"); len(got) != 1 {
		t.Fatalf("m2 sessions=%+v, want 1", got)
	}
	if got := s.ListHistoryFiltered(apitypes.HistoryQuery{MachineID: "m1", Limit: 20}); len(got) != 0 {
		t.Fatalf("m1 history=%+v, want empty", got)
	}
	if got := s.ListHistoryFiltered(apitypes.HistoryQuery{MachineID: "m2", Limit: 20}); len(got) == 0 {
		t.Fatalf("m2 history unexpectedly empty")
	}

	// 验证 usage_events 与 usage_hourly_rollups 均已清除，且总计只剩 m2。
	from := now.Add(-2 * time.Hour)
	to := now.Add(2 * time.Hour)
	allSum := s.UsageSummary(apitypes.UsageQuery{From: from, To: to})
	if allSum.EventCount != 1 || allSum.RealUsage != 280 {
		t.Fatalf("total usage after delete=%+v, want 1 event / 280", allSum)
	}
	m1Sum := s.UsageSummary(apitypes.UsageQuery{From: from, To: to, MachineID: "m1"})
	if m1Sum.EventCount != 0 || m1Sum.RealUsage != 0 {
		t.Fatalf("m1 usage=%+v, want zero", m1Sum)
	}
	ev1, err := s.ListUsageEvents(apitypes.UsageEventsQuery{From: from, To: to, MachineID: "m1"})
	if err != nil || len(ev1.Items) != 0 {
		t.Fatalf("m1 usage events=%+v err=%v, want empty", ev1, err)
	}

	// 验证 session_rollups 与 FTS5 索引已同步清理且不损坏。
	sh1 := s.ListSessionHistory(apitypes.SessionHistoryQuery{Query: "项目-m1", RollupSubagents: true})
	if sh1.Total != 0 || len(sh1.Items) != 0 {
		t.Fatalf("m1 session history search=%+v, want empty", sh1)
	}
	sh2 := s.ListSessionHistory(apitypes.SessionHistoryQuery{Query: "项目-m2", RollupSubagents: true})
	if sh2.Total != 1 || len(sh2.Items) != 1 || sh2.Items[0].MachineID != "m2" {
		t.Fatalf("m2 session history search=%+v, want 1 item", sh2)
	}

	// 验证 commands、quotas、session_projects 等表均已清除。
	if cmds, err := s.PullCommands("m1", 10); err != nil || len(cmds) != 0 {
		t.Fatalf("m1 commands=%+v err=%v, want empty", cmds, err)
	}
	if cmds, err := s.PullCommands("m2", 10); err != nil || len(cmds) != 1 {
		t.Fatalf("m2 commands=%+v err=%v, want 1", cmds, err)
	}
	q1 := s.ListQuotas(apitypes.QuotaQuery{MachineID: "m1"})
	if len(q1.Quotas) != 0 || len(q1.Diagnostics) != 0 {
		t.Fatalf("m1 quotas=%+v, want empty", q1)
	}
	q2 := s.ListQuotas(apitypes.QuotaQuery{MachineID: "m2"})
	if len(q2.Quotas) != 1 || len(q2.Diagnostics) != 1 {
		t.Fatalf("m2 quotas=%+v, want 1", q2)
	}
	var spCount, hourlyCount int
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM session_projects WHERE machine_id='m1'`).Scan(&spCount)
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM usage_hourly_rollups WHERE machine_id='m1'`).Scan(&hourlyCount)
	if spCount != 0 || hourlyCount != 0 {
		t.Fatalf("leftover rows: session_projects=%d usage_hourly_rollups=%d", spCount, hourlyCount)
	}
}

func TestSQLiteMachineArchAndBinarySHA256Preserved(t *testing.T) {
	s, err := NewSQLite(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	sha := "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
	s.ApplyReport(apitypes.ReportRequest{
		MachineID:    "m-sha",
		MachineName:  "Box",
		Platform:     "linux",
		Arch:         "AMD64",
		Version:      "v0.7.0",
		BinarySHA256: "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789",
		ReportedAt:   time.Now().UTC(),
	})
	// 模拟不带 version/arch/binary_sha256 的局部上报，不应覆盖已有元数据。
	s.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m-sha",
		MachineName: "Box",
		Platform:    "linux",
		ReportedAt:  time.Now().UTC(),
	})
	list := s.ListMachines()
	if len(list) != 1 {
		t.Fatalf("machines=%+v, want 1", list)
	}
	if list[0].Arch != "amd64" || list[0].BinarySHA256 != sha || list[0].Version != "v0.7.0" {
		t.Fatalf("got machine=%+v, want arch=amd64 version=v0.7.0 sha=%s", list[0], sha)
	}
}
