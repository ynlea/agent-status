package pricing

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/ynlea/agent-status/internal/store"
)

type memWriter struct {
	prices map[string]store.ModelPrice
	source map[string]string
}

func newMemWriter() *memWriter {
	return &memWriter{prices: map[string]store.ModelPrice{}, source: map[string]string{}}
}

func (m *memWriter) UpsertModelPrice(p store.ModelPrice, source string) error {
	id := store.NormalizeModelID(p.ModelID)
	if id == "" {
		return nil
	}
	if m.source[id] == store.SourceOverride && source != store.SourceOverride {
		return nil
	}
	p.ModelID = id
	p.Source = source
	m.prices[id] = p
	m.source[id] = source
	return nil
}

func TestMapOpenRouterModel(t *testing.T) {
	p, ok := MapOpenRouterModel("anthropic/claude-sonnet-4.5", "0.000003", "0.000015")
	if !ok {
		t.Fatal("expected map ok")
	}
	if p.ModelID != "claude-sonnet-4-5" {
		t.Fatalf("id=%s", p.ModelID)
	}
	if p.InputPerM != 3 || p.OutputPerM != 15 {
		t.Fatalf("prices in=%v out=%v", p.InputPerM, p.OutputPerM)
	}
}

func TestSyncOpenRouterHTTP(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/models" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":[
			{"id":"anthropic/claude-haiku-4.5","pricing":{"prompt":"0.000001","completion":"0.000005"}},
			{"id":"bad/model","pricing":{"prompt":"x","completion":"1"}}
		]}`))
	}))
	defer srv.Close()

	w := newMemWriter()
	// protect override
	_ = w.UpsertModelPrice(store.ModelPrice{
		ModelID: "claude-haiku-4-5", InputPerM: 9, OutputPerM: 9, CacheReadPerM: 0.1, CacheWritePerM: 1.25,
	}, store.SourceOverride)

	res, err := SyncOpenRouter(context.Background(), Config{
		BaseURL:    srv.URL + "/api/v1",
		HTTPClient: srv.Client(),
	}, w)
	if err != nil {
		t.Fatal(err)
	}
	if res.Fetched != 2 || res.Upserted != 1 || res.Skipped != 1 {
		t.Fatalf("result=%+v", res)
	}
	p := w.prices["claude-haiku-4-5"]
	if p.InputPerM != 9 || p.Source != store.SourceOverride {
		t.Fatalf("override overwritten: %+v", p)
	}
}

func TestSyncHTTPError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "nope", 500)
	}))
	defer srv.Close()
	_, err := SyncOpenRouter(context.Background(), Config{
		BaseURL:    srv.URL + "/api/v1",
		HTTPClient: srv.Client(),
	}, newMemWriter())
	if err == nil {
		t.Fatal("expected error")
	}
}

func TestOpenRouterFloatGuardsAndVariantSelection(t *testing.T) {
	// 1. 拒绝 NaN / Inf / -Inf / 乘 1e6 溢出 / 负值。
	badVals := []string{"NaN", "nan", "Inf", "+Inf", "-Inf", "1e305", "1e308", "-0.000001"}
	for _, v := range badVals {
		if _, ok := MapOpenRouterModel("openai/gpt-bad", v, "0.000001"); ok {
			t.Fatalf("expected invalid prompt %q to be rejected", v)
		}
		if _, ok := MapOpenRouterModel("openai/gpt-bad", "0.000001", v); ok {
			t.Fatalf("expected invalid completion %q to be rejected", v)
		}
	}

	// 2. 负的 MaxCompletionTokens / ContextLength 应被规整为 0。
	p, ok := MapOpenRouterModelFull(openRouterModel{
		ID:            "openai/gpt-neg-meta",
		ContextLength: -100,
		TopProvider: openRouterTopProvider{
			ContextLength:       -50,
			MaxCompletionTokens: -4096,
		},
		Pricing: openRouterPricing{Prompt: "0.000002", Completion: "0.000008"},
	})
	if !ok {
		t.Fatal("expected valid model with sanitized metadata")
	}
	if p.ContextWindow != 0 || p.MaxOutputTokens != 0 {
		t.Fatalf("expected non-negative window/max_output, got ctx=%d maxOut=%d", p.ContextWindow, p.MaxOutputTokens)
	}

	// 3. 同模型多变体（标准付费版 vs :beta / :free）：即使 :beta/:free 排在后面也不得覆盖标准付费条目。
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":[
			{"id":"anthropic/claude-test-4.6","name":"Anthropic: Claude Test 4.6","context_length":200000,"top_provider":{"max_completion_tokens":32000},"pricing":{"prompt":"0.000003","completion":"0.000015","input_cache_read":"0.0000003"}},
			{"id":"anthropic/claude-test-4.6:beta","name":"Anthropic: Claude Test 4.6 (beta)","context_length":100000,"pricing":{"prompt":"0.000009","completion":"0.000045"}},
			{"id":"anthropic/claude-test-4.6:free","name":"Anthropic: Claude Test 4.6 (free)","pricing":{"prompt":"0","completion":"0"}},
			{"id":"bad/nan-model","pricing":{"prompt":"NaN","completion":"0.000001"}},
			{"id":"bad/overflow-model","pricing":{"prompt":"1e305","completion":"0.000001"}}
		]}`))
	}))
	defer srv.Close()

	w := newMemWriter()
	res, err := SyncOpenRouter(context.Background(), Config{
		BaseURL:    srv.URL,
		HTTPClient: srv.Client(),
	}, w)
	if err != nil {
		t.Fatal(err)
	}
	if res.Fetched != 5 || res.Upserted != 1 || res.Skipped != 2 {
		t.Fatalf("unexpected sync result: %+v", res)
	}
	got, exists := w.prices["claude-test-4-6"]
	if !exists {
		t.Fatal("expected claude-test-4-6 to be upserted")
	}
	if got.InputPerM != 3 || got.OutputPerM != 15 || got.DisplayName != "Claude Test 4.6" {
		t.Fatalf("canonical variant was clobbered: %+v", got)
	}
}
