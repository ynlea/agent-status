package server

import (
	"bytes"
	"encoding/json"
	"math"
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

func TestReportQueryAndWS(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(50),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// unauthorized
	res, err := http.Get(ts.URL + "/api/v1/machines")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("status=%d", res.StatusCode)
	}

	// WS client first
	wsURL := "ws" + ts.URL[len("http"):] + "/api/v1/ws"
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer dev-secret")
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, hdr)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	events := make(chan apitypes.WSEvent, 8)
	go func() {
		for {
			_, data, err := conn.ReadMessage()
			if err != nil {
				return
			}
			var ev apitypes.WSEvent
			if json.Unmarshal(data, &ev) == nil {
				events <- ev
			}
		}
	}()

	body := map[string]interface{}{
		"machine_id":   "m1",
		"machine_name": "desk-linux",
		"platform":     "linux",
		"reported_at":  time.Now().UTC().Format(time.RFC3339),
		"sessions": []map[string]interface{}{{
			"agent":        "claude",
			"session_id":   "s1",
			"display_name": "demo",
			"state":        "confirm",
			"updated_at":   time.Now().UTC().Format(time.RFC3339),
		}},
	}
	raw, _ := json.Marshal(body)
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/report", bytes.NewReader(raw))
	req.Header.Set("Authorization", "Bearer dev-secret")
	req.Header.Set("Content-Type", "application/json")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("report status=%d", res.StatusCode)
	}

	// GET machines
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/machines", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var machines struct {
		Machines []apitypes.Machine `json:"machines"`
	}
	_ = json.NewDecoder(res.Body).Decode(&machines)
	res.Body.Close()
	if len(machines.Machines) != 1 {
		t.Fatalf("machines=%v", machines)
	}

	// GET sessions
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/machines/m1/sessions", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var sessions struct {
		Sessions []apitypes.Session `json:"sessions"`
	}
	_ = json.NewDecoder(res.Body).Decode(&sessions)
	res.Body.Close()
	if len(sessions.Sessions) != 1 || sessions.Sessions[0].State != apitypes.StateConfirm {
		t.Fatalf("sessions=%v", sessions)
	}

	// expect WS events
	deadline := time.After(2 * time.Second)
	gotUpsert, gotNotify := false, false
	for !gotUpsert || !gotNotify {
		select {
		case ev := <-events:
			if ev.Type == apitypes.WSSessionUpsert {
				gotUpsert = true
			}
			if ev.Type == apitypes.WSNotification {
				gotNotify = true
			}
		case <-deadline:
			t.Fatalf("timeout waiting for ws events upsert=%v notify=%v", gotUpsert, gotNotify)
		}
	}
}


func TestUsageReportAndQuery(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(50),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	now := time.Now().UTC().Truncate(time.Second)
	body := map[string]interface{}{
		"machine_id":   "m1",
		"machine_name": "desk",
		"platform":     "linux",
		"reported_at":  now.Format(time.RFC3339),
		"events": []map[string]interface{}{{
			"dedupe_key":        "k1",
			"agent":             "claude",
			"model":             "claude-sonnet-4-5",
			"occurred_at":       now.Format(time.RFC3339),
			"input_tokens":      100,
			"output_tokens":     20,
			"cache_hit_tokens":  400,
		}},
	}
	raw, _ := json.Marshal(body)
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/usage/report", bytes.NewReader(raw))
	req.Header.Set("Authorization", "Bearer dev-secret")
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	if res.StatusCode != http.StatusOK {
		t.Fatalf("status=%d", res.StatusCode)
	}
	res.Body.Close()

	// replay duplicate
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/usage/report", bytes.NewReader(raw))
	req.Header.Set("Authorization", "Bearer dev-secret")
	req.Header.Set("Content-Type", "application/json")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var rep apitypes.UsageReportResponse
	_ = json.NewDecoder(res.Body).Decode(&rep)
	res.Body.Close()
	if !rep.OK || rep.Accepted != 0 || rep.Duplicates != 1 {
		t.Fatalf("replay resp=%+v", rep)
	}

	from := now.Add(-time.Hour).Format(time.RFC3339)
	to := now.Add(time.Hour).Format(time.RFC3339)
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/usage/summary?from="+from+"&to="+to, nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var sum apitypes.UsageSummaryResponse
	_ = json.NewDecoder(res.Body).Decode(&sum)
	res.Body.Close()
	if sum.InputTokens != 100 || sum.OutputTokens != 20 || sum.CacheHitTokens != 400 {
		t.Fatalf("sum=%+v", sum)
	}

	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/usage/breakdown?from="+from+"&to="+to+"&group_by=model", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var bd apitypes.UsageBreakdownResponse
	_ = json.NewDecoder(res.Body).Decode(&bd)
	res.Body.Close()
	if len(bd.Groups) != 1 || bd.Groups[0].Key != "claude-sonnet-4-5" {
		t.Fatalf("bd=%+v", bd)
	}
}

