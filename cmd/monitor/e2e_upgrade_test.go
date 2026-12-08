package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func buildMonitorBinary(t *testing.T, outPath, version string) {
	t.Helper()
	cmd := exec.Command(
		"go", "build",
		"-ldflags", fmt.Sprintf("-X github.com/ynlea/agent-status/pkg/buildinfo.Version=%s", version),
		"-o", outPath,
		".",
	)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build monitor %s: %v\n%s", version, err, string(out))
	}
}

func filteredEnv(overrides map[string]string) []string {
	skip := map[string]bool{
		monitor.EnvSupervised: true,
		monitor.EnvPIDFile:    true,
		"INVOCATION_ID":       true,
	}
	for k := range overrides {
		skip[k] = true
	}
	env := make([]string, 0, len(os.Environ())+len(overrides))
	for _, kv := range os.Environ() {
		if idx := strings.IndexByte(kv, '='); idx > 0 && skip[kv[:idx]] {
			continue
		}
		env = append(env, kv)
	}
	for k, v := range overrides {
		env = append(env, k+"="+v)
	}
	return env
}

func copyFileExec(t *testing.T, src, dst string) {
	t.Helper()
	data, err := os.ReadFile(src)
	if err != nil {
		t.Fatalf("read %s: %v", src, err)
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(dst), err)
	}
	if err := os.WriteFile(dst, data, 0o755); err != nil {
		t.Fatalf("write %s: %v", dst, err)
	}
}

func killPIDBestEffort(pid int) {
	if pid <= 0 {
		return
	}
	if p, err := os.FindProcess(pid); err == nil {
		_ = p.Kill()
	}
}

func waitForMachineVersion(t *testing.T, st store.Store, machineID, wantVersion string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		for _, m := range st.ListMachines() {
			if m.MachineID == machineID && m.Online && m.Version == wantVersion {
				return
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("timeout waiting for machine %s version=%s; machines=%+v", machineID, wantVersion, st.ListMachines())
}

func enqueueSelfUpdate(t *testing.T, serverURL, apiKey, machineID, targetVersion string) string {
	t.Helper()
	body, _ := json.Marshal(apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: targetVersion,
		},
	})
	req, _ := http.NewRequest(http.MethodPost, serverURL+"/api/v1/machines/"+machineID+"/commands", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+apiKey)
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("enqueue self_update: %v", err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("enqueue self_update status=%d", res.StatusCode)
	}
	var resp apitypes.EnqueueCommandResponse
	if err := json.NewDecoder(res.Body).Decode(&resp); err != nil {
		t.Fatalf("decode enqueue resp: %v", err)
	}
	return resp.CommandID
}

func waitCommandStage(t *testing.T, st store.Store, cmdID, wantStage string, timeout time.Duration) apitypes.MachineCommand {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		cmd, err := st.GetCommand(cmdID)
		if err == nil && cmd.Stage == wantStage {
			return cmd
		}
		if err == nil && apitypes.CommandTerminal(cmd.Status) && cmd.Stage != wantStage {
			t.Fatalf("command %s ended early with status=%s stage=%s err=%s", cmdID, cmd.Status, cmd.Stage, cmd.ErrorMessage)
		}
		time.Sleep(100 * time.Millisecond)
	}
	cmd, _ := st.GetCommand(cmdID)
	t.Fatalf("timeout waiting for command %s stage=%s; last=%+v", cmdID, wantStage, cmd)
	return apitypes.MachineCommand{}
}

func waitCommandTerminalStatus(t *testing.T, st store.Store, cmdID, wantStatus string, timeout time.Duration) apitypes.MachineCommand {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		cmd, err := st.GetCommand(cmdID)
		if err == nil && apitypes.CommandTerminal(cmd.Status) {
			if cmd.Status != wantStatus {
				t.Fatalf("command %s finished with status=%s want=%s stage=%s err=%s", cmdID, cmd.Status, wantStatus, cmd.Stage, cmd.ErrorMessage)
			}
			return cmd
		}
		time.Sleep(100 * time.Millisecond)
	}
	cmd, _ := st.GetCommand(cmdID)
	t.Fatalf("timeout waiting for command %s status=%s; last=%+v", cmdID, wantStatus, cmd)
	return apitypes.MachineCommand{}
}

