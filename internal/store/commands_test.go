package store

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestMemoryCommandQueueSerial(t *testing.T) {
	m := NewMemory(20)

	// 已移除的 cc-switch 供应商指令必须被拒绝。
	if _, err := m.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  "codex",
		Type: "switch_provider",
	}); err == nil {
		t.Fatalf("expected unsupported provider command to fail")
	}

	c1, err := m.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeRescanUsage,
	})
	if err != nil {
		t.Fatal(err)
	}
	c2, err := m.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeGetUsageConfig,
	})
	if err != nil {
		t.Fatal(err)
	}

	pulled, err := m.PullCommands("m1", 1)
	if err != nil {
		t.Fatal(err)
	}
	if len(pulled) != 1 || pulled[0].ID != c1.ID || pulled[0].Status != apitypes.CommandStatusRunning {
		t.Fatalf("pull1=%+v", pulled)
	}
	// serial: second pull empty while first running
	pulled2, err := m.PullCommands("m1", 1)
	if err != nil || len(pulled2) != 0 {
		t.Fatalf("expected empty while running, got %+v err=%v", pulled2, err)
	}

	done, err := m.CompleteCommand(c1.ID, apitypes.CommandResultRequest{
		MachineID:  "m1",
		Status:     apitypes.CommandStatusSucceeded,
		ResultJSON: `{"reset":true}`,
	})
	if err != nil {
		t.Fatal(err)
	}
	if done.Status != apitypes.CommandStatusSucceeded || done.ResultJSON != `{"reset":true}` {
		t.Fatalf("done=%+v", done)
	}
	got, _ := m.GetCommand(c1.ID)
	if got.Status != apitypes.CommandStatusSucceeded || got.ResultJSON != `{"reset":true}` {
		t.Fatalf("get after complete: %+v", got)
	}

	pulled3, err := m.PullCommands("m1", 1)
	if err != nil || len(pulled3) != 1 || pulled3[0].ID != c2.ID {
		t.Fatalf("pull second: %+v err=%v", pulled3, err)
	}
}

func TestMemoryCommandTimeout(t *testing.T) {
	m := NewMemory(10)
	cmd, err := m.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeRescanUsage,
	})
	if err != nil {
		t.Fatal(err)
	}
	// backdate created_at
	m.mu.Lock()
	c := m.commands[cmd.ID]
	c.CreatedAt = time.Now().UTC().Add(-time.Duration(CommandQueuedTimeoutSec+5) * time.Second)
	m.commands[cmd.ID] = c
	m.mu.Unlock()

	n := m.ExpireCommands(time.Now().UTC())
	if n != 1 {
		t.Fatalf("expire n=%d", n)
	}
	got, err := m.GetCommand(cmd.ID)
	if err != nil || got.Status != apitypes.CommandStatusTimedOut {
		t.Fatalf("got=%+v err=%v", got, err)
	}
}

