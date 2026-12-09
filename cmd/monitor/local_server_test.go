package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/internal/pricing"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestNormalizeLocalListenAddr(t *testing.T) {
	cases := []struct {
		name        string
		input       string
		wantAddr    string
		wantClamped bool
	}{
		{name: "empty uses default", input: "", wantAddr: "127.0.0.1:29135", wantClamped: false},
		{name: "ipv4 loopback default", input: "127.0.0.1:29135", wantAddr: "127.0.0.1:29135", wantClamped: false},
		{name: "ipv4 loopback ephemeral", input: "127.0.0.1:0", wantAddr: "127.0.0.1:0", wantClamped: false},
		{name: "ipv6 loopback", input: "[::1]:29135", wantAddr: "[::1]:29135", wantClamped: false},
		{name: "localhost normalizes to 127.0.0.1", input: "localhost:29135", wantAddr: "127.0.0.1:29135", wantClamped: false},
		{name: "uppercase localhost ephemeral", input: "LOCALHOST:0", wantAddr: "127.0.0.1:0", wantClamped: false},
		{name: "ipv4-mapped ipv6 loopback", input: "[::ffff:127.0.0.1]:29135", wantAddr: "127.0.0.1:29135", wantClamped: false},
		{name: "wildcard ipv4 clamped", input: "0.0.0.0:29135", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "wildcard ipv6 clamped", input: "[::]:29135", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "empty host clamped", input: ":29135", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "lan ip clamped preserves port", input: "192.168.1.10:18080", wantAddr: "127.0.0.1:18080", wantClamped: true},
		{name: "external hostname clamped", input: "example.com:29135", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "bare non-loopback host clamped", input: "0.0.0.0", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "bare ipv6 loopback gets default port", input: "::1", wantAddr: "[::1]:29135", wantClamped: true},
		{name: "port overflow clamped", input: "127.0.0.1:99999", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "negative port clamped", input: "127.0.0.1:-1", wantAddr: "127.0.0.1:29135", wantClamped: true},
		{name: "non-numeric port clamped", input: "127.0.0.1:abc", wantAddr: "127.0.0.1:29135", wantClamped: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			gotAddr, gotClamped := normalizeLocalListenAddr(tc.input)
			if gotAddr != tc.wantAddr || gotClamped != tc.wantClamped {
				t.Fatalf("normalizeLocalListenAddr(%q) = (%q, %v), want (%q, %v)",
					tc.input, gotAddr, gotClamped, tc.wantAddr, tc.wantClamped)
			}
		})
	}
}

func TestListenLoopbackFallbackWhenPortOccupied(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))

	occupyLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("occupy port: %v", err)
	}
	defer occupyLn.Close()
	occupiedAddr := occupyLn.Addr().String()

	ln, boundAddr, err := listenLoopback(occupiedAddr, logger)
	if err != nil {
		t.Fatalf("listenLoopback fallback failed: %v", err)
	}
	defer ln.Close()

	if boundAddr == occupiedAddr {
		t.Fatalf("expected fallback to a different port, still got %q", boundAddr)
	}
	host, port, err := net.SplitHostPort(boundAddr)
	if err != nil {
		t.Fatalf("SplitHostPort(%q): %v", boundAddr, err)
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.IsLoopback() {
		t.Fatalf("bound host %q is not loopback", host)
	}
	if port == "0" || port == "" {
		t.Fatalf("expected assigned non-zero port, got %q", port)
	}

	// 非回环地址被钳制到 127.0.0.1 后，若同端口也被占用仍应平稳回落至随机回环端口。
	_, occPort, _ := net.SplitHostPort(occupiedAddr)
	ln2, boundAddr2, err := listenLoopback("0.0.0.0:"+occPort, logger)
	if err != nil {
		t.Fatalf("listenLoopback clamped+fallback failed: %v", err)
	}
	defer ln2.Close()
	host2, _, err := net.SplitHostPort(boundAddr2)
	if err != nil {
		t.Fatalf("SplitHostPort(%q): %v", boundAddr2, err)
	}
	if host2 != "127.0.0.1" {
		t.Fatalf("clamped host=%q want 127.0.0.1", host2)
	}
}

