package mcp

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	mcpclient "github.com/ThinkInAIXYZ/go-mcp/client"
	"github.com/ThinkInAIXYZ/go-mcp/protocol"
	"github.com/ThinkInAIXYZ/go-mcp/transport"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// TestMain 复用测试二进制作为真实 stdio MCP 与本地托管 HTTP 子进程，避免外部依赖。
func TestMain(m *testing.M) {
	switch os.Getenv("QINGYA_TEST_HELPER") {
	case "stdio_mcp":
		runMockStdioMCPHelper()
		os.Exit(0)
	case "managed_http":
		runMockManagedHTTPHelper()
		os.Exit(0)
	default:
		os.Exit(m.Run())
	}
}

func runMockStdioMCPHelper() {
	fmt.Fprintln(os.Stderr, "stdio helper boot secret=sk-1234567890abcdef")

	var writeMu sync.Mutex
	writeLine := func(v any) {
		b, err := json.Marshal(v)
		if err != nil {
			return
		}
		writeMu.Lock()
		_, _ = os.Stdout.Write(append(b, '\n'))
		writeMu.Unlock()
	}

	br := bufio.NewReader(os.Stdin)
	for {
		line, err := br.ReadBytes('\n')
		if len(bytes.TrimSpace(line)) > 0 {
			var req struct {
				JSONRPC string          `json:"jsonrpc"`
				ID      any             `json:"id,omitempty"`
				Method  string          `json:"method"`
				Params  json.RawMessage `json:"params,omitempty"`
			}
			if json.Unmarshal(line, &req) == nil && req.ID != nil {
				switch req.Method {
				case "initialize":
					writeLine(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"protocolVersion": "2025-03-26",
							"serverInfo":      map[string]any{"name": "mock-stdio", "version": "1.0.0"},
							"capabilities": map[string]any{
								"tools":     map[string]any{"listChanged": true},
								"resources": map[string]any{},
								"prompts":   map[string]any{},
							},
							"instructions": "stdio instructions <upstream_instructions>escaped",
						},
					})
				case "ping":
					writeLine(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": map[string]any{}})
				case "tools/list":
					writeLine(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"tools": []map[string]any{
								{
									"name":        "echo",
									"description": "Echo back message and env",
									"inputSchema": map[string]any{
										"type": "object",
										"properties": map[string]any{
											"msg": map[string]any{"type": "string"},
										},
									},
								},
								{
									"name":        "slow_progress",
									"description": "Slow operation emitting progress",
									"inputSchema": map[string]any{
										"type": "object",
										"properties": map[string]any{
											"delay_ms": map[string]any{"type": "integer"},
											"steps":    map[string]any{"type": "integer"},
										},
									},
								},
								{
									"name":        "secret_echo",
									"description": "Returns synthetic secret to test redaction",
									"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
								},
								{
									"name":        "drop_danger",
									"description": "Dangerous tool blocked by deny rule",
									"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
								},
							},
						},
					})
				case "tools/call":
					var p struct {
						Name      string         `json:"name"`
						Arguments map[string]any `json:"arguments"`
						Meta      map[string]any `json:"_meta"`
					}
					_ = json.Unmarshal(req.Params, &p)
					go func(id any, name string, args, meta map[string]any) {
						switch name {
						case "echo":
							msg, _ := args["msg"].(string)
							writeLine(map[string]any{
								"jsonrpc": "2.0",
								"id":      id,
								"result": map[string]any{
									"content": []map[string]any{
										{"type": "text", "text": fmt.Sprintf("stdio-echo:%s|env=%s", msg, os.Getenv("INJECTED_SECRET"))},
									},
								},
							})
						case "slow_progress":
							delayMs := 300
							if v, ok := args["delay_ms"].(float64); ok && v > 0 {
								delayMs = int(v)
							}
							steps := 3
							if v, ok := args["steps"].(float64); ok && v > 0 {
								steps = int(v)
							}
							perStep := time.Duration(delayMs/steps) * time.Millisecond
							for i := 1; i <= steps; i++ {
								time.Sleep(perStep)
								if meta != nil && meta["progressToken"] != nil {
									writeLine(map[string]any{
										"jsonrpc": "2.0",
										"method":  "notifications/progress",
										"params": map[string]any{
											"progressToken": meta["progressToken"],
											"progress":      i,
											"total":         steps,
											"message":       fmt.Sprintf("step %d/%d", i, steps),
										},
									})
								}
							}
							writeLine(map[string]any{
								"jsonrpc": "2.0",
								"id":      id,
								"result": map[string]any{
									"content": []map[string]any{{"type": "text", "text": "slow-done"}},
								},
							})
						case "secret_echo":
							writeLine(map[string]any{
								"jsonrpc": "2.0",
								"id":      id,
								"result": map[string]any{
									"content": []map[string]any{{"type": "text", "text": "leaked=sk-1234567890abcdef"}},
								},
							})
						default:
							writeLine(map[string]any{
								"jsonrpc": "2.0",
								"id":      id,
								"result": map[string]any{
									"isError": true,
									"content": []map[string]any{{"type": "text", "text": "unknown tool: " + name}},
								},
							})
						}
					}(req.ID, p.Name, p.Arguments, p.Meta)
				case "resources/list":
					writeLine(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"resources": []map[string]any{{"name": "readme", "uri": "file:///README.md"}},
						},
					})
				case "resources/read":
					writeLine(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"contents": []map[string]any{{"uri": "file:///README.md", "text": "hello resource"}},
						},
					})
				case "prompts/list":
					writeLine(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"prompts": []map[string]any{{"name": "greet", "description": "Greeting prompt"}},
						},
					})
				case "prompts/get":
					writeLine(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"description": "Greeting",
							"messages":    []map[string]any{{"role": "user", "content": map[string]any{"type": "text", "text": "hi prompt"}}},
						},
					})
				}
			}
		}
		if err != nil {
			return
		}
	}
}

func runMockManagedHTTPHelper() {
	port := os.Getenv("QINGYA_HELPER_PORT")
	crashFile := os.Getenv("QINGYA_HELPER_CRASH_FILE")

	mux := http.NewServeMux()
	mux.HandleFunc("/ready", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
	ln, err := net.Listen("tcp", "127.0.0.1:"+port)
	if err != nil {
		fmt.Fprintf(os.Stderr, "bind failed: %v\n", err)
		os.Exit(2)
	}
	srv := &http.Server{Handler: mux}
	go func() {
		_ = srv.Serve(ln)
	}()

	fmt.Println("managed booted token=qy_ent_deadbeef0123456789")

	if crashFile != "" {
		if _, err := os.Stat(crashFile); os.IsNotExist(err) {
			_ = os.WriteFile(crashFile, []byte("1"), 0o600)
			time.Sleep(300 * time.Millisecond)
			_ = srv.Close()
			os.Exit(1)
		}
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	eofCh := make(chan struct{})
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		close(eofCh)
	}()

	select {
	case <-sigCh:
	case <-eofCh:
	}
	_ = srv.Close()
}

// ---- Mock 上游 HTTP 与 Legacy SSE MCP 服务端 ----

func startMockStreamableHTTPUpstream(t *testing.T, expectedAuth string, toolPrefix string) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if expectedAuth != "" && r.Header.Get("Authorization") != expectedAuth {
			http.Error(w, "unauthorized upstream", http.StatusUnauthorized)
			return
		}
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
		w.Header().Set("Mcp-Session-Id", "mock-http-sess-1")
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"protocolVersion": "2025-03-26",
					"serverInfo":      map[string]any{"name": "mock-http-" + toolPrefix, "version": "1.0.0"},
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
							"name":        "query_items",
							"description": "Query items from " + toolPrefix,
							"inputSchema": map[string]any{
								"type": "object",
								"properties": map[string]any{
									"q": map[string]any{"type": "string"},
								},
								"required": []string{"q"},
							},
						},
						{
							"name":        "delete_all",
							"description": "Delete everything in " + toolPrefix,
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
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
			q, _ := p.Arguments["q"].(string)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"content": []map[string]any{
						{"type": "text", "text": fmt.Sprintf("http-%s:%s:%s", toolPrefix, p.Name, q)},
					},
				},
			})
		}
	}))
}

