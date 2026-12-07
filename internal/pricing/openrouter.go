package pricing

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/store"
)

// Config controls OpenRouter price sync.
type Config struct {
	// BaseURL is e.g. https://openrouter.ai/api/v1 (no trailing slash required).
	BaseURL string
	APIKey  string
	// HTTPClient optional; default has 30s timeout.
	HTTPClient *http.Client
}

// Result summarizes a sync run.
type Result struct {
	Fetched  int
	Upserted int
	Skipped  int
}

type openRouterResponse struct {
	Data []openRouterModel `json:"data"`
}

type openRouterArchitecture struct {
	InputModalities []string `json:"input_modalities"`
}

type openRouterTopProvider struct {
	ContextLength       int64 `json:"context_length"`
	MaxCompletionTokens int64 `json:"max_completion_tokens"`
}

type openRouterModel struct {
	ID                  string                 `json:"id"`
	Name                string                 `json:"name"`
	Created             int64                  `json:"created"`
	ContextLength       int64                  `json:"context_length"`
	Architecture        openRouterArchitecture `json:"architecture"`
	TopProvider         openRouterTopProvider  `json:"top_provider"`
	SupportedParameters []string               `json:"supported_parameters"`
	Pricing             openRouterPricing      `json:"pricing"`
}

type openRouterPricing struct {
	Prompt          string `json:"prompt"`
	Completion      string `json:"completion"`
	InputCacheRead  string `json:"input_cache_read"`
	InputCacheWrite string `json:"input_cache_write"`
}

// PriceWriter is the subset of store used by sync.
type PriceWriter interface {
	UpsertModelPrice(p store.ModelPrice, source string) error
}

// SyncOpenRouter pulls model list and upserts prices. Failures return error; partial upserts may have applied.
func SyncOpenRouter(ctx context.Context, cfg Config, w PriceWriter) (Result, error) {
	var res Result
	if w == nil {
		return res, fmt.Errorf("nil price writer")
	}
	base := strings.TrimRight(cfg.BaseURL, "/")
	if base == "" {
		base = "https://openrouter.ai/api/v1"
	}
	client := cfg.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 30 * time.Second}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/models", nil)
	if err != nil {
		return res, err
	}
	req.Header.Set("User-Agent", "agent-status-pricing/1.0")
	req.Header.Set("Accept", "application/json")
	if cfg.APIKey != "" {
		req.Header.Set("Authorization", "Bearer "+cfg.APIKey)
	}
	resp, err := client.Do(req)
	if err != nil {
		return res, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 32<<20))
	if err != nil {
		return res, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return res, fmt.Errorf("openrouter models: HTTP %d: %s", resp.StatusCode, truncate(string(body), 200))
	}
	var parsed openRouterResponse
	if err := json.Unmarshal(body, &parsed); err != nil {
		return res, fmt.Errorf("openrouter models json: %w", err)
	}
	res.Fetched = len(parsed.Data)
	// 同一规范模型名在 OpenRouter 中可能包含 :free / :beta / :nitro 等变体，先按评分收敛出唯一最佳条目以保证确定性。
	best := make(map[string]openRouterCandidate, len(parsed.Data))
	for _, m := range parsed.Data {
		p, ok := MapOpenRouterModelFull(m)
		if !ok {
			res.Skipped++
			continue
		}
		cand := openRouterCandidate{
			rawID: strings.TrimSpace(m.ID),
			price: p,
			score: scoreOpenRouterCandidate(m.ID, p),
		}
		if prev, exists := best[p.ModelID]; exists {
			if cand.score > prev.score ||
				(cand.score == prev.score && (len(cand.rawID) < len(prev.rawID) || (len(cand.rawID) == len(prev.rawID) && cand.rawID < prev.rawID))) {
				best[p.ModelID] = cand
			}
			continue
		}
		best[p.ModelID] = cand
	}

	keys := make([]string, 0, len(best))
	for k := range best {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	for _, k := range keys {
		if err := w.UpsertModelPrice(best[k].price, store.SourceOpenRouter); err != nil {
			return res, err
		}
		res.Upserted++
	}
	return res, nil
}

type openRouterCandidate struct {
	rawID string
	price store.ModelPrice
	score int
}

func scoreOpenRouterCandidate(rawID string, p store.ModelPrice) int {
	score := 0
	if p.InputPerM > 0 || p.OutputPerM > 0 {
		score += 100
	}
	// 无冒号后缀的标准模型优先于 :free / :beta / :nitro / :extended 等变体。
	if !strings.Contains(rawID, ":") {
		score += 50
	}
	if p.CacheReadPerM > 0 {
		score += 10
	}
	if p.CacheWritePerM > 0 {
		score += 5
	}
	if p.ContextWindow > 0 {
		score += 4
	}
	if p.MaxOutputTokens > 0 {
		score += 2
	}
	if p.ReleasedAt != "" {
		score += 1
	}
	return score
}

