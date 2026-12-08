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

func TestSproutHTTPFlow(t *testing.T) {
	mem := store.NewMemory(50)
	srv := &Server{Key: "test-key", Store: mem, Hub: NewHub()}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 上报 1 天足够满级的记录，触发首次开花徽章。
	now := time.Now().UTC()
	mem.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m1",
		MachineName: "DevBox",
		Platform:    "linux",
		ReportedAt:  now,
		Events: []apitypes.UsageEvent{{
			DedupeKey:    "k1",
			MachineID:    "m1",
			Agent:        "claude",
			Model:        "claude-sonnet-4-6",
			SessionID:    "s1",
			Cwd:          "/work/agent-status",
			OccurredAt:   now,
			InputTokens:  56_000_000,
			OutputTokens: 1_000_000,
		}},
	})

	doReq := func(method, path string, body any) *http.Response {
		var r *bytes.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			r = bytes.NewReader(b)
		} else {
			r = bytes.NewReader(nil)
		}
		req, _ := http.NewRequest(method, ts.URL+path, r)
		req.Header.Set("Authorization", "Bearer test-key")
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("HTTP %s %s: %v", method, path, err)
		}
		return resp
	}

	// 1. 未鉴权应返回 401
	unauth, err := http.Get(ts.URL + "/api/v1/sprout/garden")
	if err != nil {
		t.Fatalf("unauth GET: %v", err)
	}
	unauth.Body.Close()
	if unauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", unauth.StatusCode)
	}

	// 2. 获取温室全貌
	resp := doReq(http.MethodGet, "/api/v1/sprout/garden?days=30&tz_offset_min=480", nil)
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	var garden apitypes.SproutGardenResponse
	if err := json.NewDecoder(resp.Body).Decode(&garden); err != nil {
		t.Fatalf("decode garden: %v", err)
	}
	if garden.Summary.TotalBlooms != 1 || len(garden.Days) != 30 {
		t.Fatalf("unexpected garden summary/window: blooms=%d days=%d", garden.Summary.TotalBlooms, len(garden.Days))
	}

	// 3. 装备已解锁的初次破土徽章
	resp2 := doReq(http.MethodPut, "/api/v1/sprout/profile?tz_offset_min=480", map[string]any{
		"equipped_pot":   "terracotta",
		"featured_badge": "first_bloom",
	})
	defer resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 updating profile, got %d", resp2.StatusCode)
	}

	// 4. 写入当日手记与采撷
	resp3 := doReq(http.MethodPut, "/api/v1/sprout/notes/"+garden.Today, map[string]any{
		"note":    "首日开花留念",
		"harvest": true,
	})
	defer resp3.Body.Close()
	if resp3.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 saving note, got %d", resp3.StatusCode)
	}

	// 5. 非法日期格式返回 400
	resp4 := doReq(http.MethodPut, "/api/v1/sprout/notes/not-a-date", map[string]any{"note": "x"})
	defer resp4.Body.Close()
	if resp4.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for bad date, got %d", resp4.StatusCode)
	}
}
