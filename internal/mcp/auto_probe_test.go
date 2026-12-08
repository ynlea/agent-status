package mcp

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ThinkInAIXYZ/go-mcp/protocol"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestAutoProbeOnSyncSleepsStdioAndPersistsCatalogAcrossRestart(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable: %v", err)
	}

	var httpInitCalls atomic.Int32
	httpUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			JSONRPC string          `json:"jsonrpc"`
			ID      any             `json:"id,omitempty"`
			Method  string          `json:"method"`
			Params  json.RawMessage `json:"params,omitempty"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Mcp-Session-Id", "auto-probe-http-sess")
		if req.ID == nil {
			w.WriteHeader(http.StatusAccepted)
			return
		}
		switch req.Method {
		case "initialize":
			httpInitCalls.Add(1)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"protocolVersion": "2025-03-26",
					"serverInfo":      map[string]any{"name": "auto-http", "version": "1.0.0"},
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
							"name":        "ping_remote",
							"description": "Ping remote upstream",
							"inputSchema": map[string]any{"type": "object"},
						},
					},
				},
			})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": "pong"}}},
			})
		}
	}))
	defer httpUpstream.Close()

	dataDir := t.TempDir()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("pick free port: %v", err)
	}
	freePort := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()

	envEnabled := true
	emptyInit := &apitypes.MCPConfigSyncEnvelope{
		MachineID: "m-autoprobe",
		Version:   0,
		Settings:  apitypes.DefaultMCPGatewaySettings(),
		DeviceOverride: apitypes.MCPDeviceOverride{
			MachineID:  "m-autoprobe",
			Enabled:    &envEnabled,
			ListenHost: "127.0.0.1",
			ListenPort: &freePort,
		},
	}
	env := &apitypes.MCPConfigSyncEnvelope{
		MachineID: "m-autoprobe",
		Version:   1,
		Settings:  apitypes.DefaultMCPGatewaySettings(),
		Upstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:          "remote-auto",
				Scope:       apitypes.MCPScopeGlobal,
				Transport:   apitypes.MCPTransportStreamableHTTP,
				URL:         httpUpstream.URL,
				Enabled:     true,
				SleepPolicy: apitypes.MCPSleepPolicyOnDemand,
			},
		},
		DeviceOverride: apitypes.MCPDeviceOverride{
			MachineID:  "m-autoprobe",
			Enabled:    &envEnabled,
			ListenHost: "127.0.0.1",
			ListenPort: &freePort,
			LocalUpstreams: []apitypes.MCPUpstreamTemplate{
				{
					ID:          "stdio-auto",
					Transport:   apitypes.MCPTransportStdio,
					Command:     exe,
					Env:         map[string]string{"QINGYA_TEST_HELPER": "stdio_mcp"},
					Enabled:     true,
					SleepPolicy: apitypes.MCPSleepPolicyOnDemand,
				},
			},
		},
		EntryTokens: []apitypes.MCPEntryToken{
			{
				ID:        "tok-auto",
				Name:      "default",
				Token:     "qy_ent_autoprobe_secret_token_1234",
				IsDefault: true,
			},
		},
	}

	// 1. 首次启动网关并应用配置：不手动调用 TestUpstream 或 WakeService，应自动探测目录并在探测后休眠 stdio 进程。
	gw1 := NewGateway(GatewayOptions{
		MachineID:           "m-autoprobe",
		DataDir:             dataDir,
		InitialEnvelope:     emptyInit,
		ReconcileDebounce:   50 * time.Millisecond,
		MaintenanceInterval: time.Hour,
	})
	if err := gw1.Start(context.Background()); err != nil {
		t.Fatalf("gw1.Start: %v", err)
	}
	if err := gw1.ApplySyncEnvelope(env); err != nil {
		t.Fatalf("gw1.ApplySyncEnvelope: %v", err)
	}

	waitCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	gw1.WaitProbes(waitCtx, nil)
	cancel()

	rep1 := gw1.BuildReport()
	var stdioRT, remoteRT *apitypes.MCPUpstreamRuntime
	for i := range rep1.Upstreams {
		u := &rep1.Upstreams[i]
		switch u.ServiceID {
		case "global/stdio-auto":
			stdioRT = u
		case "global/remote-auto":
			remoteRT = u
		}
	}
	if stdioRT == nil || remoteRT == nil {
		t.Fatalf("expected both upstreams in report, got %+v", rep1.Upstreams)
	}
	if stdioRT.ExposedTools == 0 {
		t.Fatalf("expected stdio-auto tools auto-discovered without manual TestUpstream, got %+v", stdioRT)
	}
	if stdioRT.Status != apitypes.MCPLifecycleSleeping || stdioRT.RunningInstances != 0 {
		t.Fatalf("expected on_demand stdio-auto to sleep immediately after auto-probe, got status=%s instances=%d", stdioRT.Status, stdioRT.RunningInstances)
	}
	if remoteRT.ExposedTools != 1 {
		t.Fatalf("expected remote-auto 1 tool auto-discovered, got %+v", remoteRT)
	}

	// 验证客户端直接连接 /mcp 无需任何手动唤醒/探测即可看到两个服务的工具，并在调用时按需拉起 stdio。
	cli1 := connectGoMCPClient(t, gw1.EndpointURL(), "qy_ent_autoprobe_secret_token_1234", "claude-code", nil)
	listRes1, err := cli1.ListTools(context.Background())
	if err != nil {
		t.Fatalf("ListTools 1: %v", err)
	}
	hasStdioTool := false
	hasRemoteTool := false
	for _, tool := range listRes1.Tools {
		if tool.Name == "stdio-auto__echo" {
			hasStdioTool = true
		}
		if tool.Name == "remote-auto__ping_remote" {
			hasRemoteTool = true
		}
	}
	if !hasStdioTool || !hasRemoteTool {
		t.Fatalf("expected auto-discovered tools in tools/list, got %+v", listRes1.Tools)
	}
	// 实际调用工具应按需唤醒已休眠的 stdio 子进程并返回结果。
	callRes, err := cli1.CallTool(context.Background(), protocol.NewCallToolRequest("stdio-auto__echo", map[string]any{"msg": "hello"}))
	if err != nil || callRes.IsError {
		t.Fatalf("on-demand CallTool on sleeping stdio failed: err=%v res=%+v", err, callRes)
	}
	_ = cli1.Close()

	// 验证目录缓存文件已落盘（0600 权限）。
	cacheFile := filepath.Join(dataDir, "catalog-cache.json")
	info, err := os.Stat(cacheFile)
	if err != nil {
		t.Fatalf("expected catalog-cache.json on disk: %v", err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		t.Fatalf("expected 0600 permissions on catalog-cache.json, got %o", info.Mode().Perm())
	}

	if err := gw1.DrainAndStop(context.Background()); err != nil {
		t.Fatalf("gw1.DrainAndStop: %v", err)
	}

	// 2. 模拟监测端重启：创建全新 Gateway 指向同一 DataDir，应直接从磁盘恢复目录，零次重新探测上游。
	beforeRestartHTTPInits := httpInitCalls.Load()
	gw2 := NewGateway(GatewayOptions{
		MachineID:           "m-autoprobe",
		DataDir:             dataDir,
		InitialEnvelope:     env,
		ReconcileDebounce:   50 * time.Millisecond,
		MaintenanceInterval: time.Hour,
	})
	if err := gw2.Start(context.Background()); err != nil {
		t.Fatalf("gw2.Start: %v", err)
	}
	defer func() { _ = gw2.DrainAndStop(context.Background()) }()

	waitCtx2, cancel2 := context.WithTimeout(context.Background(), 5*time.Second)
	gw2.WaitProbes(waitCtx2, nil)
	cancel2()

	if got := httpInitCalls.Load(); got != beforeRestartHTTPInits {
		t.Fatalf("expected persisted catalog cache to avoid re-probing unchanged upstream on restart: before=%d after=%d", beforeRestartHTTPInits, got)
	}

	rep2 := gw2.BuildReport()
	var stdioRT2 *apitypes.MCPUpstreamRuntime
	for i := range rep2.Upstreams {
		if rep2.Upstreams[i].ServiceID == "global/stdio-auto" {
			stdioRT2 = &rep2.Upstreams[i]
		}
	}
	if stdioRT2 == nil || stdioRT2.ExposedTools == 0 || stdioRT2.Status != apitypes.MCPLifecycleSleeping || stdioRT2.RunningInstances != 0 {
		t.Fatalf("expected restarted gateway to immediately restore cached sleeping stdio catalog, got %+v", stdioRT2)
	}

	// 3. 当上游配置变更（指纹漂移）时，应自动失效旧缓存并重新探测。
	envV2 := *env
	envV2.Version = 2
	envV2.Upstreams = []apitypes.MCPUpstreamTemplate{
		{
			ID:          "remote-auto",
			Scope:       apitypes.MCPScopeGlobal,
			Transport:   apitypes.MCPTransportStreamableHTTP,
			URL:         httpUpstream.URL + "?v=2",
			Enabled:     true,
			SleepPolicy: apitypes.MCPSleepPolicyOnDemand,
		},
	}
	if err := gw2.ApplySyncEnvelope(&envV2); err != nil {
		t.Fatalf("gw2.ApplySyncEnvelope v2: %v", err)
	}
	waitCtx3, cancel3 := context.WithTimeout(context.Background(), 10*time.Second)
	gw2.WaitProbes(waitCtx3, []string{"global/remote-auto"})
	cancel3()

	if got := httpInitCalls.Load(); got <= beforeRestartHTTPInits {
		t.Fatalf("expected fingerprint change to trigger automatic re-probe, inits stayed at %d", got)
	}
}
