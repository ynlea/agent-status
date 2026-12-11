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

func TestMCPLiveRoutingWSOnDemandWatchAndRelay(t *testing.T) {
	_, ts := newMCPTestServer(t, "secret-live-ws")
	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	hdr := http.Header{"Authorization": []string{"Bearer test-api-key"}}

	// 1. 建立普通应用 WS 与监测端 WS；在没有任何实时路由页订阅前，监测端不得收到开启指令。
	appWS := dialWSRecorder(t, wsBase+"/api/v1/ws", hdr)
	monWS := dialWSRecorder(t, wsBase+"/api/v1/monitor/ws?machine_id=m-live", hdr)
	// 消费建连时可能触发的初始通知
	monWS.drain(80 * time.Millisecond)

	if ev, ok := monWS.next(100 * time.Millisecond); ok {
		t.Fatalf("unexpected monitor event before live watcher connected: %+v", ev)
	}

	// 2. 打开首个实时路由页连接：应收到初始空快照，且监测端立刻收到 mcp_live_watch(active=true)。
	liveWS1 := dialWSRecorder(t, wsBase+"/api/v1/mcp/live/ws?machine_id=m-live&key=test-api-key", nil)
	snapEv, ok := liveWS1.next(time.Second)
	if !ok || snapEv.Type != apitypes.WSMCPLiveSnapshot {
		t.Fatalf("expected initial mcp_live_snapshot, got ok=%v ev=%+v", ok, snapEv)
	}
	watchOn, ok := monWS.next(time.Second)
	if !ok || watchOn.Type != apitypes.WSMCPLiveWatch {
		t.Fatalf("expected monitor to receive mcp_live_watch(true), got ok=%v ev=%+v", ok, watchOn)
	}
	b, _ := json.Marshal(watchOn.Payload)
	var watchPayload apitypes.WSMCPLiveWatchPayload
	_ = json.Unmarshal(b, &watchPayload)
	if !watchPayload.Active || watchPayload.MachineID != "m-live" {
		t.Fatalf("expected active=true machine=m-live, got %+v", watchPayload)
	}

	// 3. 监测端上报工具调用开始：仅实时路由页收到 mcp_live_call(started)，普通 /api/v1/ws 不收到。
	now := time.Now().UTC()
	startedFrame, _ := json.Marshal(apitypes.WSEvent{
		Type: apitypes.WSMCPLiveCall,
		Payload: apitypes.MCPLiveCallEvent{
			CallID:     "live-c1",
			MachineID:  "m-live",
			SessionID:  "sess-1",
			ClientName: "Claude Code",
			ClientKind: "claude-code",
			UpstreamID: "context7",
			ServiceID:  "global/context7",
			ToolName:   "context7__find_lib",
			Phase:      apitypes.MCPLiveCallPhaseStarted,
			StartedAt:  now,
			At:         now,
		},
	})
	if err := monWS.conn.WriteMessage(websocket.TextMessage, startedFrame); err != nil {
		t.Fatalf("monitor write started frame: %v", err)
	}
	gotStart, ok := liveWS1.next(time.Second)
	if !ok || gotStart.Type != apitypes.WSMCPLiveCall {
		t.Fatalf("liveWS1 expected mcp_live_call(started), got ok=%v ev=%+v", ok, gotStart)
	}
	if ev, ok := appWS.next(100 * time.Millisecond); ok {
		t.Fatalf("general /api/v1/ws should NOT receive mcp_live_call, got %+v", ev)
	}

	// 4. 第二个实时路由页在调用执行期间打开：不会重复触发 active=true，但会立即收到包含该在途调用的快照。
	liveWS2 := dialWSRecorder(t, wsBase+"/api/v1/mcp/live/ws?machine_id=m-live&key=test-api-key", nil)
	snap2, ok := liveWS2.next(time.Second)
	if !ok || snap2.Type != apitypes.WSMCPLiveSnapshot {
		t.Fatalf("liveWS2 expected mcp_live_snapshot, got ok=%v ev=%+v", ok, snap2)
	}
	sb, _ := json.Marshal(snap2.Payload)
	var snapPayload apitypes.WSMCPLiveSnapshotPayload
	_ = json.Unmarshal(sb, &snapPayload)
	if len(snapPayload.InFlight) != 1 || snapPayload.InFlight[0].CallID != "live-c1" || snapPayload.InFlight[0].ToolName != "context7__find_lib" {
		t.Fatalf("expected 1 in-flight call live-c1 in snapshot, got %+v", snapPayload)
	}
	if ev, ok := monWS.next(100 * time.Millisecond); ok {
		t.Fatalf("second watcher should not re-emit mcp_live_watch, got %+v", ev)
	}

	// 5. 监测端上报工具调用完成：两个实时路由页均即时收到 finished 事件。
	finishedFrame, _ := json.Marshal(apitypes.WSEvent{
		Type: apitypes.WSMCPLiveCall,
		Payload: apitypes.MCPLiveCallEvent{
			CallID:     "live-c1",
			MachineID:  "m-live",
			SessionID:  "sess-1",
			ClientName: "Claude Code",
			ClientKind: "claude-code",
			UpstreamID: "context7",
			ServiceID:  "global/context7",
			ToolName:   "context7__find_lib",
			Phase:      apitypes.MCPLiveCallPhaseFinished,
			Status:     apitypes.MCPCallStatusOK,
			DurationMs: 128,
			StartedAt:  now,
			At:         now.Add(128 * time.Millisecond),
		},
	})
	if err := monWS.conn.WriteMessage(websocket.TextMessage, finishedFrame); err != nil {
		t.Fatalf("monitor write finished frame: %v", err)
	}
	for idx, rec := range []*wsRecorder{liveWS1, liveWS2} {
		ev, ok := rec.next(time.Second)
		if !ok || ev.Type != apitypes.WSMCPLiveCall {
			t.Fatalf("watcher %d expected finished event, got ok=%v ev=%+v", idx+1, ok, ev)
		}
	}

	// 6. 关闭第一个页面连接时仍有一个订阅者，不得停推；关闭最后一个后，监测端立刻收到 mcp_live_watch(active=false)。
	_ = liveWS1.conn.Close()
	if ev, ok := monWS.next(120 * time.Millisecond); ok {
		t.Fatalf("monitor should stay active while liveWS2 is still open, got %+v", ev)
	}
	_ = liveWS2.conn.Close()
	watchOff, ok := monWS.next(time.Second)
	if !ok || watchOff.Type != apitypes.WSMCPLiveWatch {
		t.Fatalf("expected monitor to receive mcp_live_watch(false), got ok=%v ev=%+v", ok, watchOff)
	}
	wb, _ := json.Marshal(watchOff.Payload)
	var offPayload apitypes.WSMCPLiveWatchPayload
	_ = json.Unmarshal(wb, &offPayload)
	if offPayload.Active || offPayload.MachineID != "m-live" {
		t.Fatalf("expected active=false machine=m-live, got %+v", offPayload)
	}
}

