package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestUsagePricingAndInsightHTTP(t *testing.T) {
	st := store.NewMemory(50)
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m1",
		MachineName: "dev-box",
		Platform:    "linux",
		ReportedAt:  now,
		Events: []apitypes.UsageEvent{
			{
				DedupeKey:      "k1",
				Agent:          "claude",
				Model:          "claude-sonnet-4-6",
				SessionID:      "s1",
				SessionTitle:   "API 调试",
				Cwd:            "/repo/demo",
				OccurredAt:     now.Add(-30 * time.Minute),
				InputTokens:    5_000,
				OutputTokens:   1_000,
				CacheHitTokens: 15_000,
				TTFTMs:         650,
				StreamingMs:    2_000,
				DurationMs:     2_650,
				IsTurnStart:    true,
			},
		},
	})

	srv := &Server{Key: "secret", Store: st, Hub: NewHub()}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	doGet := func(path string) *http.Response {
		t.Helper()
		req, err := http.NewRequest(http.MethodGet, ts.URL+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer secret")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}

	// 1. /api/v1/usage/pricing (full + single model)
	resp := doGet("/api/v1/usage/pricing")
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("pricing status=%d", resp.StatusCode)
	}
	var pr apitypes.ModelPricingResponse
	if err := json.NewDecoder(resp.Body).Decode(&pr); err != nil {
		t.Fatal(err)
	}
	if len(pr.Models) < 10 {
		t.Fatalf("expected >=10 bundled models, got %d", len(pr.Models))
	}

	respOne := doGet("/api/v1/usage/pricing?model=claude-sonnet-4-6")
	defer respOne.Body.Close()
	var prOne apitypes.ModelPricingResponse
	if err := json.NewDecoder(respOne.Body).Decode(&prOne); err != nil {
		t.Fatal(err)
	}
	if len(prOne.Models) != 1 || prOne.Models[0].Provider != "anthropic" || prOne.Models[0].ReleasedAt == "" {
		t.Fatalf("unexpected single pricing: %+v", prOne.Models)
	}

	// 2. /api/v1/usage/insight (model)
	q := url.Values{
		"kind":          {"model"},
		"key":           {"claude-sonnet-4-6"},
		"from":          {now.Add(-2 * time.Hour).Format(time.RFC3339)},
		"to":            {now.Format(time.RFC3339)},
		"tz_offset_min": {"480"},
	}
	respIns := doGet("/api/v1/usage/insight?" + q.Encode())
	defer respIns.Body.Close()
	if respIns.StatusCode != http.StatusOK {
		t.Fatalf("insight status=%d", respIns.StatusCode)
	}
	var ins apitypes.UsageInsightResponse
	if err := json.NewDecoder(respIns.Body).Decode(&ins); err != nil {
		t.Fatal(err)
	}
	if ins.Kind != "model" || ins.Summary.EventCount != 1 || ins.ModelInfo == nil {
		t.Fatalf("unexpected insight: %+v", ins)
	}

	// 3. validation error check
	badPaths := []string{
		"/api/v1/usage/insight?kind=model",
		"/api/v1/usage/insight?kind=bogus&key=x",
		"/api/v1/usage/insight?kind=day&key=not-a-date",
		"/api/v1/usage/insight?kind=day&key=2026-02-30",
		"/api/v1/usage/insight?kind=mover&mover_dim=invalid&key=claude",
		"/api/v1/usage/insight?kind=model&key=claude-sonnet-4-6&from=2026-12-06T12:00:00Z&to=2026-12-05T12:00:00Z",
		"/api/v1/usage/insight?kind=model&key=claude-sonnet-4-6&from=2024-01-01T00:00:00Z&to=2026-12-06T00:00:00Z",
		"/api/v1/usage/insight?kind=mover&mover_dim=model&key=claude-sonnet-4-6&prev_from=2026-12-05T00:00:00Z",
	}
	for _, p := range badPaths {
		respBad := doGet(p)
		respBad.Body.Close()
		if respBad.StatusCode != http.StatusBadRequest {
			t.Fatalf("expected 400 for %s, got %d", p, respBad.StatusCode)
		}
	}
}