func TestLocalReadyFileAtomicWritePermissionsAndCleanup(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "nested-local")
	readyPath := filepath.Join(dir, "local-server.ready.json")
	nowStr := time.Now().UTC().Format(time.RFC3339)

	want := localServerReadyInfo{
		PID:        os.Getpid(),
		BaseURL:    "http://127.0.0.1:29135",
		ListenAddr: "127.0.0.1:29135",
		DBPath:     filepath.Join(dir, "agent-status-local.db"),
		MachineID:  "desk-local",
		Version:    "v-test",
		StartedAt:  nowStr,
	}
	if err := writeLocalReadyFileAtomic(readyPath, want); err != nil {
		t.Fatalf("writeLocalReadyFileAtomic: %v", err)
	}

	if runtime.GOOS != "windows" {
		dirInfo, err := os.Stat(dir)
		if err != nil {
			t.Fatalf("stat ready dir: %v", err)
		}
		if gotPerm := dirInfo.Mode().Perm(); gotPerm != 0o700 {
			t.Fatalf("ready dir perm=%#o want 0700", gotPerm)
		}
		fileInfo, err := os.Stat(readyPath)
		if err != nil {
			t.Fatalf("stat ready file: %v", err)
		}
		if gotPerm := fileInfo.Mode().Perm(); gotPerm != 0o600 {
			t.Fatalf("ready file perm=%#o want 0600", gotPerm)
		}
	}

	// 确认目录中未残留临时文件。
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("readdir: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != "local-server.ready.json" {
		t.Fatalf("unexpected files in ready dir: %+v", entries)
	}

	raw, err := os.ReadFile(readyPath)
	if err != nil {
		t.Fatalf("read ready file: %v", err)
	}
	var got localServerReadyInfo
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatalf("unmarshal ready file: %v", err)
	}
	if got != want {
		t.Fatalf("ready info mismatch:\ngot:  %+v\nwant: %+v", got, want)
	}

	// 其他 PID 试图清理时不得误删当前进程的就绪文件。
	removeLocalReadyFile(readyPath, os.Getpid()+99999)
	if _, err := os.Stat(readyPath); err != nil {
		t.Fatalf("ready file should not be removed by mismatched pid: %v", err)
	}

	// 匹配 PID 时应清理干净。
	removeLocalReadyFile(readyPath, os.Getpid())
	if _, err := os.Stat(readyPath); !os.IsNotExist(err) {
		t.Fatalf("expected ready file removed, stat err=%v", err)
	}
}

func TestEmbeddedLocalServerPricingFailureDegradesSilently(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))

	failPricingSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, "upstream unavailable", http.StatusServiceUnavailable)
	}))
	defer failPricingSrv.Close()

	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "local-monitor.json")
	readyPath := filepath.Join(dir, "ready.json")
	key := "0123456789abcdef0123456789abcdef0123456789abcdef"

	pCfg := pricing.CombinedConfig{
		EnableLiteLLM: true,
		LiteLLM: pricing.LiteLLMConfig{
			URL:        failPricingSrv.URL + "/litellm.json",
			HTTPClient: &http.Client{Timeout: 2 * time.Second},
		},
		EnableOpenRouter: true,
		OpenRouter: pricing.Config{
			BaseURL:    failPricingSrv.URL,
			HTTPClient: &http.Client{Timeout: 2 * time.Second},
		},
	}

	start := time.Now()
	embedded, err := startEmbeddedLocalServer(localServerOptions{
		PreferredAddr: "127.0.0.1:0",
		ConfigPath:    cfgPath,
		ReadyFile:     readyPath,
		Key:           key,
		MachineID:     "pricing-degrade-test",
		Logger:        logger,
		PricingConfig: &pCfg,
	})
	if err != nil {
		t.Fatalf("startEmbeddedLocalServer: %v", err)
	}
	if elapsed := time.Since(start); elapsed > 3*time.Second {
		t.Fatalf("expected non-blocking startup even when pricing fails, took %v", elapsed)
	}

	// 默认 DB 路径应自动落在配置文件同级目录的 agent-status-local.db。
	wantDB := filepath.Join(dir, defaultLocalDBFilename)
	if embedded.DBPath != wantDB {
		t.Fatalf("default DBPath=%q want %q", embedded.DBPath, wantDB)
	}

	// 校验 /healthz 正常。
	resp, err := http.Get(embedded.BaseURL + "/healthz")
	if err != nil {
		t.Fatalf("GET /healthz: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/healthz status=%d want 200", resp.StatusCode)
	}

	// 校验外部价格同步失败时，内置价表仍能正常对外返回。
	req, _ := http.NewRequest(http.MethodGet, embedded.BaseURL+"/api/v1/usage/pricing", nil)
	req.Header.Set("Authorization", "Bearer "+key)
	pResp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("GET /api/v1/usage/pricing: %v", err)
	}
	defer pResp.Body.Close()
	if pResp.StatusCode != http.StatusOK {
		t.Fatalf("/api/v1/usage/pricing status=%d want 200", pResp.StatusCode)
	}
	var pricingBody apitypes.ModelPricingResponse
	if err := json.NewDecoder(pResp.Body).Decode(&pricingBody); err != nil {
		t.Fatalf("decode pricing: %v", err)
	}
	if len(pricingBody.Models) == 0 {
		t.Fatal("expected bundled model prices available when external sync fails")
	}

	// 优雅关闭后 ready 文件必须被清理。
	shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := embedded.Shutdown(shutCtx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if _, err := os.Stat(readyPath); !os.IsNotExist(err) {
		t.Fatalf("expected ready file removed after shutdown, stat err=%v", err)
	}
}