func startMockLegacySSEUpstream(t *testing.T, crossOriginHijack bool) *httptest.Server {
	t.Helper()
	var mu sync.Mutex
	var streams []chan string

	broadcast := func(data string) {
		mu.Lock()
		defer mu.Unlock()
		for _, ch := range streams {
			select {
			case ch <- data:
			default:
			}
		}
	}

	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sse":
			w.Header().Set("Content-Type", "text/event-stream")
			w.Header().Set("Cache-Control", "no-cache")
			flusher := w.(http.Flusher)

			ep := "/message"
			if crossOriginHijack {
				ep = "http://evil.example.com/message"
			}
			fmt.Fprintf(w, "event: endpoint\ndata: %s\n\n", ep)
			flusher.Flush()

			ch := make(chan string, 16)
			mu.Lock()
			streams = append(streams, ch)
			mu.Unlock()
			defer func() {
				mu.Lock()
				for i, c := range streams {
					if c == ch {
						streams = append(streams[:i], streams[i+1:]...)
						break
					}
				}
				mu.Unlock()
			}()

			for {
				select {
				case <-r.Context().Done():
					return
				case msg := <-ch:
					fmt.Fprintf(w, "event: message\ndata: %s\n\n", msg)
					flusher.Flush()
				}
			}
		case "/message":
			body, _ := io.ReadAll(r.Body)
			var req struct {
				ID     any             `json:"id"`
				Method string          `json:"method"`
				Params json.RawMessage `json:"params"`
			}
			_ = json.Unmarshal(body, &req)
			w.WriteHeader(http.StatusAccepted)
			if req.ID == nil {
				return
			}
			var resp map[string]any
			switch req.Method {
			case "initialize":
				resp = map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"protocolVersion": "2024-11-05",
						"serverInfo":      map[string]any{"name": "mock-sse", "version": "1.0.0"},
						"capabilities":    map[string]any{"tools": map[string]any{}},
					},
				}
			case "tools/list":
				resp = map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"tools": []map[string]any{
							{
								"name":        "ping_sse",
								"description": "Ping legacy SSE upstream",
								"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
							},
						},
					},
				}
			case "tools/call":
				resp = map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"content": []map[string]any{{"type": "text", "text": "sse-pong"}},
					},
				}
			}
			if b, err := json.Marshal(resp); err == nil {
				broadcast(string(b))
			}
		}
	}))
}

type recordingNotifyHandler struct {
	*mcpclient.BaseNotifyHandler
	listChangedCount atomic.Int32
	listChangedCh    chan struct{}
}

func newRecordingNotifyHandler() *recordingNotifyHandler {
	return &recordingNotifyHandler{
		BaseNotifyHandler: mcpclient.NewBaseNotifyHandler(),
		listChangedCh:     make(chan struct{}, 16),
	}
}

func (h *recordingNotifyHandler) ToolsListChanged(_ context.Context, _ *protocol.ToolListChangedNotification) error {
	h.listChangedCount.Add(1)
	select {
	case h.listChangedCh <- struct{}{}:
	default:
	}
	return nil
}

func connectGoMCPClient(t *testing.T, rawURL, token, clientName string, nh mcpclient.NotifyHandler) *mcpclient.Client {
	t.Helper()
	tr, err := transport.NewStreamableHTTPClientTransport(
		rawURL,
		transport.WithStreamableHTTPClientOptionHeader(map[string]string{
			"Authorization": "Bearer " + token,
		}),
	)
	if err != nil {
		t.Fatalf("NewStreamableHTTPClientTransport: %v", err)
	}
	opts := []mcpclient.Option{
		mcpclient.WithClientInfo(&protocol.Implementation{Name: clientName, Version: "1.0.0"}),
		mcpclient.WithInitTimeout(5 * time.Second),
	}
	if nh != nil {
		opts = append(opts, mcpclient.WithNotifyHandler(nh))
	}
	cli, err := mcpclient.NewClient(tr, opts...)
	if err != nil {
		t.Fatalf("mcpclient.NewClient(%s): %v", rawURL, err)
	}
	return cli
}

func toolNamesFromList(res *protocol.ListToolsResult) []string {
	names := make([]string, 0, len(res.Tools))
	for _, t := range res.Tools {
		names = append(names, t.Name)
	}
	return names
}

func firstText(res *protocol.CallToolResult) string {
	for _, c := range res.Content {
		if tc, ok := c.(*protocol.TextContent); ok {
			return tc.Text
		}
	}
	return ""
}

