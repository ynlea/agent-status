package store

import (
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestUsageIdempotentAndSummary(t *testing.T) {
	path := filepath.Join(t.TempDir(), "usage.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	now := time.Date(2026, 7, 19, 12, 0, 0, 0, time.UTC)
	req := apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
		Events: []apitypes.UsageEvent{
			{
				DedupeKey: "claude:msg1", Agent: "claude", Model: "claude-sonnet-4-5",
				OccurredAt: now, InputTokens: 100, OutputTokens: 50, CacheHitTokens: 1000,
			},
			{
				DedupeKey: "codex:e1", Agent: "codex", Model: "gpt-5.2",
				OccurredAt: now.Add(time.Minute), InputTokens: 200, OutputTokens: 20, ReasoningTokens: 10, CacheHitTokens: 500,
			},
		},
	}
	acc, dup := s.ApplyUsageReport(req)
	if acc != 2 || dup != 0 {
		t.Fatalf("first report acc=%d dup=%d", acc, dup)
	}
	acc, dup = s.ApplyUsageReport(req)
	if acc != 0 || dup != 2 {
		t.Fatalf("second report acc=%d dup=%d", acc, dup)
	}

	sum := s.UsageSummary(apitypes.UsageQuery{
		From: now.Add(-time.Hour), To: now.Add(time.Hour),
	})
	if sum.InputTokens != 300 || sum.OutputTokens != 70 || sum.ReasoningTokens != 10 || sum.CacheHitTokens != 1500 {
		t.Fatalf("metrics=%+v", sum.UsageMetrics)
	}
	// real = in + out + cache_write + cache_hit = 300 + 70 + 0 + 1500 (reasoning not in real)
	if sum.RealUsage != 1870 {
		t.Fatalf("real_usage=%d", sum.RealUsage)
	}
	if sum.CacheHitRate == nil || *sum.CacheHitRate <= 0 {
		t.Fatalf("hit rate=%v", sum.CacheHitRate)
	}
	if sum.EstimatedCostUSD == nil {
		t.Fatal("expected estimated cost")
	}

	bd := s.UsageBreakdown(apitypes.UsageQuery{
		From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "agent",
	})
	if len(bd.Groups) != 2 {
		t.Fatalf("groups=%v", bd.Groups)
	}

	// machine isolation
	_, _ = s.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m2", MachineName: "other", Platform: "linux", ReportedAt: now,
		Events: []apitypes.UsageEvent{{
			DedupeKey: "claude:other", Agent: "claude", Model: "claude-sonnet-4-5",
			OccurredAt: now, InputTokens: 999, OutputTokens: 1,
		}},
	})
	sumM1 := s.UsageSummary(apitypes.UsageQuery{
		From: now.Add(-time.Hour), To: now.Add(time.Hour), MachineID: "m1",
	})
	if sumM1.InputTokens != 300 {
		t.Fatalf("m1 input=%d", sumM1.InputTokens)
	}
}

