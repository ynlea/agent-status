package pricing

import (
	"context"
	"math"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/ynlea/agent-status/internal/store"
)

func TestSyncLiteLLMAndOpenRouterCacheMerge(t *testing.T) {
	liteSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"sample_spec": {"mode":"chat","input_cost_per_token":0.000001,"output_cost_per_token":0.000002},
			"text-embedding-3-small": {"mode":"embedding","input_cost_per_token":0.00000002,"output_cost_per_token":0},
			"gemini-2.5-pro": {"mode":"chat","input_cost_per_token":0.00000125,"output_cost_per_token":0.00001,"cache_read_input_token_cost":0.000000125,"input_cost_per_token_above_200k_tokens":0.0000025,"output_cost_per_token_above_200k_tokens":0.000015},
			"claude-sonnet-4-5-20250929": {"mode":"chat","input_cost_per_token":0.000003,"output_cost_per_token":0.000015,"cache_read_input_token_cost":0.0000003,"cache_creation_input_token_cost":0.00000375,"cache_creation_input_token_cost_above_1hr":0.000006,"input_cost_per_token_above_200k_tokens":0.000006,"output_cost_per_token_above_200k_tokens":0.0000225},
			"openrouter/gemini-2.5-pro": {"mode":"chat","input_cost_per_token":0,"output_cost_per_token":0},
			"deepseek/deepseek-v4-pro": {"mode":"chat","input_cost_per_token":0.00000165,"output_cost_per_token":0.0000033,"cache_read_input_token_cost":0.00000014}
		}`))
	}))
	defer liteSrv.Close()

	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":[
			{"id":"google/gemini-2.5-pro","pricing":{"prompt":"0.00000125","completion":"0.00001"}},
			{"id":"moonshotai/kimi-k2.5","pricing":{"prompt":"0.0000006","completion":"0.000003","input_cache_read":"0.0000001","input_cache_write":"0.00000075"}}
		]}`))
	}))
	defer orSrv.Close()

	st, err := store.NewSQLite(filepath.Join(t.TempDir(), "prices.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	res1, err := SyncLiteLLM(context.Background(), LiteLLMConfig{
		URL:        liteSrv.URL,
		HTTPClient: liteSrv.Client(),
	}, st)
	if err != nil {
		t.Fatal(err)
	}
	if res1.Upserted != 3 || res1.Skipped != 2 {
		t.Fatalf("litellm result=%+v", res1)
	}

	// OpenRouter 同步不带 gemini-2.5-pro 缓存价时，应继承 LiteLLM 的缓存读取单价；
	// 同时正确导入 OpenRouter 自身的 input_cache_read / input_cache_write。
	res2, err := SyncOpenRouter(context.Background(), Config{
		BaseURL:    orSrv.URL,
		HTTPClient: orSrv.Client(),
	}, st)
	if err != nil {
		t.Fatal(err)
	}
	if res2.Upserted != 2 {
		t.Fatalf("openrouter result=%+v", res2)
	}

	gp, ok := st.LookupModelPrice("gemini-2.5-pro")
	if !ok || gp.CacheReadPerM < 0.12 || gp.CacheReadPerM > 0.13 {
		t.Fatalf("expected preserved cache read price for gemini-2.5-pro, got %+v ok=%v", gp, ok)
	}
	kp, ok := st.LookupModelPrice("kimi-k2.5")
	if !ok || kp.CacheReadPerM < 0.099 || kp.CacheWritePerM < 0.74 {
		t.Fatalf("expected openrouter cache prices for kimi-k2.5, got %+v ok=%v", kp, ok)
	}
	dp, ok := st.LookupModelPrice("deepseek-v4-pro")
	if !ok || dp.InputPerM < 1.6 || dp.CacheReadPerM < 0.13 {
		t.Fatalf("expected litellm price for deepseek-v4-pro, got %+v ok=%v", dp, ok)
	}
	cp, ok := st.LookupModelPrice("claude-sonnet-4-5-20250929")
	if !ok || cp.CacheWrite1hPerM < 5.9 || cp.LongContextThreshold != 200000 || cp.InputAbovePerM < 5.9 || cp.OutputAbovePerM < 22.0 {
		t.Fatalf("expected 1h cache & 200k tier prices for claude-sonnet-4-5-20250929, got %+v ok=%v", cp, ok)
	}
	if gp.LongContextThreshold != 200000 || gp.InputAbovePerM < 2.4 {
		t.Fatalf("expected preserved 200k tier prices for gemini-2.5-pro after OpenRouter merge, got %+v", gp)
	}
}

