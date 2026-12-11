package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestQuotaReportAndListHTTP(t *testing.T) {
	st := store.NewMemory(50)
	srv := &Server{
		Key:   "test-key",
		Store: st,
		Hub:   NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 未鉴权请求应返回 401。
	unauthRes, err := http.Get(ts.URL + "/api/v1/quotas")
	if err != nil {
		t.Fatal(err)
	}
	unauthRes.Body.Close()
	if unauthRes.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", unauthRes.StatusCode)
	}

	rem := 92.5
	used := 7.5
	reset := time.Date(2026, 12, 6, 19, 0, 0, 0, time.UTC)
	payload := apitypes.QuotaReportRequest{
		MachineID:    "dev-1",
		MachineName:  "LinuxDev",
		Platform:     "linux",
		ReportedAt:   time.Date(2026, 12, 6, 14, 0, 0, 0, time.UTC),
		FullSnapshot: true,
		Snapshots: []apitypes.AgentQuotaSnapshot{
			{
				Agent:        "antigravity",
				AccountKey:   "u***@gmail.com",
				AccountLabel: "u***@gmail.com",
				PlanTier:     "Pro",
				Source:       "cli",
				Status:       apitypes.QuotaStatusOK,
				Buckets: []apitypes.QuotaBucket{
					{
						ID:            "gemini-5h",
						Group:         "Gemini Models",
						Label:         "5h Limit",
						Window:        apitypes.QuotaWindow5h,
						WindowMinutes: 300,
						RemainingPct:  &rem,
						UsedPct:       &used,
						ResetsAt:      &reset,
					},
				},
			},
		},
		Diagnostics: []apitypes.QuotaDiagnostic{
			{Agent: "antigravity", Installed: true, LoggedIn: true, Status: "ok"},
			{Agent: "codex", Installed: false, LoggedIn: false, Status: "not_installed"},
		},
	}

	raw, _ := json.Marshal(payload)
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/quotas/report", bytes.NewReader(raw))
	req.Header.Set("Authorization", "Bearer test-key")
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", res.StatusCode)
	}
	var repResp apitypes.QuotaReportResponse
	if err := json.NewDecoder(res.Body).Decode(&repResp); err != nil {
		t.Fatal(err)
	}
	if !repResp.OK || repResp.Updated != 1 {
		t.Fatalf("unexpected report response: %+v", repResp)
	}

	// 查询 GET /api/v1/quotas?machine_id=dev-1
	getReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/quotas?machine_id=dev-1", nil)
	getReq.Header.Set("Authorization", "Bearer test-key")
	getRes, err := http.DefaultClient.Do(getReq)
	if err != nil {
		t.Fatal(err)
	}
	defer getRes.Body.Close()
	if getRes.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", getRes.StatusCode)
	}
	var listResp apitypes.QuotaListResponse
	if err := json.NewDecoder(getRes.Body).Decode(&listResp); err != nil {
		t.Fatal(err)
	}
	if len(listResp.Quotas) != 1 || listResp.Quotas[0].Agent != "antigravity" || !listResp.Quotas[0].MachineOnline {
		t.Fatalf("unexpected quota list: %+v", listResp)
	}
	if len(listResp.Diagnostics["dev-1"]) != 2 {
		t.Fatalf("expected 2 diagnostics, got %+v", listResp.Diagnostics)
	}

	// 上报一条对应窗口内的用量事件并查询 POST /api/v1/quotas/window-usage。
	now := time.Date(2026, 12, 6, 14, 0, 0, 0, time.UTC)
	winReset := now.Add(3 * time.Hour)
	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:  "dev-1",
		ReportedAt: now,
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:    "q-win-1",
				Agent:        "antigravity",
				AccountKey:   "u***@gmail.com",
				Model:        "gemini-2.5-pro",
				OccurredAt:   now.Add(-30 * time.Minute),
				InputTokens:  2_000_000,
				OutputTokens: 500_000,
			},
		},
	})
	winReqBody, _ := json.Marshal(apitypes.QuotaWindowUsageRequest{
		Agent:      "antigravity",
		AccountKey: "u***@gmail.com",
		MachineIDs: []string{"dev-1"},
		Now:        &now,
		Buckets: []apitypes.QuotaWindowUsageBucketSpec{
			{ID: "gemini-5h", Group: "Gemini Models", Window: apitypes.QuotaWindow5h, WindowMinutes: 300, ResetsAt: &winReset},
		},
	})
	winReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/quotas/window-usage", bytes.NewReader(winReqBody))
	winReq.Header.Set("Authorization", "Bearer test-key")
	winReq.Header.Set("Content-Type", "application/json")
	winRes, err := http.DefaultClient.Do(winReq)
	if err != nil {
		t.Fatal(err)
	}
	defer winRes.Body.Close()
	if winRes.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for window-usage, got %d", winRes.StatusCode)
	}
	var winResp apitypes.QuotaWindowUsageResponse
	if err := json.NewDecoder(winRes.Body).Decode(&winResp); err != nil {
		t.Fatal(err)
	}
	if len(winResp.Buckets) != 1 || winResp.Buckets[0].RealUsage != 2_500_000 || winResp.Buckets[0].EventCount != 1 {
		t.Fatalf("unexpected window-usage response: %+v", winResp)
	}
}
