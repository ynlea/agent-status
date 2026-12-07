package monitor

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type fakeUpgradeReporter struct {
	mu      sync.Mutex
	calls   []fakeUpgradeReportCall
	failErr error
}

type fakeUpgradeReportCall struct {
	id       string
	status   string
	stage    string
	stageMsg string
	errMsg   string
}

func (f *fakeUpgradeReporter) CompleteCommandWithDetails(id, status, stage, stageMsg, errMsg, _ string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, fakeUpgradeReportCall{
		id:       id,
		status:   status,
		stage:    stage,
		stageMsg: stageMsg,
		errMsg:   errMsg,
	})
	return f.failErr
}

func (f *fakeUpgradeReporter) setFail(err error) {
	f.mu.Lock()
	f.failErr = err
	f.mu.Unlock()
}

func (f *fakeUpgradeReporter) snapshot() []fakeUpgradeReportCall {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]fakeUpgradeReportCall, len(f.calls))
	copy(out, f.calls)
	return out
}

func TestSpawnDetachedWithVerifyImmediateCrashAfterReadyFile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX shell script test")
	}

	t.Run("child_exits_immediately_after_writing_ready_file_fails", func(t *testing.T) {
		dir := t.TempDir()
		readyFile := filepath.Join(dir, "monitor.ready")
		script := filepath.Join(dir, "crash-after-ready.sh")
		body := "#!/bin/sh\necho ok > \"$AGENT_STATUS_UPGRADE_READY_FILE\"\nexit 17\n"
		if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}

		pid, err := SpawnDetachedWithVerify(
			script,
			nil,
			map[string]string{EnvUpgradeReadyFile: readyFile},
			readyFile,
			3*time.Second,
		)
		if err == nil {
			t.Fatalf("expected error when child exits immediately after writing readyFile, got pid=%d err=nil", pid)
		}
		if _, statErr := os.Stat(readyFile); !os.IsNotExist(statErr) {
			t.Fatalf("expected readyFile cleaned up on early exit")
		}
	})

	t.Run("child_exits_zero_immediately_after_writing_ready_file_fails", func(t *testing.T) {
		dir := t.TempDir()
		readyFile := filepath.Join(dir, "monitor.ready")
		script := filepath.Join(dir, "exit0-after-ready.sh")
		body := "#!/bin/sh\necho ok > \"$AGENT_STATUS_UPGRADE_READY_FILE\"\nexit 0\n"
		if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}

		pid, err := SpawnDetachedWithVerify(
			script,
			nil,
			map[string]string{EnvUpgradeReadyFile: readyFile},
			readyFile,
			3*time.Second,
		)
		if err == nil {
			t.Fatalf("expected error when child exits 0 immediately after writing readyFile, got pid=%d", pid)
		}
	})

	t.Run("healthy_child_stays_alive_succeeds", func(t *testing.T) {
		dir := t.TempDir()
		readyFile := filepath.Join(dir, "monitor.ready")
		pidFile := filepath.Join(dir, "monitor.pid")
		t.Setenv(EnvPIDFile, pidFile)

		script := filepath.Join(dir, "healthy.sh")
		body := "#!/bin/sh\necho ok > \"$AGENT_STATUS_UPGRADE_READY_FILE\"\nsleep 15\n"
		if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}

		pid, err := SpawnDetachedWithVerify(
			script,
			nil,
			map[string]string{EnvUpgradeReadyFile: readyFile},
			readyFile,
			3*time.Second,
		)
		if err != nil || pid <= 0 {
			t.Fatalf("expected healthy child to succeed, got pid=%d err=%v", pid, err)
		}
		t.Cleanup(func() {
			if p, findErr := os.FindProcess(pid); findErr == nil {
				_ = p.Kill()
			}
		})
		if _, statErr := os.Stat(readyFile); !os.IsNotExist(statErr) {
			t.Fatalf("expected readyFile cleaned up on success")
		}
		if _, readErr := os.ReadFile(pidFile); readErr != nil {
			t.Fatalf("expected pidFile written: %v", readErr)
		}
	})

	t.Run("timeout_kills_unresponsive_child", func(t *testing.T) {
		dir := t.TempDir()
		readyFile := filepath.Join(dir, "monitor.ready")
		script := filepath.Join(dir, "hang.sh")
		if err := os.WriteFile(script, []byte("#!/bin/sh\nsleep 15\n"), 0o755); err != nil {
			t.Fatal(err)
		}

		_, err := SpawnDetachedWithVerify(
			script,
			nil,
			map[string]string{EnvUpgradeReadyFile: readyFile},
			readyFile,
			400*time.Millisecond,
		)
		if err == nil {
			t.Fatalf("expected timeout error")
		}
	})
}

