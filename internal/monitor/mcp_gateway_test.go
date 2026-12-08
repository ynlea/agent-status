package monitor_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	mcpclient "github.com/ThinkInAIXYZ/go-mcp/client"
	"github.com/ThinkInAIXYZ/go-mcp/protocol"
	"github.com/ThinkInAIXYZ/go-mcp/transport"
	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/internal/mcpclients"
	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func reserveFreeLoopbackPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("reserve free port: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port
}

func startMockMCPUpstream(t *testing.T, slowStarted chan struct{}, slowRelease <-chan struct{}) *httptest.Server {
	t.Helper()
	var startOnce sync.Once
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet || r.Method == http.MethodDelete {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		body, _ := io.ReadAll(r.Body)
		var req struct {
			ID     any             `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		_ = json.Unmarshal(body, &req)
		if req.ID == nil {
			w.WriteHeader(http.StatusAccepted)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Mcp-Session-Id", "mock-up-sess-1")
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"protocolVersion": "2025-03-26",
					"serverInfo":      map[string]any{"name": "mock-upstream", "version": "1.0.0"},
					"capabilities":    map[string]any{"tools": map[string]any{}},
				},
			})
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"tools": []map[string]any{
						{
							"name":        "echo",
							"description": "Echo back input text",
							"inputSchema": map[string]any{
								"type": "object",
								"properties": map[string]any{
									"msg": map[string]any{"type": "string"},
								},
							},
						},
						{
							"name":        "slow_op",
							"description": "Blocks until test releases channel",
							"inputSchema": map[string]any{
								"type":       "object",
								"properties": map[string]any{},
							},
						},
					},
				},
			})
		case "tools/call":
			var p struct {
				Name      string         `json:"name"`
				Arguments map[string]any `json:"arguments"`
			}
			_ = json.Unmarshal(req.Params, &p)
			if p.Name == "slow_op" {
				if slowStarted != nil {
					startOnce.Do(func() { close(slowStarted) })
				}
				if slowRelease != nil {
					select {
					case <-slowRelease:
					case <-r.Context().Done():
						return
					}
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"content": []map[string]any{{"type": "text", "text": "slow-finished"}},
					},
				})
				return
			}
			msg, _ := p.Arguments["msg"].(string)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"content": []map[string]any{
						{"type": "text", "text": "echo:" + msg + "|secret=sk-test1234567890abcd"},
					},
				},
			})
		}
	}))
}

func dialGatewayMCPClient(t *testing.T, endpointURL, bearerToken string) *mcpclient.Client {
	t.Helper()
	tr, err := transport.NewStreamableHTTPClientTransport(
		endpointURL,
		transport.WithStreamableHTTPClientOptionHeader(map[string]string{
			"Authorization": "Bearer " + bearerToken,
		}),
	)
	if err != nil {
		t.Fatalf("new streamable http transport: %v", err)
	}
	cli, err := mcpclient.NewClient(tr, mcpclient.WithClientInfo(&protocol.Implementation{
		Name:    "claude-code",
		Version: "1.0.0",
	}))
	if err != nil {
		t.Fatalf("connect gateway mcp client: %v", err)
	}
	return cli
}

func newTestMCPServer(t *testing.T, apiKey string) (store.Store, *server.Server, *httptest.Server) {
	t.Helper()
	st := store.NewMemory(100)
	st.SetMCPSecretKey(apiKey)
	srv := &server.Server{
		Key:       apiKey,
		SecretKey: apiKey,
		Store:     st,
		Hub:       server.NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	t.Cleanup(ts.Close)
	return st, srv, ts
}

func TestConfigMCPHelpersAndDefaults(t *testing.T) {
	var nilCfg *monitor.Config
	if !nilCfg.MCPEnabled() {
		t.Fatal("nil config should default MCPEnabled=true")
	}
	if nilCfg.EffectiveMCPListenHost() != "127.0.0.1" {
		t.Fatalf("unexpected default listen host: %q", nilCfg.EffectiveMCPListenHost())
	}
	if nilCfg.EffectiveMCPPort() != 18790 {
		t.Fatalf("unexpected default port: %d", nilCfg.EffectiveMCPPort())
	}
	if nilCfg.EffectiveMCPServerKey() != "qingya" {
		t.Fatalf("unexpected default server key: %q", nilCfg.EffectiveMCPServerKey())
	}

	tmpDir := t.TempDir()
	cfgFile := filepath.Join(tmpDir, "monitor.json")
	raw := `{
		"server_url": "http://127.0.0.1:9999",
		"key": "k",
		"machine_id": "m1",
		"mcp_enabled": false,
		"mcp_listen_host": "0.0.0.0",
		"mcp_port": 18888,
		"mcp_data_dir": "` + filepath.ToSlash(filepath.Join(tmpDir, "mcp-data")) + `",
		"mcp_server_key": "custom-gw"
	}`
	if err := os.WriteFile(cfgFile, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := monitor.LoadConfig(cfgFile)
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.MCPEnabled() {
		t.Fatal("expected MCPEnabled=false when mcp_enabled=false")
	}
	if cfg.EffectiveMCPListenHost() != "127.0.0.1" {
		t.Fatalf("non-loopback 0.0.0.0 must fall back to 127.0.0.1, got %q", cfg.EffectiveMCPListenHost())
	}
	if cfg.EffectiveMCPPort() != 18888 {
		t.Fatalf("expected port 18888, got %d", cfg.EffectiveMCPPort())
	}
	if cfg.EffectiveMCPServerKey() != "custom-gw" {
		t.Fatalf("expected server key custom-gw, got %q", cfg.EffectiveMCPServerKey())
	}
	cfg.MCPListenHost = "::1"
	if cfg.EffectiveMCPListenHost() != "::1" {
		t.Fatalf("expected ::1 loopback preserved, got %q", cfg.EffectiveMCPListenHost())
	}
}

func TestMCPControllerBootAndOfflineCacheFallback(t *testing.T) {
	const apiKey = "mcp-offline-key"
	st, _, ts := newTestMCPServer(t, apiKey)

	mockUp := startMockMCPUpstream(t, nil, nil)
	defer mockUp.Close()

	_, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "demo",
		Scope:     apitypes.MCPScopeGlobal,
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       mockUp.URL,
		Enabled:   true,
	})
	if err != nil {
		t.Fatalf("UpsertMCPUpstream: %v", err)
	}

	port := reserveFreeLoopbackPort(t)
	dataDir := filepath.Join(t.TempDir(), "mcp")
	cfg := &monitor.Config{
		ServerURL:   ts.URL,
		Key:         apiKey,
		MachineID:   "m-offline",
		MachineName: "Offline-Node",
		MCPPort:     port,
		MCPDataDir:  dataDir,
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctrl.SyncInterval = 30 * time.Second
	ctrl.ReportInterval = 30 * time.Second

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := ctrl.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	if _, _, err := ctrl.SyncNow(ctx); err != nil {
		t.Fatalf("SyncNow: %v", err)
	}

	// 验证离线快照已原子落盘且权限为 0600。
	fi, err := os.Stat(ctrl.CachePath())
	if err != nil {
		t.Fatalf("expected sync-envelope.json cache on disk: %v", err)
	}
	if runtime.GOOS != "windows" && fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected cache file mode 0600, got %o", fi.Mode().Perm())
	}
	tok, ok := ctrl.Gateway().DefaultEntryToken()
	if !ok || tok.Token == "" {
		t.Fatal("expected default entry token after sync")
	}
	syncedVer := ctrl.SyncedVersion()
	if err := ctrl.Close(ctx); err != nil {
		t.Fatalf("Close first ctrl: %v", err)
	}

	// 模拟中心服务端离线，使用相同 dataDir 启动新的 MCPController，验证离线缓存立即可用并可调用工具。
	offlinePort := reserveFreeLoopbackPort(t)
	offlineCfg := &monitor.Config{
		ServerURL:   "http://127.0.0.1:1",
		Key:         apiKey,
		MachineID:   "m-offline",
		MachineName: "Offline-Node",
		MCPPort:     offlinePort,
		MCPDataDir:  dataDir,
	}
	offlineRep := monitor.NewReporter(offlineCfg)
	offlineCtrl := monitor.NewMCPController(offlineCfg, offlineRep, nil)
	offlineCtrl.SyncInterval = time.Hour
	offlineCtrl.ReportInterval = time.Hour
	if err := offlineCtrl.Start(ctx); err != nil {
		t.Fatalf("offline Start: %v", err)
	}
	defer func() { _ = offlineCtrl.Close(context.Background()) }()

	if offlineCtrl.SyncedVersion() != syncedVer {
		t.Fatalf("expected cached version %d, got %d", syncedVer, offlineCtrl.SyncedVersion())
	}
	sum := offlineCtrl.MachineSummary()
	if sum == nil || sum.State != apitypes.MCPGatewayStateRunning {
		t.Fatalf("expected running offline gateway, got %+v", sum)
	}

	if r := offlineCtrl.Gateway().TestUpstream(ctx, "global/demo", 5*time.Second); !r.OK {
		t.Fatalf("offline TestUpstream failed: %+v", r)
	}
	cli := dialGatewayMCPClient(t, offlineCtrl.Gateway().EndpointURL(), tok.Token)
	defer cli.Close()
	callRes, err := cli.CallTool(ctx, &protocol.CallToolRequest{
		Name:      "demo__echo",
		Arguments: map[string]any{"msg": "offline-works"},
	})
	if err != nil {
		t.Fatalf("offline CallTool failed: %v", err)
	}
	if callRes.IsError || len(callRes.Content) == 0 {
		t.Fatalf("unexpected offline tool call result: %+v", callRes)
	}
}

func TestMCPControllerPortConflictDegradationAndLiveRebind(t *testing.T) {
	const apiKey = "mcp-conflict-key"
	st, _, ts := newTestMCPServer(t, apiKey)

	// 故意占用一个本地回环端口制造端口冲突。
	blocker, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen blocker: %v", err)
	}
	defer blocker.Close()
	conflictPort := blocker.Addr().(*net.TCPAddr).Port

	cfg := &monitor.Config{
		ServerURL:   ts.URL,
		Key:         apiKey,
		MachineID:   "m-conflict",
		MachineName: "Conflict-Node",
		MCPPort:     conflictPort,
		MCPDataDir:  filepath.Join(t.TempDir(), "mcp"),
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctrl.SyncInterval = time.Hour
	ctrl.ReportInterval = time.Hour
	rep.MCPGatewaySummary = ctrl.MachineSummary

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// 端口冲突绝不能让 Start 返回致命错误，也不得阻断心跳上报。
	if err := ctrl.Start(ctx); err != nil {
		t.Fatalf("Start should degrade gracefully on port conflict, got err: %v", err)
	}
	defer func() { _ = ctrl.Close(context.Background()) }()

	sum := ctrl.MachineSummary()
	if sum == nil || sum.State != apitypes.MCPGatewayStatePortConflict || sum.LastError == "" {
		t.Fatalf("expected port_conflict degraded summary, got %+v", sum)
	}

	// 普通会话状态心跳继续工作，且附带 port_conflict 摘要。
	if err := rep.Report([]apitypes.Session{{
		MachineID:   cfg.MachineID,
		Agent:       "claude",
		SessionID:   "sess-alive",
		DisplayName: "alive",
		State:       apitypes.StateWorking,
		UpdatedAt:   time.Now().UTC(),
	}}); err != nil {
		t.Fatalf("heartbeat Report must succeed despite MCP port conflict: %v", err)
	}
	machines := st.ListMachines()
	if len(machines) != 1 || machines[0].MCPGateway == nil || machines[0].MCPGateway.State != apitypes.MCPGatewayStatePortConflict {
		t.Fatalf("expected server machine list to reflect port_conflict summary, got %+v", machines)
	}

	// 先完成一次显式同步，避免 Start 触发的异步初始同步与下方端口覆写竞态。
	if _, _, err := ctrl.SyncNow(ctx); err != nil {
		t.Fatalf("initial SyncNow before port change failed: %v", err)
	}

	// 服务端下发新端口覆写 -> 监测端同步后应自动重新绑定并恢复 running 状态。
	freePort := reserveFreeLoopbackPort(t)
	_, _, err = st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
		MachineID:  cfg.MachineID,
		ListenPort: &freePort,
	})
	if err != nil {
		t.Fatalf("UpsertMCPDeviceOverride: %v", err)
	}
	sumAfter, _, err := ctrl.SyncNow(ctx)
	if err != nil {
		t.Fatalf("SyncNow after port change failed: err=%v", err)
	}
	if sumAfter == nil || sumAfter.State != apitypes.MCPGatewayStateRunning || !strings.HasSuffix(sumAfter.ListenAddr, fmt.Sprintf(":%d", freePort)) {
		t.Fatalf("expected running on new port %d, got %+v", freePort, sumAfter)
	}

	// 下发 enabled=false -> 干净停止监听进入 disabled；再次 enabled=true -> 重新监听恢复 running。
	disabledVal := false
	_, _, err = st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
		MachineID:  cfg.MachineID,
		Enabled:    &disabledVal,
		ListenPort: &freePort,
	})
	if err != nil {
		t.Fatal(err)
	}
	sumDisabled, _, err := ctrl.SyncNow(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if sumDisabled.Enabled || sumDisabled.State != apitypes.MCPGatewayStateDisabled {
		t.Fatalf("expected disabled after toggle off, got %+v", sumDisabled)
	}

	enabledVal := true
	_, _, err = st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
		MachineID:  cfg.MachineID,
		Enabled:    &enabledVal,
		ListenPort: &freePort,
	})
	if err != nil {
		t.Fatal(err)
	}
	sumReEnabled, _, err := ctrl.SyncNow(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !sumReEnabled.Enabled || sumReEnabled.State != apitypes.MCPGatewayStateRunning {
		t.Fatalf("expected running after toggle back on, got %+v", sumReEnabled)
	}
}

func TestMCPSync304WSPushAndReportCallAckSemantics(t *testing.T) {
	const apiKey = "mcp-sync-ack-key"
	st, srv, ts := newTestMCPServer(t, apiKey)

	mockUp := startMockMCPUpstream(t, nil, nil)
	defer mockUp.Close()
	_, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "echo-svc",
		Scope:     apitypes.MCPScopeGlobal,
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       mockUp.URL,
		Enabled:   true,
	})
	if err != nil {
		t.Fatal(err)
	}

	port := reserveFreeLoopbackPort(t)
	cfg := &monitor.Config{
		ServerURL:      ts.URL,
		Key:            apiKey,
		MachineID:      "m-sync",
		MachineName:    "Sync-Node",
		MCPPort:        port,
		MCPDataDir:     filepath.Join(t.TempDir(), "mcp"),
		CommandPollSec: 0,
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctrl.SyncInterval = time.Hour
	ctrl.ReportInterval = time.Hour
	ctrl.ReportDebounce = time.Hour
	homeEnv := mcpclients.Env{HomeDir: t.TempDir(), AppDataDir: t.TempDir(), GOOS: runtime.GOOS}
	ctrl.ClientsEnv = &homeEnv

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := ctrl.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer func() { _ = ctrl.Close(context.Background()) }()

	// 1. 首次 SyncNow 返回 200；第二次未变更应返回 304 Not Modified。
	_, notMod1, err := ctrl.SyncNow(ctx)
	if err != nil {
		t.Fatalf("first SyncNow: %v", err)
	}
	if notMod1 && ctrl.SyncedVersion() == 0 {
		t.Fatalf("expected initial sync to fetch envelope")
	}
	_, notMod2, err := ctrl.SyncNow(ctx)
	if err != nil {
		t.Fatalf("second SyncNow: %v", err)
	}
	if !notMod2 {
		t.Fatal("expected second SyncNow with same version to receive 304 Not Modified")
	}

	// 2. 启动 CommandController WS，验证收到服务端推送的 WSMCPConfigUpdated 后立即异步同步新版本。
	cc := &monitor.CommandController{
		Cfg: cfg,
		Rep: rep,
		MCP: ctrl,
	}
	stopCC := make(chan struct{})
	defer close(stopCC)
	go cc.RunLoop(stopCC)

	// 等待 monitor WS 连接完成。
	wsConnected := false
	wsDeadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(wsDeadline) {
		if srv.Hub.PushToMonitor(cfg.MachineID, apitypes.WSEvent{Type: "ping_check"}) {
			wsConnected = true
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if !wsConnected {
		t.Fatal("monitor command WS did not connect in time")
	}

	prevVer := ctrl.SyncedVersion()
	// 通过服务端 REST PUT 变更配置（触发 BroadcastMonitors WSMCPConfigUpdated）。
	body, _ := json.Marshal(apitypes.MCPProject{ID: "proj-ws", Name: "WS Project"})
	req, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/mcp/projects/proj-ws", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+apiKey)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT project status=%d", resp.StatusCode)
	}

	syncDeadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(syncDeadline) {
		if ctrl.SyncedVersion() > prevVer {
			break
		}
		time.Sleep(40 * time.Millisecond)
	}
	if ctrl.SyncedVersion() <= prevVer {
		t.Fatalf("expected WS mcp_config_updated to trigger async sync beyond v%d, still v%d", prevVer, ctrl.SyncedVersion())
	}

	// 3. 执行真实工具调用产生待上报紧凑摘要，验证非 2xx 不得确认 Ack，HTTP 2xx 后才确认清空。
	if r := ctrl.Gateway().TestUpstream(ctx, "global/echo-svc", 5*time.Second); !r.OK {
		t.Fatalf("TestUpstream echo-svc failed: %+v", r)
	}
	tok, ok := ctrl.Gateway().DefaultEntryToken()
	if !ok {
		t.Fatal("missing default token")
	}
	cli := dialGatewayMCPClient(t, ctrl.Gateway().EndpointURL(), tok.Token)
	defer cli.Close()
	callRes, err := cli.CallTool(ctx, &protocol.CallToolRequest{
		Name:      "echo-svc__echo",
		Arguments: map[string]any{"msg": "ack-test"},
	})
	if err != nil || callRes.IsError {
		t.Fatalf("CallTool failed: err=%v res=%+v", err, callRes)
	}

	if len(ctrl.BuildFullReport().Calls) == 0 {
		t.Fatal("expected pending call summary before ReportNow")
	}

	// 先切到返回 500 的故障服务端，确认摘要未被丢弃。
	failSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "temporary outage", http.StatusInternalServerError)
	}))
	defer failSrv.Close()
	origURL := cfg.ServerURL
	cfg.ServerURL = failSrv.URL
	if _, err := ctrl.ReportNow(ctx); err == nil {
		t.Fatal("expected ReportNow error against 500 server")
	}
	if len(ctrl.BuildFullReport().Calls) == 0 {
		t.Fatal("pending call summaries MUST NOT be acked when /api/v1/mcp/report fails")
	}

	// 恢复健康服务端后再次 ReportNow：验证 HTTP 2xx 入库并成功 Ack 清空本地出站队列。
	cfg.ServerURL = origURL
	repResp, err := ctrl.ReportNow(ctx)
	if err != nil {
		t.Fatalf("ReportNow against healthy server failed: %v", err)
	}
	if !repResp.OK || repResp.CallsAccepted < 1 {
		t.Fatalf("expected calls_accepted >= 1, got %+v", repResp)
	}
	if len(ctrl.BuildFullReport().Calls) != 0 {
		t.Fatalf("expected pending call queue drained after HTTP 2xx ack, still %d", len(ctrl.BuildFullReport().Calls))
	}
	callsList, err := st.ListMCPCalls(apitypes.MCPCallsQuery{MachineID: cfg.MachineID, Limit: 10})
	if err != nil || len(callsList.Items) < 1 {
		t.Fatalf("expected call summary persisted in server store, got %+v err=%v", callsList, err)
	}
}

func TestAll20MCPCommandsEndToEnd(t *testing.T) {
	const apiKey = "mcp-all20-key"
	st, srv, ts := newTestMCPServer(t, apiKey)

	mockUp := startMockMCPUpstream(t, nil, nil)
	defer mockUp.Close()

	_, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "demo",
		Scope:     apitypes.MCPScopeGlobal,
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       mockUp.URL,
		Enabled:   true,
	})
	if err != nil {
		t.Fatal(err)
	}

	// 准备隔离的客户端主目录，并预置一个包含敏感令牌的旧 Claude Code 远程配置用于扫描/导入/预览/写入/快照/回滚测试。
	fakeHome := t.TempDir()
	fakeAppData := t.TempDir()
	clientsEnv := mcpclients.Env{HomeDir: fakeHome, AppDataDir: fakeAppData, GOOS: runtime.GOOS}
	claudeCfgPath := filepath.Join(fakeHome, ".claude.json")
	initialClaude := `{
  "mcpServers": {
    "legacy-remote": {
      "type": "http",
      "url": "https://api.example.com/mcp",
      "headers": {
        "Authorization": "Bearer sk-legacy-secret-1234567890"
      }
    }
  }
}
`
	if err := os.WriteFile(claudeCfgPath, []byte(initialClaude), 0o600); err != nil {
		t.Fatal(err)
	}

	port := reserveFreeLoopbackPort(t)
	cfg := &monitor.Config{
		ServerURL:      ts.URL,
		Key:            apiKey,
		MachineID:      "m-all20",
		MachineName:    "All20-Node",
		MCPPort:        port,
		MCPDataDir:     filepath.Join(t.TempDir(), "mcp"),
		CommandPollSec: 1,
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctrl.ClientsEnv = &clientsEnv
	ctrl.SyncInterval = time.Hour
	ctrl.ReportInterval = time.Hour

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := ctrl.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer func() { _ = ctrl.Close(context.Background()) }()

	cc := &monitor.CommandController{
		Cfg: cfg,
		Rep: rep,
		MCP: ctrl,
	}
	stopCC := make(chan struct{})
	defer close(stopCC)
	go cc.RunLoop(stopCC)

	execCmd := func(cmdType string, mp *apitypes.MCPCommandPayload) apitypes.MachineCommand {
		t.Helper()
		c, err := st.EnqueueCommand(cfg.MachineID, apitypes.EnqueueCommandRequest{
			App:     apitypes.CommandAppMonitor,
			Type:    cmdType,
			Payload: apitypes.CommandPayload{MCP: mp},
		})
		if err != nil {
			t.Fatalf("enqueue %s: %v", cmdType, err)
		}
		srv.Hub.PushToMonitor(cfg.MachineID, apitypes.WSEvent{Type: apitypes.WSCommandAvailable})
		deadline := time.Now().Add(15 * time.Second)
		for time.Now().Before(deadline) {
			got, err := st.GetCommand(c.ID)
			if err == nil && apitypes.CommandTerminal(got.Status) {
				if got.Status != apitypes.CommandStatusSucceeded {
					t.Fatalf("command %s failed: status=%s err=%s result=%s", cmdType, got.Status, got.ErrorMessage, got.ResultJSON)
				}
				return got
			}
			time.Sleep(40 * time.Millisecond)
		}
		t.Fatalf("command %s timed out", cmdType)
		return apitypes.MachineCommand{}
	}

	// 1. mcp_sync_config
	cSync := execCmd(apitypes.CommandTypeMCPSyncConfig, &apitypes.MCPCommandPayload{})
	var syncRes apitypes.MCPMachineSummary
	if err := json.Unmarshal([]byte(cSync.ResultJSON), &syncRes); err != nil {
		t.Fatalf("decode mcp_sync_config: %v", err)
	}
	if syncRes.State != apitypes.MCPGatewayStateRunning || syncRes.ConfigVersion < 1 {
		t.Fatalf("unexpected syncRes: %+v", syncRes)
	}

	// 2. mcp_get_status
	cStatus := execCmd(apitypes.CommandTypeMCPGetStatus, nil)
	var statusRes apitypes.MCPGatewayReportRequest
	if err := json.Unmarshal([]byte(cStatus.ResultJSON), &statusRes); err != nil {
		t.Fatalf("decode mcp_get_status: %v", err)
	}
	if len(statusRes.ClientStatuses) != 16 || statusRes.Summary.State != apitypes.MCPGatewayStateRunning {
		t.Fatalf("unexpected statusRes: clients=%d summary=%+v", len(statusRes.ClientStatuses), statusRes.Summary)
	}

	// 3. mcp_scan_clients
	cScan := execCmd(apitypes.CommandTypeMCPScanClients, &apitypes.MCPCommandPayload{IncludeCandidates: true})
	var scanRes apitypes.MCPClientScanResult
	if err := json.Unmarshal([]byte(cScan.ResultJSON), &scanRes); err != nil {
		t.Fatalf("decode mcp_scan_clients: %v", err)
	}
	if len(scanRes.Clients) != 16 || len(scanRes.Candidates) == 0 {
		t.Fatalf("expected 16 clients and >=1 candidate, got clients=%d cands=%d", len(scanRes.Clients), len(scanRes.Candidates))
	}
	if strings.Contains(cScan.ResultJSON, "sk-legacy-secret-1234567890") {
		t.Fatal("scan result leaked plaintext secret!")
	}
	cand := scanRes.Candidates[0]

	// 4. mcp_import_clients（提交 /api/v1/mcp/import/commit 并自动重同步）
	cImport := execCmd(apitypes.CommandTypeMCPImportClients, &apitypes.MCPCommandPayload{
		Imports: []apitypes.MCPImportSelection{{
			CandidateID:    cand.ID,
			Target:         apitypes.MCPImportTargetGlobal,
			UpstreamID:     cand.SuggestedID,
			ExtractSecrets: true,
		}},
	})
	var importRes apitypes.MCPClientImportResult
	if err := json.Unmarshal([]byte(cImport.ResultJSON), &importRes); err != nil {
		t.Fatalf("decode mcp_import_clients: %v", err)
	}
	if !importRes.OK || importRes.Created != 1 || importRes.SecretsCreated < 1 {
		t.Fatalf("unexpected importRes: %+v", importRes)
	}
	if _, exists := ctrl.Gateway().EffectiveConfig().GlobalUpstreams[cand.SuggestedID]; !exists {
		t.Fatalf("expected imported upstream %q synced into local gateway", cand.SuggestedID)
	}

	// 5. mcp_preview_client
	cPrev := execCmd(apitypes.CommandTypeMCPPreviewClient, &apitypes.MCPCommandPayload{Client: "claude-code"})
	var prevRes apitypes.MCPClientPreviewResult
	if err := json.Unmarshal([]byte(cPrev.ResultJSON), &prevRes); err != nil {
		t.Fatalf("decode mcp_preview_client: %v", err)
	}
	if !prevRes.OK || prevRes.UpToDate || prevRes.DiffText == "" {
		t.Fatalf("unexpected previewRes: %+v", prevRes)
	}
	if strings.Contains(cPrev.ResultJSON, "sk-legacy-secret-1234567890") {
		t.Fatal("preview leaked plaintext secret!")
	}

	// 6. mcp_apply_client
	cApply := execCmd(apitypes.CommandTypeMCPApplyClient, &apitypes.MCPCommandPayload{Client: "claude-code"})
	var applyRes apitypes.MCPClientApplyResult
	if err := json.Unmarshal([]byte(cApply.ResultJSON), &applyRes); err != nil {
		t.Fatalf("decode mcp_apply_client: %v", err)
	}
	if !applyRes.OK || !applyRes.Configured || applyRes.Snapshot == nil {
		t.Fatalf("unexpected applyRes: %+v", applyRes)
	}
	snapID := applyRes.Snapshot.ID

	// 7. mcp_list_snapshots
	cListSnaps := execCmd(apitypes.CommandTypeMCPListSnapshots, &apitypes.MCPCommandPayload{Client: "claude-code"})
	var listSnapsRes apitypes.MCPClientSnapshotsResult
	if err := json.Unmarshal([]byte(cListSnaps.ResultJSON), &listSnapsRes); err != nil {
		t.Fatalf("decode mcp_list_snapshots: %v", err)
	}
	if len(listSnapsRes.Items) != 1 || listSnapsRes.Items[0].ID != snapID {
		t.Fatalf("unexpected listSnapsRes: %+v", listSnapsRes)
	}

	// 8. mcp_get_snapshot
	cGetSnap := execCmd(apitypes.CommandTypeMCPGetSnapshot, &apitypes.MCPCommandPayload{SnapshotID: snapID})
	var getSnapRes apitypes.MCPClientSnapshotContent
	if err := json.Unmarshal([]byte(cGetSnap.ResultJSON), &getSnapRes); err != nil {
		t.Fatalf("decode mcp_get_snapshot: %v", err)
	}
	if getSnapRes.Snapshot.ID != snapID || getSnapRes.SnapshotBytes == 0 {
		t.Fatalf("unexpected getSnapRes: %+v", getSnapRes)
	}
	if strings.Contains(cGetSnap.ResultJSON, "sk-legacy-secret-1234567890") {
		t.Fatal("snapshot content leaked plaintext secret!")
	}

	// 9. mcp_restore_snapshot
	cRestore := execCmd(apitypes.CommandTypeMCPRestoreSnapshot, &apitypes.MCPCommandPayload{SnapshotID: snapID})
	var restoreRes apitypes.MCPClientRestoreResult
	if err := json.Unmarshal([]byte(cRestore.ResultJSON), &restoreRes); err != nil {
		t.Fatalf("decode mcp_restore_snapshot: %v", err)
	}
	if !restoreRes.OK || restoreRes.RestoredID != snapID || restoreRes.PreRestoreSnapshotID == "" {
		t.Fatalf("unexpected restoreRes: %+v", restoreRes)
	}

	// 10. mcp_delete_snapshots（单条删除 + 裁剪）
	cDel := execCmd(apitypes.CommandTypeMCPDeleteSnapshots, &apitypes.MCPCommandPayload{SnapshotID: restoreRes.PreRestoreSnapshotID})
	var delRes apitypes.MCPClientDeleteSnapshotsResult
	if err := json.Unmarshal([]byte(cDel.ResultJSON), &delRes); err != nil {
		t.Fatalf("decode mcp_delete_snapshots: %v", err)
	}
	if !delRes.OK || delRes.DeletedCount != 1 {
		t.Fatalf("unexpected delRes: %+v", delRes)
	}
	cPrune := execCmd(apitypes.CommandTypeMCPDeleteSnapshots, &apitypes.MCPCommandPayload{Client: "claude-code", KeepLatest: 0})
	var pruneRes apitypes.MCPClientDeleteSnapshotsResult
	if err := json.Unmarshal([]byte(cPrune.ResultJSON), &pruneRes); err != nil {
		t.Fatalf("decode prune mcp_delete_snapshots: %v", err)
	}
	if !pruneRes.OK || pruneRes.DeletedCount != 1 {
		t.Fatalf("unexpected pruneRes: %+v", pruneRes)
	}

	// 11. mcp_test_upstream
	cTestUp := execCmd(apitypes.CommandTypeMCPTestUpstream, &apitypes.MCPCommandPayload{ServiceID: "global/demo"})
	var testUpRes apitypes.MCPUpstreamTestResult
	if err := json.Unmarshal([]byte(cTestUp.ResultJSON), &testUpRes); err != nil {
		t.Fatalf("decode mcp_test_upstream: %v", err)
	}
	if !testUpRes.OK || testUpRes.ToolCount != 2 || testUpRes.EstimatedTokens <= 0 {
		t.Fatalf("unexpected testUpRes: %+v", testUpRes)
	}

	// 12. mcp_test_tool（dry_run + 真实执行）
	cToolDry := execCmd(apitypes.CommandTypeMCPTestTool, &apitypes.MCPCommandPayload{
		ServiceID: "global/demo",
		ToolName:  "echo",
		Arguments: json.RawMessage(`{"msg":"dry"}`),
		DryRun:    true,
	})
	var toolDryRes apitypes.MCPToolTestResult
	if err := json.Unmarshal([]byte(cToolDry.ResultJSON), &toolDryRes); err != nil {
		t.Fatalf("decode dry mcp_test_tool: %v", err)
	}
	if !toolDryRes.OK || !toolDryRes.DryRun {
		t.Fatalf("unexpected toolDryRes: %+v", toolDryRes)
	}

	cToolReal := execCmd(apitypes.CommandTypeMCPTestTool, &apitypes.MCPCommandPayload{
		ServiceID: "global/demo",
		ToolName:  "echo",
		Arguments: json.RawMessage(`{"msg":"live-run"}`),
	})
	var toolRealRes apitypes.MCPToolTestResult
	if err := json.Unmarshal([]byte(cToolReal.ResultJSON), &toolRealRes); err != nil {
		t.Fatalf("decode real mcp_test_tool: %v", err)
	}
	if !toolRealRes.OK || len(toolRealRes.Content) == 0 || !strings.Contains(toolRealRes.Content[0].Text, "echo:live-run") {
		t.Fatalf("unexpected toolRealRes: %+v", toolRealRes)
	}
	if strings.Contains(cToolReal.ResultJSON, "sk-test1234567890abcd") {
		t.Fatal("mcp_test_tool leaked synthetic secret!")
	}

	// 通过本地网关发起一次真实 MCP 会话调用，供 call_detail / replay / prefix_cache 测试使用。
	tok, ok := ctrl.Gateway().DefaultEntryToken()
	if !ok {
		t.Fatal("missing default token")
	}
	cli := dialGatewayMCPClient(t, ctrl.Gateway().EndpointURL(), tok.Token)
	defer cli.Close()
	if _, err := cli.CallTool(ctx, &protocol.CallToolRequest{
		Name:      "demo__echo",
		Arguments: map[string]any{"msg": "recorded-call"},
	}); err != nil {
		t.Fatalf("CallTool recorded-call failed: %v", err)
	}
	localCalls := ctrl.ListLocalCalls(mcp.CallDetailFilter{Limit: 10})
	if len(localCalls) == 0 {
		t.Fatal("expected >=1 local call detail recorded")
	}
	callID := localCalls[0].CallID

	// 13. mcp_get_call_detail
	cDetail := execCmd(apitypes.CommandTypeMCPGetCallDetail, &apitypes.MCPCommandPayload{CallID: callID})
	var detailRes apitypes.MCPCallDetail
	if err := json.Unmarshal([]byte(cDetail.ResultJSON), &detailRes); err != nil {
		t.Fatalf("decode mcp_get_call_detail: %v", err)
	}
	if detailRes.CallID != callID || !detailRes.Redacted || detailRes.RequestJSON == "" {
		t.Fatalf("unexpected detailRes: %+v", detailRes)
	}
	if strings.Contains(cDetail.ResultJSON, "sk-test1234567890abcd") {
		t.Fatal("mcp_get_call_detail leaked synthetic secret!")
	}

	// 14. mcp_replay_call
	cReplay := execCmd(apitypes.CommandTypeMCPReplayCall, &apitypes.MCPCommandPayload{
		CallID:    callID,
		Arguments: json.RawMessage(`{"msg":"replayed-override"}`),
	})
	var replayRes apitypes.MCPToolTestResult
	if err := json.Unmarshal([]byte(cReplay.ResultJSON), &replayRes); err != nil {
		t.Fatalf("decode mcp_replay_call: %v", err)
	}
	if !replayRes.OK || len(replayRes.Content) == 0 || !strings.Contains(replayRes.Content[0].Text, "replayed-override") {
		t.Fatalf("unexpected replayRes: %+v", replayRes)
	}

	// 15. mcp_wake_service
	cWake := execCmd(apitypes.CommandTypeMCPWakeService, &apitypes.MCPCommandPayload{ServiceID: "global/demo"})
	var wakeRes apitypes.MCPLifecycleActionResult
	if err := json.Unmarshal([]byte(cWake.ResultJSON), &wakeRes); err != nil {
		t.Fatalf("decode mcp_wake_service: %v", err)
	}
	if !wakeRes.OK || wakeRes.Action != "wake" {
		t.Fatalf("unexpected wakeRes: %+v", wakeRes)
	}

	// 16. mcp_get_service_logs
	cLogs := execCmd(apitypes.CommandTypeMCPGetServiceLogs, &apitypes.MCPCommandPayload{ServiceID: "global/demo", LogLines: 50})
	var logsRes apitypes.MCPServiceLogsResult
	if err := json.Unmarshal([]byte(cLogs.ResultJSON), &logsRes); err != nil {
		t.Fatalf("decode mcp_get_service_logs: %v", err)
	}
	if logsRes.ServiceID != "global/demo" || logsRes.Capacity <= 0 {
		t.Fatalf("unexpected logsRes: %+v", logsRes)
	}

	// 17. mcp_clear_service_logs
	cClearLogs := execCmd(apitypes.CommandTypeMCPClearServiceLogs, &apitypes.MCPCommandPayload{ServiceID: "global/demo"})
	var clearRes map[string]any
	if err := json.Unmarshal([]byte(cClearLogs.ResultJSON), &clearRes); err != nil {
		t.Fatalf("decode mcp_clear_service_logs: %v", err)
	}
	if clearRes["ok"] != true || clearRes["service_id"] != "global/demo" {
		t.Fatalf("unexpected clearRes: %+v", clearRes)
	}

	// 18. mcp_sleep_service
	cSleep := execCmd(apitypes.CommandTypeMCPSleepService, &apitypes.MCPCommandPayload{ServiceID: "global/demo"})
	var sleepRes apitypes.MCPLifecycleActionResult
	if err := json.Unmarshal([]byte(cSleep.ResultJSON), &sleepRes); err != nil {
		t.Fatalf("decode mcp_sleep_service: %v", err)
	}
	if !sleepRes.OK || sleepRes.Action != "sleep" {
		t.Fatalf("unexpected sleepRes: %+v", sleepRes)
	}

	// 19. mcp_sleep_all_services
	cSleepAll := execCmd(apitypes.CommandTypeMCPSleepAllServices, &apitypes.MCPCommandPayload{IncludeAlwaysOn: true})
	var sleepAllRes apitypes.MCPLifecycleActionResult
	if err := json.Unmarshal([]byte(cSleepAll.ResultJSON), &sleepAllRes); err != nil {
		t.Fatalf("decode mcp_sleep_all_services: %v", err)
	}
	if !sleepAllRes.OK || sleepAllRes.Action != "sleep_all" {
		t.Fatalf("unexpected sleepAllRes: %+v", sleepAllRes)
	}

	// 20. mcp_flush_prefix_cache
	cFlush := execCmd(apitypes.CommandTypeMCPFlushPrefixCache, &apitypes.MCPCommandPayload{})
	var flushRes apitypes.MCPFlushPrefixCacheResult
	if err := json.Unmarshal([]byte(cFlush.ResultJSON), &flushRes); err != nil {
		t.Fatalf("decode mcp_flush_prefix_cache: %v", err)
	}
	if !flushRes.OK || flushRes.ActiveSessions < 1 {
		t.Fatalf("unexpected flushRes: %+v", flushRes)
	}
}

func TestSelfUpdateGracefulDrainWaitsForInFlightMCPCall(t *testing.T) {
	const apiKey = "mcp-drain-key"
	relSrcDir := t.TempDir()
	relCacheDir := t.TempDir()

	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	assetName := "agent-status-monitor-" + runtime.GOOS + "-" + runtime.GOARCH + ext
	newBinContent := []byte("MOCK-NEW-BINARY-DRAIN-TEST\n")
	sumArr := sha256.Sum256(newBinContent)
	newBinSHA := hex.EncodeToString(sumArr[:])
	_ = os.WriteFile(filepath.Join(relSrcDir, "latest.json"), []byte(`{"tag":"v9.9.9"}`), 0o644)
	_ = os.WriteFile(filepath.Join(relSrcDir, assetName), newBinContent, 0o755)
	_ = os.WriteFile(filepath.Join(relSrcDir, "sha256sums.txt"), []byte(newBinSHA+"  "+assetName+"\n"), 0o644)

	st := store.NewMemory(100)
	st.SetMCPSecretKey(apiKey)
	srv := &server.Server{
		Key:             apiKey,
		SecretKey:       apiKey,
		Store:           st,
		Hub:             server.NewHub(),
		ReleaseBaseURL:  relSrcDir,
		ReleaseCacheDir: relCacheDir,
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	slowStarted := make(chan struct{})
	slowRelease := make(chan struct{})
	mockUp := startMockMCPUpstream(t, slowStarted, slowRelease)
	defer mockUp.Close()

	_, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "slow",
		Scope:     apitypes.MCPScopeGlobal,
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       mockUp.URL,
		Enabled:   true,
	})
	if err != nil {
		t.Fatal(err)
	}

	workDir := t.TempDir()
	fakeExe := filepath.Join(workDir, "agent-status-monitor"+ext)
	if err := os.WriteFile(fakeExe, []byte("OLD-BIN\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	port := reserveFreeLoopbackPort(t)
	cfg := &monitor.Config{
		ServerURL:      ts.URL,
		Key:            apiKey,
		MachineID:      "m-drain",
		MachineName:    "Drain-Node",
		MCPPort:        port,
		MCPDataDir:     filepath.Join(workDir, "mcp"),
		CommandPollSec: 1,
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctrl.SyncInterval = time.Hour
	ctrl.ReportInterval = time.Hour

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := ctrl.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer func() { _ = ctrl.Close(context.Background()) }()
	if _, _, err := ctrl.SyncNow(ctx); err != nil {
		t.Fatalf("SyncNow: %v", err)
	}
	if r := ctrl.Gateway().TestUpstream(ctx, "global/slow", 5*time.Second); !r.OK {
		t.Fatalf("TestUpstream slow failed: %+v", r)
	}

	var restarted atomic.Bool
	cc := &monitor.CommandController{
		Cfg:                       cfg,
		Rep:                       rep,
		MCP:                       ctrl,
		SelfUpdateExecPath:        fakeExe,
		SelfUpdatePrecheckForTest: func(string) error { return nil },
		OnRequestRestart:          func() { restarted.Store(true) },
	}
	stopCC := make(chan struct{})
	defer close(stopCC)
	go cc.RunLoop(stopCC)

	tok, ok := ctrl.Gateway().DefaultEntryToken()
	if !ok {
		t.Fatal("missing default entry token")
	}
	cli := dialGatewayMCPClient(t, ctrl.Gateway().EndpointURL(), tok.Token)
	defer cli.Close()

	// 发起一个受控的在途工具调用并等待进入上游处理中。
	callDone := make(chan error, 1)
	go func() {
		res, callErr := cli.CallTool(ctx, &protocol.CallToolRequest{
			Name:      "slow__slow_op",
			Arguments: map[string]any{},
		})
		if callErr != nil {
			callDone <- callErr
			return
		}
		if res.IsError {
			callDone <- fmt.Errorf("tool returned isError=true")
			return
		}
		callDone <- nil
	}()

	select {
	case <-slowStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("slow_op never reached mock upstream")
	}
	if ctrl.InFlightCalls() != 1 || ctrl.ActiveSessionCount() < 1 {
		t.Fatalf("expected active session & 1 in-flight call, got sessions=%d inflight=%d",
			ctrl.ActiveSessionCount(), ctrl.InFlightCalls())
	}

	// 下发 self_update：必须进入 draining 状态、上报排空进度、以 503 拒绝新请求，同时等待现有调用完成。
	updCmd, err := st.EnqueueCommand(cfg.MachineID, apitypes.EnqueueCommandRequest{
		App:     apitypes.CommandAppMonitor,
		Type:    apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{TargetVersion: "v9.9.9"},
	})
	if err != nil {
		t.Fatal(err)
	}

	drainDeadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(drainDeadline) {
		if sum := ctrl.MachineSummary(); sum != nil && sum.State == apitypes.MCPGatewayStateDraining {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if sum := ctrl.MachineSummary(); sum == nil || sum.State != apitypes.MCPGatewayStateDraining {
		t.Fatalf("expected gateway to enter draining during self_update, got %+v", sum)
	}

	// 排空期间新的 HTTP 请求应收到 503 Service Unavailable + Retry-After: 2。
	probeReq, _ := http.NewRequest(http.MethodPost, ctrl.Gateway().EndpointURL(), strings.NewReader(`{"jsonrpc":"2.0","id":99,"method":"ping"}`))
	probeReq.Header.Set("Authorization", "Bearer "+tok.Token)
	probeReq.Header.Set("Content-Type", "application/json")
	probeResp, err := http.DefaultClient.Do(probeReq)
	if err != nil {
		t.Fatalf("probe draining endpoint: %v", err)
	}
	probeResp.Body.Close()
	if probeResp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 during draining, got %d", probeResp.StatusCode)
	}

	// 释放慢调用，验证在途调用无损成功，且 self_update 顺利完成二进制替换与重启回调。
	close(slowRelease)

	select {
	case err := <-callDone:
		if err != nil {
			t.Fatalf("in-flight tool call should complete cleanly during drain, got err: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("in-flight tool call did not finish after release")
	}

	awaitDeadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(awaitDeadline) {
		got, err := st.GetCommand(updCmd.ID)
		if err == nil && got.Stage == apitypes.CommandStageAwaitingOnline && restarted.Load() {
			break
		}
		time.Sleep(40 * time.Millisecond)
	}
	if !restarted.Load() {
		got, _ := st.GetCommand(updCmd.ID)
		t.Fatalf("expected self_update to reach awaiting_online & trigger restart after drain; cmd=%+v", got)
	}
	gotBin, _ := os.ReadFile(fakeExe)
	if !bytes.Equal(gotBin, newBinContent) {
		t.Fatal("expected binary replaced cleanly after MCP drain")
	}

	// 验证排空完成后本地监听端口已释放，且慢调用摘要已刷至服务端。
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		t.Fatalf("expected port %d released after drain, got err: %v", port, err)
	}
	_ = ln.Close()

	calls, err := st.ListMCPCalls(apitypes.MCPCallsQuery{MachineID: cfg.MachineID, Limit: 10})
	if err != nil || len(calls.Items) == 0 {
		t.Fatalf("expected drained in-flight call summary flushed to server, got %+v err=%v", calls, err)
	}
}

func TestMCPTestToolBoundsOversizedContentAndStructuredContent(t *testing.T) {
	hugeUp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet || r.Method == http.MethodDelete {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		body, _ := io.ReadAll(r.Body)
		var req struct {
			ID     any    `json:"id"`
			Method string `json:"method"`
		}
		_ = json.Unmarshal(body, &req)
		if req.ID == nil {
			w.WriteHeader(http.StatusAccepted)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"protocolVersion": "2025-03-26",
					"serverInfo":      map[string]any{"name": "huge-upstream", "version": "1.0.0"},
					"capabilities":    map[string]any{"tools": map[string]any{}},
				},
			})
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"tools": []map[string]any{{
						"name":        "huge_output",
						"description": "Returns oversized content and structuredContent",
						"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
					}},
				},
			})
		case "tools/call":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"content": []map[string]any{
						{"type": "text", "text": strings.Repeat("A", 300*1024)},
						{"type": "text", "text": strings.Repeat("B", 100*1024)},
					},
					"structuredContent": map[string]any{
						"blob": strings.Repeat("Z", 200*1024),
					},
				},
			})
		}
	}))
	defer hugeUp.Close()

	const apiKey = "mcp-huge-key"
	st, _, ts := newTestMCPServer(t, apiKey)
	_, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "huge",
		Scope:     apitypes.MCPScopeGlobal,
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       hugeUp.URL,
		Enabled:   true,
	})
	if err != nil {
		t.Fatal(err)
	}

	cfg := &monitor.Config{
		ServerURL:   ts.URL,
		Key:         apiKey,
		MachineID:   "m-huge",
		MachineName: "Huge-Node",
		MCPPort:     reserveFreeLoopbackPort(t),
		MCPDataDir:  filepath.Join(t.TempDir(), "mcp"),
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctx := context.Background()
	if _, _, err := ctrl.SyncNow(ctx); err != nil {
		t.Fatalf("SyncNow: %v", err)
	}

	resJSON, err := ctrl.HandleCommand(ctx, apitypes.MachineCommand{
		ID:   "cmd-huge",
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeMCPTestTool,
		Payload: apitypes.CommandPayload{
			MCP: &apitypes.MCPCommandPayload{
				ServiceID: "global/huge",
				ToolName:  "huge_output",
			},
		},
	})
	if err != nil {
		t.Fatalf("HandleCommand mcp_test_tool failed: %v", err)
	}
	if len(resJSON) >= 256*1024 {
		t.Fatalf("result_json must stay well below 256 KiB server truncation limit, got %d bytes", len(resJSON))
	}
	var parsed apitypes.MCPToolTestResult
	if err := json.Unmarshal([]byte(resJSON), &parsed); err != nil {
		t.Fatalf("unmarshal bounded MCPToolTestResult: %v", err)
	}
	if !parsed.OK || !parsed.Truncated {
		t.Fatalf("expected ok=true truncated=true, got ok=%v truncated=%v err=%s", parsed.OK, parsed.Truncated, parsed.Error)
	}
	totalContent := 0
	for _, blk := range parsed.Content {
		totalContent += len(blk.Text) + len(blk.Data) + len(blk.Description)
	}
	if totalContent > 48*1024 {
		t.Fatalf("expected bounded Content total <= 48 KiB, got %d bytes", totalContent)
	}
	if len(parsed.StructuredContent) > 32*1024 {
		t.Fatalf("expected bounded StructuredContent <= 32 KiB, got %d bytes", len(parsed.StructuredContent))
	}
}

func TestMCPLiveWatchEndToEndToolCallFlow(t *testing.T) {
	st, _, ts := newTestMCPServer(t, "live-e2e-key")
	slowStarted := make(chan struct{})
	slowRelease := make(chan struct{})
	upstream := startMockMCPUpstream(t, slowStarted, slowRelease)
	defer upstream.Close()

	if _, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "demo",
		Scope:     apitypes.MCPScopeGlobal,
		Title:     "Demo Service",
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       upstream.URL,
		Enabled:   true,
	}); err != nil {
		t.Fatalf("UpsertMCPUpstream: %v", err)
	}
	tokResp, _, err := st.CreateMCPEntryToken(apitypes.MCPEntryTokenUpsertRequest{
		Name:       "claude-live",
		ClientKind: "claude-code",
		Agent:      "claude-code",
	}, false)
	if err != nil {
		t.Fatalf("CreateMCPEntryToken: %v", err)
	}
	plainTok := tokResp.Token

	port := reserveFreeLoopbackPort(t)
	enabled := true
	cfg := &monitor.Config{
		ServerURL:         ts.URL,
		Key:               "live-e2e-key",
		MachineID:         "m-live-e2e",
		MachineName:       "Live-Host",
		Platform:          "linux",
		MCPGatewayEnabled: &enabled,
		MCPPort:           port,
		MCPDataDir:        filepath.Join(t.TempDir(), "mcp"),
	}
	rep := monitor.NewReporter(cfg)
	ctrl := monitor.NewMCPController(cfg, rep, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := ctrl.Start(ctx); err != nil {
		t.Fatalf("ctrl.Start: %v", err)
	}
	defer func() { _ = ctrl.Close(context.Background()) }()
	if _, _, err := ctrl.SyncNow(ctx); err != nil {
		t.Fatalf("ctrl.SyncNow: %v", err)
	}
	// 探测一次上游目录以便直接路由工具名
	_ = ctrl.Gateway().TestUpstream(ctx, "global/demo", 5*time.Second)

	cc := &monitor.CommandController{Cfg: cfg, Rep: rep, MCP: ctrl}
	stopCC := make(chan struct{})
	go cc.RunLoop(stopCC)
	defer close(stopCC)

	// 1. 页面未打开实时路由前，监测端实时推流保持关闭态
	time.Sleep(150 * time.Millisecond)
	if ctrl.IsLiveWatchActive() {
		t.Fatal("expected IsLiveWatchActive=false before live routing page connects")
	}

	// 2. 模拟前端进入「实时路由」页面，打开 /api/v1/mcp/live/ws
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/mcp/live/ws?machine_id=m-live-e2e&key=live-e2e-key"
	liveConn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial live ws: %v", err)
	}
	liveEvents := make(chan apitypes.WSEvent, 32)
	go func() {
		defer close(liveEvents)
		for {
			_, data, err := liveConn.ReadMessage()
			if err != nil {
				return
			}
			var ev apitypes.WSEvent
			if json.Unmarshal(data, &ev) == nil {
				liveEvents <- ev
			}
		}
	}()

	waitActive := time.Now().Add(3 * time.Second)
	for time.Now().Before(waitActive) && !ctrl.IsLiveWatchActive() {
		time.Sleep(20 * time.Millisecond)
	}
	if !ctrl.IsLiveWatchActive() {
		t.Fatal("expected IsLiveWatchActive=true after live routing page connected")
	}

	// 3. 真实 MCP 客户端调用阻塞工具 slow_op：在工具尚未返回前，页面即刻收到 started 事件
	cli := dialGatewayMCPClient(t, fmt.Sprintf("http://127.0.0.1:%d/mcp", port), plainTok)
	defer cli.Close()

	callErrCh := make(chan error, 1)
	go func() {
		_, err := cli.CallTool(ctx, &protocol.CallToolRequest{
			Name:      "demo__slow_op",
			Arguments: map[string]any{},
		})
		callErrCh <- err
	}()

	select {
	case <-slowStarted:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for slow_op upstream to start")
	}

	var gotStarted apitypes.MCPLiveCallEvent
	deadline := time.After(3 * time.Second)
waitStarted:
	for {
		select {
		case ev := <-liveEvents:
			if ev.Type != apitypes.WSMCPLiveCall {
				continue
			}
			b, _ := json.Marshal(ev.Payload)
			var lc apitypes.MCPLiveCallEvent
			_ = json.Unmarshal(b, &lc)
			if lc.Phase == apitypes.MCPLiveCallPhaseStarted && lc.ToolName == "demo__slow_op" {
				gotStarted = lc
				break waitStarted
			}
		case <-deadline:
			t.Fatal("timeout waiting for real-time started event while slow_op is in flight")
		}
	}
	if gotStarted.ServiceID != "global/demo" || gotStarted.SessionID == "" {
		t.Fatalf("unexpected started payload: %+v", gotStarted)
	}

	// 4. 放行 slow_op：页面立刻收到 finished 事件
	close(slowRelease)
	if err := <-callErrCh; err != nil {
		t.Fatalf("CallTool slow_op error: %v", err)
	}

	var gotFinished apitypes.MCPLiveCallEvent
	deadlineDone := time.After(3 * time.Second)
waitFinished:
	for {
		select {
		case ev := <-liveEvents:
			if ev.Type != apitypes.WSMCPLiveCall {
				continue
			}
			b, _ := json.Marshal(ev.Payload)
			var lc apitypes.MCPLiveCallEvent
			_ = json.Unmarshal(b, &lc)
			if lc.Phase == apitypes.MCPLiveCallPhaseFinished && lc.CallID == gotStarted.CallID {
				gotFinished = lc
				break waitFinished
			}
		case <-deadlineDone:
			t.Fatal("timeout waiting for real-time finished event")
		}
	}
	if gotFinished.Status != apitypes.MCPCallStatusOK {
		t.Fatalf("expected ok finished status, got %+v", gotFinished)
	}

	// 5. 关闭实时路由页面连接：监测端自动停推，恢复零开销
	_ = liveConn.Close()
	waitOff := time.Now().Add(3 * time.Second)
	for time.Now().Before(waitOff) && ctrl.IsLiveWatchActive() {
		time.Sleep(20 * time.Millisecond)
	}
	if ctrl.IsLiveWatchActive() {
		t.Fatal("expected IsLiveWatchActive=false after live routing page closed")
	}
}
