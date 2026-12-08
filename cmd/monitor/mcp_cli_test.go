package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/mcpclients"
	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestMCPCLISubcommandsSmoke(t *testing.T) {
	const apiKey = "cli-mcp-secret"
	st := store.NewMemory(50)
	st.SetMCPSecretKey(apiKey)
	srv := &server.Server{
		Key:       apiKey,
		SecretKey: apiKey,
		Store:     st,
		Hub:       server.NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 隔离客户端主目录，避免触碰宿主机真实配置。
	fakeHome := t.TempDir()
	fakeAppData := t.TempDir()
	env := mcpclients.Env{HomeDir: fakeHome, AppDataDir: fakeAppData, GOOS: runtime.GOOS}
	mcpCLIEnvOverride = &env
	t.Cleanup(func() { mcpCLIEnvOverride = nil })

	// 预置一个旧客户端配置文件用于 scan / setup / snapshots / rollback 冒烟测试。
	claudePath := filepath.Join(fakeHome, ".claude.json")
	if err := os.WriteFile(claudePath, []byte(`{"mcpServers":{"docs":{"url":"https://docs.example.com/mcp"}}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	workDir := t.TempDir()
	dataDir := filepath.Join(workDir, "mcp-data")
	cfgPath := filepath.Join(workDir, "monitor.json")
	rawCfg, _ := json.Marshal(map[string]any{
		"server_url":   ts.URL,
		"key":          apiKey,
		"machine_id":   "cli-node",
		"machine_name": "CLI-Node",
		"mcp_data_dir": dataDir,
		"mcp_port":     18910,
	})
	if err := os.WriteFile(cfgPath, rawCfg, 0o600); err != nil {
		t.Fatal(err)
	}

	runCLI := func(args ...string) string {
		t.Helper()
		var buf bytes.Buffer
		if err := runMCPSubcommand(nil, args, &buf); err != nil {
			t.Fatalf("mcp %v failed: %v\noutput: %s", args, err, buf.String())
		}
		return buf.String()
	}

	// 0. help & unknown subcommand
	helpOut := runCLI("help")
	if !strings.Contains(helpOut, "sleep-all") || !strings.Contains(helpOut, "override") {
		t.Fatalf("unexpected help output: %s", helpOut)
	}
	if err := runMCPSubcommand(nil, []string{"no-such-sub"}, &bytes.Buffer{}); err == nil {
		t.Fatal("expected error for unknown mcp subcommand")
	}

	// 1. sync
	syncOut := runCLI("sync", "-config", cfgPath, "-json")
	var syncDoc map[string]any
	if err := json.Unmarshal([]byte(syncOut), &syncDoc); err != nil {
		t.Fatalf("decode sync json: %v (%s)", err, syncOut)
	}
	if syncDoc["ok"] != true {
		t.Fatalf("expected sync ok=true, got %+v", syncDoc)
	}

	// 2. status
	statusOut := runCLI("status", "-config", cfgPath, "-json")
	var statusDoc map[string]any
	if err := json.Unmarshal([]byte(statusOut), &statusDoc); err != nil {
		t.Fatalf("decode status json: %v (%s)", err, statusOut)
	}
	if statusDoc["machine_id"] != "cli-node" || statusDoc["server_key"] != "qingya" {
		t.Fatalf("unexpected statusDoc: %+v", statusDoc)
	}

	// 3. detect
	detectOut := runCLI("detect", "-config", cfgPath, "-client", "claude-code", "-json")
	var detectDoc struct {
		Clients []apitypes.MCPClientSetupStatus `json:"clients"`
	}
	if err := json.Unmarshal([]byte(detectOut), &detectDoc); err != nil {
		t.Fatalf("decode detect json: %v (%s)", err, detectOut)
	}
	if len(detectDoc.Clients) != 1 || detectDoc.Clients[0].Client != "claude-code" || !detectDoc.Clients[0].FileExists {
		t.Fatalf("unexpected detectDoc: %+v", detectDoc)
	}

	// 4. scan
	scanOut := runCLI("scan", "-config", cfgPath, "-json")
	var scanRes apitypes.MCPClientScanResult
	if err := json.Unmarshal([]byte(scanOut), &scanRes); err != nil {
		t.Fatalf("decode scan json: %v (%s)", err, scanOut)
	}
	if len(scanRes.Clients) != 16 || len(scanRes.Candidates) == 0 {
		t.Fatalf("unexpected scanRes: clients=%d cands=%d", len(scanRes.Clients), len(scanRes.Candidates))
	}

	// 5. setup (-dry-run + real apply)
	prevOut := runCLI("setup", "-config", cfgPath, "-client", "claude-code", "-dry-run", "-json")
	var prevRes apitypes.MCPClientPreviewResult
	if err := json.Unmarshal([]byte(prevOut), &prevRes); err != nil {
		t.Fatalf("decode setup dry-run json: %v (%s)", err, prevOut)
	}
	if !prevRes.OK || prevRes.DiffText == "" {
		t.Fatalf("unexpected preview result: %+v", prevRes)
	}

	applyOut := runCLI("setup", "-config", cfgPath, "-client", "claude-code", "-json")
	var applyRes apitypes.MCPClientApplyResult
	if err := json.Unmarshal([]byte(applyOut), &applyRes); err != nil {
		t.Fatalf("decode setup apply json: %v (%s)", err, applyOut)
	}
	if !applyRes.OK || !applyRes.Configured || applyRes.Snapshot == nil {
		t.Fatalf("unexpected apply result: %+v", applyRes)
	}
	snapID := applyRes.Snapshot.ID

	// 6. snapshots
	snapsOut := runCLI("snapshots", "-config", cfgPath, "-client", "claude-code", "-json")
	var snapsRes apitypes.MCPClientSnapshotsResult
	if err := json.Unmarshal([]byte(snapsOut), &snapsRes); err != nil {
		t.Fatalf("decode snapshots json: %v (%s)", err, snapsOut)
	}
	if len(snapsRes.Items) != 1 || snapsRes.Items[0].ID != snapID {
		t.Fatalf("unexpected snapshots result: %+v", snapsRes)
	}

	// 7. rollback
	rbOut := runCLI("rollback", "-config", cfgPath, "-id", snapID, "-json")
	var rbRes apitypes.MCPClientRestoreResult
	if err := json.Unmarshal([]byte(rbOut), &rbRes); err != nil {
		t.Fatalf("decode rollback json: %v (%s)", err, rbOut)
	}
	if !rbRes.OK || rbRes.RestoredID != snapID {
		t.Fatalf("unexpected rollback result: %+v", rbRes)
	}

	// 8. override（修改端口、项目路径映射并回读验证）
	ovOut := runCLI("override", "-config", cfgPath, "-port", "18922", "-project-root", "myproj=/srv/work/myproj", "-json")
	var ovMut apitypes.MCPMutationResponse
	if err := json.Unmarshal([]byte(ovOut), &ovMut); err != nil {
		t.Fatalf("decode override json: %v (%s)", err, ovOut)
	}
	if !ovMut.OK || ovMut.Override == nil || ovMut.Override.ListenPort == nil || *ovMut.Override.ListenPort != 18922 {
		t.Fatalf("unexpected override mutation: %+v", ovMut)
	}
	if ovMut.Override.ProjectRoots["myproj"] != "/srv/work/myproj" {
		t.Fatalf("expected project root mapped, got %+v", ovMut.Override.ProjectRoots)
	}
	showOut := runCLI("override", "-config", cfgPath, "-show", "-json")
	var ovShow apitypes.MCPDeviceOverride
	if err := json.Unmarshal([]byte(showOut), &ovShow); err != nil {
		t.Fatalf("decode override show json: %v (%s)", err, showOut)
	}
	if ovShow.ListenPort == nil || *ovShow.ListenPort != 18922 {
		t.Fatalf("unexpected override show: %+v", ovShow)
	}

	// 9. sleep-all（配合运行中的 CommandController 完成闭环）
	cfg, err := monitor.LoadConfig(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	cfg.CommandPollSec = 1
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctrl.ClientsEnv = &env
	ctrl.SyncInterval = time.Hour
	ctrl.ReportInterval = time.Hour
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := ctrl.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ctrl.Close(context.Background()) }()

	cc := &monitor.CommandController{Cfg: cfg, Rep: rep, MCP: ctrl}
	stopCC := make(chan struct{})
	defer close(stopCC)
	go cc.RunLoop(stopCC)

	sleepOut := runCLI("sleep-all", "-config", cfgPath, "-include-always-on", "-timeout", "10s", "-json")
	var sleepRes apitypes.MCPLifecycleActionResult
	if err := json.Unmarshal([]byte(sleepOut), &sleepRes); err != nil {
		t.Fatalf("decode sleep-all json: %v (%s)", err, sleepOut)
	}
	if !sleepRes.OK || sleepRes.Action != "sleep_all" {
		t.Fatalf("unexpected sleep-all result: %+v", sleepRes)
	}
}

// TestMCPCLIJSONStdoutPurityWithCachedEnvelope 编译真实二进制并在存在 sync-envelope.json 缓存时
// 执行 `mcp status -json` 与 `mcp setup -preview -json`，验证 stdout 绝不被 slog INFO 日志污染。
func TestMCPCLIJSONStdoutPurityWithCachedEnvelope(t *testing.T) {
	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	binPath := filepath.Join(t.TempDir(), "agent-status-monitor"+ext)
	buildMonitorBinary(t, binPath, "v0.0.0-cli-json-test")

	fakeHome := t.TempDir()
	workDir := t.TempDir()
	dataDir := filepath.Join(workDir, "mcp-data")
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		t.Fatal(err)
	}
	// 预先写入离线同步缓存，触发 NewMCPController 加载缓存日志路径。
	cachedEnv := apitypes.MCPConfigSyncEnvelope{
		Version:     7,
		ConfigHash:  "hash-v7",
		MachineID:   "cli-pure-json",
		GeneratedAt: time.Now().UTC(),
		Settings:    apitypes.DefaultMCPGatewaySettings(),
		EntryTokens: []apitypes.MCPEntryToken{{
			ID:          "tok-default",
			Name:        "default",
			Token:       "qy_ent_0123456789abcdef0123456789abcdef",
			TokenSuffix: "···cdef",
			IsDefault:   true,
		}},
	}
	rawEnv, _ := json.Marshal(cachedEnv)
	if err := os.WriteFile(filepath.Join(dataDir, "sync-envelope.json"), rawEnv, 0o600); err != nil {
		t.Fatal(err)
	}

	cfgPath := filepath.Join(workDir, "monitor.json")
	rawCfg, _ := json.Marshal(map[string]any{
		"server_url":   "http://127.0.0.1:1",
		"key":          "dummy-key",
		"machine_id":   "cli-pure-json",
		"machine_name": "CLI-Pure-JSON",
		"mcp_data_dir": dataDir,
		"mcp_port":     18933,
	})
	if err := os.WriteFile(cfgPath, rawCfg, 0o600); err != nil {
		t.Fatal(err)
	}

	runPureJSON := func(args ...string) map[string]any {
		t.Helper()
		cmd := exec.Command(binPath, args...)
		cmd.Env = filteredEnv(map[string]string{
			"HOME":            fakeHome,
			"USERPROFILE":     fakeHome,
			"XDG_CONFIG_HOME": filepath.Join(fakeHome, ".config"),
		})
		var stdoutBuf, stderrBuf bytes.Buffer
		cmd.Stdout = &stdoutBuf
		cmd.Stderr = &stderrBuf
		if err := cmd.Run(); err != nil {
			t.Fatalf("binary %v failed: %v\nstdout: %s\nstderr: %s", args, err, stdoutBuf.String(), stderrBuf.String())
		}
		trimmed := strings.TrimSpace(stdoutBuf.String())
		if !strings.HasPrefix(trimmed, "{") {
			t.Fatalf("stdout contaminated (does not start with '{'):\nstdout=%q\nstderr=%q", stdoutBuf.String(), stderrBuf.String())
		}
		var parsed map[string]any
		if err := json.Unmarshal([]byte(trimmed), &parsed); err != nil {
			t.Fatalf("stdout is not valid pure JSON: %v\nstdout=%q\nstderr=%q", err, stdoutBuf.String(), stderrBuf.String())
		}
		return parsed
	}

	statusDoc := runPureJSON("mcp", "status", "-config", cfgPath, "-json")
	if statusDoc["machine_id"] != "cli-pure-json" || statusDoc["config_version"] != float64(7) {
		t.Fatalf("unexpected mcp status JSON: %+v", statusDoc)
	}

	prevDoc := runPureJSON("mcp", "setup", "-config", cfgPath, "-client", "cursor", "-preview", "-json")
	if prevDoc["ok"] != true || prevDoc["client"] != "cursor" {
		t.Fatalf("unexpected mcp setup -preview JSON: %+v", prevDoc)
	}
}