func TestCommandsHTTP(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(20),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	auth := func(req *http.Request) {
		req.Header.Set("Authorization", "Bearer dev-secret")
		req.Header.Set("Content-Type", "application/json")
	}

	// unauthorized
	res, err := http.Post(ts.URL+"/api/v1/commands/pull", "application/json", bytes.NewReader([]byte(`{}`)))
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauth status=%d", res.StatusCode)
	}

	// removed providers endpoints must return 404
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/providers/report", bytes.NewReader([]byte(`{}`)))
	auth(req)
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for removed providers report, got %d", res.StatusCode)
	}

	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/machines/m1/providers", nil)
	auth(req)
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for removed providers list, got %d", res.StatusCode)
	}

	// enqueue monitor remote op
	raw, _ := json.Marshal(map[string]interface{}{
		"app": "monitor", "type": "rescan_usage",
		"payload": map[string]interface{}{},
	})
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/machines/m1/commands", bytes.NewReader(raw))
	auth(req)
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var enq apitypes.EnqueueCommandResponse
	_ = json.NewDecoder(res.Body).Decode(&enq)
	res.Body.Close()
	if enq.CommandID == "" || enq.Status != "queued" {
		t.Fatalf("enq=%+v", enq)
	}

	// pull
	raw, _ = json.Marshal(map[string]interface{}{"machine_id": "m1", "limit": 1})
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/commands/pull", bytes.NewReader(raw))
	auth(req)
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var pull apitypes.CommandsPullResponse
	_ = json.NewDecoder(res.Body).Decode(&pull)
	res.Body.Close()
	if len(pull.Commands) != 1 || pull.Commands[0].Status != "running" {
		t.Fatalf("pull=%+v", pull)
	}

	// result
	raw, _ = json.Marshal(map[string]interface{}{
		"machine_id": "m1", "status": "succeeded", "result_json": `{"reset":true}`,
	})
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/commands/"+enq.CommandID+"/result", bytes.NewReader(raw))
	auth(req)
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("result status=%d", res.StatusCode)
	}

	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/commands/"+enq.CommandID, nil)
	auth(req)
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var cmd apitypes.MachineCommand
	_ = json.NewDecoder(res.Body).Decode(&cmd)
	res.Body.Close()
	if cmd.Status != "succeeded" || cmd.ResultJSON != `{"reset":true}` {
		t.Fatalf("cmd=%+v", cmd)
	}
}

func TestMonitorWSCommandNotify(t *testing.T) {
	mem := store.NewMemory(20)
	srv := &Server{Key: "k", Store: mem, Hub: NewHub()}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// Connect monitor WS
	u := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/monitor/ws?machine_id=m1"
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer k")
	conn, _, err := websocket.DefaultDialer.Dial(u, hdr)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	// Enqueue command
	body := `{"app":"monitor","type":"rescan_usage","payload":{}}`
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/machines/m1/commands", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer k")
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != 200 {
		t.Fatalf("status %d", res.StatusCode)
	}

	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	_, data, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("expected push: %v", err)
	}
	if !strings.Contains(string(data), "command_available") {
		t.Fatalf("unexpected payload %s", data)
	}
}

func TestSessionUsageAndFilteredHistoryHTTP(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(50),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	now := time.Date(2026, 7, 19, 16, 30, 0, 0, time.UTC)
	_, _ = srv.Store.ApplyReport(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{Agent: "claude", SessionID: "s1", DisplayName: "proj", State: apitypes.StateWorking, UpdatedAt: now},
			{Agent: "codex", SessionID: "s2", DisplayName: "other", State: apitypes.StateConfirm, UpdatedAt: now},
		},
	})
	_, _ = srv.Store.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID: "m1", MachineName: "desk", Platform: "linux", ReportedAt: now,
		Events: []apitypes.UsageEvent{
			{
				DedupeKey: "e1", Agent: "claude", Model: "claude-sonnet-4-5",
				SessionID: "s1", OccurredAt: now, InputTokens: 200, OutputTokens: 50,
			},
		},
		ContextSnapshots: []apitypes.SessionContextBreakdown{
			{
				Agent:            "claude",
				SessionID:        "s1",
				Model:            "claude-sonnet-4-5",
				ContextUsed:      200,
				Source:           apitypes.ContextBreakdownEstimated,
				UpdatedAt:        now,
				ToolResults:      100,
				AssistantReplies: 40,
				UserMessages:     20,
				SystemOverhead:   40,
			},
		},
	})

	// GET /api/v1/usage/session
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/usage/session?machine_id=m1&agent=claude&session_id=s1&tz_offset_min=480", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var su apitypes.SessionUsageResponse
	_ = json.NewDecoder(res.Body).Decode(&su)
	res.Body.Close()
	if res.StatusCode != http.StatusOK || su.Summary.RealUsage != 250 || len(su.Series) != 1 || su.Series[0].Bucket != "00:30" {
		t.Fatalf("status=%d su=%+v", res.StatusCode, su)
	}
	if su.ContextBreakdown == nil || su.ContextBreakdown.ToolResults != 100 || su.ContextBreakdown.ContextLimit != 1_000_000 {
		t.Fatalf("expected context_breakdown with enriched limit, got %+v", su.ContextBreakdown)
	}

	// GET /api/v1/history filtered by session_id
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/history?machine_id=m1&session_id=s1&limit=10", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var hist struct {
		History []apitypes.HistoryEntry `json:"history"`
	}
	_ = json.NewDecoder(res.Body).Decode(&hist)
	res.Body.Close()
	if res.StatusCode != http.StatusOK || len(hist.History) != 1 || hist.History[0].SessionID != "s1" {
		t.Fatalf("status=%d hist=%+v", res.StatusCode, hist.History)
	}
}

