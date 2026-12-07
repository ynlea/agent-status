package pricing

import (
	"bytes"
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

const DefaultLiteLLMURL = "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"

// LiteLLMConfig 控制 LiteLLM 公开价格表同步。
type LiteLLMConfig struct {
	URL        string
	HTTPClient *http.Client
}

// flexInt64 兼容上游 JSON 中的整数、浮点、数字字符串及说明占位字符串，避免单条异常字段拖垮整份价表同步。
type flexInt64 int64

func (fi *flexInt64) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		*fi = 0
		return nil
	}
	var n int64
	if err := json.Unmarshal(trimmed, &n); err == nil {
		*fi = flexInt64(n)
		return nil
	}
	var f float64
	if err := json.Unmarshal(trimmed, &f); err == nil {
		if !math.IsNaN(f) && !math.IsInf(f, 0) && f >= math.MinInt64 && f <= float64(math.MaxInt64-1024) {
			*fi = flexInt64(int64(f))
		} else {
			*fi = 0
		}
		return nil
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err == nil {
		s = strings.TrimSpace(s)
		if n, err := strconv.ParseInt(s, 10, 64); err == nil {
			*fi = flexInt64(n)
			return nil
		}
		if f, err := strconv.ParseFloat(s, 64); err == nil && !math.IsNaN(f) && !math.IsInf(f, 0) && f >= math.MinInt64 && f <= float64(math.MaxInt64-1024) {
			*fi = flexInt64(int64(f))
			return nil
		}
		*fi = 0
		return nil
	}
	*fi = 0
	return nil
}

// flexBool 兼容上游 JSON 中的布尔值与字符串布尔表达。
type flexBool bool

func (fb *flexBool) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		*fb = false
		return nil
	}
	var b bool
	if err := json.Unmarshal(trimmed, &b); err == nil {
		*fb = flexBool(b)
		return nil
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err == nil {
		if b, err := strconv.ParseBool(strings.TrimSpace(s)); err == nil {
			*fb = flexBool(b)
			return nil
		}
	}
	*fb = false
	return nil
}

type liteLLMModelEntry struct {
	Mode                            string    `json:"mode"`
	LiteLLMProvider                 string    `json:"litellm_provider"`
	MaxInputTokens                  flexInt64 `json:"max_input_tokens"`
	MaxOutputTokens                 flexInt64 `json:"max_output_tokens"`
	MaxTokens                       flexInt64 `json:"max_tokens"`
	DeprecationDate                 string    `json:"deprecation_date"`
	SupportsVision                  flexBool  `json:"supports_vision"`
	SupportsFunctionCalling         flexBool  `json:"supports_function_calling"`
	SupportsPromptCaching           flexBool  `json:"supports_prompt_caching"`
	SupportsReasoning               flexBool  `json:"supports_reasoning"`
	InputCostPerToken               *float64  `json:"input_cost_per_token"`
	InputCostPerTokenAbove128k      *float64  `json:"input_cost_per_token_above_128k_tokens"`
	InputCostPerTokenAbove200k      *float64  `json:"input_cost_per_token_above_200k_tokens"`
	OutputCostPerToken              *float64  `json:"output_cost_per_token"`
	OutputCostPerTokenAbove128k     *float64  `json:"output_cost_per_token_above_128k_tokens"`
	OutputCostPerTokenAbove200k     *float64  `json:"output_cost_per_token_above_200k_tokens"`
	CacheReadInputTokenCost         *float64  `json:"cache_read_input_token_cost"`
	CacheReadInputTokenCostAbove128 *float64  `json:"cache_read_input_token_cost_above_128k_tokens"`
	CacheReadInputTokenCostAbove200 *float64  `json:"cache_read_input_token_cost_above_200k_tokens"`
	CacheCreationInputCost          *float64  `json:"cache_creation_input_token_cost"`
	CacheCreationInputCostAbove1hr  *float64  `json:"cache_creation_input_token_cost_above_1hr"`
	CacheCreationInputCostAbove200k *float64  `json:"cache_creation_input_token_cost_above_200k_tokens"`
}

type liteLLMCandidate struct {
	rawKey string
	price  store.ModelPrice
	score  int
}

