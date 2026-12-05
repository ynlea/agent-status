package store

import (
	"strings"
	"sync"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// Price sources for model_prices.source.
const (
	SourceBundled    = "bundled"
	SourceOverride   = "override"
	SourceOpenRouter = "openrouter"
	SourceLiteLLM    = "litellm"
)

// ModelPrice is USD per million tokens, with optional 1h cache-write and long-context tier rates.
type ModelPrice struct {
	ModelID              string
	InputPerM            float64
	OutputPerM           float64
	CacheReadPerM        float64
	CacheWritePerM       float64
	CacheWrite1hPerM     float64
	LongContextThreshold int64   // prompt tokens threshold (e.g. 128000 / 200000); 0 = flat rate
	InputAbovePerM       float64 // > threshold input USD / 1M
	OutputAbovePerM      float64 // > threshold output USD / 1M
	CacheReadAbovePerM   float64 // > threshold cache read USD / 1M
	CacheWriteAbovePerM  float64 // > threshold cache write USD / 1M
	Source               string
}

// bundledPublicPrices are cold-start fallbacks (USD / 1M tokens).
var bundledPublicPrices = []ModelPrice{
	// Claude
	{ModelID: "claude-opus-4", InputPerM: 15, OutputPerM: 75, CacheReadPerM: 1.50, CacheWritePerM: 18.75},
	{ModelID: "claude-opus-4-1", InputPerM: 15, OutputPerM: 75, CacheReadPerM: 1.50, CacheWritePerM: 18.75},
	{ModelID: "claude-opus-4-5", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25},
	{ModelID: "claude-opus-4-6", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25},
	{ModelID: "claude-opus-4-7", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25},
	{ModelID: "claude-opus-4-8", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25},
	{ModelID: "claude-sonnet-4", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75},
	{ModelID: "claude-sonnet-4-5", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75},
	{ModelID: "claude-sonnet-4-6", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75},
	{ModelID: "claude-sonnet-5", InputPerM: 2, OutputPerM: 10, CacheReadPerM: 0.20, CacheWritePerM: 2.50},
	{ModelID: "claude-haiku-4-5", InputPerM: 1, OutputPerM: 5, CacheReadPerM: 0.10, CacheWritePerM: 1.25},
	{ModelID: "claude-3-5-sonnet", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75},
	{ModelID: "claude-3-5-haiku", InputPerM: 0.80, OutputPerM: 4, CacheReadPerM: 0.08, CacheWritePerM: 1.00},
	// OpenAI / Codex-ish
	{ModelID: "gpt-5", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125},
	{ModelID: "gpt-5-1", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125},
	{ModelID: "gpt-5-2", InputPerM: 1.75, OutputPerM: 14, CacheReadPerM: 0.175},
	{ModelID: "gpt-5-4", InputPerM: 2.50, OutputPerM: 15, CacheReadPerM: 0.25},
	{ModelID: "gpt-5-4-mini", InputPerM: 0.75, OutputPerM: 4.50, CacheReadPerM: 0.075},
	{ModelID: "gpt-5-4-nano", InputPerM: 0.20, OutputPerM: 1.25, CacheReadPerM: 0.02},
	{ModelID: "gpt-5-5", InputPerM: 5, OutputPerM: 30, CacheReadPerM: 0.50},
	{ModelID: "gpt-5-6", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125},
	{ModelID: "gpt-5-6-sol", InputPerM: 5, OutputPerM: 30, CacheReadPerM: 0.50},
	{ModelID: "gpt-5-6-terra", InputPerM: 2.50, OutputPerM: 15, CacheReadPerM: 0.25},
	{ModelID: "gpt-5-6-luna", InputPerM: 1, OutputPerM: 6, CacheReadPerM: 0.10},
	{ModelID: "gpt-5-codex", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125},
	{ModelID: "codex-mini-latest", InputPerM: 1.50, OutputPerM: 6, CacheReadPerM: 0.375},
	// Gemini (2.5 Pro >200k 长上下文阶梯价)
	{ModelID: "gemini-2-5-pro", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125, LongContextThreshold: 200_000, InputAbovePerM: 2.50, OutputAbovePerM: 15, CacheReadAbovePerM: 0.25},
	{ModelID: "gemini-2-5-flash", InputPerM: 0.30, OutputPerM: 2.50, CacheReadPerM: 0.03},
	{ModelID: "gemini-3-pro-preview", InputPerM: 2.00, OutputPerM: 12, CacheReadPerM: 0.20, LongContextThreshold: 200_000, InputAbovePerM: 4.00, OutputAbovePerM: 18, CacheReadAbovePerM: 0.40},
	{ModelID: "gemini-3-flash-preview", InputPerM: 0.50, OutputPerM: 3.00, CacheReadPerM: 0.05},
	// DeepSeek
	{ModelID: "deepseek-chat", InputPerM: 0.28, OutputPerM: 0.42, CacheReadPerM: 0.028},
	{ModelID: "deepseek-reasoner", InputPerM: 0.28, OutputPerM: 0.42, CacheReadPerM: 0.028},
	{ModelID: "deepseek-v3", InputPerM: 0.28, OutputPerM: 0.42, CacheReadPerM: 0.028},
	{ModelID: "deepseek-v4-flash", InputPerM: 0.14, OutputPerM: 0.28, CacheReadPerM: 0.028},
	{ModelID: "deepseek-v4-pro", InputPerM: 1.65, OutputPerM: 3.30, CacheReadPerM: 0.14},
	// Kimi / Moonshot
	{ModelID: "kimi-k2", InputPerM: 0.60, OutputPerM: 2.50, CacheReadPerM: 0.15},
	{ModelID: "kimi-k2-5", InputPerM: 0.60, OutputPerM: 3.00, CacheReadPerM: 0.10},
	{ModelID: "kimi-k2-thinking", InputPerM: 0.60, OutputPerM: 2.50, CacheReadPerM: 0.15},
	{ModelID: "kimi-for-coding", InputPerM: 0.60, OutputPerM: 2.50, CacheReadPerM: 0.15},
	// Qwen
	{ModelID: "qwen3-coder", InputPerM: 0.30, OutputPerM: 1.20, CacheReadPerM: 0.06},
	{ModelID: "qwen3-coder-plus", InputPerM: 1.00, OutputPerM: 5.00, CacheReadPerM: 0.20},
	// GLM / Z.ai
	{ModelID: "glm-4-7", InputPerM: 0.40, OutputPerM: 1.50, CacheReadPerM: 0.08},
	{ModelID: "glm-5", InputPerM: 0.80, OutputPerM: 2.56, CacheReadPerM: 0.16},
}

// overridePublicPrices pin accurate list prices (incl. 1h cache & >200k long-context tiers). Never overwritten by external sync.
var overridePublicPrices = []ModelPrice{
	{ModelID: "claude-opus-4-5", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50},
	{ModelID: "claude-opus-4-6", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50},
	{ModelID: "claude-opus-4-7", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50},
	{ModelID: "claude-opus-4-8", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50},
	{ModelID: "claude-sonnet-4", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, CacheWrite1hPerM: 6, LongContextThreshold: 200_000, InputAbovePerM: 6, OutputAbovePerM: 22.5, CacheReadAbovePerM: 0.60, CacheWriteAbovePerM: 7.50},
	{ModelID: "claude-sonnet-4-5", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, CacheWrite1hPerM: 6, LongContextThreshold: 200_000, InputAbovePerM: 6, OutputAbovePerM: 22.5, CacheReadAbovePerM: 0.60, CacheWriteAbovePerM: 7.50},
	{ModelID: "claude-sonnet-4-6", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, CacheWrite1hPerM: 6, LongContextThreshold: 200_000, InputAbovePerM: 6, OutputAbovePerM: 22.5, CacheReadAbovePerM: 0.60, CacheWriteAbovePerM: 7.50},
	{ModelID: "claude-sonnet-5", InputPerM: 2, OutputPerM: 10, CacheReadPerM: 0.20, CacheWritePerM: 2.50, CacheWrite1hPerM: 4, LongContextThreshold: 200_000, InputAbovePerM: 4, OutputAbovePerM: 15, CacheReadAbovePerM: 0.40, CacheWriteAbovePerM: 5.00},
	{ModelID: "claude-haiku-4-5", InputPerM: 1, OutputPerM: 5, CacheReadPerM: 0.10, CacheWritePerM: 1.25, CacheWrite1hPerM: 2},
}

// priceCache is the in-process price index (store-owned).
type priceCache struct {
	mu    sync.RWMutex
	byID  map[string]ModelPrice
	order []string // stable iteration for tests
}

func newPriceCache() *priceCache {
	return &priceCache{byID: make(map[string]ModelPrice)}
}

// canReplace reports whether incoming source may replace existing source.
func canReplace(existing, incoming string) bool {
	if existing == "" {
		return true
	}
	if existing == SourceOverride && incoming != SourceOverride {
		return false
	}
	return true
}

func isExternalPriceSync(source string) bool {
	return source == SourceOpenRouter || source == SourceLiteLLM
}

func isZeroPrice(p ModelPrice) bool {
	return p.InputPerM == 0 && p.OutputPerM == 0 && p.CacheReadPerM == 0 && p.CacheWritePerM == 0
}

func (c *priceCache) exact(model string) (ModelPrice, bool) {
	id := NormalizeModelID(model)
	if id == "" {
		return ModelPrice{}, false
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	p, ok := c.byID[id]
	return p, ok
}

func (c *priceCache) upsert(p ModelPrice, source string) bool {
	id := NormalizeModelID(p.ModelID)
	if id == "" {
		return false
	}
	p.ModelID = id
	if source == "" {
		source = SourceBundled
	}
	p.Source = source

	c.mu.Lock()
	defer c.mu.Unlock()
	if old, ok := c.byID[id]; ok {
		if !canReplace(old.Source, source) {
			return false
		}
		// 避免外部同步源中的免费/订阅包装条目把已有付费单价刷成 0。
		if isExternalPriceSync(source) && isZeroPrice(p) && !isZeroPrice(old) {
			return false
		}
		// 外部同步源省略缓存单价或阶梯价时，保留已有非零配置。
		if isExternalPriceSync(source) {
			mergePriceExtras(&p, old)
		}
	} else {
		c.order = append(c.order, id)
	}
	c.byID[id] = p
	return true
}

func (c *priceCache) lookup(model string) (ModelPrice, bool) {
	id := NormalizeModelID(model)
	if id == "" {
		return ModelPrice{}, false
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	if p, ok := c.byID[id]; ok {
		return p, true
	}
	// longest ModelID match by prefix/contains
	bestLen := 0
	var best ModelPrice
	found := false
	for mid, p := range c.byID {
		if strings.HasPrefix(id, mid) || strings.Contains(id, mid) {
			if len(mid) > bestLen {
				best = p
				bestLen = len(mid)
				found = true
			}
		}
	}
	return best, found
}

func (c *priceCache) snapshot() []ModelPrice {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make([]ModelPrice, 0, len(c.byID))
	for _, id := range c.order {
		if p, ok := c.byID[id]; ok {
			out = append(out, p)
		}
	}
	// include any not in order (defensive)
	for id, p := range c.byID {
		seen := false
		for _, o := range c.order {
			if o == id {
				seen = true
				break
			}
		}
		if !seen {
			out = append(out, p)
		}
	}
	return out
}

func (c *priceCache) loadAll(rows []ModelPrice) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.byID = make(map[string]ModelPrice, len(rows))
	c.order = c.order[:0]
	for _, p := range rows {
		id := NormalizeModelID(p.ModelID)
		if id == "" {
			continue
		}
		p.ModelID = id
		if _, ok := c.byID[id]; !ok {
			c.order = append(c.order, id)
		}
		c.byID[id] = p
	}
}

// NormalizeModelID strips common wrappers for price lookup.
func NormalizeModelID(raw string) string {
	s := strings.TrimSpace(strings.ToLower(raw))
	if s == "" || s == "unknown" || s == "<synthetic>" {
		return ""
	}
	if i := strings.LastIndex(s, "/"); i >= 0 {
		s = s[i+1:]
	}
	if i := strings.Index(s, ":"); i >= 0 {
		s = s[:i]
	}
	s = strings.ReplaceAll(s, "@", "-")
	s = strings.ReplaceAll(s, ".", "-")
	s = strings.TrimSuffix(s, "[1m]")
	// drop trailing -YYYYMMDD
	parts := strings.Split(s, "-")
	if len(parts) >= 2 {
		last := parts[len(parts)-1]
		if len(last) == 8 && isAllDigit(last) {
			s = strings.Join(parts[:len(parts)-1], "-")
		}
	}
	// collapse duplicate dashes
	for strings.Contains(s, "--") {
		s = strings.ReplaceAll(s, "--", "-")
	}
	return strings.Trim(s, "-")
}

func isAllDigit(s string) bool {
	for _, r := range s {
		if r < '0' || r > '9' {
			return false
		}
	}
	return len(s) > 0
}

// LookupModelPrice finds the best matching price in the package default cache (tests / legacy).
// Prefer Store.LookupModelPrice after a store is constructed.
func LookupModelPrice(model string) (ModelPrice, bool) {
	return defaultPriceCache.lookup(model)
}

// defaultPriceCache backs package-level Lookup for tests before a Store is used.
var defaultPriceCache = func() *priceCache {
	c := newPriceCache()
	for _, p := range bundledPublicPrices {
		c.upsert(p, SourceBundled)
	}
	for _, p := range overridePublicPrices {
		c.upsert(p, SourceOverride)
	}
	return c
}()

// EstimateCostUSD returns cost and whether a price was found (package default cache).
func EstimateCostUSD(model string, m apitypes.UsageMetrics) (float64, bool) {
	return EstimateCostUSDLookup(LookupModelPrice, model, m)
}

// PriceLookup resolves a model string to a unit price.
type PriceLookup func(model string) (ModelPrice, bool)

// mergePriceExtras 在外部同步源省略缓存或长上下文阶梯字段时继承已有非零值。
func mergePriceExtras(dst *ModelPrice, old ModelPrice) {
	if dst.CacheReadPerM == 0 && old.CacheReadPerM != 0 {
		dst.CacheReadPerM = old.CacheReadPerM
	}
	if dst.CacheWritePerM == 0 && old.CacheWritePerM != 0 {
		dst.CacheWritePerM = old.CacheWritePerM
	}
	if dst.CacheWrite1hPerM == 0 && old.CacheWrite1hPerM != 0 {
		dst.CacheWrite1hPerM = old.CacheWrite1hPerM
	}
	if dst.LongContextThreshold == 0 && old.LongContextThreshold != 0 {
		dst.LongContextThreshold = old.LongContextThreshold
		dst.InputAbovePerM = old.InputAbovePerM
		dst.OutputAbovePerM = old.OutputAbovePerM
		dst.CacheReadAbovePerM = old.CacheReadAbovePerM
		dst.CacheWriteAbovePerM = old.CacheWriteAbovePerM
	}
}

func nonZeroFloat(v, fallback float64) float64 {
	if v > 0 {
		return v
	}
	return fallback
}

// PromptContextTier 根据单次调用总输入上下文划分长上下文档位：0=常规，1=>128k，2=>200k。
func PromptContextTier(input, cacheHit, cacheWrite int64) int {
	ctx := input + cacheHit + cacheWrite
	if ctx > 200_000 {
		return 2
	}
	if ctx > 128_000 {
		return 1
	}
	return 0
}

// EstimateBucketCostUSD 按单价表、长上下文档位、5m/1h 缓存写入与实报费用估算美元花费。
func EstimateBucketCostUSD(lookup PriceLookup, model string, promptTier int, cw1h int64, hasReported bool, reportedCost float64, m apitypes.UsageMetrics) (float64, bool) {
	if hasReported && reportedCost > 0 {
		return reportedCost, true
	}
	if lookup == nil {
		lookup = LookupModelPrice
	}
	p, ok := lookup(model)
	if !ok {
		return 0, false
	}
	useAbove := p.LongContextThreshold > 0 &&
		((p.LongContextThreshold <= 128_000 && promptTier >= 1) ||
			(p.LongContextThreshold <= 200_000 && promptTier >= 2))
	inRate := p.InputPerM
	outRate := p.OutputPerM
	crRate := p.CacheReadPerM
	cw5mRate := p.CacheWritePerM
	if useAbove {
		inRate = nonZeroFloat(p.InputAbovePerM, inRate)
		outRate = nonZeroFloat(p.OutputAbovePerM, outRate)
		crRate = nonZeroFloat(p.CacheReadAbovePerM, crRate)
		cw5mRate = nonZeroFloat(p.CacheWriteAbovePerM, cw5mRate)
	}
	cw1hRate := nonZeroFloat(p.CacheWrite1hPerM, cw5mRate)
	if useAbove && p.CacheWrite1hPerM > 0 && p.InputPerM > 0 && inRate > p.InputPerM {
		// 长上下文档按输入倍率同比上浮 1h 缓存写单价。
		cw1hRate = p.CacheWrite1hPerM * (inRate / p.InputPerM)
	}
	if cw1h < 0 {
		cw1h = 0
	}
	if cw1h > m.CacheWriteTokens {
		cw1h = m.CacheWriteTokens
	}
	cw5m := m.CacheWriteTokens - cw1h

	out := float64(m.OutputTokens+m.ReasoningTokens) / 1e6 * outRate
	in := float64(m.InputTokens) / 1e6 * inRate
	cr := float64(m.CacheHitTokens) / 1e6 * crRate
	cw := float64(cw5m)/1e6*cw5mRate + float64(cw1h)/1e6*cw1hRate
	return in + out + cr + cw, true
}

// EstimateCostUSDLookup estimates cost using the provided lookup.
func EstimateCostUSDLookup(lookup PriceLookup, model string, m apitypes.UsageMetrics) (float64, bool) {
	return EstimateBucketCostUSD(lookup, model, 0, 0, false, 0, m)
}

// ApplyCost fills EstimatedCostUSD / Priced on metrics for a single model key.
func ApplyCost(model string, m *apitypes.UsageMetrics) {
	ApplyCostLookup(LookupModelPrice, model, m)
}

// ApplyCostLookup is ApplyCost with a custom lookup.
func ApplyCostLookup(lookup PriceLookup, model string, m *apitypes.UsageMetrics) {
	cost, ok := EstimateCostUSDLookup(lookup, model, *m)
	if !ok {
		m.EstimatedCostUSD = nil
		m.Priced = false
		return
	}
	m.EstimatedCostUSD = &cost
	m.Priced = true
}

// FinishMetrics sets derived fields without model-specific cost.
func FinishMetrics(m *apitypes.UsageMetrics) {
	m.FillDerived()
}