func TestCORSPreflightAndHeaders(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(10),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	req, _ := http.NewRequest(http.MethodOptions, ts.URL+"/api/v1/machines", nil)
	req.Header.Set("Origin", "http://127.0.0.1:18080")
	req.Header.Set("Access-Control-Request-Method", "GET")
	req.Header.Set("Access-Control-Request-Headers", "Authorization, X-Agent-Status-Key")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusNoContent {
		t.Fatalf("OPTIONS status=%d want 204", res.StatusCode)
	}
	if got := res.Header.Get("Access-Control-Allow-Origin"); got != "*" {
		t.Fatalf("ACAO=%q want *", got)
	}
	if got := res.Header.Get("Access-Control-Allow-Headers"); !strings.Contains(got, "Authorization") || !strings.Contains(got, "X-Agent-Status-Key") {
		t.Fatalf("ACAH=%q missing auth headers", got)
	}

	// 验证 gzip 压缩正常生效（禁用 Go Client 自动解压以检查 Content-Encoding）。
	tr := &http.Transport{DisableCompression: true}
	defer tr.CloseIdleConnections()
	rawClient := &http.Client{Transport: tr}
	req2, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/machines", nil)
	req2.Header.Set("Authorization", "Bearer dev-secret")
	req2.Header.Set("Accept-Encoding", "gzip")
	res2, err := rawClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	res2.Body.Close()
	if res2.StatusCode != http.StatusOK || res2.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("gzip check failed: status=%d ce=%q", res2.StatusCode, res2.Header.Get("Content-Encoding"))
	}
}

func TestUsageEventsHTTP(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(50),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 未鉴权拒绝
	res, err := http.Get(ts.URL + "/api/v1/usage/events")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauth status=%d want 401", res.StatusCode)
	}

	now := time.Now().UTC().Truncate(time.Second)
	body := map[string]interface{}{
		"machine_id":   "m1",
		"machine_name": "desk-linux",
		"platform":     "linux",
		"reported_at":  now.Format(time.RFC3339),
		"events": []map[string]interface{}{
			{
				"dedupe_key":       "ev-1",
				"agent":            "claude",
				"model":            "claude-sonnet-4-6",
				"session_id":       "sess-1",
				"session_title":    "接口联调",
				"cwd":              "/work/demo",
				"occurred_at":      now.Add(-2 * time.Minute).Format(time.RFC3339),
				"input_tokens":     1000,
				"output_tokens":    300,
				"cache_hit_tokens": 4000,
				"duration_ms":      1200,
				"is_turn_start":    true,
			},
			{
				"dedupe_key":       "ev-2",
				"agent":            "codex",
				"model":            "gpt-5-4",
				"session_id":       "sess-2",
				"session_title":    "前端列表",
				"cwd":              "/work/demo",
				"occurred_at":      now.Add(-1 * time.Minute).Format(time.RFC3339),
				"input_tokens":     2000,
				"output_tokens":    500,
				"reasoning_tokens": 400,
				"cache_hit_tokens": 8000,
			},
		},
	}
	raw, _ := json.Marshal(body)
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/usage/report", bytes.NewReader(raw))
	req.Header.Set("Authorization", "Bearer dev-secret")
	req.Header.Set("Content-Type", "application/json")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("report status=%d", res.StatusCode)
	}

	// 首页 limit=1
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/usage/events?limit=1", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var p1 apitypes.UsageEventsResponse
	_ = json.NewDecoder(res.Body).Decode(&p1)
	res.Body.Close()
	if res.StatusCode != http.StatusOK || len(p1.Items) != 1 || !p1.HasMore || p1.NextCursor == "" || p1.Total == nil || *p1.Total != 2 || p1.Summary == nil || p1.Summary.EventCount != 2 {
		t.Fatalf("unexpected page1: status=%d resp=%+v", res.StatusCode, p1)
	}
	if p1.Items[0].Agent != "codex" || p1.Items[0].MachineName != "desk-linux" {
		t.Fatalf("unexpected newest event: %+v", p1.Items[0])
	}

	// 游标翻页
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/usage/events?limit=1&cursor="+p1.NextCursor, nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var p2 apitypes.UsageEventsResponse
	_ = json.NewDecoder(res.Body).Decode(&p2)
	res.Body.Close()
	if res.StatusCode != http.StatusOK || len(p2.Items) != 1 || p2.HasMore || p2.Items[0].Agent != "claude" || p2.Items[0].DurationMs != 1200 {
		t.Fatalf("unexpected page2: status=%d resp=%+v", res.StatusCode, p2)
	}

	// 非法游标返回 400
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/api/v1/usage/events?cursor=bad_cursor", nil)
	req.Header.Set("Authorization", "Bearer dev-secret")
	res, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("invalid cursor status=%d want 400", res.StatusCode)
	}
}