// SyncLiteLLM 拉取 LiteLLM 价格表并写入价格仓库。
func SyncLiteLLM(ctx context.Context, cfg LiteLLMConfig, w PriceWriter) (Result, error) {
	var res Result
	if w == nil {
		return res, fmt.Errorf("nil price writer")
	}
	u := strings.TrimSpace(cfg.URL)
	if u == "" {
		u = DefaultLiteLLMURL
	}
	client := cfg.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 30 * time.Second}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return res, err
	}
	req.Header.Set("User-Agent", "agent-status-pricing/1.0")
	req.Header.Set("Accept", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return res, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 48<<20))
	if err != nil {
		return res, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return res, fmt.Errorf("litellm pricing: HTTP %d: %s", resp.StatusCode, truncate(string(body), 200))
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(body, &raw); err != nil {
		return res, fmt.Errorf("litellm pricing json: %w", err)
	}
	res.Fetched = len(raw)

	// 同一规范模型名可能出现多个供应商前缀条目；先按优先级收敛出唯一最佳条目，保证写入确定性。
	// 按条目独立解码，跳过 sample_spec 或单条脏结构，避免上游个别字段变更导致整表同步失败。
	best := make(map[string]liteLLMCandidate, len(raw)/2)
	for rawKey, rawEntry := range raw {
		trimmedKey := strings.TrimSpace(rawKey)
		if trimmedKey == "" || trimmedKey == "sample_spec" {
			res.Skipped++
			continue
		}
		var entry liteLLMModelEntry
		if err := json.Unmarshal(rawEntry, &entry); err != nil {
			res.Skipped++
			continue
		}
		p, ok := MapLiteLLMModel(rawKey, entry)
		if !ok {
			res.Skipped++
			continue
		}
		cand := liteLLMCandidate{
			rawKey: rawKey,
			price:  p,
			score:  scoreLiteLLMCandidate(rawKey, p),
		}
		if prev, exists := best[p.ModelID]; exists {
			if cand.score > prev.score || (cand.score == prev.score && cand.rawKey < prev.rawKey) {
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
		if err := w.UpsertModelPrice(best[k].price, store.SourceLiteLLM); err != nil {
			return res, err
		}
		res.Upserted++
	}
	return res, nil
}

// MapLiteLLMModel 将单条 LiteLLM 模型价格换算为每百万词元美元单价。
func MapLiteLLMModel(rawKey string, entry liteLLMModelEntry) (store.ModelPrice, bool) {
	key := strings.TrimSpace(rawKey)
	if key == "" || key == "sample_spec" {
		return store.ModelPrice{}, false
	}
	mode := strings.ToLower(strings.TrimSpace(entry.Mode))
	if mode != "" && mode != "chat" && mode != "responses" {
		return store.ModelPrice{}, false
	}
	in, ok1 := validPerTokenToPerM(entry.InputCostPerToken)
	out, ok2 := validPerTokenToPerM(entry.OutputCostPerToken)
	if !ok1 || !ok2 {
		return store.ModelPrice{}, false
	}
	norm := store.NormalizeModelID(key)
	if norm == "" {
		return store.ModelPrice{}, false
	}
	cr, _ := validPerTokenToPerM(entry.CacheReadInputTokenCost)
	cw, _ := validPerTokenToPerM(entry.CacheCreationInputCost)
	cw1h, _ := validPerTokenToPerM(entry.CacheCreationInputCostAbove1hr)

	var threshold int64
	var inAbove, outAbove, crAbove, cwAbove float64
	if v, ok := validPerTokenToPerM(entry.InputCostPerTokenAbove200k); ok && v > 0 {
		threshold = 200_000
		inAbove = v
		outAbove, _ = validPerTokenToPerM(entry.OutputCostPerTokenAbove200k)
		crAbove, _ = validPerTokenToPerM(entry.CacheReadInputTokenCostAbove200)
		cwAbove, _ = validPerTokenToPerM(entry.CacheCreationInputCostAbove200k)
	} else if v, ok := validPerTokenToPerM(entry.InputCostPerTokenAbove128k); ok && v > 0 {
		threshold = 128_000
		inAbove = v
		outAbove, _ = validPerTokenToPerM(entry.OutputCostPerTokenAbove128k)
		crAbove, _ = validPerTokenToPerM(entry.CacheReadInputTokenCostAbove128)
	}

	ctxWin := int64(entry.MaxInputTokens)
	if ctxWin <= 0 {
		ctxWin = int64(entry.MaxTokens)
	}
	if ctxWin < 0 {
		ctxWin = 0
	}
	maxOut := int64(entry.MaxOutputTokens)
	if maxOut <= 0 && int64(entry.MaxInputTokens) > 0 && int64(entry.MaxTokens) > 0 && int64(entry.MaxTokens) <= int64(entry.MaxInputTokens) {
		maxOut = int64(entry.MaxTokens)
	}
	if maxOut < 0 {
		maxOut = 0
	}
	provider := store.NormalizeProvider(entry.LiteLLMProvider)
	if provider == "" {
		provider = store.NormalizeProvider(key)
	}
	var caps []string
	if bool(entry.SupportsReasoning) {
		caps = append(caps, "reasoning")
	}
	if bool(entry.SupportsVision) {
		caps = append(caps, "vision")
	}
	if bool(entry.SupportsFunctionCalling) {
		caps = append(caps, "tools")
	}
	if bool(entry.SupportsPromptCaching) || cr > 0 || cw > 0 {
		caps = append(caps, "caching")
	}

	return store.ModelPrice{
		ModelID:              norm,
		Provider:             provider,
		InputPerM:            in,
		OutputPerM:           out,
		CacheReadPerM:        cr,
		CacheWritePerM:       cw,
		CacheWrite1hPerM:     cw1h,
		LongContextThreshold: threshold,
		InputAbovePerM:       inAbove,
		OutputAbovePerM:      outAbove,
		CacheReadAbovePerM:   crAbove,
		CacheWriteAbovePerM:  cwAbove,
		ContextWindow:        ctxWin,
		MaxOutputTokens:      maxOut,
		DeprecationDate:      strings.TrimSpace(entry.DeprecationDate),
		Capabilities:         store.NormalizeCapabilities(caps),
		Source:               store.SourceLiteLLM,
	}, true
}

func validPerTokenToPerM(v *float64) (float64, bool) {
	if v == nil || math.IsNaN(*v) || math.IsInf(*v, 0) || *v < 0 {
		return 0, false
	}
	perM := *v * 1e6
	if math.IsNaN(perM) || math.IsInf(perM, 0) || perM < 0 {
		return 0, false
	}
	return perM, true
}

func scoreLiteLLMCandidate(rawKey string, p store.ModelPrice) int {
	score := 0
	// 非零付费条目优先于订阅/免费包装项。
	if p.InputPerM > 0 || p.OutputPerM > 0 {
		score += 100
	}
	// 无厂商前缀的直连标准名优先于转发/云托管别名。
	if !strings.Contains(rawKey, "/") {
		score += 40
	} else {
		low := strings.ToLower(rawKey)
		if strings.HasPrefix(low, "anthropic/") || strings.HasPrefix(low, "openai/") ||
			strings.HasPrefix(low, "gemini/") || strings.HasPrefix(low, "deepseek/") ||
			strings.HasPrefix(low, "moonshot/") || strings.HasPrefix(low, "dashscope/") {
			score += 20
		}
	}
	if p.CacheReadPerM > 0 {
		score += 10
	}
	if p.CacheWritePerM > 0 {
		score += 5
	}
	return score
}

// CombinedConfig 控制 LiteLLM + OpenRouter 联合定时价格同步。
type CombinedConfig struct {
	EnableLiteLLM    bool
	LiteLLM          LiteLLMConfig
	EnableOpenRouter bool
	OpenRouter       Config
}

// RunCombinedLoop 按周期先同步 LiteLLM 再同步 OpenRouter（互补缓存价与新模型）。
func RunCombinedLoop(ctx context.Context, cfg CombinedConfig, w PriceWriter, interval time.Duration, onStart bool, log func(string, ...any)) {
	if interval <= 0 {
		interval = 24 * time.Hour
	}
	if log == nil {
		log = func(string, ...any) {}
	}
	do := func() {
		upserted := 0
		if cfg.EnableLiteLLM {
			res, err := SyncLiteLLM(ctx, cfg.LiteLLM, w)
			if err != nil {
				log("litellm price sync failed", "error", err)
			} else {
				upserted += res.Upserted
				log("litellm price sync ok", "fetched", res.Fetched, "upserted", res.Upserted, "skipped", res.Skipped)
			}
		}
		if cfg.EnableOpenRouter {
			res, err := SyncOpenRouter(ctx, cfg.OpenRouter, w)
			if err != nil {
				log("openrouter price sync failed", "error", err)
			} else {
				upserted += res.Upserted
				log("openrouter price sync ok", "fetched", res.Fetched, "upserted", res.Upserted, "skipped", res.Skipped)
			}
		}
		if upserted > 0 && ctx.Err() == nil {
			if rb, ok := w.(interface{ RebuildSessionRollups() error }); ok {
				if err := rb.RebuildSessionRollups(); err != nil {
					log("rebuild session rollups failed", "error", err)
				}
			}
		}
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
