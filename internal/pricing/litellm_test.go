package pricing

import (
	"context"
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
