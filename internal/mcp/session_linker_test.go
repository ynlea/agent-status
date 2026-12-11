package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestCanonicalMonitorAgentSlugAndAntigravityClientAlias(t *testing.T) {
	cases := []struct {
		raw  string
		want string
	}{
		{"antigravity-client", "antigravity"},
		{"antigravity", "antigravity"},
		{"claude-code", "claude"},
		{"Claude Code", "claude"},
		{"gemini-cli", "gemini"},
		{"kiro-cli", "kiro"},
		{"codex-mcp-client", "codex"},
		{"unknown", ""},
		{"default", ""},
		{"", ""},
	}
	for _, tc := range cases {
		if got := CanonicalMonitorAgentSlug(tc.raw); got != tc.want {
			t.Errorf("CanonicalMonitorAgentSlug(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}
	if id, ok := ResolvePresetClientID("antigravity-client"); !ok || id != "antigravity" {
		t.Fatalf("ResolvePresetClientID(antigravity-client) = (%q, %v), want (antigravity, true)", id, ok)
	}
}

func TestExtractPathsFromToolArgs(t *testing.T) {
	args := map[string]any{
		"cwd":         "/home/ynlea/work/app",
		"url":         "https://example.com/path",
		"relative":    "src/main.go",
		"target_file": `C:\Users\dev\repo\a.go`,
		"nested": map[string]any{
			"project_path": "/home/ynlea/work/app/sub",
		},
		"items": []any{
			map[string]any{"file_path": "/home/ynlea/work/app"},
		},
	}
	got := ExtractPathsFromToolArgs(args)
	if len(got) != 3 {
		t.Fatalf("ExtractPathsFromToolArgs got %v (len=%d), want 3 paths", got, len(got))
	}
}

func TestMatchAgentSessionStratifiedAndConservative(t *testing.T) {
	now := time.Now().UTC()
	candidates := []AgentSessionCandidate{
		{
			SessionID:   "claude-1",
			Agent:       "claude",
			DisplayName: "后端重构",
			State:       apitypes.StateWorking,
			Cwd:         "/work/api",
			OwnerPID:    1001,
			UpdatedAt:   now,
		},
		{
			SessionID:   "claude-2",
			Agent:       "claude",
			DisplayName: "前端调整",
			State:       apitypes.StateWorking,
			Cwd:         "/work/web",
			OwnerPID:    1002,
			UpdatedAt:   now,
		},
		{
			SessionID:       "claude-1-sub",
			Agent:           "claude",
			DisplayName:     "子代理",
			State:           apitypes.StateWorking,
			Cwd:             "/work/api",
			ParentSessionID: "claude-1",
			OwnerPID:        1001,
			UpdatedAt:       now,
		},
		{
			SessionID:   "agy-1",
			Agent:       "antigravity",
			DisplayName: "MCP 网关",
			State:       apitypes.StateDone,
			Cwd:         "/work/gateway",
			OwnerPID:    2001,
			UpdatedAt:   now,
		},
		{
			SessionID:       "agy-1-sub",
			Agent:           "antigravity",
			DisplayName:     "检索子任务",
			State:           apitypes.StateDone,
			Cwd:             "/work/gateway",
			ParentSessionID: "agy-1",
			OwnerPID:        2001,
			UpdatedAt:       now,
		},
	}

	// 0. 显式 ID（含子代理）最高优先级命中
	res := MatchAgentSession(SessionLinkRequest{
		ExplicitSessionID: "claude-1-sub",
		ClientKind:        "claude-code",
	}, candidates)
	if res.SessionID != "claude-1-sub" || res.Confidence != apitypes.MCPLinkConfidenceExact || res.Reason != "explicit" {
		t.Fatalf("explicit match failed: %+v", res)
	}

	// 1. 回环端口反查父进程链精确区分两个同时 working 的 Claude 终端
	res = MatchAgentSession(SessionLinkRequest{
		ClientKind:    "claude-code",
		PeerPID:       9999,
		PeerAncestors: []int{9999, 1002, 500},
	}, candidates)
	if res.SessionID != "claude-2" || res.Confidence != apitypes.MCPLinkConfidenceExact || res.Reason != "pid" {
		t.Fatalf("pid ancestor match failed: %+v", res)
	}

	// 2. 工具参数路径在无 PID 时仍可精确区分
	res = MatchAgentSession(SessionLinkRequest{
		ClientKind:   "claude-code",
		ToolArgPaths: []string{"/work/api/internal/server.go"},
	}, candidates)
	if res.SessionID != "claude-1" || res.Confidence != apitypes.MCPLinkConfidenceExact || res.Reason != "path" {
		t.Fatalf("path match failed: %+v", res)
	}

	// 3. 多个同客户端会话同时 working 且无路径/PID 线索：保守留空，绝不硬猜
	res = MatchAgentSession(SessionLinkRequest{
		ClientKind: "claude-code",
	}, candidates)
	if res.SessionID != "" {
		t.Fatalf("expected empty on ambiguous concurrent working sessions, got: %+v", res)
	}

	// 4. 唯一根会话（即便带折叠子代理且为 done）可稳定匹配
	res = MatchAgentSession(SessionLinkRequest{
		ClientName: "antigravity-client",
	}, candidates)
	if res.SessionID != "agy-1" || res.Confidence != apitypes.MCPLinkConfidenceInferred || res.Reason != "unique_active" {
		t.Fatalf("unique active antigravity match failed: %+v", res)
	}

	// 5. 同 IDE 进程多会话且仅 1 条处于 working：PID 收窄后由 working 唯一命中
	sharedIDECands := []AgentSessionCandidate{
		{SessionID: "agy-a", Agent: "antigravity", DisplayName: "会话 A", State: apitypes.StateDone, Cwd: "/work/shared", OwnerPID: 3001},
		{SessionID: "agy-b", Agent: "antigravity", DisplayName: "会话 B", State: apitypes.StateWorking, Cwd: "/work/shared", OwnerPID: 3001},
	}
	res = MatchAgentSession(SessionLinkRequest{
		ClientName:    "antigravity-client",
		PeerPID:       3001,
		PeerAncestors: []int{3001},
	}, sharedIDECands)
	if res.SessionID != "agy-b" || res.Confidence != apitypes.MCPLinkConfidenceInferred || res.Reason != "working" {
		t.Fatalf("shared IDE PID + working match failed: %+v", res)
	}

	// 6. 同目录两条均为 done 且无 working：保守留空
	bothDone := []AgentSessionCandidate{
		{SessionID: "agy-a", Agent: "antigravity", DisplayName: "会话 A", State: apitypes.StateDone, Cwd: "/work/shared", OwnerPID: 3001},
		{SessionID: "agy-b", Agent: "antigravity", DisplayName: "会话 B", State: apitypes.StateDone, Cwd: "/work/shared", OwnerPID: 3001},
	}
	res = MatchAgentSession(SessionLinkRequest{
		ClientName: "antigravity-client",
		PeerPID:    3001,
	}, bothDone)
	if res.SessionID != "" {
		t.Fatalf("expected empty when both sessions are done, got: %+v", res)
	}

	// 7. 连接已拿到 PeerPID 且全部候选带明确 OwnerPID 但完全不匹配：绝不落入 working / unique_active 误绑
	res = MatchAgentSession(SessionLinkRequest{
		ClientName:    "antigravity-client",
		PeerPID:       8888,
		PeerAncestors: []int{8888, 7777},
	}, []AgentSessionCandidate{
		{SessionID: "agy-live", Agent: "antigravity", DisplayName: "当前会话", State: apitypes.StateWorking, Cwd: "/work/app", OwnerPID: 2001},
	})
	if res.SessionID != "" {
		t.Fatalf("expected empty when PeerPID mismatches all known OwnerPIDs, got: %+v", res)
	}
}

func TestGatewayDynamicSessionAttributionAndRefresh(t *testing.T) {
	upSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ID     any    `json:"id"`
			Method string `json:"method"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Mcp-Session-Id", "mock-up-sess")
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"protocolVersion": "2025-03-26",
					"capabilities":    map[string]any{"tools": map[string]any{}},
					"serverInfo":      map[string]any{"name": "mock-up", "version": "1.0.0"},
				},
			})
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"tools": []map[string]any{
						{
							"name":        "search",
							"description": "search code",
							"inputSchema": map[string]any{"type": "object"},
						},
					},
				},
			})
		case "tools/call":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"content": []map[string]any{{"type": "text", "text": "ok"}},
				},
			})
		default:
			w.WriteHeader(http.StatusAccepted)
		}
	}))
	defer upSrv.Close()

	var mu sync.RWMutex
	cands := []AgentSessionCandidate{
		{SessionID: "conv-a", Agent: "antigravity", DisplayName: "网关设计", State: apitypes.StateWorking, Cwd: "/work/proj-a", OwnerPID: 4200},
		{SessionID: "conv-b", Agent: "antigravity", DisplayName: "文档整理", State: apitypes.StateDone, Cwd: "/work/proj-b", OwnerPID: 4200},
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("allocate free port: %v", err)
	}
	gwPort := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()

	settings := apitypes.DefaultMCPGatewaySettings()
	settings.DefaultListenPort = gwPort
	settings.CallIdleTimeoutSec = 15
	enabled := true
	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   1,
		MachineID: "m-test",
		Settings:  settings,
		EntryTokens: []apitypes.MCPEntryToken{
			{ID: "tok-1", Name: "default", Token: "secret-test-token", IsDefault: true},
		},
		Upstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:        "docs",
				Scope:     apitypes.MCPScopeGlobal,
				Title:     "Docs",
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       upSrv.URL,
				Enabled:   true,
			},
		},
		DeviceOverride: apitypes.MCPDeviceOverride{
			Enabled: &enabled,
		},
	}

	gw := NewGateway(GatewayOptions{
		MachineID:        "m-test",
		MachineName:      "test-box",
		Platform:         "linux",
		DataDir:          t.TempDir(),
		DisableAutoProbe: true,
		InitialEnvelope:  env,
		AgentSessionProvider: func() []AgentSessionCandidate {
			mu.RLock()
			defer mu.RUnlock()
			return append([]AgentSessionCandidate(nil), cands...)
		},
		PeerPIDResolver: func(_, _ string) (int, []int) {
			return 4200, []int{4200}
		},
	})
	if err := gw.Start(context.Background()); err != nil {
		t.Fatalf("gw.Start failed: %v", err)
	}
	defer func() {
		stopCtx, stopCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer stopCancel()
		_ = gw.DrainAndStop(stopCtx)
	}()

	if res := gw.TestUpstream(context.Background(), "global/docs", 5*time.Second); !res.OK {
		t.Fatalf("TestUpstream failed: %+v", res)
	}

	baseURL := gw.EndpointURL()
	postRPC := func(sessionID, explicitAgentSess string, body map[string]any) (string, *http.Response) {
		raw, _ := json.Marshal(body)
		req, _ := http.NewRequest(http.MethodPost, baseURL, bytes.NewReader(raw))
		req.Header.Set("Authorization", "Bearer secret-test-token")
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		if sessionID != "" {
			req.Header.Set("Mcp-Session-Id", sessionID)
		}
		if explicitAgentSess != "" {
			req.Header.Set("X-Agent-Session-ID", explicitAgentSess)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("HTTP POST failed: %v", err)
		}
		_, _ = io.ReadAll(resp.Body)
		sid := resp.Header.Get("Mcp-Session-Id")
		return sid, resp
	}

	// 1. 握手建连：conv-a 为 working -> 初始关联 conv-a
	mcpSessID, resp := postRPC("", "", map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "initialize",
		"params": map[string]any{
			"protocolVersion": "2025-03-26",
			"clientInfo":      map[string]any{"name": "antigravity-client", "version": "1.0"},
		},
	})
	resp.Body.Close()
	if mcpSessID == "" {
		t.Fatalf("expected non-empty Mcp-Session-Id")
	}

	rep1 := gw.BuildReport()
	if len(rep1.ActiveSessions) != 1 || rep1.ActiveSessions[0].AgentSessionID != "conv-a" {
		t.Fatalf("after init want AgentSessionID=conv-a, got: %+v", rep1.ActiveSessions)
	}

	// 2. 第 1 次调用：归属 conv-a
	_, resp = postRPC(mcpSessID, "", map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "tools/call",
		"params":  map[string]any{"name": "docs__search", "arguments": map[string]any{"query": "a"}},
	})
	resp.Body.Close()

	// 3. 同一连接切到 conv-b 工作：第 2 次调用归属 conv-b，且连接指向同步切换
	mu.Lock()
	cands[0].State = apitypes.StateDone
	cands[1].State = apitypes.StateWorking
	mu.Unlock()

	_, resp = postRPC(mcpSessID, "", map[string]any{
		"jsonrpc": "2.0",
		"id":      3,
		"method":  "tools/call",
		"params":  map[string]any{"name": "docs__search", "arguments": map[string]any{"query": "b"}},
	})
	resp.Body.Close()

	rep2 := gw.BuildReport()
	if len(rep2.ActiveSessions) != 1 || rep2.ActiveSessions[0].AgentSessionID != "conv-b" || rep2.ActiveSessions[0].AgentSessionName != "文档整理" {
		t.Fatalf("after switch want AgentSessionID=conv-b, got: %+v", rep2.ActiveSessions)
	}

	// 4. conv-a 与 conv-b 同时 working 且无路径线索：第 3 次调用保守留空
	mu.Lock()
	cands[0].State = apitypes.StateWorking
	cands[1].State = apitypes.StateWorking
	mu.Unlock()

	_, resp = postRPC(mcpSessID, "", map[string]any{
		"jsonrpc": "2.0",
		"id":      4,
		"method":  "tools/call",
		"params":  map[string]any{"name": "docs__search", "arguments": map[string]any{"query": "ambiguous"}},
	})
	resp.Body.Close()

	// 5. 同时 working 但参数带入 /work/proj-a：第 4 次调用精确归属 conv-a
	_, resp = postRPC(mcpSessID, "", map[string]any{
		"jsonrpc": "2.0",
		"id":      5,
		"method":  "tools/call",
		"params":  map[string]any{"name": "docs__search", "arguments": map[string]any{"project_path": "/work/proj-a/internal"}},
	})
	resp.Body.Close()

	// 6. 显式头最高优先级
	_, resp = postRPC(mcpSessID, "conv-explicit", map[string]any{
		"jsonrpc": "2.0",
		"id":      6,
		"method":  "tools/call",
		"params":  map[string]any{"name": "docs__search", "arguments": map[string]any{"query": "explicit"}},
	})
	resp.Body.Close()

	rep3 := gw.BuildReport()
	if len(rep3.Calls) != 5 {
		t.Fatalf("expected 5 recorded calls, got %d", len(rep3.Calls))
	}
	wantIDs := []string{"conv-a", "conv-b", "", "conv-a", "conv-explicit"}
	for i, want := range wantIDs {
		if rep3.Calls[i].AgentSessionID != want {
			t.Errorf("call[%d] AgentSessionID = %q, want %q", i, rep3.Calls[i].AgentSessionID, want)
		}
	}
}

func TestSessionStoreReapsDeadPIDAndSupersededReconnects(t *testing.T) {
	store := NewSessionStore(
		time.Millisecond,
		func() *EffectiveConfig { return &EffectiveConfig{Version: 1} },
		func() map[string]*UpstreamCatalog { return nil },
		func() map[string]int { return nil },
		nil,
		nil,
	)

	// 1. 对端进程退出后，即便未建立 SSE 流且未满 30 分钟空闲阈值，ReapExpired 也应立刻清理
	sDead := store.RegisterInitializedSession(sessionInitParams{
		ClientName: "antigravity-client",
		AutoMode:   true,
		PeerPID:    41001,
	})
	sAlive := store.RegisterInitializedSession(sessionInitParams{
		ClientName: "antigravity-client",
		AutoMode:   true,
		PeerPID:    41002,
	})
	reaped := store.ReapExpired(&EffectiveConfig{Version: 1}, func(pid int) bool {
		return pid == 41002
	})
	if len(reaped) != 1 || reaped[0] != sDead.ID {
		t.Fatalf("expected dead PID session %q reaped, got %v", sDead.ID, reaped)
	}
	if _, ok := store.Get(sAlive.ID); !ok {
		t.Fatalf("expected alive PID session %q preserved", sAlive.ID)
	}

	// 2. 同一进程并发初始化（10s 宽限期内）保留双连接；超过宽限期的空闲旧连接在重新握手时自动顶替清理
	sTwin := store.RegisterInitializedSession(sessionInitParams{
		ClientName: "antigravity-client",
		AutoMode:   true,
		PeerPID:    41002,
	})
	if store.ActiveCount() != 2 {
		t.Fatalf("expected twin startup connections preserved within grace, got %d", store.ActiveCount())
	}
	sAlive.mu.Lock()
	sAlive.LastActiveAt = time.Now().UTC().Add(-samePIDReconnectGrace - time.Second)
	sAlive.mu.Unlock()

	sNew := store.RegisterInitializedSession(sessionInitParams{
		ClientName: "antigravity-client",
		AutoMode:   true,
		PeerPID:    41002,
	})
	if _, ok := store.Get(sAlive.ID); ok {
		t.Fatalf("expected stale superseded session %q closed on reconnect", sAlive.ID)
	}
	if _, ok := store.Get(sTwin.ID); !ok {
		t.Fatalf("expected fresh sibling session %q preserved", sTwin.ID)
	}
	if _, ok := store.Get(sNew.ID); !ok {
		t.Fatalf("expected newly initialized session %q active", sNew.ID)
	}
}