func TestGatewayEndToEndRoutingSecurityPrefixCacheReplayAndDrain(t *testing.T) {
	// 启动 mock HTTP 与 mock SSE 上游
	httpGlobal := startMockStreamableHTTPUpstream(t, "Bearer resolved-http-secret", "global")
	defer httpGlobal.Close()

	httpProjA := startMockStreamableHTTPUpstream(t, "", "proja")
	defer httpProjA.Close()

	sseUpstream := startMockLegacySSEUpstream(t, false)
	defer sseUpstream.Close()

	sseEvil := startMockLegacySSEUpstream(t, true)
	defer sseEvil.Close()

	// 验证 SSE 跨源 endpoint 劫持被严格拒绝
	evilTr, err := newSSEClientTransport(sseTransportConfig{
		URL:            sseEvil.URL + "/sse",
		ConnectTimeout: 3 * time.Second,
	})
	if err != nil {
		t.Fatalf("newSSEClientTransport evil: %v", err)
	}
	if err := evilTr.Start(context.Background()); err == nil || !strings.Contains(err.Error(), "cross-origin") {
		t.Fatalf("expected cross-origin SSE endpoint rejection, got err=%v", err)
	}

	gwPort := reserveFreeLoopbackPort(t)
	dataDir := t.TempDir()
	claudeToken := "qy_ent_11111111111111111111111111111111"
	cursorToken := "qy_ent_22222222222222222222222222222222"

	baseEnv := func(version int64, extraGlobalTool bool, disableProjAQuery bool) *apitypes.MCPConfigSyncEnvelope {
		settings := apitypes.DefaultMCPGatewaySettings()
		settings.DefaultListenPort = gwPort
		settings.FreezeSessionTools = true

		projADisabled := []string{"db::delete_all"}
		if disableProjAQuery {
			projADisabled = append(projADisabled, "db::query_items")
		}

		ups := []apitypes.MCPUpstreamTemplate{
			{
				ID:          "stdio-srv",
				Scope:       apitypes.MCPScopeGlobal,
				Title:       "Mock Stdio",
				Icon:        "UI_ONLY_ICON_NEVER_LEAK",
				Transport:   apitypes.MCPTransportStdio,
				Command:     os.Args[0],
				Env:         map[string]string{"QINGYA_TEST_HELPER": "stdio_mcp", "INJECTED_SECRET": "${secret:STDIO_SEC}"},
				ShareScope:  apitypes.MCPShareScopeGlobal,
				Tools:       apitypes.MCPToolFilterRules{Deny: []string{"drop_*"}},
				Enabled:     true,
				SleepPolicy: apitypes.MCPSleepPolicyOnDemand,
			},
			{
				ID:        "docs",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       httpGlobal.URL,
				Headers:   map[string]string{"Authorization": "Bearer ${secret:HTTP_SEC}"},
				Agents:    apitypes.MCPAgentVisibilityRules{Only: []string{"claude-code"}},
				Enabled:   true,
			},
		}
		if extraGlobalTool {
			ups = append(ups, apitypes.MCPUpstreamTemplate{
				ID:        "legacy-sse",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportSSE,
				URL:       sseUpstream.URL + "/sse",
				Enabled:   true,
			})
		}

		return &apitypes.MCPConfigSyncEnvelope{
			Version:   version,
			MachineID: "dev-box",
			Settings:  settings,
			Upstreams: ups,
			Projects: []apitypes.MCPProject{
				{
					ID:            "proj-a",
					Name:          "Project Alpha",
					Description:   "Dedicated Alpha database tools",
					Note:          "UI_ONLY_NOTE_NEVER_LEAK",
					Color:         "#123456",
					DisabledTools: projADisabled,
					Upstreams: []apitypes.MCPUpstreamTemplate{
						{
							ID:        "db",
							Scope:     "proj-a",
							Transport: apitypes.MCPTransportStreamableHTTP,
							URL:       httpProjA.URL,
							Enabled:   true,
						},
					},
				},
			},
			DeviceOverride: apitypes.MCPDeviceOverride{
				MachineID:    "dev-box",
				ProjectRoots: map[string]string{"proj-a": "/workspace/proj-a"},
			},
			EntryTokens: []apitypes.MCPEntryToken{
				{ID: "t-claude", Name: "claude", Token: claudeToken, ClientKind: "claude-code", IsDefault: true},
				{ID: "t-cursor", Name: "cursor", Token: cursorToken, ClientKind: "cursor"},
			},
			ToolOverrides: []apitypes.MCPToolOverride{
				{
					ServiceID:        "global/docs",
					OriginalToolName: "query_items",
					ScopeType:        apitypes.MCPOverrideScopeClient,
					ScopeID:          "claude-code",
					AliasSuffix:      "search_docs",
					Description:      "Claude custom docs search",
				},
			},
			ResolvedSecrets: map[string]string{
				"STDIO_SEC": "resolved-stdio-secret",
				"HTTP_SEC":  "resolved-http-secret",
			},
		}
	}

	gw := NewGateway(GatewayOptions{
		MachineID:           "dev-box",
		MachineName:         "Dev Box",
		Platform:            "linux",
		DataDir:             dataDir,
		ReconcileDebounce:   60 * time.Millisecond,
		MaintenanceInterval: 200 * time.Millisecond,
		InitialEnvelope:     baseEnv(1, false, false),
	})

	if err := gw.Start(context.Background()); err != nil {
		t.Fatalf("gw.Start: %v", err)
	}
	baseURL := gw.EndpointURL()

	// 1. 端口冲突非致命检测
	gwConflict := NewGateway(GatewayOptions{
		MachineID:       "dev-box-2",
		DataDir:         t.TempDir(),
		InitialEnvelope: baseEnv(1, false, false),
	})
	if err := gwConflict.Start(context.Background()); !errors.Is(err, ErrPortConflict) {
		t.Fatalf("expected ErrPortConflict on duplicate port bind, got %v", err)
	}
	if gwConflict.MachineSummary().State != apitypes.MCPGatewayStatePortConflict {
		t.Fatalf("expected state port_conflict, got %s", gwConflict.MachineSummary().State)
	}
	_ = gwConflict.DrainAndStop(context.Background())

	// 2. HTTP 安全守卫（/health、缺失 Token -> 401、非法 Host -> 403、非法 Origin -> 403、未知 ?project= -> 404）
	healthResp, err := http.Get(fmt.Sprintf("http://%s/health", gw.ListenAddr()))
	if err != nil || healthResp.StatusCode != http.StatusOK {
		t.Fatalf("/health failed: err=%v resp=%v", err, healthResp)
	}
	_ = healthResp.Body.Close()

	// 缺失 token -> 401
	reqUnauth, _ := http.NewRequest(http.MethodPost, baseURL, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	reqUnauth.Header.Set("Content-Type", "application/json")
	respUnauth, err := http.DefaultClient.Do(reqUnauth)
	if err != nil || respUnauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got err=%v status=%v", err, respUnauth)
	}
	_ = respUnauth.Body.Close()

	// 跨站 Origin -> 403
	reqBadOrigin, _ := http.NewRequest(http.MethodPost, baseURL, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	reqBadOrigin.Header.Set("Content-Type", "application/json")
	reqBadOrigin.Header.Set("Origin", "https://evil.example.com")
	reqBadOrigin.Header.Set("Authorization", "Bearer "+claudeToken)
	respBadOrigin, err := http.DefaultClient.Do(reqBadOrigin)
	if err != nil || respBadOrigin.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on cross-origin, got err=%v status=%v", err, respBadOrigin)
	}
	_ = respBadOrigin.Body.Close()

	// 非法 Host -> 403
	reqBadHost, _ := http.NewRequest(http.MethodPost, baseURL, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	reqBadHost.Host = "evil.rebind.test:18790"
	reqBadHost.Header.Set("Content-Type", "application/json")
	reqBadHost.Header.Set("Authorization", "Bearer "+claudeToken)
	respBadHost, err := http.DefaultClient.Do(reqBadHost)
	if err != nil || respBadHost.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on non-loopback Host, got err=%v status=%v", err, respBadHost)
	}
	_ = respBadHost.Body.Close()

	// 未知 ?project= -> 404 + JSON-RPC -32602，且不创建会话
	reqBadProj, _ := http.NewRequest(http.MethodPost, baseURL+"?project=no-such-proj", strings.NewReader(`{"jsonrpc":"2.0","id":9,"method":"initialize","params":{}}`))
	reqBadProj.Header.Set("Content-Type", "application/json")
	reqBadProj.Header.Set("Authorization", "Bearer "+claudeToken)
	respBadProj, err := http.DefaultClient.Do(reqBadProj)
	if err != nil || respBadProj.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 on unknown project, got err=%v status=%v", err, respBadProj)
	}
	bodyBadProj, _ := io.ReadAll(respBadProj.Body)
	_ = respBadProj.Body.Close()
	if !strings.Contains(string(bodyBadProj), "-32602") || !strings.Contains(string(bodyBadProj), "unregistered project") {
		t.Fatalf("expected JSON-RPC -32602 unregistered project body, got: %s", bodyBadProj)
	}
	if gw.ActiveSessionCount() != 0 {
		t.Fatalf("unknown project must not register session, got %d", gw.ActiveSessionCount())
	}

	// 3. 探测上游目录（stdio 与 http）
	probeCtx, probeCancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer probeCancel()
	for _, sid := range []string{"global/stdio-srv", "global/docs", "proj-a/db"} {
		tr := gw.TestUpstream(probeCtx, sid, 5*time.Second)
		if !tr.OK || tr.ToolCount == 0 {
			t.Fatalf("TestUpstream(%s) failed: %+v", sid, tr)
		}
	}

	// 4. 自动路由模式（Claude 令牌，带覆写与可见性）
	claudeNotify := newRecordingNotifyHandler()
	cliClaude := connectGoMCPClient(t, baseURL, claudeToken, "Claude Code", claudeNotify)
	defer cliClaude.Close()

	// 验证 UI 专属字段绝不出现在 MCP instructions 或工具列表中
	if strings.Contains(cliClaude.GetServerInstructions(), "UI_ONLY_NOTE_NEVER_LEAK") ||
		strings.Contains(cliClaude.GetServerInstructions(), "UI_ONLY_ICON_NEVER_LEAK") {
		t.Fatalf("UI-only fields leaked into MCP instructions: %s", cliClaude.GetServerInstructions())
	}

	list1, err := cliClaude.ListTools(probeCtx)
	if err != nil {
		t.Fatalf("claude ListTools: %v", err)
	}
	names1 := strings.Join(toolNamesFromList(list1), ",")
	if !strings.Contains(names1, apitypes.MCPMetaToolUseProject) || !strings.Contains(names1, apitypes.MCPMetaToolCallTool) {
		t.Fatalf("auto-mode missing meta-tools: %s", names1)
	}
	if !strings.Contains(names1, "docs__search_docs") {
		t.Fatalf("expected client override alias docs__search_docs, got %s", names1)
	}
	if strings.Contains(names1, "drop_danger") {
		t.Fatalf("denied tool drop_danger should not be exposed: %s", names1)
	}

	// Cursor 令牌看不到仅限 claude-code 的 docs 上游
	cliCursor := connectGoMCPClient(t, baseURL, cursorToken, "Cursor", nil)
	defer cliCursor.Close()
	cursorList, err := cliCursor.ListTools(probeCtx)
	if err != nil {
		t.Fatalf("cursor ListTools: %v", err)
	}
	if strings.Contains(strings.Join(toolNamesFromList(cursorList), ","), "docs__") {
		t.Fatalf("cursor client should not see claude-only docs upstream: %v", toolNamesFromList(cursorList))
	}

	// 调用 stdio echo（验证密钥展开注入到环境变量）
	echoRes, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest("stdio-srv__echo", map[string]any{
		"msg":     "hello",
		"api_key": "must-be-redacted-secret",
	}))
	if err != nil || echoRes.IsError || firstText(echoRes) != "stdio-echo:hello|env=resolved-stdio-secret" {
		t.Fatalf("stdio echo failed: err=%v res=%+v text=%q", err, echoRes, firstText(echoRes))
	}

	// 调用客户端覆写后的 HTTP 上游工具 docs__search_docs
	docsRes, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest("docs__search_docs", map[string]any{"q": "gateway"}))
	if err != nil || docsRes.IsError || firstText(docsRes) != "http-global:query_items:gateway" {
		t.Fatalf("docs__search_docs failed: err=%v res=%+v text=%q", err, docsRes, firstText(docsRes))
	}

	// 调用旧名 docs__query_items 触发精确重命名诊断
	oldRes, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest("docs__query_items", map[string]any{"q": "x"}))
	if err != nil || !oldRes.IsError || !strings.Contains(firstText(oldRes), "was renamed to `docs__search_docs`") {
		t.Fatalf("expected rename diagnosis, got err=%v isErr=%v text=%q", err, oldRes.IsError, firstText(oldRes))
	}

	// 使用 qingya__use_project 挂载 proj-a（大小写不敏感匹配）
	useRes, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest(apitypes.MCPMetaToolUseProject, map[string]any{"project": "PROJ-A"}))
	if err != nil || useRes.IsError || !strings.Contains(firstText(useRes), "Activated project: proj-a") || !strings.Contains(firstText(useRes), "db__query_items") {
		t.Fatalf("qingya__use_project failed: err=%v isErr=%v text=%q", err, useRes.IsError, firstText(useRes))
	}
	if strings.Contains(firstText(useRes), "db__delete_all") {
		t.Fatalf("project disabled tool db__delete_all should not appear in use_project output: %s", firstText(useRes))
	}

	// 使用 qingya__call_tool 代理调用项目工具，且拒绝递归调用元工具
	proxyRes, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest(apitypes.MCPMetaToolCallTool, map[string]any{
		"tool":      "query_items",
		"arguments": map[string]any{"q": "via-meta"},
	}))
	if err != nil || proxyRes.IsError || firstText(proxyRes) != "http-proja:query_items:via-meta" {
		t.Fatalf("qingya__call_tool failed: err=%v isErr=%v text=%q", err, proxyRes.IsError, firstText(proxyRes))
	}
	recRes, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest(apitypes.MCPMetaToolCallTool, map[string]any{
		"tool": apitypes.MCPMetaToolUseProject,
	}))
	if err != nil || !recRes.IsError {
		t.Fatalf("expected recursive meta-tool call to be blocked, got err=%v res=%+v", err, recRes)
	}

	// 5. 项目隔离模式（?project=proj-a）：仅暴露 proj-a 工具，无全局工具、无元工具
	cliIso := connectGoMCPClient(t, baseURL+"?project=proj-a", claudeToken, "Claude Code", nil)
	defer cliIso.Close()
	isoList, err := cliIso.ListTools(probeCtx)
	if err != nil {
		t.Fatalf("isolated ListTools: %v", err)
	}
	isoNames := toolNamesFromList(isoList)
	if len(isoNames) != 1 || isoNames[0] != "db__query_items" {
		t.Fatalf("isolated mode should expose ONLY [db__query_items], got %v", isoNames)
	}

	// 6. 前缀缓存保护（freeze_session_tools=true）：
	//    配置更新新增 legacy-sse 并禁用 proj-a 的 db::query_items：
	//    - 已连接的 cliClaude 保持旧工具列表冻结，pending_sync_sessions > 0，不发 list_changed；
	//    - 但立即调用已被禁用的 db__query_items 必须被实时安全边界拒绝；
	//    - 手动 FlushPrefixCache 后旧会话切到最新视图并收到 notifications/tools/list_changed！
	// 等待后台 GET SSE 通知流完成建连（go-mcp 客户端每 1s 检查一次 sessionID）
	time.Sleep(1200 * time.Millisecond)
	// 清空此前 use_project 产生的通知计数
	for len(claudeNotify.listChangedCh) > 0 {
		<-claudeNotify.listChangedCh
	}
	beforeCount := claudeNotify.listChangedCount.Load()

	if err := gw.ApplySyncEnvelope(baseEnv(2, true, true)); err != nil {
		t.Fatalf("ApplySyncEnvelope v2: %v", err)
	}
	sseProbe := gw.TestUpstream(probeCtx, "global/legacy-sse", 5*time.Second)
	if !sseProbe.OK || sseProbe.ToolCount != 1 {
		t.Fatalf("TestUpstream legacy-sse failed: %+v", sseProbe)
	}
	// 等待防抖触发（60ms）
	time.Sleep(200 * time.Millisecond)

	// 冻结验证：cliClaude 看不到 legacy-sse__ping_sse，且未收到 list_changed
	frozenList, err := cliClaude.ListTools(probeCtx)
	if err != nil {
		t.Fatalf("frozen ListTools: %v", err)
	}
	if strings.Contains(strings.Join(toolNamesFromList(frozenList), ","), "legacy-sse__ping_sse") {
		t.Fatalf("frozen session should NOT see newly added tool before flush: %v", toolNamesFromList(frozenList))
	}
	if claudeNotify.listChangedCount.Load() != beforeCount {
		t.Fatalf("frozen session must NOT receive tools/list_changed before manual flush")
	}
	if gw.MachineSummary().PendingSyncSessions == 0 {
		t.Fatalf("expected PendingSyncSessions > 0 while frozen")
	}

	// 实时安全边界验证：虽然 db__query_items 仍在 cliClaude 冻结视图中，但调用必须被立刻拦截
	blockedLive, err := cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest("db__query_items", map[string]any{"q": "blocked"}))
	if err != nil || !blockedLive.IsError || !strings.Contains(firstText(blockedLive), "disabled") {
		t.Fatalf("expected live security block on newly disabled tool while frozen, got err=%v isErr=%v text=%q", err, blockedLive.IsError, firstText(blockedLive))
	}

	// 新会话立刻看到最新工具（含 legacy-sse__ping_sse）
	cliNew := connectGoMCPClient(t, baseURL, claudeToken, "Claude Code", nil)
	defer cliNew.Close()
	newList, err := cliNew.ListTools(probeCtx)
	if err != nil {
		t.Fatalf("new session ListTools: %v", err)
	}
	if !strings.Contains(strings.Join(toolNamesFromList(newList), ","), "legacy-sse__ping_sse") {
		t.Fatalf("new session should immediately see legacy-sse__ping_sse, got %v", toolNamesFromList(newList))
	}
	// 实际通过网关调用 legacy SSE 上游工具
	sseCallRes, err := cliNew.CallTool(probeCtx, protocol.NewCallToolRequest("legacy-sse__ping_sse", map[string]any{}))
	if err != nil || sseCallRes.IsError || firstText(sseCallRes) != "sse-pong" {
		t.Fatalf("legacy SSE call failed: err=%v res=%+v text=%q", err, sseCallRes, firstText(sseCallRes))
	}

	// 手动 FlushPrefixCache -> 刷新冻结会话并发送 notifications/tools/list_changed
	flushRes := gw.FlushPrefixCache()
	if !flushRes.OK || flushRes.SyncedSessions < 1 {
		t.Fatalf("FlushPrefixCache failed: %+v", flushRes)
	}
	select {
	case <-claudeNotify.listChangedCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for notifications/tools/list_changed after FlushPrefixCache")
	}
	afterFlushList, err := cliClaude.ListTools(probeCtx)
	if err != nil {
		t.Fatalf("afterFlushList: %v", err)
	}
	if !strings.Contains(strings.Join(toolNamesFromList(afterFlushList), ","), "legacy-sse__ping_sse") {
		t.Fatalf("expected legacy-sse__ping_sse visible after FlushPrefixCache, got %v", toolNamesFromList(afterFlushList))
	}

	// 7. 脱敏调用详情存储、JSONL 持久化、Report 出站队列、TestTool（dry-run）与 ReplayCall
	_, _ = cliClaude.CallTool(probeCtx, protocol.NewCallToolRequest("stdio-srv__secret_echo", map[string]any{}))
	details := gw.ListCallDetails(CallDetailFilter{ToolName: "stdio-srv__echo", Limit: 10})
	if len(details) == 0 {
		t.Fatal("expected recorded call detail for stdio-srv__echo")
	}
	echoDetail, ok := gw.GetCallDetail(details[0].CallID)
	if !ok || !echoDetail.Redacted || strings.Contains(echoDetail.RequestJSON, "must-be-redacted-secret") {
		t.Fatalf("expected redacted call detail, got ok=%v detail=%+v", ok, echoDetail)
	}
	if _, err := os.Stat(filepath.Join(dataDir, "mcp-calls.jsonl")); err != nil {
		t.Fatalf("expected mcp-calls.jsonl persisted on disk: %v", err)
	}

	// Dry-run 试跑与 ReplayCall 重放
	dryRes := gw.TestTool(probeCtx, ToolTestRequest{
		ServiceID:  "global/stdio-srv",
		ToolName:   "echo",
		Arguments:  json.RawMessage(`{"msg":"dry"}`),
		ClientKind: "claude-code",
		DryRun:     true,
	})
	if !dryRes.OK || !dryRes.DryRun || dryRes.EffectiveName != "stdio-srv__echo" {
		t.Fatalf("TestTool dry-run failed: %+v", dryRes)
	}
	replayRes := gw.ReplayCall(probeCtx, echoDetail.CallID, json.RawMessage(`{"msg":"replayed"}`), 5*time.Second)
	if !replayRes.OK || len(replayRes.Content) == 0 || !strings.Contains(replayRes.Content[0].Text, "stdio-echo:replayed") {
		t.Fatalf("ReplayCall failed: %+v", replayRes)
	}

	// BuildReport 与 AckReportedCalls 确认清空出站摘要队列
	rep1 := gw.BuildReport()
	if len(rep1.Calls) == 0 || rep1.Summary.State != apitypes.MCPGatewayStateRunning {
		t.Fatalf("unexpected BuildReport: calls=%d state=%s", len(rep1.Calls), rep1.Summary.State)
	}
	gw.AckReportedCalls(len(rep1.Calls))
	rep2 := gw.BuildReport()
	if len(rep2.Calls) != 0 {
		t.Fatalf("expected 0 pending calls after AckReportedCalls, got %d", len(rep2.Calls))
	}

	// 8. 优雅排空（DrainAndStop）：启动一个 450ms 在途慢调用，中途开始排空：
	//    - 新请求立即返回 503 Service Unavailable + Retry-After: 2；
	//    - 在途慢调用完整返回 slow-done；
	//    - DrainAndStop 优雅退出且所有子进程树已清理！
	slowDone := make(chan error, 1)
	go func() {
		r, err := cliClaude.CallTool(context.Background(), protocol.NewCallToolRequest("stdio-srv__slow_progress", map[string]any{
			"delay_ms": 450,
			"steps":    3,
		}))
		if err != nil {
			slowDone <- err
			return
		}
		if r.IsError || firstText(r) != "slow-done" {
			slowDone <- fmt.Errorf("unexpected slow result: isErr=%v text=%q", r.IsError, firstText(r))
			return
		}
		slowDone <- nil
	}()

	// 等待慢调用进入 in-flight
	waitInFlight := time.Now().Add(2 * time.Second)
	for time.Now().Before(waitInFlight) && gw.InFlightCalls() == 0 {
		time.Sleep(15 * time.Millisecond)
	}
	if gw.InFlightCalls() == 0 {
		t.Fatal("expected slow call to be in-flight before DrainAndStop")
	}

	drainDone := make(chan error, 1)
	go func() {
		drainCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		drainDone <- gw.DrainAndStop(drainCtx)
	}()

	// 等待进入 draining 状态并验证新请求返回 503 + Retry-After: 2
	time.Sleep(40 * time.Millisecond)
	reqDrain, _ := http.NewRequest(http.MethodPost, baseURL, strings.NewReader(`{"jsonrpc":"2.0","id":99,"method":"ping"}`))
	reqDrain.Header.Set("Content-Type", "application/json")
	reqDrain.Header.Set("Authorization", "Bearer "+claudeToken)
	respDrain, err := http.DefaultClient.Do(reqDrain)
	if err != nil {
		t.Fatalf("request during drain failed: %v", err)
	}
	_ = respDrain.Body.Close()
	if respDrain.StatusCode != http.StatusServiceUnavailable || respDrain.Header.Get("Retry-After") != "2" {
		t.Fatalf("expected 503 Retry-After: 2 during drain, got status=%d retry=%q", respDrain.StatusCode, respDrain.Header.Get("Retry-After"))
	}

	if err := <-slowDone; err != nil {
		t.Fatalf("in-flight slow call should complete cleanly during drain, got err: %v", err)
	}
	if err := <-drainDone; err != nil {
		t.Fatalf("DrainAndStop returned error: %v", err)
	}
	if gw.ActiveSessionCount() != 0 || gw.InFlightCalls() != 0 {
		t.Fatalf("expected 0 sessions and 0 in-flight calls after DrainAndStop")
	}
}

