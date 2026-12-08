package store

import (
	"errors"
	"math"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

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

func TestDownloadURLAllowlistValidation(t *testing.T) {
	valid := []string{
		"",
		"/api/v1/releases/download",
		"/api/v1/releases/download?version=v1.2.3&os=linux&arch=amd64",
		"/api/v1/releases/download?version=latest&component=monitor&os=windows&arch=amd64",
	}
	for _, u := range valid {
		if err := ValidateReleaseDownloadURL(u); err != nil {
			t.Fatalf("expected valid download_url %q, got err=%v", u, err)
		}
	}
	invalid := []string{
		"https://evil.example/bin",
		"http://127.0.0.1:8080/api/v1/releases/download",
		"//evil.example/api/v1/releases/download",
		"/api/v1/releases/download-evil",
		"/api/v1/releases/download/extra",
		"/api/v1/releases/download/../other",
		"/api/v1/releases/download?version=../etc/passwd",
		"/api/v1/releases/download?version=%2e%2e/foo",
		"/api/v1/releases/download\r\nX-Inject: 1",
		"/api/v1/releases/download?version=v1 2",
		" /api/v1/releases/download",
		`/api/v1/releases/download\evil`,
		"/api/v1/releases/download#frag",
	}
	m := NewMemory(10)
	for _, u := range invalid {
		if err := ValidateReleaseDownloadURL(u); err == nil {
			t.Fatalf("expected invalid download_url %q to be rejected", u)
		}
		if _, err := m.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
			Payload: apitypes.CommandPayload{
				DownloadURL: u,
			},
		}); err == nil {
			t.Fatalf("expected EnqueueCommand to reject download_url %q", u)
		}
	}
}

