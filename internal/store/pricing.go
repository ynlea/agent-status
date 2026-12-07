package store

import (
	"fmt"
	"math"
	"sort"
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

// ModelPrice is USD per million tokens, with optional 1h cache-write, long-context tier rates, and model catalog metadata.
type ModelPrice struct {
	ModelID              string
	DisplayName          string
	Provider             string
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
	ContextWindow        int64
	MaxOutputTokens      int64
	ReleasedAt           string
	DeprecationDate      string
	Capabilities         []string
	Source               string
	UpdatedAt            string
}

func isValidPriceFloat(v float64) bool {
	return !math.IsNaN(v) && !math.IsInf(v, 0) && v >= 0
}

func sanitizePriceFloat(v float64) float64 {
	if !isValidPriceFloat(v) {
		return 0
	}
	return v
}

// validateModelPriceFloats 拒绝任何 NaN / Inf / 负值单价，避免脏浮点污染价格缓存或导致 JSON 编码失败。
func validateModelPriceFloats(p ModelPrice) error {
	fields := []struct {
		name string
		val  float64
	}{
		{"input_per_mtok", p.InputPerM},
		{"output_per_mtok", p.OutputPerM},
		{"cache_read_per_mtok", p.CacheReadPerM},
		{"cache_write_per_mtok", p.CacheWritePerM},
		{"cache_write_1h_per_mtok", p.CacheWrite1hPerM},
		{"input_above_per_mtok", p.InputAbovePerM},
		{"output_above_per_mtok", p.OutputAbovePerM},
		{"cache_read_above_per_mtok", p.CacheReadAbovePerM},
		{"cache_write_above_per_mtok", p.CacheWriteAbovePerM},
	}
	for _, f := range fields {
		if !isValidPriceFloat(f.val) {
			return fmt.Errorf("invalid price float %s: %v", f.name, f.val)
		}
	}
	return nil
}

// sanitizeModelPrice 清洗读入或展示的定价与元数据字段，确保绝不包含 NaN / Inf 或非法负值。
func sanitizeModelPrice(p ModelPrice) ModelPrice {
	p.InputPerM = sanitizePriceFloat(p.InputPerM)
	p.OutputPerM = sanitizePriceFloat(p.OutputPerM)
	p.CacheReadPerM = sanitizePriceFloat(p.CacheReadPerM)
	p.CacheWritePerM = sanitizePriceFloat(p.CacheWritePerM)
	p.CacheWrite1hPerM = sanitizePriceFloat(p.CacheWrite1hPerM)
	p.InputAbovePerM = sanitizePriceFloat(p.InputAbovePerM)
	p.OutputAbovePerM = sanitizePriceFloat(p.OutputAbovePerM)
	p.CacheReadAbovePerM = sanitizePriceFloat(p.CacheReadAbovePerM)
	p.CacheWriteAbovePerM = sanitizePriceFloat(p.CacheWriteAbovePerM)
	if p.LongContextThreshold < 0 {
		p.LongContextThreshold = 0
	}
	if p.ContextWindow < 0 {
		p.ContextWindow = 0
	}
	if p.MaxOutputTokens < 0 {
		p.MaxOutputTokens = 0
	}
	p.Capabilities = NormalizeCapabilities(p.Capabilities)
	return p
}

// ToAPI 将内部定价结构转为接口返回模型。
func (p ModelPrice) ToAPI() apitypes.ModelPriceInfo {
	p = sanitizeModelPrice(p)
	return apitypes.ModelPriceInfo{
		ModelID:              p.ModelID,
		DisplayName:          p.DisplayName,
		Provider:             p.Provider,
		InputPerM:            p.InputPerM,
		OutputPerM:           p.OutputPerM,
		CacheReadPerM:        p.CacheReadPerM,
		CacheWritePerM:       p.CacheWritePerM,
		CacheWrite1hPerM:     p.CacheWrite1hPerM,
		LongContextThreshold: p.LongContextThreshold,
		InputAbovePerM:       p.InputAbovePerM,
		OutputAbovePerM:      p.OutputAbovePerM,
		CacheReadAbovePerM:   p.CacheReadAbovePerM,
		CacheWriteAbovePerM:  p.CacheWriteAbovePerM,
		ContextWindow:        p.ContextWindow,
		MaxOutputTokens:      p.MaxOutputTokens,
		ReleasedAt:           p.ReleasedAt,
		DeprecationDate:      p.DeprecationDate,
		Capabilities:         p.Capabilities,
		Source:               p.Source,
		UpdatedAt:            p.UpdatedAt,
	}
}

// NormalizeProvider 统一常见模型厂商标识，便于前端展示与分组。
func NormalizeProvider(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	if i := strings.Index(s, "/"); i > 0 {
		s = s[:i]
	}
	switch {
	case strings.Contains(s, "anthropic"), strings.Contains(s, "claude"):
		return "anthropic"
	case s == "openai", strings.HasPrefix(s, "openai"), s == "azure", strings.HasPrefix(s, "gpt"), strings.HasPrefix(s, "codex"):
		return "openai"
	case strings.Contains(s, "google"), strings.Contains(s, "gemini"), strings.Contains(s, "vertex"):
		return "google"
	case strings.Contains(s, "deepseek"):
		return "deepseek"
	case strings.Contains(s, "moonshot"), strings.Contains(s, "kimi"):
		return "moonshot"
	case strings.Contains(s, "qwen"), strings.Contains(s, "dashscope"), strings.Contains(s, "alibaba"):
		return "qwen"
	case strings.Contains(s, "zhipu"), strings.Contains(s, "z-ai"), strings.Contains(s, "zai"), strings.Contains(s, "glm"):
		return "zhipu"
	case strings.Contains(s, "x-ai"), s == "xai", strings.Contains(s, "grok"):
		return "xai"
	case strings.Contains(s, "mistral"):
		return "mistral"
	case strings.Contains(s, "meta"), strings.Contains(s, "llama"):
		return "meta"
	case strings.Contains(s, "minimax"):
		return "minimax"
	default:
		return s
	}
}

// NormalizeCapabilities 去重并按固定优先级排序模型能力标签。
func NormalizeCapabilities(in []string) []string {
	if len(in) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(in))
	out := make([]string, 0, len(in))
	for _, raw := range in {
		tag := strings.ToLower(strings.TrimSpace(raw))
		if tag == "" {
			continue
		}
		if _, ok := seen[tag]; ok {
			continue
		}
		seen[tag] = struct{}{}
		out = append(out, tag)
	}
	order := map[string]int{
		"reasoning": 1,
		"vision":    2,
		"tools":     3,
		"caching":   4,
	}
	sort.Slice(out, func(i, j int) bool {
		oi, oki := order[out[i]]
		oj, okj := order[out[j]]
		if oki && okj {
			return oi < oj
		}
		if oki != okj {
			return oki
		}
		return out[i] < out[j]
	})
	return out
}