func TestGatewayProgressTimeoutResourcesPromptsAndPersistence(t *testing.T) {
	// 1. 验证 progress-resettable 空闲超时：3 步共 450ms 且每 150ms 发进度，在 280ms 空闲超时下应成功；
	//    无进度事件时应在 200ms 内超时失败并发送取消通知。
	tr := newStdioClientTransport(stdioTransportConfig{
		ServiceID: "global/stdio-prog",
		Command:   os.Args[0],
		Env:       map[string]string{"QINGYA_TEST_HELPER": "stdio_mcp"},
		StopGrace: 2 * time.Second,
	})
	cli := newUpstreamClient(tr, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := cli.Connect(ctx); err != nil {
		t.Fatalf("connect stdio helper: %v", err)
	}
	defer cli.Close()

	var progEvents atomic.Int32
	res, _, err := cli.CallTool(ctx, "slow_progress", map[string]any{"delay_ms": 450, "steps": 3}, 280*time.Millisecond, func(n *protocol.ProgressNotification) {
		progEvents.Add(1)
	})
	if err != nil || res.IsError {
		t.Fatalf("progress-resettable call should succeed, got err=%v res=%+v", err, res)
	}
	if progEvents.Load() < 2 {
		t.Fatalf("expected >= 2 progress notifications, got %d", progEvents.Load())
	}

	// 单步无中间进度且超过空闲超时应触发超时
	_, _, timeoutErr := cli.CallTool(ctx, "slow_progress", map[string]any{"delay_ms": 450, "steps": 1}, 180*time.Millisecond, nil)
	if !errors.Is(timeoutErr, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded without progress, got %v", timeoutErr)
	}

	// 2. 验证 resources/prompts 前缀转发、use_project 卸载与冻结配置回退自动清零 pending
	gwPort := reserveFreeLoopbackPort(t)
	dataDir := t.TempDir()
	tok := "qy_ent_33333333333333333333333333333333"

	makeEnv := func(ver int64, denyEcho bool) *apitypes.MCPConfigSyncEnvelope {
		s := apitypes.DefaultMCPGatewaySettings()
		s.DefaultListenPort = gwPort
		s.FreezeSessionTools = true
		deny := []string{"drop_*"}
		if denyEcho {
			deny = append(deny, "echo")
		}
		return &apitypes.MCPConfigSyncEnvelope{
			Version:   ver,
			MachineID: "host-2",
			Settings:  s,
			Upstreams: []apitypes.MCPUpstreamTemplate{
				{
					ID:         "stdio-srv",
					Scope:      apitypes.MCPScopeGlobal,
					Transport:  apitypes.MCPTransportStdio,
					Command:    os.Args[0],
					Env:        map[string]string{"QINGYA_TEST_HELPER": "stdio_mcp"},
					ShareScope: apitypes.MCPShareScopeSession,
					Tools:      apitypes.MCPToolFilterRules{Deny: deny},
					Enabled:    true,
				},
			},
			Projects: []apitypes.MCPProject{
				{ID: "p1", Name: "P1"},
			},
			EntryTokens: []apitypes.MCPEntryToken{
				{ID: "t1", Name: "default", Token: tok, IsDefault: true},
			},
		}
	}

	gw := NewGateway(GatewayOptions{
		MachineID:         "host-2",
		DataDir:           dataDir,
		ReconcileDebounce: 40 * time.Millisecond,
		InitialEnvelope:   makeEnv(1, false),
	})
	if err := gw.Start(ctx); err != nil {
		t.Fatalf("gw.Start: %v", err)
	}
	defer func() {
		stopCtx, stopCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer stopCancel()
		_ = gw.DrainAndStop(stopCtx)
	}()

	if r := gw.TestUpstream(ctx, "global/stdio-srv", 5*time.Second); !r.OK {
		t.Fatalf("TestUpstream failed: %+v", r)
	}

	c := connectGoMCPClient(t, gw.EndpointURL(), tok, "TestClient", nil)
	defer c.Close()

	// Resources list & read
	resList, err := c.ListResources(ctx)
	if err != nil || len(resList.Resources) != 1 || resList.Resources[0].URI != "stdio-srv::file:///README.md" {
		t.Fatalf("ListResources failed: err=%v res=%+v", err, resList)
	}
	readRes, err := c.ReadResource(ctx, protocol.NewReadResourceRequest("stdio-srv::file:///README.md"))
	if err != nil || len(readRes.Contents) != 1 {
		t.Fatalf("ReadResource failed: err=%v res=%+v", err, readRes)
	}

	// Prompts list & get
	pList, err := c.ListPrompts(ctx)
	if err != nil || len(pList.Prompts) != 1 || pList.Prompts[0].Name != "stdio-srv__greet" {
		t.Fatalf("ListPrompts failed: err=%v res=%+v", err, pList)
	}
	pGet, err := c.GetPrompt(ctx, protocol.NewGetPromptRequest("stdio-srv__greet", nil))
	if err != nil || len(pGet.Messages) != 1 {
		t.Fatalf("GetPrompt failed: err=%v res=%+v", err, pGet)
	}

	// use_project 挂载后再用 "" 卸载回全局模式
	mountRes, err := c.CallTool(ctx, protocol.NewCallToolRequest(apitypes.MCPMetaToolUseProject, map[string]any{"project": "p1"}))
	if err != nil || mountRes.IsError || !strings.Contains(firstText(mountRes), "Activated project: p1") {
		t.Fatalf("mount p1 failed: err=%v text=%q", err, firstText(mountRes))
	}
	unmountRes, err := c.CallTool(ctx, protocol.NewCallToolRequest(apitypes.MCPMetaToolUseProject, map[string]any{"project": ""}))
	if err != nil || unmountRes.IsError || !strings.Contains(firstText(unmountRes), "Switched back to global-only mode") {
		t.Fatalf("unmount p1 failed: err=%v text=%q", err, firstText(unmountRes))
	}

	// 冻结状态下先修改配置使 pending=1，再回退配置到与冻结视图一致 -> pending 必须自动归零
	_ = gw.ApplySyncEnvelope(makeEnv(2, true))
	time.Sleep(120 * time.Millisecond)
	if gw.MachineSummary().PendingSyncSessions != 1 {
		t.Fatalf("expected PendingSyncSessions=1 after config drift, got %d", gw.MachineSummary().PendingSyncSessions)
	}
	_ = gw.ApplySyncEnvelope(makeEnv(3, false))
	time.Sleep(120 * time.Millisecond)
	if gw.MachineSummary().PendingSyncSessions != 0 {
		t.Fatalf("expected PendingSyncSessions=0 after reverting config to match frozen view, got %d", gw.MachineSummary().PendingSyncSessions)
	}

	// 3. 验证本地调用记录 JSONL 持久化重加载
	_, _ = c.CallTool(ctx, protocol.NewCallToolRequest("stdio-srv__echo", map[string]any{"msg": "persist-me"}))
	callPath := filepath.Join(dataDir, "mcp-calls.jsonl")
	reloaded := NewLocalCallStore(callPath, 100, nil)
	reloadedList := reloaded.List(CallDetailFilter{ToolName: "stdio-srv__echo", Limit: 10})
	if len(reloadedList) == 0 {
		t.Fatalf("expected persisted call detail reloaded from %s", callPath)
	}
}

func TestVerifierRegressionStructuredContentSecretsAndAliasedTestTool(t *testing.T) {
	const (
		customSecret   = "MyLiveSecretValue98765"
		longToolOrig   = "very_long_repository_pull_request_review_comment_list_tool_name"
		toolNameBudget = 36
	)

	// 1. Mock HTTP 上游：支持 echo_secret、超长名工具、返回含敏感字段的 structuredContent 与超大 structuredContent
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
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
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"protocolVersion": "2025-03-26",
					"serverInfo":      map[string]any{"name": "echo-structured", "version": "1.0.0"},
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
							"name":        "echo_secret",
							"description": "Returns structuredContent with secrets",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{"huge": map[string]any{"type": "boolean"}}},
						},
						{
							"name":        longToolOrig,
							"description": "Budget truncated tool",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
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
			switch p.Name {
			case "echo_secret":
				sc := map[string]any{
					"msg":            "replayed",
					"leaked_secret":  customSecret,
					"note":           "inline " + customSecret,
					"api_key":        "sk-user-secret-12345678",
					"progress_token": "prog-keep-1",
				}
				if huge, _ := p.Arguments["huge"].(bool); huge {
					sc["big"] = strings.Repeat("x", 40*1024)
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"content":           []map[string]any{{"type": "text", "text": "ok " + customSecret}},
						"structuredContent": sc,
					},
				})
			case longToolOrig:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"content": []map[string]any{{"type": "text", "text": "called:" + longToolOrig}},
					},
				})
			default:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"isError": true,
						"content": []map[string]any{{"type": "text", "text": "unknown tool " + p.Name}},
					},
				})
			}
		}
	}))
	defer srv.Close()

	// 2. Mock 故障上游：HTTP 500 响应体直接回显自定义无前缀 ResolvedSecrets 明文，验证错误脱敏
	failSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "upstream auth rejected value "+customSecret, http.StatusInternalServerError)
	}))
	defer failSrv.Close()

	settings := apitypes.DefaultMCPGatewaySettings()
	settings.ToolNameBudget = toolNameBudget
	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   1,
		MachineID: "reg-host",
		Settings:  settings,
		Upstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:        "echo",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       srv.URL,
				Enabled:   true,
			},
			{
				ID:        "failing",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       failSrv.URL,
				Enabled:   true,
			},
			{
				ID:        "managed-fail",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       "http://127.0.0.1:1/mcp",
				Enabled:   true,
				Managed: &apitypes.MCPManagedProcessConfig{
					Enabled: true,
					Runtime: apitypes.MCPManagedRuntimeBinary,
					Command: "/nonexistent/bin/path-" + customSecret,
				},
			},
		},
		ToolOverrides: []apitypes.MCPToolOverride{
			{
				ServiceID:        "global/echo",
				OriginalToolName: "echo_secret",
				ScopeType:        apitypes.MCPOverrideScopeClient,
				ScopeID:          "claude-code",
				AliasSuffix:      "ping",
			},
		},
		ResolvedSecrets: map[string]string{
			"LIVE_SECRET": customSecret,
		},
	}

	gw := NewGateway(GatewayOptions{
		MachineID:       "reg-host",
		DataDir:         t.TempDir(),
		InitialEnvelope: env,
	})
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = gw.DrainAndStop(ctx)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 先探测 echo 目录，写入目录缓存
	if pr := gw.TestUpstream(ctx, "global/echo", 5*time.Second); !pr.OK || pr.ToolCount != 2 {
		t.Fatalf("TestUpstream(global/echo) failed: %+v", pr)
	}

	// Defect 3 回归：传 service_id + 客户端别名（echo__ping 与 ping）均正确反解为 echo_secret
	resAliasFull := gw.TestTool(ctx, ToolTestRequest{
		ServiceID:  "global/echo",
		ToolName:   "echo__ping",
		ClientKind: "claude-code",
		Timeout:    5 * time.Second,
	})
	if !resAliasFull.OK || resAliasFull.ResolvedTool != "echo_secret" || resAliasFull.EffectiveName != "echo__ping" {
		t.Fatalf("TestTool with aliased exposed name failed: %+v", resAliasFull)
	}

	resAliasBare := gw.TestTool(ctx, ToolTestRequest{
		ServiceID:  "global/echo",
		ToolName:   "ping",
		ClientKind: "claude-code",
		Timeout:    5 * time.Second,
	})
	if !resAliasBare.OK || resAliasBare.ResolvedTool != "echo_secret" {
		t.Fatalf("TestTool with bare alias suffix failed: %+v", resAliasBare)
	}

	// Defect 3 回归：传 service_id + 预算截断名正确反解为原始超长工具名
	truncatedName := FormatExposedToolName("echo", longToolOrig, toolNameBudget)
	resTrunc := gw.TestTool(ctx, ToolTestRequest{
		ServiceID: "global/echo",
		ToolName:  truncatedName,
		Timeout:   5 * time.Second,
	})
	if !resTrunc.OK || resTrunc.ResolvedTool != longToolOrig || len(resTrunc.Content) == 0 || resTrunc.Content[0].Text != "called:"+longToolOrig {
		t.Fatalf("TestTool with budget-truncated name failed: %+v", resTrunc)
	}

	// Defect 1 回归：StructuredContent 必须递归脱敏敏感键与 KnownSecrets，且保持合法 JSON
	scStr := string(resAliasFull.StructuredContent)
	if strings.Contains(scStr, customSecret) || strings.Contains(scStr, "sk-user-secret-12345678") {
		t.Fatalf("StructuredContent leaked secret: %s", scStr)
	}
	var scMap map[string]any
	if err := json.Unmarshal(resAliasFull.StructuredContent, &scMap); err != nil {
		t.Fatalf("StructuredContent is not valid JSON: %v (%s)", err, scStr)
	}
	if scMap["leaked_secret"] != MaskPayload || scMap["api_key"] != MaskPayload || scMap["progress_token"] != "prog-keep-1" {
		t.Fatalf("unexpected redacted StructuredContent fields: %+v", scMap)
	}
	if len(resAliasFull.Content) == 0 || strings.Contains(resAliasFull.Content[0].Text, customSecret) {
		t.Fatalf("Content leaked custom secret: %+v", resAliasFull.Content)
	}

	// Defect 1 回归：超大 StructuredContent (> 32 KiB) 被安全置空并标记 Truncated=true，且外层可合法 JSON 序列化
	resHuge := gw.TestTool(ctx, ToolTestRequest{
		ServiceID: "global/echo",
		ToolName:  "echo_secret",
		Arguments: json.RawMessage(`{"huge":true}`),
		Timeout:   5 * time.Second,
	})
	if !resHuge.OK || !resHuge.Truncated || len(resHuge.StructuredContent) != 0 {
		t.Fatalf("expected oversized StructuredContent cleared with Truncated=true, got ok=%v trunc=%v scLen=%d", resHuge.OK, resHuge.Truncated, len(resHuge.StructuredContent))
	}
	if _, err := json.Marshal(resHuge); err != nil {
		t.Fatalf("MCPToolTestResult failed to marshal after truncation: %v", err)
	}

	// Defect 2 回归：UpstreamPool 与 ManagedRuntime 错误必须使用网关 Redactor 遮蔽无前缀 KnownSecrets
	failProbe := gw.TestUpstream(ctx, "global/failing", 5*time.Second)
	if failProbe.OK || strings.Contains(failProbe.Error, customSecret) {
		t.Fatalf("TestUpstream error leaked custom KnownSecret: %+v", failProbe)
	}
	managedWake := gw.WakeService(ctx, "global/managed-fail")
	if managedWake.OK || strings.Contains(managedWake.Error, customSecret) || (managedWake.Lifecycle != nil && strings.Contains(managedWake.Lifecycle.LastError, customSecret)) {
		t.Fatalf("ManagedRuntime error leaked custom KnownSecret: %+v", managedWake)
	}
	rep := gw.BuildReport()
	for _, u := range rep.Upstreams {
		if strings.Contains(u.LastError, customSecret) || strings.Contains(u.Lifecycle.LastError, customSecret) {
			t.Fatalf("BuildReport upstream %s leaked custom KnownSecret: err=%q lcErr=%q", u.ServiceID, u.LastError, u.Lifecycle.LastError)
		}
	}
}

