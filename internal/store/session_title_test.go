package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSessionTitleProtectionAndRichHistory(t *testing.T) {
	runCase := func(t *testing.T, st Store) {
		t0 := time.Date(2026, 12, 7, 14, 0, 0, 0, time.UTC)

		// 1) 用量先写入带英文自动标题的会话记录
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   "m1",
			MachineName: "ynlea",
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:    "agy:s1:1",
					Agent:        "antigravity",
					Model:        "gemini-3-pro",
					SessionID:    "s1",
					SessionTitle: "Optimize Notification Style",
					Cwd:          "/home/ynlea/projects/agent-status",
					OccurredAt:   t0,
					InputTokens:  1000,
					OutputTokens: 200,
				},
			},
		})

		// 2) 状态上报带目录名 DisplayName="agent-status" 与中文真实会话名 Message
		st.ApplyReport(apitypes.ReportRequest{
			MachineID:   "m1",
			MachineName: "ynlea",
			Platform:    "linux",
			ReportedAt:  t0.Add(10 * time.Second),
			Sessions: []apitypes.Session{
				{
					Agent:       "antigravity",
					SessionID:   "s1",
					DisplayName: "agent-status",
					Cwd:         "/home/ynlea/projects/agent-status",
					State:       apitypes.StateWorking,
					Message:     "合并手机通知栏并优化样式",
					UpdatedAt:   t0.Add(10 * time.Second),
				},
			},
		})

		// 3) 45 秒后转为 confirm，带 attention_reason
		st.ApplyReport(apitypes.ReportRequest{
			MachineID:   "m1",
			MachineName: "ynlea",
			Platform:    "linux",
			ReportedAt:  t0.Add(55 * time.Second),
			Sessions: []apitypes.Session{
				{
					Agent:           "antigravity",
					SessionID:       "s1",
					DisplayName:     "agent-status",
					Cwd:             "/home/ynlea/projects/agent-status",
					State:           apitypes.StateConfirm,
					AttentionReason: "等待执行 git push 审批",
					Message:         "合并手机通知栏并优化样式",
					UpdatedAt:       t0.Add(55 * time.Second),
				},
			},
		})

		// 4) 再次进入 working 后，30 秒后 done，带助手回复摘要，同时模拟仅传目录名 DisplayName 不覆盖真实标题
		st.ApplyReport(apitypes.ReportRequest{
			MachineID:   "m1",
			MachineName: "ynlea",
			Platform:    "linux",
			ReportedAt:  t0.Add(60 * time.Second),
			Sessions: []apitypes.Session{
				{
					Agent:       "antigravity",
					SessionID:   "s1",
					DisplayName: "agent-status",
					Cwd:         "/home/ynlea/projects/agent-status",
					State:       apitypes.StateWorking,
					Message:     "",
					UpdatedAt:   t0.Add(60 * time.Second),
				},
			},
		})
		st.ApplyReport(apitypes.ReportRequest{
			MachineID:   "m1",
			MachineName: "ynlea",
			Platform:    "linux",
			ReportedAt:  t0.Add(90 * time.Second),
			Sessions: []apitypes.Session{
				{
					Agent:                "antigravity",
					SessionID:            "s1",
					DisplayName:          "agent-status",
					Cwd:                  "/home/ynlea/projects/agent-status",
					State:                apitypes.StateDone,
					Message:              "",
					LastAssistantMessage: "## 完成\n**已改为单条覆盖通知并优化圆标样式。**",
					UpdatedAt:            t0.Add(90 * time.Second),
				},
			},
		})

		// 校验历史会话标题已升级为中文且未被目录名 agent-status 覆盖
		histResp := st.ListSessionHistory(apitypes.SessionHistoryQuery{Limit: 10})
		if len(histResp.Items) != 1 {
			t.Fatalf("expected 1 session history item, got %d", len(histResp.Items))
		}
		if histResp.Items[0].Title != "合并手机通知栏并优化样式" {
			t.Fatalf("expected protected Chinese session title, got %q", histResp.Items[0].Title)
		}

		// 校验状态历史携带 detail 与 duration_sec
		events := st.ListHistoryFiltered(apitypes.HistoryQuery{
			MachineID: "m1",
			Agent:     "antigravity",
			SessionID: "s1",
			Limit:     10,
		})
		var gotDone, gotConfirm *apitypes.HistoryEntry
		for i := range events {
			if events[i].ToState == apitypes.StateDone && gotDone == nil {
				gotDone = &events[i]
			}
			if events[i].ToState == apitypes.StateConfirm && gotConfirm == nil {
				gotConfirm = &events[i]
			}
		}
		if gotConfirm == nil || gotConfirm.Detail != "等待执行 git push 审批" || gotConfirm.DurationSec != 45 {
			t.Fatalf("unexpected confirm history entry: %+v", gotConfirm)
		}
		if gotDone == nil || gotDone.Detail != "完成" || gotDone.DurationSec != 30 {
			t.Fatalf("unexpected done history entry: %+v", gotDone)
		}
	}

	t.Run("sqlite", func(t *testing.T) {
		dbPath := filepath.Join(t.TempDir(), "test.db")
		s, err := NewSQLite(dbPath)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = s.Close() })
		runCase(t, s)
	})

	t.Run("memory", func(t *testing.T) {
		runCase(t, NewMemory(100))
	})
}