// bundledPublicPrices are cold-start fallbacks (USD / 1M tokens) with catalog metadata.
var bundledPublicPrices = []ModelPrice{
	// Claude
	{ModelID: "claude-opus-4", DisplayName: "Claude Opus 4", Provider: "anthropic", InputPerM: 15, OutputPerM: 75, CacheReadPerM: 1.50, CacheWritePerM: 18.75, ContextWindow: 200_000, MaxOutputTokens: 32_000, ReleasedAt: "2025-05-22", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-1", DisplayName: "Claude Opus 4.1", Provider: "anthropic", InputPerM: 15, OutputPerM: 75, CacheReadPerM: 1.50, CacheWritePerM: 18.75, ContextWindow: 200_000, MaxOutputTokens: 32_000, ReleasedAt: "2025-08-05", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-5", DisplayName: "Claude Opus 4.5", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, ContextWindow: 200_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-11-24", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-6", DisplayName: "Claude Opus 4.6", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-02-05", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-7", DisplayName: "Claude Opus 4.7", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-04-16", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-8", DisplayName: "Claude Opus 4.8", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-4", DisplayName: "Claude Sonnet 4", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-05-22", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-4-5", DisplayName: "Claude Sonnet 4.5", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-09-29", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-4-6", DisplayName: "Claude Sonnet 4.6", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, ReleasedAt: "2026-02-17", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-5", DisplayName: "Claude Sonnet 5", Provider: "anthropic", InputPerM: 2, OutputPerM: 10, CacheReadPerM: 0.20, CacheWritePerM: 2.50, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-haiku-4-5", DisplayName: "Claude Haiku 4.5", Provider: "anthropic", InputPerM: 1, OutputPerM: 5, CacheReadPerM: 0.10, CacheWritePerM: 1.25, ContextWindow: 200_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-10-15", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-3-5-sonnet", DisplayName: "Claude 3.5 Sonnet", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, ContextWindow: 200_000, MaxOutputTokens: 8_192, ReleasedAt: "2024-10-22", Capabilities: []string{"vision", "tools", "caching"}},
	{ModelID: "claude-3-5-haiku", DisplayName: "Claude 3.5 Haiku", Provider: "anthropic", InputPerM: 0.80, OutputPerM: 4, CacheReadPerM: 0.08, CacheWritePerM: 1.00, ContextWindow: 200_000, MaxOutputTokens: 8_192, ReleasedAt: "2024-11-04", Capabilities: []string{"tools", "caching"}},
	// OpenAI / Codex-ish
	{ModelID: "gpt-5", DisplayName: "GPT-5", Provider: "openai", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125, ContextWindow: 400_000, MaxOutputTokens: 128_000, ReleasedAt: "2025-08-07", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-1", DisplayName: "GPT-5.1", Provider: "openai", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125, ContextWindow: 400_000, MaxOutputTokens: 128_000, ReleasedAt: "2025-11-13", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-2", DisplayName: "GPT-5.2", Provider: "openai", InputPerM: 1.75, OutputPerM: 14, CacheReadPerM: 0.175, ContextWindow: 400_000, MaxOutputTokens: 128_000, ReleasedAt: "2025-12-11", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-4", DisplayName: "GPT-5.4", Provider: "openai", InputPerM: 2.50, OutputPerM: 15, CacheReadPerM: 0.25, ContextWindow: 1_050_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-03-05", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-4-mini", DisplayName: "GPT-5.4 Mini", Provider: "openai", InputPerM: 0.75, OutputPerM: 4.50, CacheReadPerM: 0.075, ContextWindow: 400_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-03-17", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-4-nano", DisplayName: "GPT-5.4 Nano", Provider: "openai", InputPerM: 0.20, OutputPerM: 1.25, CacheReadPerM: 0.02, ContextWindow: 400_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-03-17", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-5", DisplayName: "GPT-5.5", Provider: "openai", InputPerM: 5, OutputPerM: 30, CacheReadPerM: 0.50, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-6", DisplayName: "GPT-5.6", Provider: "openai", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-6-sol", DisplayName: "GPT-5.6 Sol", Provider: "openai", InputPerM: 5, OutputPerM: 30, CacheReadPerM: 0.50, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-6-terra", DisplayName: "GPT-5.6 Terra", Provider: "openai", InputPerM: 2.50, OutputPerM: 15, CacheReadPerM: 0.25, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-6-luna", DisplayName: "GPT-5.6 Luna", Provider: "openai", InputPerM: 1, OutputPerM: 6, CacheReadPerM: 0.10, ContextWindow: 400_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gpt-5-codex", DisplayName: "GPT-5 Codex", Provider: "openai", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125, ContextWindow: 400_000, MaxOutputTokens: 128_000, ReleasedAt: "2025-09-15", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "codex-mini-latest", DisplayName: "Codex Mini", Provider: "openai", InputPerM: 1.50, OutputPerM: 6, CacheReadPerM: 0.375, ContextWindow: 200_000, MaxOutputTokens: 100_000, ReleasedAt: "2025-05-16", Capabilities: []string{"reasoning", "tools", "caching"}},
	// Gemini (2.5 Pro >200k 长上下文阶梯价)
	{ModelID: "gemini-2-5-pro", DisplayName: "Gemini 2.5 Pro", Provider: "google", InputPerM: 1.25, OutputPerM: 10, CacheReadPerM: 0.125, LongContextThreshold: 200_000, InputAbovePerM: 2.50, OutputAbovePerM: 15, CacheReadAbovePerM: 0.25, ContextWindow: 1_048_576, MaxOutputTokens: 65_536, ReleasedAt: "2025-03-25", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gemini-2-5-flash", DisplayName: "Gemini 2.5 Flash", Provider: "google", InputPerM: 0.30, OutputPerM: 2.50, CacheReadPerM: 0.03, ContextWindow: 1_048_576, MaxOutputTokens: 65_536, ReleasedAt: "2025-04-17", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gemini-3-pro-preview", DisplayName: "Gemini 3 Pro Preview", Provider: "google", InputPerM: 2.00, OutputPerM: 12, CacheReadPerM: 0.20, LongContextThreshold: 200_000, InputAbovePerM: 4.00, OutputAbovePerM: 18, CacheReadAbovePerM: 0.40, ContextWindow: 1_048_576, MaxOutputTokens: 65_536, ReleasedAt: "2025-11-18", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "gemini-3-flash-preview", DisplayName: "Gemini 3 Flash Preview", Provider: "google", InputPerM: 0.50, OutputPerM: 3.00, CacheReadPerM: 0.05, ContextWindow: 1_048_576, MaxOutputTokens: 65_536, ReleasedAt: "2025-12-17", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	// DeepSeek
	{ModelID: "deepseek-chat", DisplayName: "DeepSeek Chat", Provider: "deepseek", InputPerM: 0.28, OutputPerM: 0.42, CacheReadPerM: 0.028, ContextWindow: 128_000, MaxOutputTokens: 8_192, ReleasedAt: "2025-01-20", Capabilities: []string{"tools", "caching"}},
	{ModelID: "deepseek-reasoner", DisplayName: "DeepSeek Reasoner", Provider: "deepseek", InputPerM: 0.28, OutputPerM: 0.42, CacheReadPerM: 0.028, ContextWindow: 128_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-01-20", Capabilities: []string{"reasoning", "tools", "caching"}},
	{ModelID: "deepseek-v3", DisplayName: "DeepSeek V3", Provider: "deepseek", InputPerM: 0.28, OutputPerM: 0.42, CacheReadPerM: 0.028, ContextWindow: 128_000, MaxOutputTokens: 8_192, ReleasedAt: "2024-12-26", Capabilities: []string{"tools", "caching"}},
	{ModelID: "deepseek-v4-flash", DisplayName: "DeepSeek V4 Flash", Provider: "deepseek", InputPerM: 0.14, OutputPerM: 0.28, CacheReadPerM: 0.028, ContextWindow: 128_000, MaxOutputTokens: 64_000, Capabilities: []string{"reasoning", "tools", "caching"}},
	{ModelID: "deepseek-v4-pro", DisplayName: "DeepSeek V4 Pro", Provider: "deepseek", InputPerM: 1.65, OutputPerM: 3.30, CacheReadPerM: 0.14, ContextWindow: 256_000, MaxOutputTokens: 64_000, Capabilities: []string{"reasoning", "tools", "caching"}},
	// Kimi / Moonshot
	{ModelID: "kimi-k2", DisplayName: "Kimi K2", Provider: "moonshot", InputPerM: 0.60, OutputPerM: 2.50, CacheReadPerM: 0.15, ContextWindow: 131_072, MaxOutputTokens: 32_768, ReleasedAt: "2025-07-11", Capabilities: []string{"tools", "caching"}},
	{ModelID: "kimi-k2-5", DisplayName: "Kimi K2.5", Provider: "moonshot", InputPerM: 0.60, OutputPerM: 3.00, CacheReadPerM: 0.10, ContextWindow: 262_144, MaxOutputTokens: 32_768, ReleasedAt: "2026-01-27", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "kimi-k2-thinking", DisplayName: "Kimi K2 Thinking", Provider: "moonshot", InputPerM: 0.60, OutputPerM: 2.50, CacheReadPerM: 0.15, ContextWindow: 262_144, MaxOutputTokens: 32_768, ReleasedAt: "2025-11-06", Capabilities: []string{"reasoning", "tools", "caching"}},
	{ModelID: "kimi-for-coding", DisplayName: "Kimi for Coding", Provider: "moonshot", InputPerM: 0.60, OutputPerM: 2.50, CacheReadPerM: 0.15, ContextWindow: 262_144, MaxOutputTokens: 32_768, Capabilities: []string{"reasoning", "tools", "caching"}},
	// Qwen
	{ModelID: "qwen3-coder", DisplayName: "Qwen3 Coder", Provider: "qwen", InputPerM: 0.30, OutputPerM: 1.20, CacheReadPerM: 0.06, ContextWindow: 262_144, MaxOutputTokens: 65_536, ReleasedAt: "2025-07-23", Capabilities: []string{"tools", "caching"}},
	{ModelID: "qwen3-coder-plus", DisplayName: "Qwen3 Coder Plus", Provider: "qwen", InputPerM: 1.00, OutputPerM: 5.00, CacheReadPerM: 0.20, ContextWindow: 1_000_000, MaxOutputTokens: 65_536, ReleasedAt: "2025-07-23", Capabilities: []string{"tools", "caching"}},
	// GLM / Z.ai
	{ModelID: "glm-4-7", DisplayName: "GLM-4.7", Provider: "zhipu", InputPerM: 0.40, OutputPerM: 1.50, CacheReadPerM: 0.08, ContextWindow: 200_000, MaxOutputTokens: 128_000, ReleasedAt: "2025-12-22", Capabilities: []string{"reasoning", "tools", "caching"}},
	{ModelID: "glm-5", DisplayName: "GLM-5", Provider: "zhipu", InputPerM: 0.80, OutputPerM: 2.56, CacheReadPerM: 0.16, ContextWindow: 200_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-02-11", Capabilities: []string{"reasoning", "tools", "caching"}},
}

// overridePublicPrices pin accurate list prices (incl. 1h cache & >200k long-context tiers). Never overwritten by external sync.
var overridePublicPrices = []ModelPrice{
	{ModelID: "claude-opus-4-5", DisplayName: "Claude Opus 4.5", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50, ContextWindow: 200_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-11-24", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-6", DisplayName: "Claude Opus 4.6", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-02-05", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-7", DisplayName: "Claude Opus 4.7", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, ReleasedAt: "2026-04-16", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-opus-4-8", DisplayName: "Claude Opus 4.8", Provider: "anthropic", InputPerM: 5, OutputPerM: 25, CacheReadPerM: 0.50, CacheWritePerM: 6.25, CacheWrite1hPerM: 10, LongContextThreshold: 200_000, InputAbovePerM: 10, OutputAbovePerM: 37.5, CacheReadAbovePerM: 1.00, CacheWriteAbovePerM: 12.50, ContextWindow: 1_000_000, MaxOutputTokens: 128_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-4", DisplayName: "Claude Sonnet 4", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, CacheWrite1hPerM: 6, LongContextThreshold: 200_000, InputAbovePerM: 6, OutputAbovePerM: 22.5, CacheReadAbovePerM: 0.60, CacheWriteAbovePerM: 7.50, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-05-22", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-4-5", DisplayName: "Claude Sonnet 4.5", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, CacheWrite1hPerM: 6, LongContextThreshold: 200_000, InputAbovePerM: 6, OutputAbovePerM: 22.5, CacheReadAbovePerM: 0.60, CacheWriteAbovePerM: 7.50, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-09-29", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-4-6", DisplayName: "Claude Sonnet 4.6", Provider: "anthropic", InputPerM: 3, OutputPerM: 15, CacheReadPerM: 0.30, CacheWritePerM: 3.75, CacheWrite1hPerM: 6, LongContextThreshold: 200_000, InputAbovePerM: 6, OutputAbovePerM: 22.5, CacheReadAbovePerM: 0.60, CacheWriteAbovePerM: 7.50, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, ReleasedAt: "2026-02-17", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-sonnet-5", DisplayName: "Claude Sonnet 5", Provider: "anthropic", InputPerM: 2, OutputPerM: 10, CacheReadPerM: 0.20, CacheWritePerM: 2.50, CacheWrite1hPerM: 4, LongContextThreshold: 200_000, InputAbovePerM: 4, OutputAbovePerM: 15, CacheReadAbovePerM: 0.40, CacheWriteAbovePerM: 5.00, ContextWindow: 1_000_000, MaxOutputTokens: 64_000, Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
	{ModelID: "claude-haiku-4-5", DisplayName: "Claude Haiku 4.5", Provider: "anthropic", InputPerM: 1, OutputPerM: 5, CacheReadPerM: 0.10, CacheWritePerM: 1.25, CacheWrite1hPerM: 2, ContextWindow: 200_000, MaxOutputTokens: 64_000, ReleasedAt: "2025-10-15", Capabilities: []string{"reasoning", "vision", "tools", "caching"}},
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
	if err := validateModelPriceFloats(p); err != nil {
		return false
	}
	p = sanitizeModelPrice(p)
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
		p = sanitizeModelPrice(p)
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

// mergePriceExtras 在外部同步源省略缓存、长上下文阶梯或模型元数据字段时继承已有非零值。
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
	if strings.TrimSpace(dst.DisplayName) == "" && strings.TrimSpace(old.DisplayName) != "" {
		dst.DisplayName = old.DisplayName
	}
	if strings.TrimSpace(dst.Provider) == "" && strings.TrimSpace(old.Provider) != "" {
		dst.Provider = old.Provider
	}
	if dst.ContextWindow == 0 && old.ContextWindow > 0 {
		dst.ContextWindow = old.ContextWindow
	}
	if dst.MaxOutputTokens == 0 && old.MaxOutputTokens > 0 {
		dst.MaxOutputTokens = old.MaxOutputTokens
	}
	if strings.TrimSpace(dst.ReleasedAt) == "" && strings.TrimSpace(old.ReleasedAt) != "" {
		dst.ReleasedAt = old.ReleasedAt
	}
	if strings.TrimSpace(dst.DeprecationDate) == "" && strings.TrimSpace(old.DeprecationDate) != "" {
		dst.DeprecationDate = old.DeprecationDate
	}
	if len(old.Capabilities) > 0 {
		combined := make([]string, 0, len(dst.Capabilities)+len(old.Capabilities))
		combined = append(combined, dst.Capabilities...)
		combined = append(combined, old.Capabilities...)
		dst.Capabilities = NormalizeCapabilities(combined)
	} else {
		dst.Capabilities = NormalizeCapabilities(dst.Capabilities)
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
	total := in + out + cr + cw
	if !isValidPriceFloat(total) {
		return 0, false
	}
	return total, true
}

// EstimateBucketCacheSavedUSD 计算缓存命中相对于同档位普通输入的节省金额（美元）。
func EstimateBucketCacheSavedUSD(lookup PriceLookup, model string, promptTier int, cacheHitTokens int64) (float64, bool) {
	if lookup == nil {
		lookup = LookupModelPrice
	}
	p, ok := lookup(model)
	if !ok {
		return 0, false
	}
	if cacheHitTokens <= 0 {
		return 0, true
	}
	useAbove := p.LongContextThreshold > 0 &&
		((p.LongContextThreshold <= 128_000 && promptTier >= 1) ||
			(p.LongContextThreshold <= 200_000 && promptTier >= 2))
	inRate := p.InputPerM
	crRate := p.CacheReadPerM
	if useAbove {
		inRate = nonZeroFloat(p.InputAbovePerM, inRate)
		crRate = nonZeroFloat(p.CacheReadAbovePerM, crRate)
	}
	diff := inRate - crRate
	if diff <= 0 {
		return 0, true
	}
	saved := float64(cacheHitTokens) / 1e6 * diff
	if !isValidPriceFloat(saved) {
		return 0, false
	}
	return saved, true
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