func waitCommandSucceeded(t *testing.T, st store.Store, cmdID string, timeout time.Duration) {
	t.Helper()
	waitCommandTerminalStatus(t, st, cmdID, apitypes.CommandStatusSucceeded, timeout)
}

func patchIsolatedMonitorConfig(t *testing.T, cfgPath string) {
	t.Helper()
	raw, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatalf("read config: %v", err)
	}
	var doc map[string]interface{}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse config: %v", err)
	}
	emptyDir := filepath.Join(t.TempDir(), "empty")
	_ = os.MkdirAll(emptyDir, 0o755)
	doc["report_interval_sec"] = 2
	doc["command_poll_sec"] = 1
	doc["codex_file_watch"] = false
	doc["codex_sessions_dir"] = emptyDir
	doc["claude_projects_dir"] = emptyDir
	doc["markers_dir"] = emptyDir
	doc["usage_enabled"] = false
	doc["quota_enabled"] = false
	doc["mcp_data_dir"] = filepath.Join(t.TempDir(), "mcp")
	out, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}
	if err := os.WriteFile(cfgPath, out, 0o600); err != nil {
		t.Fatalf("write config: %v", err)
	}
}

// TestE2EPairingAndSelfUpdateRealProcesses 使用本地编译的真实旧/新两版监测端进程，
// 完整验证一次性配对、远程自更新替换、独立模式自拉新进程重启、托管模式退出交由托管拉起闭环。
func TestE2EPairingAndSelfUpdateRealProcesses(t *testing.T) {
	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	buildDir := t.TempDir()
	binV1 := filepath.Join(buildDir, "monitor-v1"+ext)
	binV2 := filepath.Join(buildDir, "monitor-v2"+ext)
	buildMonitorBinary(t, binV1, "v0.0.1-e2e")
	buildMonitorBinary(t, binV2, "v0.0.2-e2e")

	// 准备本地 Release 源目录（含 sha256sums.txt）。
	releaseDir := t.TempDir()
	cacheDir := t.TempDir()
	assetName := fmt.Sprintf("agent-status-monitor-%s-%s%s", runtime.GOOS, runtime.GOARCH, ext)
	v2Bytes, err := os.ReadFile(binV2)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(v2Bytes)
	sumHex := hex.EncodeToString(sum[:])
	if err := os.WriteFile(filepath.Join(releaseDir, "latest.json"), []byte(`{"tag":"v0.0.2-e2e"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(releaseDir, assetName), v2Bytes, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(releaseDir, "sha256sums.txt"), []byte(sumHex+"  "+assetName+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	const apiKey = "e2e-upgrade-secret"
	st := store.NewMemory(100)
	srv := &server.Server{
		Key:             apiKey,
		Store:           st,
		Hub:             server.NewHub(),
		ReleaseBaseURL:  releaseDir,
		ReleaseCacheDir: cacheDir,
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	t.Run("standalone_pairing_and_self_relaunch", func(t *testing.T) {
		workDir := t.TempDir()
		runExe := filepath.Join(workDir, "agent-status-monitor"+ext)
		cfgPath := filepath.Join(workDir, "monitor.json")
		pidFile := filepath.Join(workDir, "monitor.pid")
		copyFileExec(t, binV1, runExe)

		// 1. 生成一次性配对码并由真实监测端二进制执行 -pair 写入配置。
		tokReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/pairing-tokens", strings.NewReader(`{"label":"e2e","ttl_seconds":300}`))
		tokReq.Header.Set("Authorization", "Bearer "+apiKey)
		tokRes, err := http.DefaultClient.Do(tokReq)
		if err != nil {
			t.Fatal(err)
		}
		var tokResp apitypes.PairingTokenResponse
		if err := json.NewDecoder(tokRes.Body).Decode(&tokResp); err != nil {
			t.Fatal(err)
		}
		tokRes.Body.Close()

		pairCmd := exec.Command(runExe, "-pair", tokResp.Token, "-server", ts.URL, "-config", cfgPath, "-machine-id", "e2e-standalone", "-name", "E2E-Standalone")
		if out, err := pairCmd.CombinedOutput(); err != nil {
			t.Fatalf("pair command failed: %v\n%s", err, string(out))
		}
		patchIsolatedMonitorConfig(t, cfgPath)

		// 2. 无托管模式启动旧版监测端，记录初始 PID。
		proc1 := exec.Command(runExe, "-config", cfgPath)
		proc1.Env = filteredEnv(map[string]string{
			monitor.EnvPIDFile: pidFile,
		})
		if err := proc1.Start(); err != nil {
			t.Fatalf("start v1 monitor: %v", err)
		}
		pid1 := proc1.Process.Pid
		t.Cleanup(func() {
			killPIDBestEffort(pid1)
			if raw, err := os.ReadFile(pidFile); err == nil {
				if pid2, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil {
					killPIDBestEffort(pid2)
				}
			}
		})

		waitForMachineVersion(t, st, "e2e-standalone", "v0.0.1-e2e", 10*time.Second)

		// 3. 下发 self_update，等待旧进程自拉新进程并退出，服务端看到新版本号且 PID 已更新。
		cmdID := enqueueSelfUpdate(t, ts.URL, apiKey, "e2e-standalone", "v0.0.2-e2e")
		waitCommandSucceeded(t, st, cmdID, 15*time.Second)

		exited := make(chan error, 1)
		go func() { exited <- proc1.Wait() }()
		select {
		case err := <-exited:
			if err != nil {
				t.Fatalf("old monitor exited with error: %v", err)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("timeout waiting for old monitor process to exit")
		}

		waitForMachineVersion(t, st, "e2e-standalone", "v0.0.2-e2e", 10*time.Second)

		rawPID, err := os.ReadFile(pidFile)
		if err != nil {
			t.Fatalf("read updated pid file: %v", err)
		}
		pid2, err := strconv.Atoi(strings.TrimSpace(string(rawPID)))
		if err != nil || pid2 <= 0 || pid2 == pid1 {
			t.Fatalf("expected new pid != %d in pid file, got %q", pid1, string(rawPID))
		}
		// 新版启动后会顺手清理上一次自更新残留的 .bak 备份。
		if _, err := os.Stat(runExe + ".bak"); !os.IsNotExist(err) {
			t.Fatalf("expected stale .bak to be cleaned up by restarted monitor")
		}
	})

	t.Run("supervised_exits_cleanly_for_supervisor_relaunch", func(t *testing.T) {
		workDir := t.TempDir()
		runExe := filepath.Join(workDir, "agent-status-monitor"+ext)
		cfgPath := filepath.Join(workDir, "monitor.json")
		copyFileExec(t, binV1, runExe)

		cfgDoc := map[string]interface{}{
			"server_url":   ts.URL,
			"key":          apiKey,
			"machine_id":   "e2e-supervised",
			"machine_name": "E2E-Supervised",
			"platform":     runtime.GOOS,
		}
		raw, _ := json.Marshal(cfgDoc)
		if err := os.WriteFile(cfgPath, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		patchIsolatedMonitorConfig(t, cfgPath)

		// 1. 托管模式启动旧版。
		proc1 := exec.Command(runExe, "-config", cfgPath)
		proc1.Env = filteredEnv(map[string]string{
			monitor.EnvSupervised: "1",
		})
		if err := proc1.Start(); err != nil {
			t.Fatalf("start supervised v1: %v", err)
		}
		t.Cleanup(func() { killPIDBestEffort(proc1.Process.Pid) })
		waitForMachineVersion(t, st, "e2e-supervised", "v0.0.1-e2e", 10*time.Second)

		// 2. 下发 self_update：受托管进程完成预检和替换后进入 awaiting_online，并正常退出 0（不自行拉起双进程）。
		cmdID := enqueueSelfUpdate(t, ts.URL, apiKey, "e2e-supervised", "v0.0.2-e2e")
		awaitCmd := waitCommandStage(t, st, cmdID, apitypes.CommandStageAwaitingOnline, 15*time.Second)
		if awaitCmd.Status != apitypes.CommandStatusRunning {
			t.Fatalf("expected running while awaiting_online, got %+v", awaitCmd)
		}

		exited := make(chan error, 1)
		go func() { exited <- proc1.Wait() }()
		select {
		case err := <-exited:
			if err != nil {
				t.Fatalf("supervised monitor exited non-zero: %v", err)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("timeout waiting for supervised monitor exit")
		}

		// 新版本尚未拉起前，备份与升级标记必须保留（延迟清理防失联）。
		if _, err := os.Stat(runExe + ".bak"); err != nil {
			t.Fatalf("expected .bak to remain before new monitor reports healthy: %v", err)
		}

		// 3. 模拟托管器（systemd / 桌面客户端）重新拉起同一路径，应立即上报 v0.0.2-e2e 并触发服务端确认完成。
		proc2 := exec.Command(runExe, "-config", cfgPath)
		proc2.Env = filteredEnv(map[string]string{
			monitor.EnvSupervised: "1",
		})
		if err := proc2.Start(); err != nil {
			t.Fatalf("supervisor relaunch v2: %v", err)
		}
		t.Cleanup(func() { killPIDBestEffort(proc2.Process.Pid) })

		waitCommandSucceeded(t, st, cmdID, 15*time.Second)
		waitForMachineVersion(t, st, "e2e-supervised", "v0.0.2-e2e", 10*time.Second)
		// 新版健康上报后应清理 .bak 与 .upgrade.json
		cleanDeadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(cleanDeadline) {
			_, bakErr := os.Stat(runExe + ".bak")
			_, markErr := os.Stat(monitor.UpgradeMarkerPath(runExe))
			if os.IsNotExist(bakErr) && os.IsNotExist(markErr) {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
		if _, err := os.Stat(runExe + ".bak"); !os.IsNotExist(err) {
			t.Fatalf("expected .bak cleaned after healthy startup")
		}
	})

	t.Run("preflight_rejects_broken_binary_without_disconnect", func(t *testing.T) {
		badRelDir := t.TempDir()
		badCacheDir := t.TempDir()
		badBytes := []byte("NOT-A-VALID-BINARY-PAYLOAD\n")
		badSum := sha256.Sum256(badBytes)
		badHex := hex.EncodeToString(badSum[:])
		_ = os.WriteFile(filepath.Join(badRelDir, "latest.json"), []byte(`{"tag":"v0.0.3-broken"}`), 0o644)
		_ = os.WriteFile(filepath.Join(badRelDir, assetName), badBytes, 0o755)
		_ = os.WriteFile(filepath.Join(badRelDir, "sha256sums.txt"), []byte(badHex+"  "+assetName+"\n"), 0o644)

		badStore := store.NewMemory(50)
		badSrv := &server.Server{
			Key:             apiKey,
			Store:           badStore,
			Hub:             server.NewHub(),
			ReleaseBaseURL:  badRelDir,
			ReleaseCacheDir: badCacheDir,
		}
		badTS := httptest.NewServer(badSrv.Routes())
		defer badTS.Close()

		workDir := t.TempDir()
		runExe := filepath.Join(workDir, "agent-status-monitor"+ext)
		cfgPath := filepath.Join(workDir, "monitor.json")
		copyFileExec(t, binV1, runExe)
		rawCfg, _ := json.Marshal(map[string]interface{}{
			"server_url":   badTS.URL,
			"key":          apiKey,
			"machine_id":   "e2e-preflight",
			"machine_name": "E2E-Preflight",
			"platform":     runtime.GOOS,
		})
		_ = os.WriteFile(cfgPath, rawCfg, 0o600)
		patchIsolatedMonitorConfig(t, cfgPath)

		proc := exec.Command(runExe, "-config", cfgPath)
		proc.Env = filteredEnv(nil)
		if err := proc.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { killPIDBestEffort(proc.Process.Pid) })

		waitForMachineVersion(t, badStore, "e2e-preflight", "v0.0.1-e2e", 10*time.Second)

		cmdID := enqueueSelfUpdate(t, badTS.URL, apiKey, "e2e-preflight", "v0.0.3-broken")
		failed := waitCommandTerminalStatus(t, badStore, cmdID, apitypes.CommandStatusFailed, 15*time.Second)
		if failed.Stage != apitypes.CommandStageVerifying {
			t.Fatalf("expected failed at verifying stage, got %+v", failed)
		}
		// 原程序未被替换，设备保持在线
		gotBytes, _ := os.ReadFile(runExe)
		v1Bytes, _ := os.ReadFile(binV1)
		if !bytes.Equal(gotBytes, v1Bytes) {
			t.Fatalf("original binary was modified despite preflight failure")
		}
	})

	if runtime.GOOS != "windows" {
		t.Run("standalone_auto_rollback_on_new_binary_startup_crash", func(t *testing.T) {
			// 构造一个“能通过 -self-check，但真正启动立刻崩溃”的故障新版，验证独立模式自动回滚且不失联。
			crashRelDir := t.TempDir()
			crashCacheDir := t.TempDir()
			crashScript := []byte("#!/bin/sh\nfor a in \"$@\"; do\n  if [ \"$a\" = \"-self-check\" ]; then\n    echo '{\"ok\":true}'\n    exit 0\n  fi\ndone\nexit 17\n")
			crashSum := sha256.Sum256(crashScript)
			crashHex := hex.EncodeToString(crashSum[:])
			_ = os.WriteFile(filepath.Join(crashRelDir, "latest.json"), []byte(`{"tag":"v0.0.4-crash"}`), 0o644)
			_ = os.WriteFile(filepath.Join(crashRelDir, assetName), crashScript, 0o755)
			_ = os.WriteFile(filepath.Join(crashRelDir, "sha256sums.txt"), []byte(crashHex+"  "+assetName+"\n"), 0o644)

			rbStore := store.NewMemory(50)
			rbSrv := &server.Server{
				Key:             apiKey,
				Store:           rbStore,
				Hub:             server.NewHub(),
				ReleaseBaseURL:  crashRelDir,
				ReleaseCacheDir: crashCacheDir,
			}
			rbTS := httptest.NewServer(rbSrv.Routes())
			defer rbTS.Close()

			workDir := t.TempDir()
			runExe := filepath.Join(workDir, "agent-status-monitor"+ext)
			cfgPath := filepath.Join(workDir, "monitor.json")
			pidFile := filepath.Join(workDir, "monitor.pid")
			copyFileExec(t, binV1, runExe)
			rawCfg, _ := json.Marshal(map[string]interface{}{
				"server_url":   rbTS.URL,
				"key":          apiKey,
				"machine_id":   "e2e-rollback",
				"machine_name": "E2E-Rollback",
				"platform":     runtime.GOOS,
			})
			_ = os.WriteFile(cfgPath, rawCfg, 0o600)
			patchIsolatedMonitorConfig(t, cfgPath)

			proc := exec.Command(runExe, "-config", cfgPath)
			proc.Env = filteredEnv(map[string]string{
				monitor.EnvPIDFile:                 pidFile,
				monitor.EnvUpgradeVerifyTimeoutSec: "5",
			})
			if err := proc.Start(); err != nil {
				t.Fatal(err)
			}
			pid1 := proc.Process.Pid
			t.Cleanup(func() {
				killPIDBestEffort(pid1)
				if raw, err := os.ReadFile(pidFile); err == nil {
					if pid2, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil {
						killPIDBestEffort(pid2)
					}
				}
			})

			waitForMachineVersion(t, rbStore, "e2e-rollback", "v0.0.1-e2e", 10*time.Second)

			cmdID := enqueueSelfUpdate(t, rbTS.URL, apiKey, "e2e-rollback", "v0.0.4-crash")
			rbCmd := waitCommandTerminalStatus(t, rbStore, cmdID, apitypes.CommandStatusRolledBack, 20*time.Second)
			if rbCmd.Stage != apitypes.CommandStageRolledBack {
				t.Fatalf("expected rolled_back stage, got %+v", rbCmd)
			}

			// 旧进程应已还原旧版并重新拉起旧版进程，文件回到 binV1，且新拉起的旧版继续保持在线
			v1Bytes, _ := os.ReadFile(binV1)
			gotBytes, _ := os.ReadFile(runExe)
			if !bytes.Equal(gotBytes, v1Bytes) {
				t.Fatalf("expected binary restored to v1 after rollback")
			}
			waitForMachineVersion(t, rbStore, "e2e-rollback", "v0.0.1-e2e", 10*time.Second)
		})
	}
}