func TestMCPHubBroadcastNonBlockingWithSlowClient(t *testing.T) {
	srv, ts := newMCPTestServer(t, "secret-nonblocking")
	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	hdr := http.Header{"Authorization": []string{"Bearer test-api-key"}}

	healthyWS := dialWSRecorder(t, wsBase+"/api/v1/ws", hdr)

	// 模拟一个建连后从不消费数据的僵死客户端连接，持续灌满其发送缓冲区。
	stalledConn, _, err := websocket.DefaultDialer.Dial(wsBase+"/api/v1/ws", hdr)
	if err != nil {
		t.Fatalf("dial stalled ws: %v", err)
	}
	t.Cleanup(func() { _ = stalledConn.Close() })

	// 分批广播超过单连接缓冲上限的消息：每批等待健康客户端确认收到（保证其队列不满），
	// 同时僵死连接从不读取导致其发送缓冲区溢出被异步淘汰，整个广播链路保持非阻塞。
	const (
		batches   = 4
		batchSize = wsPeerSendBuffer/2 + 16
	)
	burstStart := time.Now()
	seq := 0
	for b := 0; b < batches; b++ {
		lastSeq := seq + batchSize - 1
		for i := 0; i < batchSize; i++ {
			srv.Hub.Broadcast(apitypes.WSEvent{
				Type:    apitypes.WSMCPStatusUpdated,
				Payload: map[string]int{"seq": seq},
			})
			seq++
		}
		batchDeadline := time.Now().Add(2 * time.Second)
		for {
			ev, ok := healthyWS.next(time.Until(batchDeadline))
			if !ok {
				t.Fatalf("healthy WS stalled during burst batch %d", b)
			}
			if ev.Type == apitypes.WSMCPStatusUpdated {
				if m, ok := ev.Payload.(map[string]any); ok {
					if f, ok := m["seq"].(float64); ok && int(f) >= lastSeq {
						break
					}
				}
			}
		}
	}
	if elapsed := time.Since(burstStart); elapsed > 2*time.Second {
		t.Fatalf("expected non-blocking hub broadcast, took %v", elapsed)
	}
	healthyWS.drain(40 * time.Millisecond)

	// 在存在慢客户端的前提下，MCP 配置写入接口仍须毫秒级返回且健康客户端正常收到推送。
	putStart := time.Now()
	resp := doMCPReq(t, ts, http.MethodPut, "/api/v1/mcp/upstreams/fast-svc", "test-api-key", apitypes.MCPUpstreamTemplate{
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       "https://fast.example.com/mcp",
		Enabled:   true,
	})
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT upstream failed: %d", resp.StatusCode)
	}
	if elapsed := time.Since(putStart); elapsed > 500*time.Millisecond {
		t.Fatalf("expected fast PUT response with async broadcast, took %v", elapsed)
	}
	deadline := time.Now().Add(time.Second)
	for {
		ev, ok := healthyWS.next(time.Until(deadline))
		if !ok {
			t.Fatalf("expected healthy WS to receive mcp_config_updated before timeout")
		}
		if ev.Type == apitypes.WSMCPConfigUpdated {
			break
		}
	}
}