func TestUsageBreakdownByProject(t *testing.T) {
	path := filepath.Join(t.TempDir(), "usage-project.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	now := time.Date(2026, 7, 21, 10, 0, 0, 0, time.UTC)
	// Seed machine + session with cwd so project key can resolve path.
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{{
			MachineID: "m1", Agent: "claude", SessionID: "s-proj",
			DisplayName: "agent-status", State: apitypes.StateWorking,
			Cwd: "/home/u/projects/agent-status", UpdatedAt: now,
		}},
	})
	acc, _ := s.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
		Events: []apitypes.UsageEvent{{
			DedupeKey: "claude:p1", Agent: "claude", Model: "claude-sonnet-4-5",
			SessionID: "s-proj", OccurredAt: now, InputTokens: 100, OutputTokens: 20,
		}},
	})
	if acc != 1 {
		t.Fatalf("acc=%d", acc)
	}
	bd := s.UsageBreakdown(apitypes.UsageQuery{
		From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "project",
	})
	if len(bd.Groups) != 1 {
		t.Fatalf("groups=%+v", bd.Groups)
	}
	wantKey := "desk" + "\x1f" + "/home/u/projects/agent-status"
	if bd.Groups[0].Key != wantKey {
		t.Fatalf("key=%q want=%q", bd.Groups[0].Key, wantKey)
	}
	if bd.Groups[0].RealUsage != 120 {
		t.Fatalf("real=%d", bd.Groups[0].RealUsage)
	}

	// Prune live session row; durable map should still resolve path.
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now.Add(time.Minute),
		Sessions: []apitypes.Session{},
	})
	bd2 := s.UsageBreakdown(apitypes.UsageQuery{
		From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "project",
	})
	if len(bd2.Groups) != 1 || bd2.Groups[0].Key != wantKey {
		t.Fatalf("after prune groups=%+v", bd2.Groups)
	}

	// Unknown path collapses to 未知项目 (not raw session id).
	acc2, _ := s.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
		Events: []apitypes.UsageEvent{{
			DedupeKey: "claude:orphan", Agent: "claude", Model: "claude-sonnet-4-5",
			SessionID: "orphan-session-id-xxx", OccurredAt: now, InputTokens: 10, OutputTokens: 1,
		}},
	})
	if acc2 != 1 {
		t.Fatalf("acc2=%d", acc2)
	}
	bd3 := s.UsageBreakdown(apitypes.UsageQuery{
		From: now.Add(-time.Hour), To: now.Add(time.Hour), GroupBy: "project",
	})
	var sawUnknown bool
	for _, g := range bd3.Groups {
		if g.Key == "desk"+"\x1f"+"未知项目" {
			sawUnknown = true
		}
		if strings.Contains(g.Key, "orphan-session") {
			t.Fatalf("should not expose raw session id: %q", g.Key)
		}
	}
	if !sawUnknown {
		t.Fatalf("expected 未知项目 group, got %+v", bd3.Groups)
	}
}

func TestUsageHitRateZeroDenom(t *testing.T) {
	m := NewMemory(10)
	// empty
	sum := m.UsageSummary(apitypes.UsageQuery{})
	if sum.CacheHitRate != nil {
		t.Fatalf("want nil rate, got %v", *sum.CacheHitRate)
	}
}

func TestLookupModelPriceGrokFallback(t *testing.T) {
	_, ok := LookupModelPrice("grok-4.5-build-free")
	if ok {
		t.Fatal("unexpected price for grok free alias")
	}
	_, ok = LookupModelPrice("claude-sonnet-4-5-20250929")
	if !ok {
		t.Fatal("expected sonnet price match")
	}
}

func TestWorkingStartedAtResets(t *testing.T) {
	path := filepath.Join(t.TempDir(), "started.db")
	s, err := NewSQLite(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	t1 := time.Date(2026, 7, 21, 10, 0, 0, 0, time.UTC)
	t2 := t1.Add(30 * time.Minute)
	t3 := t2.Add(10 * time.Minute)
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: t1,
		Sessions: []apitypes.Session{{
			MachineID: "m1", Agent: "claude", SessionID: "s1", DisplayName: "p",
			State: apitypes.StateWorking, UpdatedAt: t1,
		}},
	})
	list := s.ListSessions("m1")
	if len(list) != 1 || list[0].StartedAt == nil || !list[0].StartedAt.Equal(t1) {
		t.Fatalf("first working started=%v", list[0].StartedAt)
	}
	// still working later — started_at stable
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: t2,
		Sessions: []apitypes.Session{{
			MachineID: "m1", Agent: "claude", SessionID: "s1", DisplayName: "p",
			State: apitypes.StateWorking, UpdatedAt: t2,
		}},
	})
	list = s.ListSessions("m1")
	if list[0].StartedAt == nil || !list[0].StartedAt.Equal(t1) {
		t.Fatalf("stable working started=%v want %v", list[0].StartedAt, t1)
	}
	// leave working
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: t2.Add(time.Minute),
		Sessions: []apitypes.Session{{
			MachineID: "m1", Agent: "claude", SessionID: "s1", DisplayName: "p",
			State: apitypes.StateDone, UpdatedAt: t2.Add(time.Minute),
		}},
	})
	list = s.ListSessions("m1")
	if list[0].StartedAt != nil {
		t.Fatalf("non-working should clear started_at, got %v", list[0].StartedAt)
	}
	// re-enter working — new start
	_, _ = s.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: t3,
		Sessions: []apitypes.Session{{
			MachineID: "m1", Agent: "claude", SessionID: "s1", DisplayName: "p",
			State: apitypes.StateWorking, UpdatedAt: t3,
		}},
	})
	list = s.ListSessions("m1")
	if list[0].StartedAt == nil || !list[0].StartedAt.Equal(t3) {
		t.Fatalf("reenter working started=%v want %v", list[0].StartedAt, t3)
	}
}