func TestSubagentDoneSuppressesNotificationAndStatusCommandsEnqueue(t *testing.T) {
	srv := &Server{Store: store.NewMemory(50), Hub: NewHub(), Key: "dev-secret"}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 连接 WebSocket 客户端监听广播事件。
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws"
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer dev-secret")
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, hdr)
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer conn.Close()

	now := time.Now().UTC()
	reportBody, _ := json.Marshal(apitypes.ReportRequest{
		MachineID: "m1", MachineName: "linux-box", Platform: "linux", ReportedAt: now,
		Sessions: []apitypes.Session{
			{
				Agent:           "claude",
				SessionID:       "root-1",
				DisplayName:     "proj",
				State:           apitypes.StateConfirm,
				Confidence:      apitypes.ConfidenceExact,
				AttentionReason: "等待命令审批",
				UpdatedAt:       now,
			},
			{
				Agent:           "claude",
				SessionID:       "child-1",
				ParentSessionID: "root-1",
				DisplayName:     "sub",
				State:           apitypes.StateDone,
				Confidence:      apitypes.ConfidenceExact,
				UpdatedAt:       now,
			},
			{
				Agent:           "antigravity",
				SessionID:       "child-working",
				ParentSessionID: "root-1",
				DisplayName:     "image-generator",
				State:           apitypes.StateWorking,
				Confidence:      apitypes.ConfidenceExact,
				UpdatedAt:       now,
			},
		},
	})
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/report", bytes.NewReader(reportBody))
	req.Header.Set("Authorization", "Bearer dev-secret")
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("report status=%d", res.StatusCode)
	}

	_ = conn.SetReadDeadline(time.Now().Add(400 * time.Millisecond))
	var rootNotify *apitypes.NotificationPayload
	childNotified := false
	childUpsertSeen := false
	for {
		_, data, err := conn.ReadMessage()
		if err != nil {
			break
		}
		var env struct {
			Type    string          `json:"type"`
			Payload json.RawMessage `json:"payload"`
		}
		if json.Unmarshal(data, &env) != nil {
			continue
		}
		switch env.Type {
		case apitypes.WSSessionUpsert:
			var sess apitypes.Session
			if json.Unmarshal(env.Payload, &sess) == nil && sess.SessionID == "child-1" {
				childUpsertSeen = true
			}
		case apitypes.WSNotification:
			var n apitypes.NotificationPayload
			if json.Unmarshal(env.Payload, &n) == nil {
				if n.SessionID == "root-1" {
					cp := n
					rootNotify = &cp
				}
				if n.ParentSessionID != "" || n.SessionID == "child-1" || n.SessionID == "child-working" {
					childNotified = true
				}
			}
		}
	}
	if !childUpsertSeen {
		t.Fatalf("expected child session_upsert broadcast for detail tree")
	}
	if childNotified {
		t.Fatalf("subagent rows must NEVER broadcast standalone notifications for any state")
	}
	if rootNotify == nil || rootNotify.Confidence != apitypes.ConfidenceExact || rootNotify.AttentionReason != "等待命令审批" {
		t.Fatalf("expected root notification with confidence & attention_reason, got %+v", rootNotify)
	}

	// 验证新增的两个远程状态运维命令可以入队。
	for _, cmdType := range []string{apitypes.CommandTypeGetStatusConfig, apitypes.CommandTypeSetupStatusHooks} {
		enqBody, _ := json.Marshal(apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: cmdType,
			Payload: apitypes.CommandPayload{
				InstallAgents: []string{"claude"},
			},
		})
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/machines/m1/commands", bytes.NewReader(enqBody))
		req.Header.Set("Authorization", "Bearer dev-secret")
		req.Header.Set("Content-Type", "application/json")
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != http.StatusOK {
			t.Fatalf("enqueue %s status=%d", cmdType, res.StatusCode)
		}
	}
}