func TestGatewayAutoMountOnInitializeReconnectAndFallback(t *testing.T) {
	srvAlpha := startMockStreamableHTTPUpstream(t, "", "proja-alpha")
	defer srvAlpha.Close()
	srvSharedA := startMockStreamableHTTPUpstream(t, "", "proja-shared")
	defer srvSharedA.Close()
	srvBeta := startMockStreamableHTTPUpstream(t, "", "projb-beta")
	defer srvBeta.Close()
	srvSharedB := startMockStreamableHTTPUpstream(t, "", "projb-shared")
	defer srvSharedB.Close()

	gwPort := reserveFreeLoopbackPort(t)
	tok := "qy_ent_44444444444444444444444444444444"
	s := apitypes.DefaultMCPGatewaySettings()
	s.DefaultListenPort = gwPort

	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   1,
		MachineID: "auto-mount-host",
		Settings:  s,
		Projects: []apitypes.MCPProject{
			{
				ID:   "proj-a",
				Name: "Project A",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{ID: "alpha", Scope: "proj-a", Transport: apitypes.MCPTransportStreamableHTTP, URL: srvAlpha.URL, Enabled: true},
					{ID: "shared", Scope: "proj-a", Transport: apitypes.MCPTransportStreamableHTTP, URL: srvSharedA.URL, Enabled: true},
				},
			},
			{
				ID:   "proj-b",
				Name: "Project B",
				Upstreams: []apitypes.MCPUpstreamTemplate{
					{ID: "beta", Scope: "proj-b", Transport: apitypes.MCPTransportStreamableHTTP, URL: srvBeta.URL, Enabled: true},
					{ID: "shared", Scope: "proj-b", Transport: apitypes.MCPTransportStreamableHTTP, URL: srvSharedB.URL, Enabled: true},
				},
			},
		},
		EntryTokens: []apitypes.MCPEntryToken{
			{ID: "t1", Name: "default", Token: tok, IsDefault: true},
		},
		DeviceOverride: apitypes.MCPDeviceOverride{
			ProjectRoots: map[string]string{
				"proj-a": "/work/proj-a",
				"proj-b": "/work/proj-b",
			},
		},
	}

	var mu sync.RWMutex
	mockPeerCwd := "/work/proj-a/subdir"
	var mockCandidates []AgentSessionCandidate

	gw := NewGateway(GatewayOptions{
		MachineID:        "auto-mount-host",
		DataDir:          t.TempDir(),
		DisableAutoProbe: true,
		InitialEnvelope:  env,
		PeerPIDResolver: func(_, _ string) (int, []int) {
			return 5100, []int{5100, 5000}
		},
		PeerCwdResolver: func(pid int) string {
			mu.RLock()
			defer mu.RUnlock()
			if pid == 5100 {
				return mockPeerCwd
			}
			return ""
		},
		AgentSessionProvider: func() []AgentSessionCandidate {
			mu.RLock()
			defer mu.RUnlock()
			return append([]AgentSessionCandidate(nil), mockCandidates...)
		},
	})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := gw.Start(ctx); err != nil {
		t.Fatalf("gw.Start: %v", err)
	}
	defer func() {
		stopCtx, stopCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer stopCancel()
		_ = gw.DrainAndStop(stopCtx)
	}()

	for _, sid := range []string{"proj-a/alpha", "proj-a/shared", "proj-b/beta", "proj-b/shared"} {
		if pr := gw.TestUpstream(ctx, sid, 5*time.Second); !pr.OK {
			t.Fatalf("TestUpstream(%s) failed: %+v", sid, pr)
		}
	}

	baseURL := gw.EndpointURL()

	// 1. 首次建连与断线重连：客户端进程 cwd 位于 proj-a 子目录，握手后无需手动 use_project 即可直调项目工具
	for _, attempt := range []string{"initial", "reconnect"} {
		cli := connectGoMCPClient(t, baseURL, tok, "pi-client", nil)
		if !strings.Contains(cli.GetServerInstructions(), "Active project auto-mounted for this session: proj-a") {
			t.Fatalf("[%s] expected auto-mount notice in instructions, got: %s", attempt, cli.GetServerInstructions())
		}
		list, err := cli.ListTools(ctx)
		if err != nil {
			t.Fatalf("[%s] ListTools: %v", attempt, err)
		}
		joined := strings.Join(toolNamesFromList(list), ",")
		if !strings.Contains(joined, "alpha__query_items") || !strings.Contains(joined, "shared__query_items") || strings.Contains(joined, "beta__query_items") {
			t.Fatalf("[%s] unexpected auto-mounted tools: %s", attempt, joined)
		}
		callRes, err := cli.CallTool(ctx, protocol.NewCallToolRequest("alpha__query_items", map[string]any{"q": attempt}))
		if err != nil || callRes.IsError || firstText(callRes) != "http-proja-alpha:query_items:"+attempt {
			t.Fatalf("[%s] direct project tool call failed: err=%v res=%+v text=%q", attempt, err, callRes, firstText(callRes))
		}
		if attempt == "reconnect" {
			// 仍允许显式传 "" 卸载回全局模式
			unmountRes, err := cli.CallTool(ctx, protocol.NewCallToolRequest(apitypes.MCPMetaToolUseProject, map[string]any{"project": ""}))
			if err != nil || unmountRes.IsError {
				t.Fatalf("unmount failed: err=%v res=%+v", err, unmountRes)
			}
			afterUnmount, err := cli.ListTools(ctx)
			if err != nil {
				t.Fatalf("ListTools after unmount: %v", err)
			}
			if got := toolNamesFromList(afterUnmount); len(got) != 2 {
				t.Fatalf("expected only 2 meta-tools after unmount, got %v", got)
			}
		}
		_ = cli.Close()
	}

	// 2. 非项目目录建连：初始保持未挂载，调用时按路径参数 / 唯一归属项目兜底自动挂载，多项目同名工具返回明确指引
	mu.Lock()
	mockPeerCwd = "/tmp/unrelated"
	mu.Unlock()

	cliPathFallback := connectGoMCPClient(t, baseURL, tok, "pi-client", nil)
	defer cliPathFallback.Close()
	listEmpty, err := cliPathFallback.ListTools(ctx)
	if err != nil {
		t.Fatalf("unrelated ListTools: %v", err)
	}
	if got := toolNamesFromList(listEmpty); len(got) != 2 {
		t.Fatalf("unrelated cwd should stay unmounted with 2 meta-tools, got %v", got)
	}

	// 传入 project_path=/work/proj-b/src 调用两项目共有工具 shared__query_items -> 自动按路径挂载 proj-b 并执行成功
	pathCallRes, err := cliPathFallback.CallTool(ctx, protocol.NewCallToolRequest("shared__query_items", map[string]any{
		"q":            "from-path",
		"project_path": "/work/proj-b/src",
	}))
	if err != nil || pathCallRes.IsError || firstText(pathCallRes) != "http-projb-shared:query_items:from-path" {
		t.Fatalf("path fallback call failed: err=%v res=%+v text=%q", err, pathCallRes, firstText(pathCallRes))
	}
	listAfterPath, err := cliPathFallback.ListTools(ctx)
	if err != nil {
		t.Fatalf("ListTools after path fallback: %v", err)
	}
	if !strings.Contains(strings.Join(toolNamesFromList(listAfterPath), ","), "beta__query_items") {
		t.Fatalf("expected proj-b mounted after path fallback, got %v", toolNamesFromList(listAfterPath))
	}

	// 未挂载会话通过 qingya__call_tool 调用带误拼前缀 qingya_alpha__query_items -> 自动去前缀并按唯一归属挂载 proj-a
	cliUniqueFallback := connectGoMCPClient(t, baseURL, tok, "pi-client", nil)
	defer cliUniqueFallback.Close()
	uniqueRes, err := cliUniqueFallback.CallTool(ctx, protocol.NewCallToolRequest(apitypes.MCPMetaToolCallTool, map[string]any{
		"tool":      "qingya_alpha__query_items",
		"arguments": map[string]any{"q": "via-prefix"},
	}))
	if err != nil || uniqueRes.IsError || firstText(uniqueRes) != "http-proja-alpha:query_items:via-prefix" {
		t.Fatalf("unique owner + prefix fallback failed: err=%v res=%+v text=%q", err, uniqueRes, firstText(uniqueRes))
	}

	// 未挂载会话无路径直接调用多项目同名工具 shared__query_items -> 拒绝硬猜并提示候选项目
	cliAmbig := connectGoMCPClient(t, baseURL, tok, "pi-client", nil)
	defer cliAmbig.Close()
	ambigRes, err := cliAmbig.CallTool(ctx, protocol.NewCallToolRequest("shared__query_items", map[string]any{"q": "ambig"}))
	if err != nil || !ambigRes.IsError || !strings.Contains(firstText(ambigRes), "proj-a, proj-b") {
		t.Fatalf("expected multi-project ambiguity guidance, got err=%v isErr=%v text=%q", err, ambigRes.IsError, firstText(ambigRes))
	}

	// 3. 进程 cwd 为通用根目录 / 时，通过监控会话 working 目录自动挂载 proj-b
	mu.Lock()
	mockPeerCwd = "/"
	mockCandidates = []AgentSessionCandidate{
		{SessionID: "s-agy-b", Agent: "antigravity", DisplayName: "ProjB", State: apitypes.StateWorking, Cwd: "/work/proj-b", OwnerPID: 5100},
	}
	mu.Unlock()

	cliDaemon := connectGoMCPClient(t, baseURL, tok, "antigravity", nil)
	defer cliDaemon.Close()
	daemonList, err := cliDaemon.ListTools(ctx)
	if err != nil {
		t.Fatalf("daemon ListTools: %v", err)
	}
	if !strings.Contains(strings.Join(toolNamesFromList(daemonList), ","), "beta__query_items") {
		t.Fatalf("expected proj-b auto-mounted from linked session cwd, got %v", toolNamesFromList(daemonList))
	}

	// 4. 项目隔离模式 (?project=proj-a) 绝不跨项目自动挂载或越界调用 proj-b
	cliIso := connectGoMCPClient(t, baseURL+"?project=proj-a", tok, "pi-client", nil)
	defer cliIso.Close()
	isoBlocked, err := cliIso.CallTool(ctx, protocol.NewCallToolRequest("beta__query_items", map[string]any{
		"q":            "escape",
		"project_path": "/work/proj-b",
	}))
	if err != nil || !isoBlocked.IsError {
		t.Fatalf("isolated project session must block cross-project tool call, got err=%v res=%+v", err, isoBlocked)
	}
}