func TestMCPLiveRoutingWSWildcardMultiMachine(t *testing.T) {
	_, ts := newMCPTestServer(t, "secret-live-all")
	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	hdr := http.Header{"Authorization": []string{"Bearer test-api-key"}}

	monA := dialWSRecorder(t, wsBase+"/api/v1/monitor/ws?machine_id=m-a", hdr)
	monB := dialWSRecorder(t, wsBase+"/api/v1/monitor/ws?machine_id=m-b", hdr)
	monA.drain(80 * time.Millisecond)
	monB.drain(80 * time.Millisecond)

	// 订阅全设备实时路由流（machine_id=*）-> 同时激活两台在线监测端
	liveAll := dialWSRecorder(t, wsBase+"/api/v1/mcp/live/ws?machine_id=*&key=test-api-key", nil)
	if snap, ok := liveAll.next(time.Second); !ok || snap.Type != apitypes.WSMCPLiveSnapshot {
		t.Fatalf("expected initial wildcard snapshot, got ok=%v ev=%+v", ok, snap)
	}
	for name, rec := range map[string]*wsRecorder{"m-a": monA, "m-b": monB} {
		ev, ok := rec.next(time.Second)
		if !ok || ev.Type != apitypes.WSMCPLiveWatch {
			t.Fatalf("%s expected mcp_live_watch(true), got ok=%v ev=%+v", name, ok, ev)
		}
	}

	// 两台设备分别上报调用事件 -> 均由全设备 WS 实时转发
	now := time.Now().UTC()
	for _, pair := range []struct {
		mid  string
		rec  *wsRecorder
		call string
	}{
		{"m-a", monA, "c-a"},
		{"m-b", monB, "c-b"},
	} {
		frame, _ := json.Marshal(apitypes.WSEvent{
			Type: apitypes.WSMCPLiveCall,
			Payload: apitypes.MCPLiveCallEvent{
				CallID:     pair.call,
				MachineID:  pair.mid,
				ClientKind: "antigravity",
				UpstreamID: "context7",
				ToolName:   "context7__query_docs",
				Phase:      apitypes.MCPLiveCallPhaseStarted,
				StartedAt:  now,
				At:         now,
			},
		})
		if err := pair.rec.conn.WriteMessage(websocket.TextMessage, frame); err != nil {
			t.Fatalf("write %s frame: %v", pair.mid, err)
		}
		ev, ok := liveAll.next(time.Second)
		if !ok || ev.Type != apitypes.WSMCPLiveCall {
			t.Fatalf("expected relayed call for %s, got ok=%v ev=%+v", pair.mid, ok, ev)
		}
	}

	// 断开全设备实时路由连接 -> 两台设备同时收到停推指令
	_ = liveAll.conn.Close()
	for name, rec := range map[string]*wsRecorder{"m-a": monA, "m-b": monB} {
		ev, ok := rec.next(time.Second)
		if !ok || ev.Type != apitypes.WSMCPLiveWatch {
			t.Fatalf("%s expected mcp_live_watch(false), got ok=%v ev=%+v", name, ok, ev)
		}
		b, _ := json.Marshal(ev.Payload)
		var p apitypes.WSMCPLiveWatchPayload
		_ = json.Unmarshal(b, &p)
		if p.Active {
			t.Fatalf("%s expected active=false, got %+v", name, p)
		}
	}
}