func TestUsageReportBroadcastsWSUsageUpdated(t *testing.T) {
	srv := &Server{Store: store.NewMemory(50), Hub: NewHub(), Key: "dev-secret"}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws"
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer dev-secret")
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, hdr)
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer conn.Close()

	postUsage := func(key string) {
		body, _ := json.Marshal(apitypes.UsageReportRequest{
			MachineID: "m-live",
			Events: []apitypes.UsageEvent{
				{
					DedupeKey:    key,
					Agent:        "claude",
					Model:        "claude-sonnet-4-6",
					SessionID:    "s-live",
					OccurredAt:   time.Now().UTC(),
					InputTokens:  100,
					OutputTokens: 50,
				},
			},
		})
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/usage/report", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer dev-secret")
		req.Header.Set("Content-Type", "application/json")
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != http.StatusOK {
			t.Fatalf("usage report status=%d", res.StatusCode)
		}
	}

	// 新事件应广播 usage_updated；重复事件（accepted=0）不广播噪音。
	postUsage("live-ev-1")
	postUsage("live-ev-1")

	_ = conn.SetReadDeadline(time.Now().Add(400 * time.Millisecond))
	var got []apitypes.UsageUpdatedPayload
	for {
		_, data, err := conn.ReadMessage()
		if err != nil {
			break
		}
		var env struct {
			Type    string          `json:"type"`
			Payload json.RawMessage `json:"payload"`
		}
		if json.Unmarshal(data, &env) == nil && env.Type == apitypes.WSUsageUpdated {
			var p apitypes.UsageUpdatedPayload
			if json.Unmarshal(env.Payload, &p) == nil {
				got = append(got, p)
			}
		}
	}
	if len(got) != 1 || got[0].MachineID != "m-live" || got[0].Accepted != 1 || len(got[0].Agents) != 1 || got[0].Agents[0] != "claude" {
		t.Fatalf("unexpected usage_updated broadcasts: %+v", got)
	}
}

func TestDeleteMachineEndpointBroadcastAndDisconnectMonitor(t *testing.T) {
	srv := &Server{Store: store.NewMemory(50), Hub: NewHub(), Key: "dev-secret"}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	now := time.Now().UTC()
	for _, mid := range []string{"m-del", "m-keep"} {
		_, _ = srv.Store.ApplyReport(apitypes.ReportRequest{
			MachineID: mid, MachineName: "node-" + mid, Platform: "linux", ReportedAt: now,
			Sessions: []apitypes.Session{
				{Agent: "claude", SessionID: "s-" + mid, DisplayName: "demo", State: apitypes.StateWorking, UpdatedAt: now},
			},
		})
	}

	// 1. 未鉴权删除应返回 401
	unauthReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/api/v1/machines/m-del", nil)
	unauthRes, err := http.DefaultClient.Do(unauthReq)
	if err != nil {
		t.Fatal(err)
	}
	unauthRes.Body.Close()
	if unauthRes.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauth delete status=%d, want 401", unauthRes.StatusCode)
	}

	// 2. 连接应用端 WS 与被删除设备的监控端命令 WS
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer dev-secret")
	appWS, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(ts.URL, "http")+"/api/v1/ws", hdr)
	if err != nil {
		t.Fatalf("app ws dial: %v", err)
	}
	defer appWS.Close()

	monWS, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(ts.URL, "http")+"/api/v1/monitor/ws?machine_id=m-del", hdr)
	if err != nil {
		t.Fatalf("monitor ws dial: %v", err)
	}
	defer monWS.Close()
	// 先消费建连后立即推送的 command_available，确保服务端已完成 SetMonitor 注册。
	_ = monWS.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	if _, _, err := monWS.ReadMessage(); err != nil {
		t.Fatalf("monitor ws initial message: %v", err)
	}

	// 3. 删除设备
	delReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/api/v1/machines/m-del", nil)
	delReq.Header.Set("Authorization", "Bearer dev-secret")
	delRes, err := http.DefaultClient.Do(delReq)
	if err != nil {
		t.Fatal(err)
	}
	var delBody struct {
		OK        bool   `json:"ok"`
		MachineID string `json:"machine_id"`
	}
	_ = json.NewDecoder(delRes.Body).Decode(&delBody)
	delRes.Body.Close()
	if delRes.StatusCode != http.StatusOK || !delBody.OK || delBody.MachineID != "m-del" {
		t.Fatalf("delete status=%d body=%+v", delRes.StatusCode, delBody)
	}

	// 4. 重复删除应返回 404
	delAgainReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/api/v1/machines/m-del", nil)
	delAgainReq.Header.Set("Authorization", "Bearer dev-secret")
	delAgainRes, err := http.DefaultClient.Do(delAgainReq)
	if err != nil {
		t.Fatal(err)
	}
	delAgainRes.Body.Close()
	if delAgainRes.StatusCode != http.StatusNotFound {
		t.Fatalf("second delete status=%d, want 404", delAgainRes.StatusCode)
	}

	// 5. 应用端 WS 应收到 machine_deleted 广播
	_ = appWS.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	var gotDeleted *apitypes.MachineDeletedPayload
	for {
		_, data, err := appWS.ReadMessage()
		if err != nil {
			break
		}
		var env struct {
			Type    string          `json:"type"`
			Payload json.RawMessage `json:"payload"`
		}
		if json.Unmarshal(data, &env) == nil && env.Type == apitypes.WSMachineDeleted {
			var p apitypes.MachineDeletedPayload
			if json.Unmarshal(env.Payload, &p) == nil {
				gotDeleted = &p
				break
			}
		}
	}
	if gotDeleted == nil || gotDeleted.MachineID != "m-del" {
		t.Fatalf("expected machine_deleted ws event for m-del, got %+v", gotDeleted)
	}

	// 6. 被删设备的监控端 WS 应被服务端主动断开
	_ = monWS.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	if _, _, err := monWS.ReadMessage(); err == nil {
		t.Fatalf("expected monitor ws to be closed after delete")
	}

	// 7. 仅保留 m-keep
	machines := srv.Store.ListMachines()
	if len(machines) != 1 || machines[0].MachineID != "m-keep" {
		t.Fatalf("remaining machines=%+v, want only m-keep", machines)
	}
}

