package server

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func newMCPTestServer(t *testing.T, secretKey string) (*Server, *httptest.Server) {
	t.Helper()
	st, err := store.NewSQLite(filepath.Join(t.TempDir(), "server_mcp.db"))
	if err != nil {
		t.Fatalf("NewSQLite failed: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	srv := &Server{
		Key:       "test-api-key",
		SecretKey: secretKey,
		Store:     st,
		Hub:       NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	t.Cleanup(ts.Close)
	return srv, ts
}

func doMCPReq(t *testing.T, ts *httptest.Server, method, path, apiKey string, body interface{}) *http.Response {
	t.Helper()
	var r io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, ts.URL+path, r)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	if apiKey != "" {
		req.Header.Set("Authorization", "Bearer "+apiKey)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http %s %s failed: %v", method, path, err)
	}
	return resp
}

type wsRecorder struct {
	conn *websocket.Conn
	ch   chan apitypes.WSEvent
}

func dialWSRecorder(t *testing.T, url string, hdr http.Header) *wsRecorder {
	t.Helper()
	conn, _, err := websocket.DefaultDialer.Dial(url, hdr)
	if err != nil {
		t.Fatalf("dial ws %s: %v", url, err)
	}
	rec := &wsRecorder{
		conn: conn,
		ch:   make(chan apitypes.WSEvent, 64),
	}
	go func() {
		defer close(rec.ch)
		for {
			_, data, err := conn.ReadMessage()
			if err != nil {
				return
			}
			var ev apitypes.WSEvent
			if json.Unmarshal(data, &ev) == nil {
				rec.ch <- ev
			}
		}
	}()
	t.Cleanup(func() { _ = conn.Close() })
	return rec
}

func (r *wsRecorder) next(timeout time.Duration) (apitypes.WSEvent, bool) {
	select {
	case ev, ok := <-r.ch:
		return ev, ok
	case <-time.After(timeout):
		return apitypes.WSEvent{}, false
	}
}

func (r *wsRecorder) drain(quiet time.Duration) {
	for {
		select {
		case _, ok := <-r.ch:
			if !ok {
				return
			}
		case <-time.After(quiet):
			return
		}
	}
}

func TestMCPControlPlaneAuthMaskingSyncAndWS(t *testing.T) {
	_, ts := newMCPTestServer(t, "dedicated-secret-master-key")

	// 1. 未鉴权请求必须返回 401。
	unauth := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/config", "", nil)
	unauth.Body.Close()
	if unauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without key, got %d", unauth.StatusCode)
	}

	// 连接 App WS 与两台监测端 WS（m1、m2），验证全局广播与单机定向推送。
	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	hdr := http.Header{"Authorization": []string{"Bearer test-api-key"}}
	appWS := dialWSRecorder(t, wsBase+"/api/v1/ws", hdr)
	m1WS := dialWSRecorder(t, wsBase+"/api/v1/monitor/ws?machine_id=m1", hdr)
	m2WS := dialWSRecorder(t, wsBase+"/api/v1/monitor/ws?machine_id=m2", hdr)
	// 等待监测端连接初期 command_available 到达并排空。
	_, _ = m1WS.next(300 * time.Millisecond)
	_, _ = m2WS.next(300 * time.Millisecond)

	// 2. 更新全局设置（校验非法值拒绝 + 合法更新触发全局广播）。
	badResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/settings", "test-api-key", map[string]interface{}{
		"tool_name_budget": 10,
	})
	badResp.Body.Close()
	if badResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on invalid tool_name_budget, got %d", badResp.StatusCode)
	}

	setResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/settings", "test-api-key", map[string]interface{}{
		"tool_name_budget":    48,
		"default_listen_port": 18792,
	})
	var setMut apitypes.MCPMutationResponse
	_ = json.NewDecoder(setResp.Body).Decode(&setMut)
	setResp.Body.Close()
	if setResp.StatusCode != http.StatusOK || !setMut.OK || setMut.Settings.DefaultListenPort != 18792 {
		t.Fatalf("PUT settings failed: status=%d body=%+v", setResp.StatusCode, setMut)
	}
	if ev, ok := appWS.next(time.Second); !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected app WS mcp_config_updated, got ok=%v ev=%+v", ok, ev)
	}
	if ev, ok := m1WS.next(time.Second); !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected m1 WS mcp_config_updated, got ok=%v ev=%+v", ok, ev)
	}
	if ev, ok := m2WS.next(time.Second); !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected m2 WS mcp_config_updated, got ok=%v ev=%+v", ok, ev)
	}

	// 3. 全局上游模板 + 项目 + 项目级上游 + 工具覆写。
	upResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/upstreams/github", "test-api-key", apitypes.MCPUpstreamTemplate{
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       "https://api.githubcopilot.com/mcp/",
		Headers:   map[string]string{"Authorization": "Bearer ${secret:GH_TOKEN}"},
		Enabled:   true,
	})
	upResp.Body.Close()
	if upResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT upstream failed: %d", upResp.StatusCode)
	}
	upListResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/upstreams", "test-api-key", nil)
	var upList apitypes.MCPUpstreamsListResponse
	_ = json.NewDecoder(upListResp.Body).Decode(&upList)
	upListResp.Body.Close()
	if upListResp.StatusCode != http.StatusOK || len(upList.Items) != 1 || upList.Items[0].ID != "github" {
		t.Fatalf("GET upstreams failed: status=%d body=%+v", upListResp.StatusCode, upList)
	}

	projResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/projects/core-api", "test-api-key", apitypes.MCPProject{
		Name:        "Core API",
		Description: "Backend service",
	})
	projResp.Body.Close()
	if projResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT project failed: %d", projResp.StatusCode)
	}
	pUpResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/projects/core-api/upstreams/db", "test-api-key", apitypes.MCPUpstreamTemplate{
		Transport: apitypes.MCPTransportStdio,
		Command:   "uvx",
		Args:      []string{"mcp-db"},
		Enabled:   true,
	})
	pUpResp.Body.Close()
	if pUpResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT project upstream failed: %d", pUpResp.StatusCode)
	}
	projListResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/projects", "test-api-key", nil)
	var projList apitypes.MCPProjectsListResponse
	_ = json.NewDecoder(projListResp.Body).Decode(&projList)
	projListResp.Body.Close()
	if projListResp.StatusCode != http.StatusOK || len(projList.Items) != 1 || len(projList.Items[0].Upstreams) != 1 {
		t.Fatalf("GET projects failed: status=%d body=%+v", projListResp.StatusCode, projList)
	}

	toResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/tool-overrides", "test-api-key", apitypes.MCPToolOverride{
		ServiceID:        "global/github",
		OriginalToolName: "create_issue",
		ScopeType:        apitypes.MCPOverrideScopeClient,
		ScopeID:          "claude-code",
		AliasSuffix:      "issue_new",
		Description:      "Shortened issue tool",
	})
	toResp.Body.Close()
	if toResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT tool-override failed: %d", toResp.StatusCode)
	}
	toListResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/tool-overrides?service_id=global/github", "test-api-key", nil)
	var toList apitypes.MCPToolOverridesListResponse
	_ = json.NewDecoder(toListResp.Body).Decode(&toList)
	toListResp.Body.Close()
	if toListResp.StatusCode != http.StatusOK || len(toList.Items) != 1 {
		t.Fatalf("GET tool-overrides failed: status=%d body=%+v", toListResp.StatusCode, toList)
	}

	// 4. 密钥 CRUD：App 接口绝不返回明文，单机密钥仅定向推送目标设备 m1（不打扰 m2）。
	secGlobalResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/secrets/GH_TOKEN", "test-api-key", apitypes.MCPSecretUpsertRequest{
		Scope: "global",
		Value: "ghp_global_secret_value_1122",
	})
	secGlobalResp.Body.Close()
	if secGlobalResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT global secret failed: %d", secGlobalResp.StatusCode)
	}
	m1WS.drain(120 * time.Millisecond)
	m2WS.drain(120 * time.Millisecond)

	// 单机覆写拒绝非回环地址。
	badOv := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/machines/m1/override", "test-api-key", apitypes.MCPDeviceOverride{
		ListenHost: "0.0.0.0",
	})
	badOv.Body.Close()
	if badOv.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on non-loopback override, got %d", badOv.StatusCode)
	}

	// 单机覆写 + 单机密钥仅推送 m1，不打扰 m2。
	port := 19901
	ovResp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/machines/m1/override", "test-api-key", apitypes.MCPDeviceOverride{
		ListenHost: "127.0.0.1",
		ListenPort: &port,
	})
	ovResp.Body.Close()
	if ovResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT machine override failed: %d", ovResp.StatusCode)
	}
	if ev, ok := m1WS.next(time.Second); !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected m1 to receive targeted override push, got ok=%v ev=%+v", ok, ev)
	}
	if ev, ok := m2WS.next(150 * time.Millisecond); ok {
		t.Fatalf("m2 should NOT receive m1-only override push, got %+v", ev)
	}

	ovGetResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/devices/m1/override", "test-api-key", nil)
	var ovGot apitypes.MCPDeviceOverride
	_ = json.NewDecoder(ovGetResp.Body).Decode(&ovGot)
	ovGetResp.Body.Close()
	if ovGetResp.StatusCode != http.StatusOK || ovGot.ListenPort == nil || *ovGot.ListenPort != 19901 {
		t.Fatalf("GET device override failed: status=%d body=%+v", ovGetResp.StatusCode, ovGot)
	}

	secM1Resp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/secrets/GH_TOKEN", "test-api-key", apitypes.MCPSecretUpsertRequest{
		Scope: "machine:m1",
		Value: "ghp_m1_override_value_9988",
	})
	secM1Resp.Body.Close()
	if secM1Resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT m1 secret failed: %d", secM1Resp.StatusCode)
	}
	if ev, ok := m1WS.next(time.Second); !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected m1 to receive machine secret push, got ok=%v ev=%+v", ok, ev)
	}
	if ev, ok := m2WS.next(150 * time.Millisecond); ok {
		t.Fatalf("m2 should NOT receive m1-only secret push, got %+v", ev)
	}

	// 检查 GET /api/v1/mcp/config 与 GET /api/v1/mcp/secrets 绝不含任何明文。
	for _, path := range []string{"/api/v1/mcp/config", "/api/v1/mcp/secrets"} {
		resp := doMCPReq(t, ts, http.MethodGet, path, "test-api-key", nil)
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s failed: %d", path, resp.StatusCode)
		}
		if strings.Contains(string(raw), "ghp_global_secret_value_1122") || strings.Contains(string(raw), "ghp_m1_override_value_9988") || strings.Contains(string(raw), "qy_ent_") {
			t.Fatalf("GET %s leaked plaintext secret or entry token!", path)
		}
	}

	// 5. 入口令牌创建（返回一次明文）、列表脱敏、更新、轮换、reveal、删除与最后全局令牌保护。
	tokCreateResp := doMCPReq(t, ts, http.MethodPost, "/api/v1/mcp/tokens", "test-api-key", apitypes.MCPEntryTokenUpsertRequest{
		Name:       "cursor-dev",
		ClientKind: "cursor",
	})
	var tokMut apitypes.MCPMutationResponse
	_ = json.NewDecoder(tokCreateResp.Body).Decode(&tokMut)
	tokCreateResp.Body.Close()
	if tokCreateResp.StatusCode != http.StatusOK || tokMut.Token == nil || !strings.HasPrefix(tokMut.Token.Token, "qy_ent_") {
		t.Fatalf("POST /api/v1/mcp/tokens failed: status=%d body=%+v", tokCreateResp.StatusCode, tokMut)
	}
	tokID := tokMut.Token.ID

	patchResp := doMCPReq(t, ts, http.MethodPatch, "/api/v1/mcp/tokens/"+tokID, "test-api-key", apitypes.MCPEntryTokenUpsertRequest{
		Name:       "cursor-renamed",
		ClientKind: "cursor",
		Color:      "#10b981",
	})
	var patchMut apitypes.MCPMutationResponse
	_ = json.NewDecoder(patchResp.Body).Decode(&patchMut)
	patchResp.Body.Close()
	if patchResp.StatusCode != http.StatusOK || patchMut.Token == nil || patchMut.Token.Name != "cursor-renamed" || patchMut.Token.Token != "" {
		t.Fatalf("PATCH token failed: status=%d body=%+v", patchResp.StatusCode, patchMut)
	}

	tokListResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/tokens", "test-api-key", nil)
	var tokList apitypes.MCPEntryTokensListResponse
	_ = json.NewDecoder(tokListResp.Body).Decode(&tokList)
	tokListResp.Body.Close()
	var defaultTokID string
	for _, item := range tokList.Items {
		if item.Token != "" {
			t.Fatalf("GET /api/v1/mcp/tokens leaked plaintext token")
		}
		if item.IsDefault {
			defaultTokID = item.ID
		}
	}

	rotResp := doMCPReq(t, ts, http.MethodPost, "/api/v1/mcp/tokens/"+tokID+"/rotate", "test-api-key", nil)
	var rotMut apitypes.MCPMutationResponse
	_ = json.NewDecoder(rotResp.Body).Decode(&rotMut)
	rotResp.Body.Close()
	if rotResp.StatusCode != http.StatusOK || rotMut.Token == nil || rotMut.Token.Token == tokMut.Token.Token {
		t.Fatalf("rotate token failed: status=%d body=%+v", rotResp.StatusCode, rotMut)
	}

	revResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/tokens/"+tokID+"/reveal", "test-api-key", nil)
	var revMut apitypes.MCPMutationResponse
	_ = json.NewDecoder(revResp.Body).Decode(&revMut)
	revResp.Body.Close()
	if revResp.StatusCode != http.StatusOK || revMut.Token == nil || revMut.Token.Token != rotMut.Token.Token {
		t.Fatalf("reveal token mismatch: status=%d body=%+v", revResp.StatusCode, revMut)
	}

	// 6. 监测端配置同步 GET /api/v1/mcp/sync（含解密密钥 + 304 协商）。
	syncResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/sync?machine_id=m1", "test-api-key", nil)
	var env apitypes.MCPConfigSyncEnvelope
	_ = json.NewDecoder(syncResp.Body).Decode(&env)
	syncResp.Body.Close()
	if syncResp.StatusCode != http.StatusOK || env.ResolvedSecrets["GH_TOKEN"] != "ghp_m1_override_value_9988" || len(env.EntryTokens) < 2 {
		t.Fatalf("GET /api/v1/mcp/sync failed: status=%d env=%+v", syncResp.StatusCode, env)
	}
	notModResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/sync?machine_id=m1&since_version=9999", "test-api-key", nil)
	notModResp.Body.Close()
	if notModResp.StatusCode != http.StatusNotModified {
		t.Fatalf("expected 304 Not Modified, got %d", notModResp.StatusCode)
	}

	// 7. 显式触发单机同步 POST /api/v1/mcp/devices/m1/sync。
	trigResp := doMCPReq(t, ts, http.MethodPost, "/api/v1/mcp/devices/m1/sync", "test-api-key", nil)
	var trigBody map[string]interface{}
	_ = json.NewDecoder(trigResp.Body).Decode(&trigBody)
	trigResp.Body.Close()
	if trigResp.StatusCode != http.StatusOK || trigBody["command_id"] == "" {
		t.Fatalf("POST /api/v1/mcp/devices/m1/sync failed: status=%d body=%+v", trigResp.StatusCode, trigBody)
	}

	// 8. 删除路由覆盖：删除非默认令牌成功，随后删除最后一个全局令牌返回 409 Conflict；删除工具覆写、密钥、项目与上游。
	delTokResp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/tokens/"+tokID, "test-api-key", nil)
	delTokResp.Body.Close()
	if delTokResp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE non-last token failed: %d", delTokResp.StatusCode)
	}
	delLastResp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/tokens/"+defaultTokID, "test-api-key", nil)
	delLastResp.Body.Close()
	if delLastResp.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 deleting last global token, got %d", delLastResp.StatusCode)
	}
	delTOResp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/tool-overrides?service_id=global/github&original_tool_name=create_issue&scope_type=client&scope_id=claude-code", "test-api-key", nil)
	delTOResp.Body.Close()
	if delTOResp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE tool-override failed: %d", delTOResp.StatusCode)
	}
	delSecResp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/secrets/GH_TOKEN?scope=machine:m1", "test-api-key", nil)
	delSecResp.Body.Close()
	if delSecResp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE machine secret failed: %d", delSecResp.StatusCode)
	}
	delProjUp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/projects/core-api/upstreams/db", "test-api-key", nil)
	delProjUp.Body.Close()
	if delProjUp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE project upstream failed: %d", delProjUp.StatusCode)
	}
	delProj := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/projects/core-api", "test-api-key", nil)
	delProj.Body.Close()
	if delProj.StatusCode != http.StatusOK {
		t.Fatalf("DELETE project failed: %d", delProj.StatusCode)
	}
	delUp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/upstreams/github", "test-api-key", nil)
	delUp.Body.Close()
	if delUp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE global upstream failed: %d", delUp.StatusCode)
	}
}