func TestEmbeddedLocalServerShutdownClosesWebSockets(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	dir := t.TempDir()
	key := "fedcba9876543210fedcba9876543210fedcba9876543210"
	pCfg := pricing.CombinedConfig{} // 关闭外部同步以聚焦 WS 与关库路径

	embedded, err := startEmbeddedLocalServer(localServerOptions{
		PreferredAddr: "127.0.0.1:0",
		DBPath:        filepath.Join(dir, "ws.db"),
		ReadyFile:     filepath.Join(dir, "ws.ready.json"),
		Key:           key,
		MachineID:     "ws-close-test",
		Logger:        logger,
		PricingConfig: &pCfg,
	})
	if err != nil {
		t.Fatalf("startEmbeddedLocalServer: %v", err)
	}

	wsURL := "ws://" + embedded.ListenAddr + "/api/v1/ws"
	hdr := http.Header{"Authorization": []string{"Bearer " + key}}
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, hdr)
	if err != nil {
		t.Fatalf("dial local WS: %v", err)
	}
	defer conn.Close()

	shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := embedded.Shutdown(shutCtx); err != nil {
		t.Fatalf("Shutdown with active WS: %v", err)
	}

	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, _, err := conn.ReadMessage(); err == nil {
		t.Fatal("expected active WS connection closed after embedded server Shutdown")
	}
}