func TestBatchUpgradeProgressAndOnlineWS(t *testing.T) {
	srv := &Server{
		Key:   "dev-secret",
		Store: store.NewMemory(50),
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 连接应用端 WS 接收 command_updated 实时广播
	appWSURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws?key=dev-secret"
	appWS, _, err := websocket.DefaultDialer.Dial(appWSURL, nil)
	if err != nil {
		t.Fatalf("dial app ws: %v", err)
	}
	defer appWS.Close()

	auth := func(req *http.Request) {
		req.Header.Set("Authorization", "Bearer dev-secret")
		req.Header.Set("Content-Type", "application/json")
	}

	// 1. 批量下发两台设备升级
	batchBody, _ := json.Marshal(apitypes.BatchUpgradeRequest{
		TargetVersion: "v1.5.0",
		Targets: []apitypes.BatchUpgradeTarget{
			{MachineID: "m1"},
			{MachineID: "m2"},
		},
	})
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/upgrades/batch", bytes.NewReader(batchBody))
	auth(req)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var batchResp apitypes.BatchUpgradeResponse
	_ = json.NewDecoder(res.Body).Decode(&batchResp)
	res.Body.Close()
	if res.StatusCode != http.StatusOK || len(batchResp.Commands) != 2 {
		t.Fatalf("batch status=%d resp=%+v", res.StatusCode, batchResp)
	}
	cmdM1 := batchResp.Commands[0]

	// 2. 再次批量提交 m1 应被识别为 skipped（避免并发升级冲突）
	req2, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/upgrades/batch", bytes.NewReader(batchBody))
	auth(req2)
	res2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	var batchResp2 apitypes.BatchUpgradeResponse
	_ = json.NewDecoder(res2.Body).Decode(&batchResp2)
	res2.Body.Close()
	if len(batchResp2.Skipped) != 2 {
		t.Fatalf("expected 2 skipped on duplicate batch, got %+v", batchResp2)
	}

	// 3. 模拟 m1 拉取并回报下载进度与 awaiting_online
	pullBody, _ := json.Marshal(apitypes.CommandsPullRequest{MachineID: "m1", Limit: 1})
	pReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/commands/pull", bytes.NewReader(pullBody))
	auth(pReq)
	pRes, err := http.DefaultClient.Do(pReq)
	if err != nil {
		t.Fatal(err)
	}
	pRes.Body.Close()

	progBody, _ := json.Marshal(apitypes.CommandProgressRequest{
		MachineID:    "m1",
		Stage:        apitypes.CommandStageAwaitingOnline,
		StageMessage: "等待新版本上线",
		Progress:     100,
		ResultJSON:   `{"from_version":"v1.4.0","to_version":"v1.5.0","restart_scheduled":true}`,
	})
	prReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/commands/"+cmdM1.ID+"/progress", bytes.NewReader(progBody))
	auth(prReq)
	prRes, err := http.DefaultClient.Do(prReq)
	if err != nil {
		t.Fatal(err)
	}
	prRes.Body.Close()
	if prRes.StatusCode != http.StatusOK {
		t.Fatalf("progress status=%d", prRes.StatusCode)
	}

	// 4. 模拟 m1 新版本 v1.5.0 上报心跳，服务端自动确认升级完成
	repBody, _ := json.Marshal(apitypes.ReportRequest{
		MachineID:   "m1",
		MachineName: "node-1",
		Platform:    "linux",
		Version:     "v1.5.0",
		ReportedAt:  time.Now().UTC(),
	})
	repReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/report", bytes.NewReader(repBody))
	auth(repReq)
	repRes, err := http.DefaultClient.Do(repReq)
	if err != nil {
		t.Fatal(err)
	}
	repRes.Body.Close()
	if repRes.StatusCode != http.StatusOK {
		t.Fatalf("report status=%d", repRes.StatusCode)
	}

	// 5. GET /api/v1/commands?type=self_update 能查到 m1 已完成、m2 仍在排队
	listReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/commands?type=self_update&recent_sec=600", nil)
	auth(listReq)
	listRes, err := http.DefaultClient.Do(listReq)
	if err != nil {
		t.Fatal(err)
	}
	var listBody apitypes.CommandListResponse
	_ = json.NewDecoder(listRes.Body).Decode(&listBody)
	listRes.Body.Close()
	if len(listBody.Commands) != 2 {
		t.Fatalf("expected 2 upgrade commands, got %+v", listBody.Commands)
	}
	gotM1, _ := srv.Store.GetCommand(cmdM1.ID)
	if gotM1.Status != apitypes.CommandStatusSucceeded || gotM1.Stage != apitypes.CommandStageCompleted {
		t.Fatalf("expected m1 upgrade completed, got %+v", gotM1)
	}

	// 6. 验证应用端 WS 收到了 m1 的 command_updated 完成事件
	_ = appWS.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	sawCompleted := false
	for {
		_, data, err := appWS.ReadMessage()
		if err != nil {
			break
		}
		var env struct {
			Type    string                  `json:"type"`
			Payload apitypes.MachineCommand `json:"payload"`
		}
		if json.Unmarshal(data, &env) == nil && env.Type == apitypes.WSCommandUpdated {
			if env.Payload.ID == cmdM1.ID && env.Payload.Status == apitypes.CommandStatusSucceeded {
				sawCompleted = true
				break
			}
		}
	}
	if !sawCompleted {
		t.Fatalf("expected WS command_updated succeeded event for %s", cmdM1.ID)
	}
}

func TestUpgradeDownloadURLAllowlistAndTimeoutWSBroadcast(t *testing.T) {
	st := store.NewMemory(50)
	srv := &Server{Key: "sec", Store: st, Hub: NewHub()}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	auth := func(req *http.Request) {
		req.Header.Set("Authorization", "Bearer sec")
		req.Header.Set("Content-Type", "application/json")
	}

	// 1. 单设备下发与批量升级均应拒绝非法 download_url（400），且批量接口不得部分入队。
	badBatch, _ := json.Marshal(apitypes.BatchUpgradeRequest{
		Targets: []apitypes.BatchUpgradeTarget{
			{MachineID: "m-ok", TargetVersion: "v2.0.0", DownloadURL: "/api/v1/releases/download?version=v2.0.0&os=linux&arch=amd64"},
			{MachineID: "m-bad", TargetVersion: "v2.0.0", DownloadURL: "https://evil.example/payload"},
		},
	})
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/upgrades/batch", bytes.NewReader(badBatch))
	auth(req)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid batch download_url, got %d", res.StatusCode)
	}
	if cmds := st.ListCommands(apitypes.CommandListQuery{}); len(cmds) != 0 {
		t.Fatalf("invalid batch must not partially enqueue valid targets, got %+v", cmds)
	}

	badSingle, _ := json.Marshal(apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			DownloadURL: "//evil.example/api/v1/releases/download",
		},
	})
	req2, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/machines/m1/commands", bytes.NewReader(badSingle))
	auth(req2)
	res2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	res2.Body.Close()
	if res2.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid single command download_url, got %d", res2.StatusCode)
	}

	// 2. handleReport 必须使用本次请求原始 Version/BinarySHA256，不被库里陈旧 SHA 毒化确认流程。
	st.ApplyReport(apitypes.ReportRequest{
		MachineID:    "m-sha",
		MachineName:  "node-sha",
		Platform:     "linux",
		Version:      "v1.0.0",
		BinarySHA256: "1111111111111111111111111111111111111111111111111111111111111111",
		ReportedAt:   time.Now().UTC(),
	})
	cmdSha, err := st.EnqueueCommand("m-sha", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v2.0.0",
			SHA256:        "2222222222222222222222222222222222222222222222222222222222222222",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	_, _ = st.PullCommands("m-sha", 1)
	_, _ = st.UpdateCommandProgress(cmdSha.ID, apitypes.CommandProgressRequest{
		MachineID: "m-sha",
		Stage:     apitypes.CommandStageAwaitingOnline,
		Progress:  100,
	})
	// 新版本上报仅带 Version="v2.0.0" 未带 BinarySHA256：不应被库里旧 SHA "1111..." 回填导致校验失败！
	repBody, _ := json.Marshal(apitypes.ReportRequest{
		MachineID:   "m-sha",
		MachineName: "node-sha",
		Platform:    "linux",
		Version:     "v2.0.0",
		ReportedAt:  time.Now().UTC(),
	})
	repReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/report", bytes.NewReader(repBody))
	auth(repReq)
	repRes, err := http.DefaultClient.Do(repReq)
	if err != nil {
		t.Fatal(err)
	}
	repRes.Body.Close()
	gotSha, _ := st.GetCommand(cmdSha.ID)
	if gotSha.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("expected report with Version=v2.0.0 to confirm without stale DB SHA poisoning, got %+v", gotSha)
	}

	// 3. 只读 GET /api/v1/commands 与 GET /api/v1/commands/{id} 不得吞掉超时事件，清理循环仍需广播 WS command_updated(timed_out)。
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws?key=sec"
	appWS, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer appWS.Close()

	cmdExp, err := st.EnqueueCommand("m-timeout", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v2.0.0",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	// 先模拟读接口轮询，再推进时间触发清理广播。
	gReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/commands/"+cmdExp.ID, nil)
	auth(gReq)
	gRes, err := http.DefaultClient.Do(gReq)
	if err != nil {
		t.Fatal(err)
	}
	gRes.Body.Close()

	lReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/commands?active_only=true", nil)
	auth(lReq)
	lRes, err := http.DefaultClient.Do(lReq)
	if err != nil {
		t.Fatal(err)
	}
	lRes.Body.Close()

	future := time.Now().UTC().Add(time.Duration(store.CommandQueuedTimeoutSec+30) * time.Second)
	if n := srv.expireAndBroadcastCommands(future); n != 1 {
		t.Fatalf("expected 1 expired command broadcast, got %d", n)
	}

	_ = appWS.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	sawTimedOut := false
	for {
		_, data, err := appWS.ReadMessage()
		if err != nil {
			break
		}
		var env struct {
			Type    string                  `json:"type"`
			Payload apitypes.MachineCommand `json:"payload"`
		}
		if json.Unmarshal(data, &env) == nil && env.Type == apitypes.WSCommandUpdated {
			if env.Payload.ID == cmdExp.ID && env.Payload.Status == apitypes.CommandStatusTimedOut {
				sawTimedOut = true
				break
			}
		}
	}
	if !sawTimedOut {
		t.Fatalf("expected WS command_updated timed_out event for %s", cmdExp.ID)
	}
}