// MapOpenRouterModel converts per-token USD strings to ModelPrice (USD / 1M).
func MapOpenRouterModel(id, prompt, completion string) (store.ModelPrice, bool) {
	return MapOpenRouterPricing(id, openRouterPricing{Prompt: prompt, Completion: completion})
}

// MapOpenRouterModelFull 解析 OpenRouter 单条模型的定价与元数据（发布时间、上下文窗口、能力标签）。
func MapOpenRouterModelFull(m openRouterModel) (store.ModelPrice, bool) {
	p, ok := MapOpenRouterPricing(m.ID, m.Pricing)
	if !ok {
		return store.ModelPrice{}, false
	}
	if name := strings.TrimSpace(m.Name); name != "" {
		// OpenRouter 名称常带 "Anthropic: Claude ..." 前缀，截短后更适合卡片标题。
		if idx := strings.Index(name, ": "); idx > 0 && idx < len(name)-2 {
			name = strings.TrimSpace(name[idx+2:])
		}
		p.DisplayName = name
	}
	p.Provider = store.NormalizeProvider(m.ID)
	ctxWin := m.ContextLength
	if ctxWin <= 0 {
		ctxWin = m.TopProvider.ContextLength
	}
	if ctxWin < 0 {
		ctxWin = 0
	}
	p.ContextWindow = ctxWin
	maxOut := m.TopProvider.MaxCompletionTokens
	if maxOut < 0 {
		maxOut = 0
	}
	p.MaxOutputTokens = maxOut
	if m.Created > 0 {
		p.ReleasedAt = time.Unix(m.Created, 0).UTC().Format("2006-01-02")
	}
	var caps []string
	for _, mod := range m.Architecture.InputModalities {
		if strings.EqualFold(strings.TrimSpace(mod), "image") {
			caps = append(caps, "vision")
			break
		}
	}
	for _, param := range m.SupportedParameters {
		low := strings.ToLower(strings.TrimSpace(param))
		switch low {
		case "tools", "tool_choice":
			caps = append(caps, "tools")
		case "reasoning", "include_reasoning":
			caps = append(caps, "reasoning")
		}
	}
	if p.CacheReadPerM > 0 || p.CacheWritePerM > 0 {
		caps = append(caps, "caching")
	}
	p.Capabilities = store.NormalizeCapabilities(caps)
	return p, true
}

// MapOpenRouterPricing converts OpenRouter pricing including cache read/write rates.
func MapOpenRouterPricing(id string, pr openRouterPricing) (store.ModelPrice, bool) {
	id = strings.TrimSpace(id)
	if id == "" {
		return store.ModelPrice{}, false
	}
	in, ok1 := perTokenToPerM(pr.Prompt)
	out, ok2 := perTokenToPerM(pr.Completion)
	if !ok1 || !ok2 {
		return store.ModelPrice{}, false
	}
	norm := store.NormalizeModelID(id)
	if norm == "" {
		return store.ModelPrice{}, false
	}
	cr, _ := perTokenToPerM(pr.InputCacheRead)
	cw, _ := perTokenToPerM(pr.InputCacheWrite)
	return store.ModelPrice{
		ModelID:        norm,
		InputPerM:      in,
		OutputPerM:     out,
		CacheReadPerM:  cr,
		CacheWritePerM: cw,
		Source:         store.SourceOpenRouter,
	}, true
}

func perTokenToPerM(s string) (float64, bool) {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0, false
	}
	f, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) || f < 0 {
		return 0, false
	}
	perM := f * 1e6
	if math.IsNaN(perM) || math.IsInf(perM, 0) || perM < 0 {
		return 0, false
	}
	return perM, true
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "..."
}

// RunLoop periodically syncs until ctx is done. First sync runs immediately when onStart is true.
func RunLoop(ctx context.Context, cfg Config, w PriceWriter, interval time.Duration, onStart bool, log func(string, ...any)) {
	if interval <= 0 {
		interval = 24 * time.Hour
	}
	if log == nil {
		log = func(string, ...any) {}
	}
	do := func() {
		res, err := SyncOpenRouter(ctx, cfg, w)
		if err != nil {
			log("openrouter price sync failed", "error", err)
			return
		}
		log("openrouter price sync ok", "fetched", res.Fetched, "upserted", res.Upserted, "skipped", res.Skipped)
	}
	if onStart {
		do()
	}
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			do()
		}
	}
}