func TestSanitizeUsageEventPi(t *testing.T) {
	// agent=pi is now whitelisted; the event must survive sanitize.
	ev, ok := sanitizeUsageEvent("m1", apitypes.UsageEvent{
		DedupeKey:   "pi:file.jsonl:a1b2c3d4",
		Agent:       "pi",
		Model:       "deepseek-v4-flash",
		SessionID:   "s1",
		OccurredAt:  time.Now().UTC(),
		InputTokens: 10,
	})
	if !ok {
		t.Fatal("agent=pi event should be accepted")
	}
	if ev.MachineID != "m1" {
		t.Fatalf("machineID=%s", ev.MachineID)
	}
	// Unknown agents stay rejected.
	if _, ok := sanitizeUsageEvent("m1", apitypes.UsageEvent{
		DedupeKey:  "x:y",
		Agent:      "foo",
		OccurredAt: time.Now().UTC(),
	}); ok {
		t.Fatal("unknown agent should be rejected")
	}
}

func TestUsageTZOffsetAndStackedAgentAndSession(t *testing.T) {
	runCase := func(t *testing.T, st Store) {
		// 2026-07-19 16:30:00.123456789 UTC == 2026-07-20 00:30:00 UTC+8
		t1 := time.Date(2026, 7, 19, 16, 30, 0, 123456789, time.UTC)
		t2 := t1.Add(10 * time.Minute)
		acc, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: t2,
			Events: []apitypes.UsageEvent{
				{
					DedupeKey: "c1", Agent: "claude", Model: "claude-sonnet-4-5",
					SessionID: "sess-1", OccurredAt: t1, InputTokens: 100, OutputTokens: 50, CacheHitTokens: 200,
				},
				{
					DedupeKey: "c2", Agent: "claude", Model: "claude-sonnet-4-5",
					SessionID: "sess-1", OccurredAt: t2, InputTokens: 80, OutputTokens: 20, CacheHitTokens: 100,
				},
				{
					DedupeKey: "x1", Agent: "codex", Model: "gpt-5.2",
					SessionID: "sess-2", OccurredAt: t1, InputTokens: 300, OutputTokens: 40,
				},
			},
		})
		if acc != 3 {
			t.Fatalf("accepted=%d want 3", acc)
		}

		// UTC+8 (+480 min) shifts 16:30Z into 2026-07-20 and 2026-07-20T00.
		bdDay := st.UsageBreakdown(apitypes.UsageQuery{
			From: t1.Add(-time.Hour), To: t2.Add(time.Hour), GroupBy: "day", TZOffsetMin: 480,
		})
		if len(bdDay.Groups) != 1 || bdDay.Groups[0].Key != "2026-07-20" {
			t.Fatalf("day with tz=%+v", bdDay.Groups)
		}

		bdDayAgent := st.UsageBreakdown(apitypes.UsageQuery{
			From: t1.Add(-time.Hour), To: t2.Add(time.Hour), GroupBy: "day_agent", TZOffsetMin: 480,
		})
		if len(bdDayAgent.Groups) != 2 ||
			bdDayAgent.Groups[0].Key != "2026-07-20|claude" ||
			bdDayAgent.Groups[1].Key != "2026-07-20|codex" {
			t.Fatalf("day_agent=%+v", bdDayAgent.Groups)
		}

		bdHourAgent := st.UsageBreakdown(apitypes.UsageQuery{
			From: t1.Add(-time.Hour), To: t2.Add(time.Hour), GroupBy: "hour_agent", TZOffsetMin: 480,
		})
		if len(bdHourAgent.Groups) != 2 ||
			bdHourAgent.Groups[0].Key != "2026-07-20T00|claude" ||
			bdHourAgent.Groups[1].Key != "2026-07-20T00|codex" {
			t.Fatalf("hour_agent=%+v", bdHourAgent.Groups)
		}

		// Session usage timeline (span 10m -> 5m buckets -> 2 points: 00:30, 00:40).
		su := st.SessionUsage(apitypes.SessionUsageQuery{
			MachineID: "m1", Agent: "claude", SessionID: "sess-1", TZOffsetMin: 480,
		})
		if su.Summary.EventCount != 2 || su.Summary.RealUsage != 550 {
			t.Fatalf("session summary=%+v", su.Summary)
		}
		if len(su.Models) != 1 || su.Models[0].Key != "claude-sonnet-4-5" {
			t.Fatalf("session models=%+v", su.Models)
		}
		if len(su.Series) != 2 || su.Series[0].Bucket != "00:30" || su.Series[1].Bucket != "00:40" {
			t.Fatalf("session series=%+v", su.Series)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		s, err := NewSQLite(filepath.Join(t.TempDir(), "tz.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		runCase(t, s)
	})
	t.Run("memory", func(t *testing.T) {
		runCase(t, NewMemory(50))
	})
}

