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
