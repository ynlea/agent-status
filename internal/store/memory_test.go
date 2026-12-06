package store

import (
	"errors"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestApplyReportStateChange(t *testing.T) {
	m := NewMemory(10)
	now := time.Date(2026, 7, 18, 12, 0, 0, 0, time.UTC)
	req := apitypes.ReportRequest{
		MachineID:   "m1",
		MachineName: "desk",
		Platform:    "linux",
		ReportedAt:  now,
		Sessions: []apitypes.Session{{
			Agent:       "claude",
			SessionID:   "s1",
			DisplayName: "demo",
			State:       apitypes.StateConfirm,
			UpdatedAt:   now,
		}},
	}
	changed, wasOnline := m.ApplyReport(req)
	if wasOnline {
		t.Fatal("expected first report not previously online")
	}
	if len(changed) != 1 {
		t.Fatalf("changed=%d", len(changed))
	}
	machines := m.ListMachines()
	if len(machines) != 1 || machines[0].MachineID != "m1" {
		t.Fatalf("machines=%v", machines)
	}
	sessions := m.ListSessions("m1")
	if len(sessions) != 1 || sessions[0].State != apitypes.StateConfirm {
		t.Fatalf("sessions=%v", sessions)
	}
	// same state: no change
	changed, _ = m.ApplyReport(req)
	if len(changed) != 0 {
		t.Fatalf("expected no change, got %d", len(changed))
	}
	// state flip
	req.Sessions[0].State = apitypes.StateWorking
	changed, _ = m.ApplyReport(req)
	if len(changed) != 1 {
		t.Fatalf("expected 1 change, got %d", len(changed))
	}
	hist := m.ListHistory(10)
	if len(hist) < 2 {
		t.Fatalf("history len=%d", len(hist))
	}
}

func TestMemoryStartedAtRealUsageAndRename(t *testing.T) {
	m := NewMemory(20)
	t0 := time.Date(2026, 7, 21, 11, 0, 0, 0, time.UTC)
	t1 := t0.Add(2 * time.Minute)
	changed, _ := m.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "raw", Platform: "linux", ReportedAt: t0,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateWorking, UpdatedAt: t0},
		},
	})
	if len(changed) != 1 || changed[0].StartedAt == nil {
		t.Fatalf("changed=%+v", changed)
	}
	first := *changed[0].StartedAt
	_, _ = m.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "raw", Platform: "linux", ReportedAt: t1,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateWorking, Message: "x", UpdatedAt: t1},
		},
	})
	list := m.ListSessions("m1")
	if list[0].StartedAt == nil || !list[0].StartedAt.Equal(first) {
		t.Fatalf("started_at not stable: %v vs %v", first, list[0].StartedAt)
	}

	m.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "raw", Platform: "linux", ReportedAt: t1,
		Events: []apitypes.UsageEvent{
			{DedupeKey: "u1", Agent: "claude", Model: "m", SessionID: "s1", OccurredAt: t1, InputTokens: 40, OutputTokens: 10},
		},
	})
	list = m.ListSessions("m1")
	if list[0].RealUsage != 50 {
		t.Fatalf("real_usage=%d", list[0].RealUsage)
	}

	if _, err := m.RenameMachine("m1", "客厅 Mac"); err != nil {
		t.Fatal(err)
	}
	changed, _ = m.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "raw", Platform: "linux", ReportedAt: t1.Add(time.Second),
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "demo", State: apitypes.StateDone, UpdatedAt: t1.Add(time.Second)},
		},
	})
	if len(changed) != 1 || changed[0].MachineName != "客厅 Mac" {
		t.Fatalf("rename notify name=%+v", changed)
	}
}

// A partial report (full_snapshot=false) must not prune absent sessions.
func TestMemoryPartialReportDoesNotDrop(t *testing.T) {
	m := NewMemory(10)
	now := time.Date(2026, 8, 1, 1, 0, 0, 0, time.UTC)
	_, _ = m.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "c1", DisplayName: "c", State: apitypes.StateWorking, UpdatedAt: now},
			{Agent: "pi", SessionID: "p1", DisplayName: "p", State: apitypes.StateWorking, UpdatedAt: now},
		},
	})
	full := false
	_, _ = m.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "a", Platform: "linux", ReportedAt: now.Add(time.Second),
		FullSnapshot: &full,
		Sessions: []apitypes.Session{
			{Agent: "pi", SessionID: "p1", DisplayName: "p", State: apitypes.StateIdle, UpdatedAt: now.Add(time.Second)},
		},
	})
	if got := len(m.ListSessions("m1")); got != 2 {
		t.Fatalf("partial report dropped sessions: want 2, got %d", got)
	}
}