func TestMCPImportReportCallsAndSessionAnalyticsLinkage(t *testing.T) {
	t.Setenv("AGENT_STATUS_SECRET_KEY", "env-master-secret-key")
	_, ts := newMCPTestServer(t, "") // 留空 SecretKey，验证从 AGENT_STATUS_SECRET_KEY 环境变量读取。

	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	hdr := http.Header{"Authorization": []string{"Bearer test-api-key"}}
	appWS := dialWSRecorder(t, wsBase+"/api/v1/ws", hdr)

	// 1. 提交客户端扫描导入。
	impResp := doMCPReq(t, ts, http.MethodPost, "/api/v1/mcp/import/commit", "test-api-key", apitypes.MCPImportCommitRequest{
		MachineID: "box-1",
		GlobalUpstreams: []apitypes.MCPUpstreamTemplate{
			{ID: "context7", Transport: apitypes.MCPTransportStreamableHTTP, URL: "https://mcp.context7.com/mcp", Enabled: true},
		},
		Secrets: []apitypes.MCPImportCommitSecret{
			{Name: "CTX7_KEY", Scope: "global", Value: "sk-ctx7-1234567890abcd"},
		},
	})
	var impRes apitypes.MCPClientImportResult
	_ = json.NewDecoder(impResp.Body).Decode(&impRes)
	impResp.Body.Close()
	if impResp.StatusCode != http.StatusOK || !impRes.OK || impRes.Created != 1 || impRes.SecretsCreated != 1 {
		t.Fatalf("import commit failed: status=%d body=%+v", impResp.StatusCode, impRes)
	}
	if ev, ok := appWS.next(time.Second); !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected WSMCPConfigUpdated after import, got ok=%v ev=%+v", ok, ev)
	}

	// 2. 监测端上报运行态与紧凑调用摘要，验证 WS 推送与会话/用量统计联动。
	now := time.Now().UTC().Truncate(time.Second)
	repResp := doMCPReq(t, ts, http.MethodPost, "/api/v1/mcp/report", "test-api-key", apitypes.MCPGatewayReportRequest{
		MachineID:   "box-1",
		MachineName: "Dev Workstation",
		Platform:    "linux",
		ReportedAt:  now,
		Summary: apitypes.MCPMachineSummary{
			Enabled:        true,
			State:          apitypes.MCPGatewayStateRunning,
			ListenAddr:     "127.0.0.1:18790",
			ActiveSessions: 1,
			UpstreamCount:  1,
			TotalTools:     4,
			ExposedTools:   4,
		},
		Upstreams: []apitypes.MCPUpstreamRuntime{
			{ServiceID: "global/context7", Scope: "global", UpstreamID: "context7", Transport: "streamable_http", Status: "running", Health: "running", ExposedTools: 4, TotalTools: 4},
		},
		Calls: []apitypes.MCPCallSummary{
			{CallID: "call-1", SessionID: "mcp-sess-1", AgentSessionID: "claude-sess-77", ClientName: "Claude Code", ClientKind: "claude-code", UpstreamID: "context7", ServiceID: "global/context7", ToolName: "context7__query_docs", Status: apitypes.MCPCallStatusOK, DurationMs: 90, OccurredAt: now.Add(-5 * time.Minute)},
			{CallID: "call-2", SessionID: "mcp-sess-1", AgentSessionID: "claude-sess-77", ClientName: "Claude Code", ClientKind: "claude-code", UpstreamID: "context7", ServiceID: "global/context7", ToolName: "context7__query_docs", Status: apitypes.MCPCallStatusFailed, DurationMs: 310, ErrorSummary: "timeout", OccurredAt: now.Add(-1 * time.Minute)},
		},
	})
	var repBody apitypes.MCPGatewayReportResponse
	_ = json.NewDecoder(repResp.Body).Decode(&repBody)
	repResp.Body.Close()
	if repResp.StatusCode != http.StatusOK || !repBody.OK || repBody.CallsAccepted != 2 || repBody.ConfigVersion != impRes.ConfigVersion {
		t.Fatalf("POST /api/v1/mcp/report failed: status=%d body=%+v", repResp.StatusCode, repBody)
	}
	ev1, ok1 := appWS.next(time.Second)
	ev2, ok2 := appWS.next(time.Second)
	if !ok1 || !ok2 || ev1.Type != apitypes.WSMCPStatusUpdated || ev2.Type != apitypes.WSMCPCallsUpdated {
		t.Fatalf("expected mcp_status_updated + mcp_calls_updated, got (%v,%s) (%v,%s)", ok1, ev1.Type, ok2, ev2.Type)
	}

	// 3. 验证总览/单机详情（同时兼容 /machines 与 /devices、/overview 路由）。
	for _, path := range []string{"/api/v1/mcp/machines", "/api/v1/mcp/devices", "/api/v1/mcp/overview"} {
		resp := doMCPReq(t, ts, http.MethodGet, path, "test-api-key", nil)
		var ov apitypes.MCPMachinesOverviewResponse
		_ = json.NewDecoder(resp.Body).Decode(&ov)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK || len(ov.Machines) != 1 || ov.Machines[0].Summary.ExposedTools != 4 {
			t.Fatalf("GET %s failed: status=%d body=%+v", path, resp.StatusCode, ov)
		}
	}
	for _, path := range []string{"/api/v1/mcp/machines/box-1", "/api/v1/mcp/devices/box-1/status"} {
		resp := doMCPReq(t, ts, http.MethodGet, path, "test-api-key", nil)
		var det apitypes.MCPMachineDetailResponse
		_ = json.NewDecoder(resp.Body).Decode(&det)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK || det.MachineID != "box-1" || len(det.Upstreams) != 1 {
			t.Fatalf("GET %s failed: status=%d body=%+v", path, resp.StatusCode, det)
		}
	}

	// 4. 验证会话与用量页联动：/api/v1/mcp/calls 与 /api/v1/mcp/analytics。
	callsResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/calls?session_id=claude-sess-77", "test-api-key", nil)
	var callsBody apitypes.MCPCallsListResponse
	_ = json.NewDecoder(callsResp.Body).Decode(&callsBody)
	callsResp.Body.Close()
	if callsResp.StatusCode != http.StatusOK || callsBody.Total != 2 || callsBody.Counts.Failed != 1 {
		t.Fatalf("GET /api/v1/mcp/calls linkage failed: status=%d body=%+v", callsResp.StatusCode, callsBody)
	}

	for _, gb := range []string{"tool", "upstream", "project", "client", "machine", "day"} {
		anaResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/analytics?session_id=claude-sess-77&group_by="+gb+"&tz_offset_min=480", "test-api-key", nil)
		var anaBody apitypes.MCPAnalyticsResponse
		_ = json.NewDecoder(anaResp.Body).Decode(&anaBody)
		anaResp.Body.Close()
		if anaResp.StatusCode != http.StatusOK || anaBody.Counts.All != 2 || len(anaBody.Groups) != 1 {
			t.Fatalf("GET /api/v1/mcp/analytics group_by=%s failed: status=%d body=%+v", gb, anaResp.StatusCode, anaBody)
		}
	}
	badAna := doMCPReq(t, ts, http.MethodGet, "/api/v1/mcp/analytics?group_by=invalid", "test-api-key", nil)
	badAna.Body.Close()
	if badAna.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on invalid group_by, got %d", badAna.StatusCode)
	}

	// 5. 心跳上报附带 MCPGateway 摘要后，GET /api/v1/machines 暴露 mcp_gateway。
	hbResp := doMCPReq(t, ts, http.MethodPost, "/api/v1/report", "test-api-key", apitypes.ReportRequest{
		MachineID:   "box-1",
		MachineName: "Dev Workstation",
		Platform:    "linux",
		ReportedAt:  now.Add(10 * time.Second),
		MCPGateway: &apitypes.MCPMachineSummary{
			Enabled:        true,
			State:          apitypes.MCPGatewayStateRunning,
			ActiveSessions: 3,
			InFlightCalls:  1,
		},
	})
	hbResp.Body.Close()
	if hbResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/v1/report failed: %d", hbResp.StatusCode)
	}
	macsResp := doMCPReq(t, ts, http.MethodGet, "/api/v1/machines", "test-api-key", nil)
	var macsBody struct {
		Machines []apitypes.Machine `json:"machines"`
	}
	_ = json.NewDecoder(macsResp.Body).Decode(&macsBody)
	macsResp.Body.Close()
	if macsResp.StatusCode != http.StatusOK || len(macsBody.Machines) != 1 || macsBody.Machines[0].MCPGateway == nil || macsBody.Machines[0].MCPGateway.ActiveSessions != 3 {
		t.Fatalf("GET /api/v1/machines missing updated mcp_gateway: %+v", macsBody.Machines)
	}

	// 6. 手动清理调用日志 DELETE /api/v1/mcp/calls。
	delResp := doMCPReq(t, ts, http.MethodDelete, "/api/v1/mcp/calls?machine_id=box-1", "test-api-key", nil)
	var delBody struct {
		OK      bool  `json:"ok"`
		Deleted int64 `json:"deleted"`
	}
	_ = json.NewDecoder(delResp.Body).Decode(&delBody)
	delResp.Body.Close()
	if delResp.StatusCode != http.StatusOK || !delBody.OK || delBody.Deleted != 2 {
		t.Fatalf("DELETE /api/v1/mcp/calls failed: status=%d body=%+v", delResp.StatusCode, delBody)
	}
}