func TestMCPAgentsVisibilityBatchEndpoint(t *testing.T) {
	srv, ts := newMCPTestServer(t, "batch-secret-key")
	st := srv.Store

	if _, _, err := st.UpsertMCPUpstream(apitypes.MCPUpstreamTemplate{
		ID:        "context7",
		Scope:     apitypes.MCPScopeGlobal,
		Transport: apitypes.MCPTransportStreamableHTTP,
		URL:       "https://mcp.context7.com/mcp",
		Enabled:   true,
	}); err != nil {
		t.Fatalf("seed global upstream failed: %v", err)
	}
	if _, _, err := st.UpsertMCPDeviceOverride(apitypes.MCPDeviceOverride{
		MachineID: "m1",
		LocalUpstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:        "local-fs",
				Transport: apitypes.MCPTransportStdio,
				Command:   "npx",
				Args:      []string{"-y", "@modelcontextprotocol/server-filesystem"},
				Enabled:   true,
			},
		},
	}); err != nil {
		t.Fatalf("seed device override failed: %v", err)
	}

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws"
	appWS := dialWSRecorder(t, wsURL, http.Header{"Authorization": []string{"Bearer test-api-key"}})
	defer appWS.conn.Close()

	resp := doMCPReq(t, ts, http.MethodPost, "/api/v1/mcp/agents/visibility/batch", "test-api-key", apitypes.MCPAgentVisibilityBatchRequest{
		ClientID: "claude-code",
		Items: []apitypes.MCPAgentVisibilityBatchItem{
			{Scope: apitypes.MCPScopeGlobal, UpstreamID: "context7", Enabled: false},
			{Scope: "device_local", MachineID: "m1", UpstreamID: "local-fs", Enabled: false},
		},
	})
	defer resp.Body.Close()
	var body apitypes.MCPAgentVisibilityBatchResponse
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatalf("decode batch resp failed: %v", err)
	}
	if resp.StatusCode != http.StatusOK || !body.OK || len(body.UpdatedUpstreams) != 1 || len(body.UpdatedOverrides) != 1 {
		t.Fatalf("unexpected batch response: status=%d body=%+v", resp.StatusCode, body)
	}
	ev, ok := appWS.next(time.Second)
	if !ok || ev.Type != apitypes.WSMCPConfigUpdated {
		t.Fatalf("expected WSMCPConfigUpdated broadcast, got ok=%v ev=%+v", ok, ev)
	}
}