func TestUsageMultiDimTimeBreakdowns(t *testing.T) {
	runCase := func(t *testing.T, st Store) {
		t1 := time.Date(2026, 7, 19, 16, 30, 0, 0, time.UTC) // UTC+8 -> 2026-07-20T00
		t2 := time.Date(2026, 7, 19, 17, 15, 0, 0, time.UTC) // UTC+8 -> 2026-07-20T01

		_, _ = st.ApplyReport(apitypes.ReportRequest{
			MachineID: "m1", MachineName: "Mac-Pro", Platform: "darwin", ReportedAt: t1,
			Sessions: []apitypes.Session{{Agent: "claude", SessionID: "s1", Cwd: "/work/qingya", State: apitypes.StateWorking}},
		})
		_, _ = st.ApplyReport(apitypes.ReportRequest{
			MachineID: "m2", MachineName: "Win-Desk", Platform: "windows", ReportedAt: t2,
			Sessions: []apitypes.Session{{Agent: "codex", SessionID: "s2", Cwd: "D:\\proj\\agent-status", State: apitypes.StateWorking}},
		})
		acc, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID: "m1",
			Events: []apitypes.UsageEvent{
				{
					DedupeKey: "dm1", Agent: "claude", Model: "claude-sonnet-4-5",
					SessionID: "s1", Cwd: "/work/qingya", OccurredAt: t1,
					InputTokens: 100, OutputTokens: 50, CacheHitTokens: 200,
				},
				{
					DedupeKey: "dm2", Agent: "claude", Model: "gpt-5.2",
					SessionID: "s1", Cwd: "/work/qingya", OccurredAt: t2,
					InputTokens: 80, OutputTokens: 20,
				},
			},
		})
		acc2, _ := st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID: "m2",
			Events: []apitypes.UsageEvent{
				{
					DedupeKey: "dm3", Agent: "codex", Model: "gpt-5.2",
					SessionID: "s2", Cwd: "D:\\proj\\agent-status", OccurredAt: t2,
					InputTokens: 300, OutputTokens: 40,
				},
			},
		})
		if acc != 2 || acc2 != 1 {
			t.Fatalf("accepted=%d,%d want 2,1", acc, acc2)
		}

		from := t1.Add(-time.Hour)
		to := t2.Add(time.Hour)

		// 1) day_model & hour_model (UTC+8 hits SQLite hourly rollup fast path)
		bdDayModel := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "day_model", TZOffsetMin: 480,
		})
		if len(bdDayModel.Groups) != 2 ||
			bdDayModel.Groups[0].Key != "2026-07-20|claude-sonnet-4-5" ||
			bdDayModel.Groups[0].RealUsage != 350 ||
			bdDayModel.Groups[1].Key != "2026-07-20|gpt-5.2" ||
			bdDayModel.Groups[1].RealUsage != 440 {
			t.Fatalf("day_model=%+v", bdDayModel.Groups)
		}
		bdHourModel := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "hour_model", TZOffsetMin: 480,
		})
		if len(bdHourModel.Groups) != 2 ||
			bdHourModel.Groups[0].Key != "2026-07-20T00|claude-sonnet-4-5" ||
			bdHourModel.Groups[1].Key != "2026-07-20T01|gpt-5.2" {
			t.Fatalf("hour_model=%+v", bdHourModel.Groups)
		}

		// 2) day_machine & hour_machine (must map machine_id -> machine_name)
		bdDayMachine := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "day_machine", TZOffsetMin: 480,
		})
		if len(bdDayMachine.Groups) != 2 ||
			bdDayMachine.Groups[0].Key != "2026-07-20|Mac-Pro" ||
			bdDayMachine.Groups[0].RealUsage != 450 ||
			bdDayMachine.Groups[1].Key != "2026-07-20|Win-Desk" ||
			bdDayMachine.Groups[1].RealUsage != 340 {
			t.Fatalf("day_machine=%+v", bdDayMachine.Groups)
		}
		bdHourMachine := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "hour_machine", TZOffsetMin: 480,
		})
		if len(bdHourMachine.Groups) != 3 ||
			bdHourMachine.Groups[0].Key != "2026-07-20T00|Mac-Pro" ||
			bdHourMachine.Groups[1].Key != "2026-07-20T01|Mac-Pro" ||
			bdHourMachine.Groups[2].Key != "2026-07-20T01|Win-Desk" {
			t.Fatalf("hour_machine=%+v", bdHourMachine.Groups)
		}

		// 3) day_project & hour_project (must preserve machineName\x1fcwd format)
		bdDayProject := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "day_project", TZOffsetMin: 480,
		})
		if len(bdDayProject.Groups) != 2 ||
			bdDayProject.Groups[0].Key != "2026-07-20|Mac-Pro\x1f/work/qingya" ||
			bdDayProject.Groups[0].RealUsage != 450 ||
			bdDayProject.Groups[1].Key != "2026-07-20|Win-Desk\x1fD:\\proj\\agent-status" ||
			bdDayProject.Groups[1].RealUsage != 340 {
			t.Fatalf("day_project=%+v", bdDayProject.Groups)
		}
		bdHourProject := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "hour_project", TZOffsetMin: 480,
		})
		if len(bdHourProject.Groups) != 3 ||
			bdHourProject.Groups[0].Key != "2026-07-20T00|Mac-Pro\x1f/work/qingya" ||
			bdHourProject.Groups[1].Key != "2026-07-20T01|Mac-Pro\x1f/work/qingya" ||
			bdHourProject.Groups[2].Key != "2026-07-20T01|Win-Desk\x1fD:\\proj\\agent-status" {
			t.Fatalf("hour_project=%+v", bdHourProject.Groups)
		}

		// 4) Non-hourly timezone offset (+330 / UTC+5:30) exercises SQLite detail fallback path
		bdFallbackMachine := st.UsageBreakdown(apitypes.UsageQuery{
			From: from, To: to, GroupBy: "day_machine", TZOffsetMin: 330,
		})
		if len(bdFallbackMachine.Groups) != 2 ||
			bdFallbackMachine.Groups[0].Key != "2026-07-19|Mac-Pro" ||
			bdFallbackMachine.Groups[1].Key != "2026-07-19|Win-Desk" {
			t.Fatalf("fallback day_machine (+330)=%+v", bdFallbackMachine.Groups)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		s, err := NewSQLite(filepath.Join(t.TempDir(), "multidim.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		runCase(t, s)
	})
	t.Run("memory", func(t *testing.T) {
		runCase(t, NewMemory(50))
	})
}

