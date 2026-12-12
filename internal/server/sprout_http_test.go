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
			InputTokens:  60_000_000, // 300 pts
			OutputTokens: 2_500_000,  // 250 pts -> total 558 pts -> 2 draws unlocked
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

	// 2. 获取温室全貌（今日满 500 分解锁 2 抽，尚未抽花）
	resp := doReq(http.MethodGet, "/api/v1/sprout/garden?days=30&tz_offset_min=480", nil)
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	var garden apitypes.SproutGardenResponse
	if err := json.NewDecoder(resp.Body).Decode(&garden); err != nil {
		t.Fatalf("decode garden: %v", err)
	}
	if !garden.Lottery.CanDrawToday || garden.Lottery.TodayDrawsUnlocked != 2 || garden.Summary.TotalBlooms != 0 {
		t.Fatalf("expected CanDrawToday=true, 2 unlocked draws and 0 blooms before draw, got lottery=%+v blooms=%d",
			garden.Lottery, garden.Summary.TotalBlooms)
	}

	// 3. 切换抽花主题池至中国传统花，校验非法池拦截与抽花命中传统花品种
	respBadPool := doReq(http.MethodPut, "/api/v1/sprout/profile?tz_offset_min=480", map[string]any{
		"draw_pool": "unknown_pool",
	})
	respBadPool.Body.Close()
	if respBadPool.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid draw_pool, got %d", respBadPool.StatusCode)
	}
	respPool := doReq(http.MethodPut, "/api/v1/sprout/profile?tz_offset_min=480", map[string]any{
		"draw_pool": apitypes.SproutPoolCNTraditional,
	})
	defer respPool.Body.Close()
	if respPool.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 switching draw_pool, got %d", respPool.StatusCode)
	}

	// 连续抽取今日第 1、2 朵花（均来自中国传统花池，2 朵后同步解锁宜兴紫砂盆）
	drawResp := doReq(http.MethodPost, "/api/v1/sprout/draw?tz_offset_min=480", nil)
	defer drawResp.Body.Close()
	if drawResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 drawing sprout #1, got %d", drawResp.StatusCode)
	}
	var drawRes apitypes.SproutDrawResult
	if err := json.NewDecoder(drawResp.Body).Decode(&drawRes); err != nil {
		t.Fatalf("decode drawRes: %v", err)
	}
	if drawRes.Variety == "" || drawRes.DrawSlot != 1 || drawRes.Garden.Summary.TotalBlooms != 1 {
		t.Fatalf("expected slot 1 and 1 bloom after first draw, got %+v", drawRes)
	}
	if len(drawRes.Variety) < 3 || drawRes.Variety[:3] != "cn_" {
		t.Fatalf("expected cn_traditional variety from cn_traditional pool, got %q", drawRes.Variety)
	}

	drawResp2 := doReq(http.MethodPost, "/api/v1/sprout/draw?tz_offset_min=480", nil)
	defer drawResp2.Body.Close()
	if drawResp2.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 drawing sprout #2, got %d", drawResp2.StatusCode)
	}
	var drawRes2 apitypes.SproutDrawResult
	if err := json.NewDecoder(drawResp2.Body).Decode(&drawRes2); err != nil {
		t.Fatalf("decode drawRes2: %v", err)
	}
	if drawRes2.DrawSlot != 2 || drawRes2.BonusMultiplier != 1.2 || drawRes2.Garden.Summary.TotalBlooms != 2 {
		t.Fatalf("expected slot 2 with 1.2x bonus and 2 blooms after second draw, got %+v", drawRes2)
	}

	// 第 3 次抽取因尚未达 1200 分，应返回 400
	drawResp3 := doReq(http.MethodPost, "/api/v1/sprout/draw?tz_offset_min=480", nil)
	defer drawResp3.Body.Close()
	if drawResp3.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 drawing sprout #3 before 1200 pts, got %d", drawResp3.StatusCode)
	}

	// 4. 装备已解锁的初次破土徽章并保存自定义展示架排序与单盆独立花盆（2 朵已解锁 wicker）
	resp2 := doReq(http.MethodPut, "/api/v1/sprout/profile?tz_offset_min=480", map[string]any{
		"equipped_pot":   "terracotta",
		"featured_badge": "first_bloom",
		"showcase_slots": []map[string]any{
			{"day": garden.Today, "draw_slot": 2, "pot": "wicker"},
			{"day": garden.Today, "draw_slot": 1, "pot": "terracotta"},
		},
	})
	defer resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 updating profile with showcase_slots, got %d", resp2.StatusCode)
	}
	var updatedProf apitypes.SproutProfile
	if err := json.NewDecoder(resp2.Body).Decode(&updatedProf); err != nil {
		t.Fatalf("decode updated profile: %v", err)
	}
	if len(updatedProf.ShowcaseSlots) != 2 || updatedProf.ShowcaseSlots[0].Pot != "wicker" || updatedProf.ShowcaseSlots[0].DrawSlot != 2 {
		t.Fatalf("unexpected showcase_slots in response: %+v", updatedProf.ShowcaseSlots)
	}

	// 未解锁花盆放入展示架应返回 400
	respBadSlot := doReq(http.MethodPut, "/api/v1/sprout/profile?tz_offset_min=480", map[string]any{
		"showcase_slots": []map[string]any{
			{"day": garden.Today, "draw_slot": 1, "pot": "astral"},
		},
	})
	defer respBadSlot.Body.Close()
	if respBadSlot.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for locked pot in showcase_slots, got %d", respBadSlot.StatusCode)
	}

	// 5. 写入当日手记与花架置顶
	resp3 := doReq(http.MethodPut, "/api/v1/sprout/notes/"+garden.Today, map[string]any{
		"note":   "首日抽花留念",
		"pinned": true,
	})
	defer resp3.Body.Close()
	if resp3.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 saving note, got %d", resp3.StatusCode)
	}

	// 6. 重置温室记录为从今日重新起算
	respReset := doReq(http.MethodPost, "/api/v1/sprout/reset?tz_offset_min=480", nil)
	defer respReset.Body.Close()
	if respReset.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 resetting garden, got %d", respReset.StatusCode)
	}
}