func TestMemoryDeleteMachineCascadesAllData(t *testing.T) {
	m := NewMemory(20)
	now := time.Date(2026, 8, 2, 10, 0, 0, 0, time.UTC)

	for _, mid := range []string{"m1", "m2"} {
		_, _ = m.ApplyReport(apitypes.ReportRequest{
			MachineID: mid, MachineName: "node-" + mid, Platform: "linux", ReportedAt: now,
			Sessions: []apitypes.Session{
				{Agent: "claude", SessionID: "s-" + mid, DisplayName: "proj-" + mid, Cwd: "/work/" + mid, State: apitypes.StateWorking, UpdatedAt: now},
			},
		})
		m.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID: mid, MachineName: "node-" + mid, Platform: "linux", ReportedAt: now,
			Events: []apitypes.UsageEvent{
				{DedupeKey: "ev-" + mid, Agent: "claude", Model: "claude-sonnet-4-6", SessionID: "s-" + mid, OccurredAt: now, InputTokens: 100, OutputTokens: 50},
			},
		})
		_, _ = m.EnqueueCommand(mid, apitypes.EnqueueCommandRequest{Type: apitypes.CommandTypeRescanUsage})
		m.ApplyQuotaReport(apitypes.QuotaReportRequest{
			MachineID: mid, MachineName: "node-" + mid, Platform: "linux", ReportedAt: now,
			Snapshots: []apitypes.AgentQuotaSnapshot{
				{Agent: "claude", AccountKey: "acc-" + mid, Status: "ok", CapturedAt: now},
			},
			Diagnostics: []apitypes.QuotaDiagnostic{
				{Agent: "claude", Status: "ok"},
			},
		})
	}

	if err := m.DeleteMachine("m1"); err != nil {
		t.Fatalf("DeleteMachine m1: %v", err)
	}
	if err := m.DeleteMachine("m1"); !errors.Is(err, ErrMachineNotFound) {
		t.Fatalf("second DeleteMachine err=%v, want ErrMachineNotFound", err)
	}

	machines := m.ListMachines()
	if len(machines) != 1 || machines[0].MachineID != "m2" {
		t.Fatalf("machines=%+v, want only m2", machines)
	}
	if got := m.ListSessions("m1"); len(got) != 0 {
		t.Fatalf("m1 sessions=%+v, want empty", got)
	}
	if got := m.ListSessions("m2"); len(got) != 1 {
		t.Fatalf("m2 sessions=%+v, want 1", got)
	}
	if got := m.ListHistoryFiltered(apitypes.HistoryQuery{MachineID: "m1", Limit: 20}); len(got) != 0 {
		t.Fatalf("m1 history=%+v, want empty", got)
	}
	if got := m.ListHistoryFiltered(apitypes.HistoryQuery{MachineID: "m2", Limit: 20}); len(got) == 0 {
		t.Fatalf("m2 history unexpectedly empty")
	}
	sum1 := m.UsageSummary(apitypes.UsageQuery{MachineID: "m1"})
	if sum1.EventCount != 0 || sum1.RealUsage != 0 {
		t.Fatalf("m1 usage=%+v, want zero", sum1)
	}
	sum2 := m.UsageSummary(apitypes.UsageQuery{MachineID: "m2"})
	if sum2.EventCount != 1 || sum2.RealUsage != 150 {
		t.Fatalf("m2 usage=%+v, want 1 event / 150", sum2)
	}
	if cmds, err := m.PullCommands("m1", 10); err != nil || len(cmds) != 0 {
		t.Fatalf("m1 commands=%+v err=%v, want empty", cmds, err)
	}
	if cmds, err := m.PullCommands("m2", 10); err != nil || len(cmds) != 1 {
		t.Fatalf("m2 commands=%+v err=%v, want 1", cmds, err)
	}
	q1 := m.ListQuotas(apitypes.QuotaQuery{MachineID: "m1"})
	if len(q1.Quotas) != 0 || len(q1.Diagnostics) != 0 {
		t.Fatalf("m1 quotas=%+v, want empty", q1)
	}
	q2 := m.ListQuotas(apitypes.QuotaQuery{MachineID: "m2"})
	if len(q2.Quotas) != 1 || len(q2.Diagnostics) != 1 {
		t.Fatalf("m2 quotas=%+v, want 1 quota & 1 diag", q2)
	}
}

func TestMemoryMachineArchAndBinarySHA256Preserved(t *testing.T) {
	m := NewMemory(20)
	sha := "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
	m.ApplyReport(apitypes.ReportRequest{
		MachineID:    "m-sha",
		MachineName:  "Box",
		Platform:     "linux",
		Arch:         "arm64",
		Version:      "v0.7.0",
		BinarySHA256: sha,
		ReportedAt:   time.Now().UTC(),
	})
	// 用量上报与无元数据局部上报不应清空已有版本/架构/摘要。
	m.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m-sha",
		MachineName: "Box",
		Platform:    "linux",
		ReportedAt:  time.Now().UTC(),
	})
	m.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m-sha",
		MachineName: "Box",
		Platform:    "linux",
		ReportedAt:  time.Now().UTC(),
	})
	list := m.ListMachines()
	if len(list) != 1 {
		t.Fatalf("machines=%+v, want 1", list)
	}
	if list[0].Arch != "arm64" || list[0].BinarySHA256 != sha || list[0].Version != "v0.7.0" {
		t.Fatalf("got machine=%+v, want arch=arm64 version=v0.7.0 sha=%s", list[0], sha)
	}
}