func TestSyncModelMetadataPersistence(t *testing.T) {
	liteSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"acme/nova-pro": {
				"mode": "chat",
				"litellm_provider": "openai",
				"max_input_tokens": 512000,
				"max_output_tokens": 64000,
				"supports_vision": true,
				"supports_function_calling": true,
				"supports_reasoning": true,
				"supports_prompt_caching": true,
				"input_cost_per_token": 0.000002,
				"output_cost_per_token": 0.000008,
				"cache_read_input_token_cost": 0.0000002
			}
		}`))
	}))
	defer liteSrv.Close()

	orSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":[
			{
				"id": "openai/nova-pro",
				"name": "OpenAI: Nova Pro",
				"created": 1767225600,
				"context_length": 512000,
				"architecture": {"input_modalities": ["text", "image"]},
				"top_provider": {"max_completion_tokens": 64000},
				"supported_parameters": ["tools", "reasoning"],
				"pricing": {"prompt": "0.000002", "completion": "0.000008"}
			}
		]}`))
	}))
	defer orSrv.Close()

	dbPath := filepath.Join(t.TempDir(), "meta.db")
	st, err := store.NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := SyncLiteLLM(context.Background(), LiteLLMConfig{URL: liteSrv.URL, HTTPClient: liteSrv.Client()}, st); err != nil {
		t.Fatal(err)
	}
	if _, err := SyncOpenRouter(context.Background(), Config{BaseURL: orSrv.URL, HTTPClient: orSrv.Client()}, st); err != nil {
		t.Fatal(err)
	}
	_ = st.Close()

	// 重新打开 SQLite，确认元数据与价格全部持久化加载。
	st2, err := store.NewSQLite(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer st2.Close()

	p, ok := st2.LookupModelPrice("nova-pro")
	if !ok {
		t.Fatal("nova-pro missing after reload")
	}
	if p.DisplayName != "Nova Pro" || p.Provider != "openai" || p.ReleasedAt != "2026-01-01" {
		t.Fatalf("unexpected metadata: %+v", p)
	}
	if p.ContextWindow != 512000 || p.MaxOutputTokens != 64000 || len(p.Capabilities) != 4 {
		t.Fatalf("unexpected window/caps: %+v", p)
	}
	if p.CacheReadPerM < 0.19 || p.CacheReadPerM > 0.21 {
		t.Fatalf("expected preserved cache read price after openrouter merge: %+v", p)
	}
}

func TestLiteLLMFloatOverflowAndNaNGuards(t *testing.T) {
	fPtr := func(v float64) *float64 { return &v }
	cases := []struct {
		name string
		val  *float64
	}{
		{"nil", nil},
		{"nan", fPtr(math.NaN())},
		{"pos_inf", fPtr(math.Inf(1))},
		{"neg_inf", fPtr(math.Inf(-1))},
		{"negative", fPtr(-1e-6)},
		{"overflow_1e305", fPtr(1e305)},
		{"overflow_maxfloat", fPtr(math.MaxFloat64)},
	}
	for _, tc := range cases {
		if v, ok := validPerTokenToPerM(tc.val); ok {
			t.Fatalf("case %s should be rejected, got v=%v", tc.name, v)
		}
		if _, ok := MapLiteLLMModel("openai/test-bad", liteLLMModelEntry{
			Mode:               "chat",
			InputCostPerToken:  tc.val,
			OutputCostPerToken: fPtr(0.000001),
		}); ok {
			t.Fatalf("case %s should reject model mapping", tc.name)
		}
	}
	// 负窗口/负输出上限应被规整为 0。
	p, ok := MapLiteLLMModel("openai/test-ok", liteLLMModelEntry{
		Mode:               "chat",
		MaxInputTokens:     -10,
		MaxOutputTokens:    -20,
		InputCostPerToken:  fPtr(0.000002),
		OutputCostPerToken: fPtr(0.000006),
	})
	if !ok || p.ContextWindow != 0 || p.MaxOutputTokens != 0 {
		t.Fatalf("expected sanitized valid model, got ok=%v p=%+v", ok, p)
	}
}

func TestSyncLiteLLMToleratesStringTokensAndMalformedEntries(t *testing.T) {
	liteSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"sample_spec": {
				"max_tokens": "int",
				"max_input_tokens": "int",
				"max_output_tokens": "int",
				"supports_vision": "bool",
				"input_cost_per_token": "float"
			},
			"broken/entry": {
				"mode": "chat",
				"input_cost_per_token": "not-a-float",
				"output_cost_per_token": 0.000001
			},
			"anthropic/claude-test-flex": {
				"mode": "chat",
				"litellm_provider": "anthropic",
				"max_input_tokens": "200000",
				"max_output_tokens": 8192.0,
				"max_tokens": "invalid-placeholder",
				"supports_vision": "true",
				"supports_reasoning": true,
				"input_cost_per_token": 0.000003,
				"output_cost_per_token": 0.000015
			}
		}`))
	}))
	defer liteSrv.Close()

	st, err := store.NewSQLite(filepath.Join(t.TempDir(), "flex.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	res, err := SyncLiteLLM(context.Background(), LiteLLMConfig{
		URL:        liteSrv.URL,
		HTTPClient: liteSrv.Client(),
	}, st)
	if err != nil {
		t.Fatalf("SyncLiteLLM should tolerate sample_spec and malformed entries, got err=%v", err)
	}
	if res.Fetched != 3 || res.Upserted != 1 || res.Skipped != 2 {
		t.Fatalf("unexpected sync result: %+v", res)
	}
	p, ok := st.LookupModelPrice("claude-test-flex")
	if !ok {
		t.Fatal("claude-test-flex missing")
	}
	if p.ContextWindow != 200000 || p.MaxOutputTokens != 8192 {
		t.Fatalf("unexpected flex token limits: %+v", p)
	}
	if len(p.Capabilities) != 2 {
		t.Fatalf("expected vision + reasoning caps, got %+v", p.Capabilities)
	}
}