func TestListHistoryFiltered(t *testing.T) {
	runCase := func(t *testing.T, st Store) {
		now := time.Date(2026, 7, 20, 10, 0, 0, 0, time.UTC)
		_, _ = st.ApplyReport(apitypes.ReportRequest{
			MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
			Sessions: []apitypes.Session{
				{Agent: "claude", SessionID: "s1", DisplayName: "a", State: apitypes.StateWorking, UpdatedAt: now},
				{Agent: "codex", SessionID: "s2", DisplayName: "b", State: apitypes.StateConfirm, UpdatedAt: now.Add(time.Second)},
			},
		})
		_, _ = st.ApplyReport(apitypes.ReportRequest{
			MachineID: "m2", MachineName: "mac", Platform: "darwin", ReportedAt: now.Add(2 * time.Second),
			Sessions: []apitypes.Session{
				{Agent: "pi", SessionID: "s3", DisplayName: "c", State: apitypes.StateDone, UpdatedAt: now.Add(2 * time.Second)},
			},
		})
		hM1 := st.ListHistoryFiltered(apitypes.HistoryQuery{Limit: 10, MachineID: "m1"})
		if len(hM1) != 2 {
			t.Fatalf("m1 history len=%d", len(hM1))
		}
		hS1 := st.ListHistoryFiltered(apitypes.HistoryQuery{Limit: 10, MachineID: "m1", Agent: "claude", SessionID: "s1"})
		if len(hS1) != 1 || hS1[0].SessionID != "s1" {
			t.Fatalf("s1 history=%+v", hS1)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		s, err := NewSQLite(filepath.Join(t.TempDir(), "hist.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		runCase(t, s)
	})
	t.Run("memory", func(t *testing.T) {
		runCase(t, NewMemory(50))
	})
}