// TestEmbeddedLocalServerSingleProcessE2E 编译真实 agent-status-monitor 二进制，
// 端到端验证 -local-server 单进程运行：端口冲突自动回落、ready 文件原子 0600 写入与退出清理、
// /healthz 与鉴权 /api/v1/machines、监控端自上报入 SQLite、本地 MCP 网关与加密密钥跨重启持久化、
// 以及不带 -local-server 时缺少 server_url 仍严格报错的回归检查。
func TestEmbeddedLocalServerSingleProcessE2E(t *testing.T) {
	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	binPath := filepath.Join(t.TempDir(), "agent-status-monitor"+ext)
	buildMonitorBinary(t, binPath, "v-test-local")

	workDir := t.TempDir()
	emptyDir := filepath.Join(workDir, "empty")
	if err := os.MkdirAll(emptyDir, 0o755); err != nil {
		t.Fatalf("mkdir empty: %v", err)
	}
	dbPath := filepath.Join(workDir, "db", "agent-status-local.db")
	readyPath := filepath.Join(workDir, "ready", "local-server.ready.json")
	cfgPath := filepath.Join(workDir, "local-monitor.json")
	mcpDataDir := filepath.Join(workDir, "mcp")
	stableKey := "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718"
	machineID := "local-e2e-machine"
	mcpPort := allocateFreeLoopbackPort(t)

	cfgDoc := map[string]interface{}{
		"server_url":          "",
		"key":                 stableKey,
		"machine_id":          machineID,
		"machine_name":        "Local Desktop E2E",
		"platform":            runtime.GOOS,
		"report_interval_sec": 2,
		"command_poll_sec":    1,
		"codex_file_watch":    false,
		"codex_sessions_dir":  emptyDir,
		"claude_projects_dir": emptyDir,
		"pi_sessions_dir":     emptyDir,
		"markers_dir":         emptyDir,
		"usage_enabled":       false,
		"quota_enabled":       false,
		"mcp_enabled":         true,
		"mcp_listen_host":     "127.0.0.1",
		"mcp_port":            mcpPort,
		"mcp_data_dir":        mcpDataDir,
	}
	cfgRaw, _ := json.MarshalIndent(cfgDoc, "", "  ")
	if err := os.WriteFile(cfgPath, cfgRaw, 0o600); err != nil {
		t.Fatalf("write local-monitor.json: %v", err)
	}

	// 回归检查：未传 -local-server 时，缺少 server_url 必须失败退出。
	standaloneCmd := exec.Command(binPath, "-config", cfgPath, "-once")
	if out, err := standaloneCmd.CombinedOutput(); err == nil {
		t.Fatalf("expected standalone monitor without server_url to fail, got success: %s", string(out))
	}

	// 启动本地可控的价格失败服务，确保测试完全离线且快速验证失败静默降级。
	failPricingSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, "offline", http.StatusServiceUnavailable)
	}))
	defer failPricingSrv.Close()

	// 故意占用一个首选回环端口，验证真实进程在端口冲突时自动回落到 127.0.0.1:0。
	occupyLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("occupy preferred port: %v", err)
	}
	defer occupyLn.Close()
	occupiedAddr := occupyLn.Addr().String()

	// ---- 第 1 次启动：验证 ready 文件、自上报、MCP 网关与写入加密密钥/上游 ----
	proc1, out1 := startLocalServerProcess(t, binPath, []string{
		"-local-server",
		"-local-addr", occupiedAddr,
		"-local-db", dbPath,
		"-local-ready-file", readyPath,
		"-config", cfgPath,
	}, failPricingSrv.URL)

	ready1 := waitLocalReadyFile(t, readyPath, proc1.Process.Pid, 12*time.Second, out1)
	if runtime.GOOS != "windows" {
		if st, err := os.Stat(readyPath); err != nil || st.Mode().Perm() != 0o600 {
			t.Fatalf("ready file stat/perm invalid: err=%v mode=%v", err, st.Mode().Perm())
		}
	}
	if ready1.ListenAddr == occupiedAddr {
		t.Fatalf("expected fallback away from occupied addr %q", occupiedAddr)
	}
	if ready1.BaseURL != "http://"+ready1.ListenAddr {
		t.Fatalf("base_url=%q want http://%s", ready1.BaseURL, ready1.ListenAddr)
	}
	absDB, _ := filepath.Abs(dbPath)
	if ready1.DBPath != absDB {
		t.Fatalf("db_path=%q want %q", ready1.DBPath, absDB)
	}
	if ready1.MachineID != machineID || ready1.Version != "v-test-local" {
		t.Fatalf("unexpected ready metadata: %+v", ready1)
	}
	if _, err := time.Parse(time.RFC3339, ready1.StartedAt); err != nil {
		t.Fatalf("invalid started_at %q: %v", ready1.StartedAt, err)
	}

	// /healthz 无需鉴权即可返回 200 ok。
	healthResp, err := http.Get(ready1.BaseURL + "/healthz")
	if err != nil {
		t.Fatalf("GET /healthz: %v", err)
	}
	healthBody, _ := io.ReadAll(healthResp.Body)
	healthResp.Body.Close()
	if healthResp.StatusCode != http.StatusOK || strings.TrimSpace(string(healthBody)) != "ok" {
		t.Fatalf("/healthz got %d %q", healthResp.StatusCode, string(healthBody))
	}

	// 未携带密钥访问 /api/v1/machines 必须返回 401。
	unauthResp, err := http.Get(ready1.BaseURL + "/api/v1/machines")
	if err != nil {
		t.Fatalf("GET unauth /api/v1/machines: %v", err)
	}
	unauthResp.Body.Close()
	if unauthResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauthenticated /api/v1/machines status=%d want 401", unauthResp.StatusCode)
	}

	// 等待单进程内监控端完成首次心跳上报并入本地 SQLite，同时确认本地 MCP 网关已启动。
	machine := waitMachineOnlineWithMCP(t, ready1.BaseURL, stableKey, machineID, 12*time.Second)
	if machine.Version != "v-test-local" {
		t.Fatalf("machine version=%q want v-test-local", machine.Version)
	}
	if machine.MCPGateway == nil || machine.MCPGateway.State != apitypes.MCPGatewayStateRunning {
		t.Fatalf("expected MCP gateway running, got %+v", machine.MCPGateway)
	}
	wantEndpoint := fmt.Sprintf("http://127.0.0.1:%d/mcp", mcpPort)
	if machine.MCPGateway.EndpointURL != wantEndpoint {
		t.Fatalf("MCP endpoint=%q want %q", machine.MCPGateway.EndpointURL, wantEndpoint)
	}

	// 直接探测本地 MCP 网关 HTTP 端点：无令牌应返回 401（说明本地网关确实在线监听）。
	mcpProbeResp, err := http.Post(wantEndpoint, "application/json", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	if err != nil {
		t.Fatalf("probe local MCP endpoint %s: %v", wantEndpoint, err)
	}
	mcpProbeResp.Body.Close()
	if mcpProbeResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauthenticated local MCP endpoint status=%d want 401", mcpProbeResp.StatusCode)
	}

	// 写入加密 MCP 密钥与引用该密钥的上游模板，验证加解密及热同步闭环。
	doAuthedJSON(t, http.MethodPut, ready1.BaseURL+"/api/v1/mcp/secrets/LOCAL_API_SECRET", stableKey, apitypes.MCPSecretUpsertRequest{
		Scope:       "global",
		Description: "local e2e secret",
		Value:       "super-secret-value-123",
	}, nil)

	var upResp apitypes.MCPMutationResponse
	doAuthedJSON(t, http.MethodPost, ready1.BaseURL+"/api/v1/mcp/upstreams", stableKey, apitypes.MCPUpstreamTemplate{
		ID:        "demo-upstream",
		Title:     "Demo Local Upstream",
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       "http://127.0.0.1:19999/mcp",
		Headers:   map[string]string{"Authorization": "Bearer ${secret:LOCAL_API_SECRET}"},
		Enabled:   true,
	}, &upResp)
	if !upResp.OK || upResp.Version <= 0 {
		t.Fatalf("upsert MCP upstream unexpected response: %+v", upResp)
	}

	// 校验 /api/v1/mcp/sync 已用稳定密钥解密并返回上游与密钥明文。
	var syncEnv1 apitypes.MCPConfigSyncEnvelope
	doAuthedJSON(t, http.MethodGet, ready1.BaseURL+"/api/v1/mcp/sync?machine_id="+machineID, stableKey, nil, &syncEnv1)
	if got := syncEnv1.ResolvedSecrets["LOCAL_API_SECRET"]; got != "super-secret-value-123" {
		t.Fatalf("run1 decrypted secret=%q want super-secret-value-123", got)
	}
	if !hasUpstreamID(syncEnv1.Upstreams, "demo-upstream") {
		t.Fatalf("run1 missing demo-upstream in sync envelope: %+v", syncEnv1.Upstreams)
	}

	// 验证本地服务模式下远程 self_update 命令会被安全拒绝且不触发自替换重启。
	cmdID := enqueueSelfUpdate(t, ready1.BaseURL, stableKey, machineID, "v9.9.9")
	deadline := time.Now().Add(8 * time.Second)
	for {
		var listResp struct {
			Commands []apitypes.MachineCommand `json:"commands"`
		}
		doAuthedJSON(t, http.MethodGet, ready1.BaseURL+"/api/v1/commands?machine_id="+machineID, stableKey, nil, &listResp)
		var found *apitypes.MachineCommand
		for i := range listResp.Commands {
			if listResp.Commands[i].ID == cmdID {
				found = &listResp.Commands[i]
				break
			}
		}
		if found != nil && apitypes.CommandTerminal(found.Status) {
			if found.Status != apitypes.CommandStatusFailed || !strings.Contains(found.ErrorMessage, "disabled") {
				t.Fatalf("expected self_update rejected in local-server mode, got %+v", *found)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timeout waiting for self_update command %s rejection", cmdID)
		}
		time.Sleep(100 * time.Millisecond)
	}

	// 优雅停机并验证 ready 文件已被清理。
	stopLocalServerProcessGracefully(t, proc1, out1)
	if _, err := os.Stat(readyPath); !os.IsNotExist(err) {
		t.Fatalf("expected ready file removed after run1 graceful shutdown, stat err=%v", err)
	}

	// ---- 第 2 次启动：复用同一 local-monitor.json（相同稳定 key）与同一 SQLite DB，验证跨重启持久化 ----
	proc2, out2 := startLocalServerProcess(t, binPath, []string{
		"-local-server",
		"-local-addr", "127.0.0.1:0",
		"-local-db", dbPath,
		"-local-ready-file", readyPath,
		"-config", cfgPath,
	}, failPricingSrv.URL)

	ready2 := waitLocalReadyFile(t, readyPath, proc2.Process.Pid, 12*time.Second, out2)
	if ready2.PID != proc2.Process.Pid {
		t.Fatalf("run2 ready pid=%d want %d", ready2.PID, proc2.Process.Pid)
	}

	var syncEnv2 apitypes.MCPConfigSyncEnvelope
	doAuthedJSON(t, http.MethodGet, ready2.BaseURL+"/api/v1/mcp/sync?machine_id="+machineID, stableKey, nil, &syncEnv2)
	if got := syncEnv2.ResolvedSecrets["LOCAL_API_SECRET"]; got != "super-secret-value-123" {
		t.Fatalf("run2 decrypted secret across restart=%q want super-secret-value-123", got)
	}
	if !hasUpstreamID(syncEnv2.Upstreams, "demo-upstream") {
		t.Fatalf("run2 missing persisted demo-upstream across restart: %+v", syncEnv2.Upstreams)
	}

	machine2 := waitMachineOnlineWithMCP(t, ready2.BaseURL, stableKey, machineID, 12*time.Second)
	if machine2.MCPGateway == nil || machine2.MCPGateway.State != apitypes.MCPGatewayStateRunning {
		t.Fatalf("run2 expected MCP gateway running after restart, got %+v", machine2.MCPGateway)
	}

	stopLocalServerProcessGracefully(t, proc2, out2)
	if _, err := os.Stat(readyPath); !os.IsNotExist(err) {
		t.Fatalf("expected ready file removed after run2 graceful shutdown, stat err=%v", err)
	}
}

func allocateFreeLoopbackPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("allocate free port: %v", err)
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port
}

func startLocalServerProcess(t *testing.T, binPath string, args []string, pricingURL string) (*exec.Cmd, *bytes.Buffer) {
	t.Helper()
	// 隔离用户主目录与各桌面数据目录，避免单测进程扫描宿主机真实会话文件造成波动或耗时。
	isolatedHome := t.TempDir()
	cmd := exec.Command(binPath, args...)
	cmd.Env = filteredEnv(map[string]string{
		"HOME":                isolatedHome,
		"USERPROFILE":         isolatedHome,
		"XDG_CONFIG_HOME":     filepath.Join(isolatedHome, ".config"),
		"XDG_DATA_HOME":       filepath.Join(isolatedHome, ".local", "share"),
		"APPDATA":             filepath.Join(isolatedHome, "AppData", "Roaming"),
		"LOCALAPPDATA":        filepath.Join(isolatedHome, "AppData", "Local"),
		"ORCA_USER_DATA_PATH": filepath.Join(isolatedHome, "orca"),
		"GEMINI_CLI_HOME":     filepath.Join(isolatedHome, ".gemini"),
		"LITELLM_PRICING_URL": pricingURL + "/litellm.json",
		"OPENROUTER_API_URL":  pricingURL,
	})
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	if err := cmd.Start(); err != nil {
		t.Fatalf("start local-server process: %v", err)
	}
	t.Cleanup(func() {
		if cmd.Process != nil && cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_, _ = cmd.Process.Wait()
		}
	})
	return cmd, &out
}