func TestSelfUpdateNegativeVersionAndRestartingStageRejection(t *testing.T) {
	run := func(t *testing.T, st Store) {
		cmd, err := st.EnqueueCommand("m-neg", apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
			Payload: apitypes.CommandPayload{
				TargetVersion: "v2.0.0",
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		_, _ = st.PullCommands("m-neg", 1)

		// 1. restarting 阶段即使心跳版本号匹配也不得提前确认完成。
		_, err = st.UpdateCommandProgress(cmd.ID, apitypes.CommandProgressRequest{
			MachineID:  "m-neg",
			Stage:      apitypes.CommandStageRestarting,
			Progress:   85,
			ResultJSON: `{"from_version":"v1.0.0","to_version":"v2.0.0","from_sha256":"oldsha"}`,
		})
		if err != nil {
			t.Fatal(err)
		}
		if got, ok := st.ConfirmSelfUpdateOnline("m-neg", "v2.0.0", "newsha", time.Now().UTC()); ok || got != nil {
			t.Fatalf("restarting stage must not confirm online: ok=%v cmd=%+v", ok, got)
		}

		// 2. 进入 awaiting_online 后，错误的中间版本 v1.5.0（既非 v1.0.0 也非 v2.0.0）不得误判成功！
		_, err = st.UpdateCommandProgress(cmd.ID, apitypes.CommandProgressRequest{
			MachineID:  "m-neg",
			Stage:      apitypes.CommandStageAwaitingOnline,
			Progress:   100,
			ResultJSON: `{"from_version":"v1.0.0","to_version":"v2.0.0","from_sha256":"oldsha"}`,
		})
		if err != nil {
			t.Fatal(err)
		}
		if got, ok := st.ConfirmSelfUpdateOnline("m-neg", "v1.5.0", "othersha", time.Now().UTC()); ok || got != nil {
			t.Fatalf("wrong version v1.5.0 must not confirm v2.0.0 upgrade: ok=%v cmd=%+v", ok, got)
		}
		// 3. 明确指定目标版本但缺失 reportVersion（且无 wantSHA）时同样不得误判成功。
		if got, ok := st.ConfirmSelfUpdateOnline("m-neg", "", "othersha", time.Now().UTC()); ok || got != nil {
			t.Fatalf("empty reportVersion must not confirm explicit target version: ok=%v cmd=%+v", ok, got)
		}
		// 4. 正确版本 v2.0.0 才确认完成。
		confirmed, ok := st.ConfirmSelfUpdateOnline("m-neg", "v2.0.0", "", time.Now().UTC())
		if !ok || confirmed == nil || confirmed.Status != apitypes.CommandStatusSucceeded || confirmed.Stage != apitypes.CommandStageCompleted {
			t.Fatalf("expected v2.0.0 confirmation, got ok=%v cmd=%+v", ok, confirmed)
		}
	}

	t.Run("memory", func(t *testing.T) { run(t, NewMemory(20)) })
	t.Run("sqlite", func(t *testing.T) {
		sq, err := NewSQLite(filepath.Join(t.TempDir(), "neg.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer sq.Close()
		run(t, sq)
	})
}

func TestSQLiteConcurrentSelfUpdateEnqueueDedup(t *testing.T) {
	sq, err := NewSQLite(filepath.Join(t.TempDir(), "conc_upg.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()

	const workers = 12
	var wg sync.WaitGroup
	start := make(chan struct{})
	var mu sync.Mutex
	var createdIDs []string
	var dupCount int
	var otherErrs []error

	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			cmd, err := sq.EnqueueCommand("m-race", apitypes.EnqueueCommandRequest{
				App:  apitypes.CommandAppMonitor,
				Type: apitypes.CommandTypeSelfUpdate,
				Payload: apitypes.CommandPayload{
					TargetVersion: "v2.1.0",
				},
			})
			mu.Lock()
			defer mu.Unlock()
			if err == nil {
				createdIDs = append(createdIDs, cmd.ID)
			} else if errors.Is(err, ErrUpgradeInProgress) {
				dupCount++
			} else {
				otherErrs = append(otherErrs, err)
			}
		}()
	}
	close(start)
	wg.Wait()

	if len(otherErrs) > 0 {
		t.Fatalf("unexpected errors during concurrent enqueue: %v", otherErrs)
	}
	if len(createdIDs) != 1 || dupCount != workers-1 {
		t.Fatalf("expected 1 created and %d ErrUpgradeInProgress, got created=%d dup=%d", workers-1, len(createdIDs), dupCount)
	}
	active := sq.ListCommands(apitypes.CommandListQuery{MachineID: "m-race", Type: apitypes.CommandTypeSelfUpdate, ActiveOnly: true})
	if len(active) != 1 || active[0].ID != createdIDs[0] {
		t.Fatalf("expected exactly 1 active self_update in SQLite, got %+v", active)
	}
}

func TestReadPathsDoNotSwallowExpiredCommands(t *testing.T) {
	run := func(t *testing.T, st Store, backdate func(id string)) {
		cmd, err := st.EnqueueCommand("m-exp", apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
			Payload: apitypes.CommandPayload{
				TargetVersion: "v2.0.0",
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		_, _ = st.PullCommands("m-exp", 1)
		_, _ = st.UpdateCommandProgress(cmd.ID, apitypes.CommandProgressRequest{
			MachineID: "m-exp",
			Stage:     apitypes.CommandStageAwaitingOnline,
			Progress:  100,
		})
		backdate(cmd.ID)

		// 只读路径 GetCommand / ListCommands / 心跳 ConfirmSelfUpdateOnline 不得修改状态或吞掉超时事件。
		got, err := st.GetCommand(cmd.ID)
		if err != nil || got.Status != apitypes.CommandStatusRunning {
			t.Fatalf("GetCommand should not mutate status, got %+v err=%v", got, err)
		}
		if active := st.ListCommands(apitypes.CommandListQuery{MachineID: "m-exp", ActiveOnly: true}); len(active) != 0 {
			t.Fatalf("ListCommands(ActiveOnly) should filter stale timed-out row without mutating, got %+v", active)
		}
		if c, ok := st.ConfirmSelfUpdateOnline("m-exp", "v2.0.0", "", time.Now().UTC()); ok || c != nil {
			t.Fatalf("ConfirmSelfUpdateOnline must not confirm timed-out command: %+v", c)
		}

		// 周期清理 ExpireCommandsReturning 仍应拿到该超时命令以便广播 WSCommandUpdated。
		expired := st.ExpireCommandsReturning(time.Now().UTC())
		if len(expired) != 1 || expired[0].ID != cmd.ID || expired[0].Status != apitypes.CommandStatusTimedOut {
			t.Fatalf("expected ExpireCommandsReturning to return 1 timed_out cmd, got %+v", expired)
		}
	}

	t.Run("memory", func(t *testing.T) {
		m := NewMemory(20)
		run(t, m, func(id string) {
			m.mu.Lock()
			defer m.mu.Unlock()
			c := m.commands[id]
			past := time.Now().UTC().Add(-2 * time.Minute)
			c.LeaseUntil = &past
			m.commands[id] = c
		})
	})
	t.Run("sqlite", func(t *testing.T) {
		sq, err := NewSQLite(filepath.Join(t.TempDir(), "exp.db"))
		if err != nil {
			t.Fatal(err)
		}
		defer sq.Close()
		run(t, sq, func(id string) {
			past := formatSQLiteTime(time.Now().UTC().Add(-2 * time.Minute))
			if _, err := sq.db.Exec(`UPDATE machine_commands SET lease_until=? WHERE id=?`, past, id); err != nil {
				t.Fatal(err)
			}
		})
	})
}

func TestUTF8SafeTruncationAndRecentSecOverflow(t *testing.T) {
	cn := strings.Repeat("正在下载安装包并校验完整性", 40) // > 300 字节且每个汉字 3 字节
	msg := truncateStageMessage(cn)
	if !utf8.ValidString(msg) || len(msg) > 300 {
		t.Fatalf("truncateStageMessage broke UTF-8 or length: valid=%v len=%d", utf8.ValidString(msg), len(msg))
	}
	errMsg := truncateErrorMessage(strings.Repeat("升级失败原因详情", 50))
	if !utf8.ValidString(errMsg) || len(errMsg) > 500 {
		t.Fatalf("truncateErrorMessage broke UTF-8 or length: valid=%v len=%d", utf8.ValidString(errMsg), len(errMsg))
	}
	resJSON := truncateResultJSON(`{"msg":"` + strings.Repeat("中文日志内容", 20000) + `"}`)
	if !utf8.ValidString(resJSON) || len(resJSON) > 262144 {
		t.Fatalf("truncateResultJSON broke UTF-8 or length: valid=%v len=%d", utf8.ValidString(resJSON), len(resJSON))
	}

	// recent_sec 极大值不应发生 int64 Duration 乘法溢出。
	if got := ClampCommandRecentSec(math.MaxInt); got != MaxCommandRecentSec {
		t.Fatalf("expected clamped recent_sec=%d, got %d", MaxCommandRecentSec, got)
	}
	sq, err := NewSQLite(filepath.Join(t.TempDir(), "recent.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer sq.Close()
	cmd, err := sq.EnqueueCommand("m1", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeRescanUsage,
	})
	if err != nil {
		t.Fatal(err)
	}
	_, _ = sq.CompleteCommand(cmd.ID, apitypes.CommandResultRequest{
		MachineID: "m1",
		Status:    apitypes.CommandStatusSucceeded,
	})
	list := sq.ListCommands(apitypes.CommandListQuery{RecentSec: math.MaxInt})
	if len(list) != 1 || list[0].ID != cmd.ID {
		t.Fatalf("recent_sec overflow dropped finished command: %+v", list)
	}
}