func TestManagedUpgradeGuardBootCountOverflowAndRetryReport(t *testing.T) {
	dir := t.TempDir()
	exe := filepath.Join(dir, "agent-status-monitor")
	bak := exe + ".bak"
	if err := os.WriteFile(exe, []byte("NEW-BROKEN"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bak, []byte("OLD-GOOD"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := SaveUpgradeMarker(exe, &UpgradeMarker{
		CommandID:   "cmd-boot-overflow",
		MachineID:   "m1",
		FromVersion: "v1.0.0",
		ToVersion:   "v2.0.0",
		BackupPath:  bak,
	}); err != nil {
		t.Fatal(err)
	}

	var exitCode atomic.Int32
	for boot := 1; boot <= UpgradeStartupMaxBoots; boot++ {
		g := NewManagedUpgradeGuard(exe, true, nil)
		g.onExit = func(code int) { exitCode.Store(int32(code)) }
		if rolled := g.RecordBootOrRollback(); rolled {
			t.Fatalf("boot %d should not trigger rollback yet", boot)
		}
		if exitCode.Load() != 0 {
			t.Fatalf("boot %d exited unexpectedly with %d", boot, exitCode.Load())
		}
	}

	// Boot 3 exceeds UpgradeStartupMaxBoots -> restores backup and exits 43.
	g3 := NewManagedUpgradeGuard(exe, true, nil)
	g3.onExit = func(code int) { exitCode.Store(int32(code)) }
	if rolled := g3.RecordBootOrRollback(); !rolled {
		t.Fatalf("boot %d should trigger rollback", UpgradeStartupMaxBoots+1)
	}
	if exitCode.Load() != 43 {
		t.Fatalf("expected exit 43 after successful restore, got %d", exitCode.Load())
	}
	restored, _ := os.ReadFile(exe)
	if string(restored) != "OLD-GOOD" {
		t.Fatalf("expected backup restored over exe, got %q", string(restored))
	}
	m, err := LoadUpgradeMarker(exe)
	if err != nil || m == nil || !m.RolledBack {
		t.Fatalf("expected marker marked RolledBack=true, got m=%+v err=%v", m, err)
	}

	// Next startup as restored old binary: if reporting rollback fails transiently, keep marker and retry next report.
	rep := &fakeUpgradeReporter{failErr: errors.New("server offline")}
	g4 := NewManagedUpgradeGuard(exe, true, nil)
	g4.SetReporter(rep)
	g4.onExit = func(code int) { t.Fatalf("unexpected exit %d on rolled-back marker", code) }
	if g4.RecordBootOrRollback() {
		t.Fatalf("rolled-back marker must not trigger rollback again")
	}
	g4.HandleFirstHealthyReport(context.Background())
	if m2, _ := LoadUpgradeMarker(exe); m2 == nil {
		t.Fatalf("marker must be retained when rollback report fails")
	}

	// Server comes back -> next healthy report succeeds and removes marker.
	rep.setFail(nil)
	g4.HandleFirstHealthyReport(context.Background())
	if m3, _ := LoadUpgradeMarker(exe); m3 != nil {
		t.Fatalf("marker should be removed after rollback report succeeds, got %+v", m3)
	}
	calls := rep.snapshot()
	if len(calls) != 2 || calls[1].status != apitypes.CommandStatusRolledBack {
		t.Fatalf("unexpected rollback report calls: %+v", calls)
	}
}

func TestManagedUpgradeGuardTimeoutRollback(t *testing.T) {
	dir := t.TempDir()
	exe := filepath.Join(dir, "agent-status-monitor")
	bak := exe + ".bak"
	_ = os.WriteFile(exe, []byte("NEW-HUNG"), 0o755)
	_ = os.WriteFile(bak, []byte("OLD-GOOD"), 0o755)
	_ = SaveUpgradeMarker(exe, &UpgradeMarker{
		CommandID:  "cmd-timeout",
		MachineID:  "m1",
		BackupPath: bak,
	})

	exited := make(chan int, 1)
	g := NewManagedUpgradeGuard(exe, true, nil)
	g.onExit = func(code int) { exited <- code }

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	g.StartWatchdog(ctx, 60*time.Millisecond)

	select {
	case code := <-exited:
		if code != 43 {
			t.Fatalf("expected exit 43, got %d", code)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("timeout waiting for watchdog rollback")
	}
	got, _ := os.ReadFile(exe)
	if string(got) != "OLD-GOOD" {
		t.Fatalf("expected restored binary OLD-GOOD, got %q", string(got))
	}
}

func TestManagedUpgradeGuardRestoreFailureNoExit43Loop(t *testing.T) {
	t.Run("online_reports_failed_and_clears_marker_without_exit_43", func(t *testing.T) {
		dir := t.TempDir()
		exe := filepath.Join(dir, "agent-status-monitor")
		_ = os.WriteFile(exe, []byte("NEW-ONLY"), 0o755)
		// Deliberately NO .bak file on disk!
		_ = SaveUpgradeMarker(exe, &UpgradeMarker{
			CommandID:  "cmd-nobak-online",
			MachineID:  "m1",
			BackupPath: exe + ".bak",
			BootCount:  UpgradeStartupMaxBoots,
		})

		rep := &fakeUpgradeReporter{}
		g := NewManagedUpgradeGuard(exe, true, nil)
		g.SetReporter(rep)
		g.onExit = func(code int) {
			t.Fatalf("must NOT exit (got %d) when backup restore fails", code)
		}

		if rolled := g.RecordBootOrRollback(); rolled {
			t.Fatalf("expected rolled=false on restore failure")
		}
		if m, _ := LoadUpgradeMarker(exe); m != nil {
			t.Fatalf("expected marker removed after failure report succeeded, got %+v", m)
		}
		calls := rep.snapshot()
		if len(calls) != 1 || calls[0].status != apitypes.CommandStatusFailed {
			t.Fatalf("expected CommandStatusFailed reported, got %+v", calls)
		}
	})

	t.Run("offline_marks_unrecoverable_no_exit_43_and_reports_on_reconnect", func(t *testing.T) {
		dir := t.TempDir()
		exe := filepath.Join(dir, "agent-status-monitor")
		_ = os.WriteFile(exe, []byte("NEW-ONLY"), 0o755)
		_ = SaveUpgradeMarker(exe, &UpgradeMarker{
			CommandID:  "cmd-nobak-offline",
			MachineID:  "m1",
			BackupPath: exe + ".bak",
			BootCount:  UpgradeStartupMaxBoots,
		})

		rep := &fakeUpgradeReporter{failErr: errors.New("network down")}
		g := NewManagedUpgradeGuard(exe, true, nil)
		g.SetReporter(rep)
		g.onExit = func(code int) {
			t.Fatalf("must NOT exit (got %d) when backup restore fails offline", code)
		}

		if rolled := g.RecordBootOrRollback(); rolled {
			t.Fatalf("expected rolled=false on restore failure")
		}
		m, err := LoadUpgradeMarker(exe)
		if err != nil || m == nil || !m.RolledBack || !m.RollbackFailed {
			t.Fatalf("expected marker persisted with RolledBack+RollbackFailed, got m=%+v err=%v", m, err)
		}

		// Subsequent restart must NOT increment BootCount or trigger exit 43.
		g2 := NewManagedUpgradeGuard(exe, true, nil)
		g2.SetReporter(rep)
		g2.onExit = func(code int) {
			t.Fatalf("second boot must NOT exit %d on unrecoverable marker", code)
		}
		if g2.RecordBootOrRollback() {
			t.Fatalf("second boot must not re-attempt rollback")
		}

		// Once server is reachable again, first healthy report delivers CommandStatusFailed and clears marker.
		rep.setFail(nil)
		g2.HandleFirstHealthyReport(context.Background())
		if mAfter, _ := LoadUpgradeMarker(exe); mAfter != nil {
			t.Fatalf("expected marker cleared after reconnect report, got %+v", mAfter)
		}
		calls := rep.snapshot()
		if len(calls) < 2 || calls[len(calls)-1].status != apitypes.CommandStatusFailed {
			t.Fatalf("expected CommandStatusFailed on reconnect, got %+v", calls)
		}
	})
}

func TestManagedUpgradeGuardDiagnosticModeAndConcurrency(t *testing.T) {
	dir := t.TempDir()
	exe := filepath.Join(dir, "agent-status-monitor")
	_ = os.WriteFile(exe, []byte("BIN"), 0o755)
	_ = SaveUpgradeMarker(exe, &UpgradeMarker{
		CommandID: "cmd-diag",
		BootCount: UpgradeStartupMaxBoots,
	})

	// Diagnostic runs (trackUpgradeBoot=false) must never increment BootCount or rollback.
	gDiag := NewManagedUpgradeGuard(exe, false, nil)
	gDiag.onExit = func(code int) { t.Fatalf("diagnostic run must not exit %d", code) }
	gDiag.RecordBootOrRollback()
	gDiag.HandleConfigLoadFailure(errors.New("bad cfg"))
	m, _ := LoadUpgradeMarker(exe)
	if m == nil || m.BootCount != UpgradeStartupMaxBoots {
		t.Fatalf("diagnostic run mutated upgrade marker: %+v", m)
	}

	// Race test between concurrent StartWatchdog and HandleFirstHealthyReport.
	for i := 0; i < 20; i++ {
		subDir := t.TempDir()
		subExe := filepath.Join(subDir, "mon")
		subBak := subExe + ".bak"
		_ = os.WriteFile(subExe, []byte("V2"), 0o755)
		_ = os.WriteFile(subBak, []byte("V1"), 0o755)
		_ = SaveUpgradeMarker(subExe, &UpgradeMarker{
			CommandID:  "cmd-race",
			BackupPath: subBak,
		})

		g := NewManagedUpgradeGuard(subExe, true, nil)
		g.onExit = func(int) {}
		g.signalReadyFn = func() {}
		ctx, cancel := context.WithCancel(context.Background())
		g.StartWatchdog(ctx, 2*time.Millisecond)
		time.Sleep(time.Duration(i%4) * time.Millisecond)
		g.HandleFirstHealthyReport(ctx)
		time.Sleep(5 * time.Millisecond)
		cancel()
	}
}