func stopLocalServerProcessGracefully(t *testing.T, cmd *exec.Cmd, out *bytes.Buffer) {
	t.Helper()
	if runtime.GOOS == "windows" {
		_ = cmd.Process.Signal(os.Interrupt)
	} else {
		if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
			t.Fatalf("send SIGTERM: %v", err)
		}
	}
	done := make(chan error, 1)
	go func() {
		done <- cmd.Wait()
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("expected graceful exit 0, got err=%v\nlogs:\n%s", err, out.String())
		}
	case <-time.After(10 * time.Second):
		_ = cmd.Process.Kill()
		t.Fatalf("timeout waiting for graceful shutdown\nlogs:\n%s", out.String())
	}
}

func waitLocalReadyFile(t *testing.T, path string, wantPID int, timeout time.Duration, out *bytes.Buffer) localServerReadyInfo {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		raw, err := os.ReadFile(path)
		if err == nil && len(raw) > 0 {
			var info localServerReadyInfo
			if json.Unmarshal(raw, &info) == nil && info.PID == wantPID && strings.TrimSpace(info.BaseURL) != "" {
				return info
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("timeout waiting for ready file %s (pid=%d)\nlogs:\n%s", path, wantPID, out.String())
	return localServerReadyInfo{}
}

func waitMachineOnlineWithMCP(t *testing.T, baseURL, key, machineID string, timeout time.Duration) apitypes.Machine {
	t.Helper()
	deadline := time.Now().Add(timeout)
	var last []apitypes.Machine
	for time.Now().Before(deadline) {
		var resp struct {
			Machines []apitypes.Machine `json:"machines"`
		}
		req, _ := http.NewRequest(http.MethodGet, baseURL+"/api/v1/machines", nil)
		req.Header.Set("Authorization", "Bearer "+key)
		res, err := http.DefaultClient.Do(req)
		if err == nil {
			if res.StatusCode == http.StatusOK && json.NewDecoder(res.Body).Decode(&resp) == nil {
				last = resp.Machines
				for _, m := range resp.Machines {
					// 同时等待首次心跳（写入 Version）与本地 MCP 网关运行态上报双双入库，避免 MCP 先上报导致的竞态。
					if m.MachineID == machineID && m.Online && strings.TrimSpace(m.Version) != "" &&
						m.MCPGateway != nil && m.MCPGateway.State == apitypes.MCPGatewayStateRunning {
						res.Body.Close()
						return m
					}
				}
			}
			res.Body.Close()
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("timeout waiting for machine %s online with running MCP gateway; last=%+v", machineID, last)
	return apitypes.Machine{}
}

func doAuthedJSON(t *testing.T, method, targetURL, key string, body interface{}, out interface{}) {
	t.Helper()
	var bodyReader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal %s %s: %v", method, targetURL, err)
		}
		bodyReader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, targetURL, bodyReader)
	if err != nil {
		t.Fatalf("new request %s %s: %v", method, targetURL, err)
	}
	req.Header.Set("Authorization", "Bearer "+key)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do %s %s: %v", method, targetURL, err)
	}
	defer res.Body.Close()
	rawResp, _ := io.ReadAll(res.Body)
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		t.Fatalf("%s %s status=%d body=%s", method, targetURL, res.StatusCode, string(rawResp))
	}
	if out != nil {
		if err := json.Unmarshal(rawResp, out); err != nil {
			t.Fatalf("decode %s %s: %v (body=%s)", method, targetURL, err, string(rawResp))
		}
	}
}

func hasUpstreamID(items []apitypes.MCPUpstreamTemplate, id string) bool {
	for _, item := range items {
		if item.ID == id {
			return true
		}
	}
	return false
}