func TestWriteJSONEncodingFailureReturns500(t *testing.T) {
	rec := httptest.NewRecorder()
	writeJSON(rec, http.StatusOK, map[string]float64{"bad": math.NaN()})
	if rec.Code != http.StatusInternalServerError {
		t.Fatalf("expected HTTP 500 when JSON marshal fails, got %d body=%q", rec.Code, rec.Body.String())
	}
	var errBody apitypes.ErrorBody
	if err := json.Unmarshal(rec.Body.Bytes(), &errBody); err != nil || errBody.Error.Code != "internal_error" {
		t.Fatalf("expected valid JSON error body, got %q err=%v", rec.Body.String(), err)
	}
}

func TestRunCleanupOnceBroadcastsOfflineAndResetSessions(t *testing.T) {
	st, err := store.NewSQLite(filepath.Join(t.TempDir(), "cleanup_ws.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })

	srv := &Server{
		Key:   "dev-secret",
		Store: st,
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	staleAt := time.Now().UTC().Add(-5 * time.Minute)
	st.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m-lap",
		MachineName: "笔记本#公司",
		Platform:    "windows",
		ReportedAt:  staleAt,
		Sessions: []apitypes.Session{
			{Agent: "antigravity", SessionID: "s-work", DisplayName: "整理文档", State: apitypes.StateWorking, UpdatedAt: staleAt},
			{Agent: "pi", SessionID: "s-done", DisplayName: "已完成", State: apitypes.StateDone, UpdatedAt: staleAt},
		},
	})

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws?key=dev-secret"
	appWS, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial ws: %v", err)
	}
	defer appWS.Close()

	res := srv.runCleanupOnce(86400, 100, 120)
	if len(res.OfflineMachines) != 1 || len(res.ResetSessions) != 1 {
		t.Fatalf("unexpected cleanup result: %+v", res)
	}

	_ = appWS.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	gotOffline := false
	gotResetUpsert := false
	gotNotification := false
	for {
		_, data, err := appWS.ReadMessage()
		if err != nil {
			break
		}
		var env struct {
			Type    string          `json:"type"`
			Payload json.RawMessage `json:"payload"`
		}
		if json.Unmarshal(data, &env) != nil {
			continue
		}
		switch env.Type {
		case apitypes.WSMachineOffline:
			var mac apitypes.Machine
			if json.Unmarshal(env.Payload, &mac) == nil && mac.MachineID == "m-lap" && !mac.Online {
				gotOffline = true
			}
		case apitypes.WSSessionUpsert:
			var sess apitypes.Session
			if json.Unmarshal(env.Payload, &sess) == nil && sess.SessionID == "s-work" && sess.State == apitypes.StateIdle && sess.StartedAt == nil {
				gotResetUpsert = true
			}
		case apitypes.WSNotification:
			gotNotification = true
		}
		if gotOffline && gotResetUpsert {
			break
		}
	}
	if !gotOffline || !gotResetUpsert {
		t.Fatalf("expected machine_offline=%v and session_upsert=%v", gotOffline, gotResetUpsert)
	}
	if gotNotification {
		t.Fatalf("offline cleanup should not emit noisy push notifications")
	}
}
