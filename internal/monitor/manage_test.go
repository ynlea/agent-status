package monitor_test

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestMonitorRemoteOpsAndSelfUpdate(t *testing.T) {
	relSrcDir := t.TempDir()
	relCacheDir := t.TempDir()

	// 为当前运行 OS/Arch 准备模拟新版监测端二进制。
	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	assetName := "agent-status-monitor-" + runtime.GOOS + "-" + runtime.GOARCH + ext
	newBinContent := []byte("MOCK-NEW-MONITOR-BINARY-v9.9.9\n")
	sumArr := sha256.Sum256(newBinContent)
	newBinSHA := hex.EncodeToString(sumArr[:])

	if err := os.WriteFile(filepath.Join(relSrcDir, "latest.json"), []byte(`{"tag":"v9.9.9"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relSrcDir, assetName), newBinContent, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relSrcDir, "sha256sums.txt"), []byte(newBinSHA+"  "+assetName+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	st := store.NewMemory(50)
	srv := &server.Server{
		Key:             "test-secret-key",
		Store:           st,
		Hub:             server.NewHub(),
		ReleaseBaseURL:  relSrcDir,
		ReleaseCacheDir: relCacheDir,
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 准备临时 monitor.json、用量日志与伪造当前二进制。
	workDir := t.TempDir()
	cfgPath := filepath.Join(workDir, "monitor.json")
	claudeDir := filepath.Join(workDir, "claude-projects", "demo")
	if err := os.MkdirAll(claudeDir, 0o755); err != nil {
		t.Fatal(err)
	}
	sampleJSONL := `{"type":"assistant","uuid":"u1","sessionId":"s-remote","timestamp":"2026-12-01T10:00:00Z","message":{"id":"msg1","model":"claude-sonnet-4-5","usage":{"input_tokens":300,"output_tokens":100}}}` + "\n"
	if err := os.WriteFile(filepath.Join(claudeDir, "s-remote.jsonl"), []byte(sampleJSONL), 0o644); err != nil {
		t.Fatal(err)
	}

	if err := os.WriteFile(cfgPath, []byte(`{"server_url":"`+ts.URL+`","key":"test-secret-key","machine_id":"m-ops","machine_name":"ops-node","claude_projects_dir":"`+filepath.ToSlash(filepath.Join(workDir, "claude-projects"))+`","usage_state_file":"`+filepath.ToSlash(filepath.Join(workDir, "cursors.json"))+`"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := &monitor.Config{
		ServerURL:         ts.URL,
		Key:               "test-secret-key",
		MachineID:         "m-ops",
		MachineName:       "ops-node",
		ClaudeProjectsDir: filepath.Join(workDir, "claude-projects"),
		UsageStateFile:    filepath.Join(workDir, "cursors.json"),
		ConfigPath:        cfgPath,
		CommandPollSec:    1,
	}
	rep := monitor.NewReporter(cfg)
	us := monitor.NewUsageSyncer(cfg, rep, nil)

	fakeExe := filepath.Join(workDir, "agent-status-monitor"+ext)
	origContent := []byte("OLD-MONITOR-BINARY-v0.1.0\n")
	if err := os.WriteFile(fakeExe, origContent, 0o755); err != nil {
		t.Fatal(err)
	}

	var restarted atomic.Bool
	pc := &monitor.CommandController{
		Cfg:                cfg,
		Rep:                rep,
		Usage:              us,
		SelfUpdateExecPath: fakeExe,
		SyncRescanForTest:  true,
		OnRequestRestart:   func() { restarted.Store(true) },
	}

	// 启动 CommandController 后台循环（WebSocket + 轮询）。
	stop := make(chan struct{})
	defer close(stop)
	go pc.RunLoop(stop)

	waitCmd := func(id string) apitypes.MachineCommand {
		t.Helper()
		deadline := time.Now().Add(8 * time.Second)
		for time.Now().Before(deadline) {
			c, err := st.GetCommand(id)
			if err == nil && apitypes.CommandTerminal(c.Status) {
				return c
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatalf("command %s timed out waiting for terminal status", id)
		return apitypes.MachineCommand{}
	}

	// 1. get_usage_config
	cGet, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeGetUsageConfig,
	})
	if err != nil {
		t.Fatal(err)
	}
	doneGet := waitCmd(cGet.ID)
	if doneGet.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("get_usage_config failed: %+v", doneGet)
	}
	var snap apitypes.MonitorUsageConfigSnapshot
	if err := json.Unmarshal([]byte(doneGet.ResultJSON), &snap); err != nil {
		t.Fatalf("unmarshal get_usage_config result: %v (%s)", err, doneGet.ResultJSON)
	}
	if snap.OS != runtime.GOOS || snap.Arch != runtime.GOARCH {
		t.Fatalf("unexpected snapshot: %+v", snap)
	}

	// 2. rescan_usage -> 触发全量重扫并将样本事件上传至服务端
	cRescan, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeRescanUsage,
	})
	if err != nil {
		t.Fatal(err)
	}
	doneRescan := waitCmd(cRescan.ID)
	if doneRescan.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("rescan_usage failed: %+v", doneRescan)
	}
	hist := st.ListSessionHistory(apitypes.SessionHistoryQuery{MachineID: "m-ops", RollupSubagents: true})
	if hist.Total != 1 || hist.Items[0].SessionID != "s-remote" {
		t.Fatalf("expected rescan to upload s-remote, got %+v", hist)
	}

	// 3. update_usage_config -> 禁用 pi 与 omp，验证持久化到 monitor.json 且保留原字段
	disabled := []string{"pi", "omp"}
	wslMode := "native-only"
	cUpd, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeUpdateUsageConfig,
		Payload: apitypes.CommandPayload{
			UsageDisabledAgents: &disabled,
			UsageWSLMode:        &wslMode,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	doneUpd := waitCmd(cUpd.ID)
	if doneUpd.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("update_usage_config failed: %+v", doneUpd)
	}
	if !cfg.UsageAgentDisabled("pi") || !cfg.UsageAgentDisabled("omp") || cfg.UsageAgentDisabled("claude") {
		t.Fatalf("disabled agents not applied in memory")
	}
	reloaded, err := monitor.LoadConfig(cfgPath)
	if err != nil {
		t.Fatalf("reload persisted monitor.json: %v", err)
	}
	if !reloaded.UsageAgentDisabled("pi") || reloaded.EffectiveWSLMode() != monitor.WSLModeNativeOnly || reloaded.Key != "test-secret-key" {
		t.Fatalf("persisted config mismatch: %+v", reloaded)
	}

	// 4. self_update 校验失败（错误的 SHA256）：必须拒绝且保留原二进制
	cBadUpd, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v9.9.9",
			SHA256:        "0000000000000000000000000000000000000000000000000000000000000000",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	doneBad := waitCmd(cBadUpd.ID)
	if doneBad.Status != apitypes.CommandStatusFailed {
		t.Fatalf("expected failed on sha256 mismatch, got %+v", doneBad)
	}
	curBytes, _ := os.ReadFile(fakeExe)
	if string(curBytes) != string(origContent) {
		t.Fatalf("binary modified despite sha256 mismatch!")
	}

	// 4.5 self_update 预检失败：模拟新程序无法通过自检，必须中止且保留原二进制
	cBadPre, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v9.9.9",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	doneBadPre := waitCmd(cBadPre.ID)
	if doneBadPre.Status != apitypes.CommandStatusFailed || doneBadPre.Stage != apitypes.CommandStageVerifying {
		t.Fatalf("expected failed at verifying stage when precheck fails, got %+v", doneBadPre)
	}
	curBytes, _ = os.ReadFile(fakeExe)
	if string(curBytes) != string(origContent) {
		t.Fatalf("binary modified despite precheck failure!")
	}

	// 5. self_update 正常升级：校验 SHA256 + 预检通过 -> 原子替换 -> 生成 .bak/.upgrade.json -> 进入 awaiting_online -> 触发重启回调 -> 新版本心跳上线确认完成
	pc.SelfUpdatePrecheckForTest = func(string) error { return nil }
	cSelf, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v9.9.9",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	// 等待进入 awaiting_online 阶段（尚未收到新版心跳前不得提前标为 succeeded）
	awaitDeadline := time.Now().Add(8 * time.Second)
	var awaitingCmd apitypes.MachineCommand
	for time.Now().Before(awaitDeadline) {
		c, err := st.GetCommand(cSelf.ID)
		if err == nil && c.Stage == apitypes.CommandStageAwaitingOnline {
			awaitingCmd = c
			break
		}
		if err == nil && apitypes.CommandTerminal(c.Status) {
			t.Fatalf("self_update ended prematurely: %+v", c)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if awaitingCmd.Status != apitypes.CommandStatusRunning || awaitingCmd.Stage != apitypes.CommandStageAwaitingOnline {
		t.Fatalf("expected running+awaiting_online, got %+v", awaitingCmd)
	}
	updatedBytes, _ := os.ReadFile(fakeExe)
	if string(updatedBytes) != string(newBinContent) {
		t.Fatalf("expected replaced binary content, got %q", string(updatedBytes))
	}
	bakBytes, _ := os.ReadFile(fakeExe + ".bak")
	if string(bakBytes) != string(origContent) {
		t.Fatalf("expected .bak to hold original binary, got %q", string(bakBytes))
	}
	if marker, err := monitor.LoadUpgradeMarker(fakeExe); err != nil || marker == nil || marker.CommandID != cSelf.ID {
		t.Fatalf("expected upgrade marker for %s, got marker=%+v err=%v", cSelf.ID, marker, err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for !restarted.Load() && time.Now().Before(deadline) {
		time.Sleep(30 * time.Millisecond)
	}
	if !restarted.Load() {
		t.Fatalf("expected OnRequestRestart to be called after self_update")
	}
	// 模拟新版本启动后向服务端上报心跳，服务端自动推进升级任务为 succeeded
	if confirmed, ok := st.ConfirmSelfUpdateOnline("m-ops", "v9.9.9", newBinSHA, time.Now().UTC()); !ok || confirmed == nil || confirmed.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("expected ConfirmSelfUpdateOnline to complete upgrade, got ok=%v cmd=%+v", ok, confirmed)
	}
}

func TestPairAndWriteConfig(t *testing.T) {
	st := store.NewMemory(20)
	srv := &server.Server{
		Key:   "pair-master-key",
		Store: st,
		Hub:   server.NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	tok, _, err := st.CreatePairingToken(5*time.Minute, "edge-box")
	if err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(t.TempDir(), "sub", "monitor.json")
	res, err := monitor.PairAndWriteConfig(cfgPath, ts.URL, tok, "edge-01", "边缘节点")
	if err != nil {
		t.Fatalf("PairAndWriteConfig: %v", err)
	}
	if res.Key != "pair-master-key" {
		t.Fatalf("got key=%q", res.Key)
	}
	loaded, err := monitor.LoadConfig(cfgPath)
	if err != nil {
		t.Fatalf("LoadConfig after pair: %v", err)
	}
	if loaded.Key != "pair-master-key" || loaded.MachineID != "edge-01" || loaded.MachineName != "边缘节点" {
		t.Fatalf("loaded=%+v", loaded)
	}
	// 同一配对码第二次使用必须失败。
	if _, err := monitor.PairAndWriteConfig(cfgPath, ts.URL, tok, "edge-01", "边缘节点"); err == nil {
		t.Fatalf("expected error on reused pairing token")
	}
}