func TestSQLiteCommands(t *testing.T) {
	dir := t.TempDir()
	s, err := NewSQLite(filepath.Join(dir, "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	cmd, err := s.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v1.2.3",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	pulled, err := s.PullCommands("m1", 1)
	if err != nil || len(pulled) != 1 {
		t.Fatalf("pull=%+v err=%v", pulled, err)
	}
	// lease holds second pull
	empty, _ := s.PullCommands("m1", 1)
	if len(empty) != 0 {
		t.Fatalf("expected empty: %+v", empty)
	}
	done, err := s.CompleteCommand(cmd.ID, apitypes.CommandResultRequest{
		MachineID:    "m1",
		Status:       apitypes.CommandStatusFailed,
		ErrorMessage: "checksum mismatch",
	})
	if err != nil {
		t.Fatal(err)
	}
	if done.Status != apitypes.CommandStatusFailed || done.ErrorMessage != "checksum mismatch" {
		t.Fatalf("done=%+v", done)
	}
}

func TestSelfUpdateProgressAndOnlineConfirmation(t *testing.T) {
	run := func(t *testing.T, st Store) {
		// 1. 入队升级指令并验证同设备重复下发被去重
		cmd, err := st.EnqueueCommand("m-upg", apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
			Payload: apitypes.CommandPayload{
				TargetVersion: "v2.0.0",
				SHA256:        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		if cmd.Stage != apitypes.CommandStageQueued {
			t.Fatalf("expected queued stage, got %+v", cmd)
		}
		dup, err := st.EnqueueCommand("m-upg", apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
		})
		if err != ErrUpgradeInProgress || dup.ID != cmd.ID {
			t.Fatalf("expected ErrUpgradeInProgress with existing cmd, got err=%v dup=%+v", err, dup)
		}

		// 2. 拉取并持续汇报下载 -> 预检 -> 等待上线
		pulled, err := st.PullCommands("m-upg", 1)
		if err != nil || len(pulled) != 1 {
			t.Fatalf("pull=%+v err=%v", pulled, err)
		}
		p1, err := st.UpdateCommandProgress(cmd.ID, apitypes.CommandProgressRequest{
			MachineID:    "m-upg",
			Stage:        apitypes.CommandStageDownloading,
			StageMessage: "正在下载 55%",
			Progress:     55,
			ExtendSec:    120,
		})
		if err != nil || p1.Stage != apitypes.CommandStageDownloading || p1.Progress != 55 {
			t.Fatalf("progress download=%+v err=%v", p1, err)
		}
		p2, err := st.UpdateCommandProgress(cmd.ID, apitypes.CommandProgressRequest{
			MachineID:    "m-upg",
			Stage:        apitypes.CommandStageAwaitingOnline,
			StageMessage: "替换完成，等待新版本上线",
			Progress:     100,
			ResultJSON:   `{"from_version":"v1.0.0","to_version":"v2.0.0","from_sha256":"bbbb","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","restart_scheduled":true}`,
		})
		if err != nil || p2.Stage != apitypes.CommandStageAwaitingOnline || p2.Status != apitypes.CommandStatusRunning {
			t.Fatalf("progress awaiting=%+v err=%v", p2, err)
		}

		// 3. 旧版本心跳不应误判完成
		if confirmed, ok := st.ConfirmSelfUpdateOnline("m-upg", "v1.0.0", "bbbb", time.Now().UTC()); ok || confirmed != nil {
			t.Fatalf("old heartbeat must not confirm upgrade: %+v", confirmed)
		}

		// 4. 新版本心跳匹配 SHA256 后自动推进为 succeeded + completed
		confirmed, ok := st.ConfirmSelfUpdateOnline("m-upg", "v2.0.0", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", time.Now().UTC())
		if !ok || confirmed == nil || confirmed.Status != apitypes.CommandStatusSucceeded || confirmed.Stage != apitypes.CommandStageCompleted {
			t.Fatalf("expected confirmed upgrade, got ok=%v cmd=%+v", ok, confirmed)
		}

		// 5. 列表查询能查到最近完成的升级任务，active_only 不包含它
		active := st.ListCommands(apitypes.CommandListQuery{Type: apitypes.CommandTypeSelfUpdate, ActiveOnly: true})
		if len(active) != 0 {
			t.Fatalf("expected 0 active commands, got %+v", active)
		}
		recent := st.ListCommands(apitypes.CommandListQuery{Type: apitypes.CommandTypeSelfUpdate, RecentSec: 600})
		if len(recent) != 1 || recent[0].ID != cmd.ID {
			t.Fatalf("expected 1 recent command, got %+v", recent)
		}

		// 6. 验证回滚终态持久化
		cmd2, err := st.EnqueueCommand("m-upg", apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
		})
		if err != nil {
			t.Fatal(err)
		}
		_, _ = st.PullCommands("m-upg", 1)
		rb, err := st.CompleteCommand(cmd2.ID, apitypes.CommandResultRequest{
			MachineID:    "m-upg",
			Status:       apitypes.CommandStatusRolledBack,
			Stage:        apitypes.CommandStageRolledBack,
			StageMessage: "新版本启动崩溃，已自动回滚旧版",
			ErrorMessage: "exit status 2",
		})
		if err != nil || rb.Status != apitypes.CommandStatusRolledBack || rb.Stage != apitypes.CommandStageRolledBack {
			t.Fatalf("rollback result=%+v err=%v", rb, err)
		}
	}

	t.Run("memory", func(t *testing.T) {
		run(t, NewMemory(50))
	})
	t.Run("sqlite", func(t *testing.T) {
		st, err := NewSQLite(filepath.Join(t.TempDir(), "upg.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		run(t, st)
	})
}
