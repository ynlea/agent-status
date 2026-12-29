use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Duration;

use chrono::{DateTime, Utc};
use core_types::common::now_timestamp_ms;
use core_types::usage::ModelPriceInfo;
use foldhash::HashMap;
use serde_json::Value;
use store::QingyaStore;
use tokio::sync::watch;

use crate::state::AppState;

pub const OPENROUTER_MODELS_URL: &str = "https://openrouter.ai/api/v1/models";
pub const LITELLM_CDN_URL: &str =
    "https://cdn.jsdelivr.net/gh/BerriAI/litellm@main/model_prices_and_context_window.json";
pub const LITELLM_PRICES_URL: &str =
    "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json";
const PRICING_FETCH_TIMEOUT: Duration = Duration::from_secs(20);
const PRICING_RETRY_INTERVAL: Duration = Duration::from_secs(15 * 60);
const MAX_PRICING_BODY_BYTES: usize = 32 * 1024 * 1024;
const ONE_MILLION: f64 = 1_000_000.0;

/// 单次公开价表同步汇总结果。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PricingSyncReport {
    pub litellm_upserted: usize,
    pub openrouter_upserted: usize,
    pub rollups_rebuilt: bool,
    pub errors: Vec<String>,
}

/// 标准化公开价表与上报日志中的模型标识（去厂商前缀与变体后缀、小写化）。
pub fn normalize_model_id(raw: &str) -> String {
    let mut s = raw.trim().to_ascii_lowercase();
    if s.is_empty() {
        return String::new();
    }

    // 去掉 OpenRouter 计费/路由后缀（:free / :batch / :extended / :nitro 等）。
    for suffix in [
        ":free",
        ":batch",
        ":flex",
        ":priority",
        ":extended",
        ":thinking",
        ":nitro",
        ":floor",
        ":online",
        ":exacto",
    ] {
        if let Some(stripped) = s.strip_suffix(suffix) {
            s = stripped.to_owned();
            break;
        }
    }

    // 剥离已知路由/聚合商前缀，仅保留规范模型名。
    if let Some((prefix, rest)) = s.rsplit_once('/') {
        if !rest.is_empty() && is_known_vendor_prefix(prefix) {
            s = rest.to_owned();
        }
    }

    // 剥离 LiteLLM 区域/云平台前缀（如 us.anthropic.claude-... / global.anthropic....）。
    for region_prefix in [
        "us.anthropic.",
        "eu.anthropic.",
        "apac.anthropic.",
        "global.anthropic.",
        "anthropic.",
        "openai.",
        "google.",
        "deepseek.",
        "meta.",
        "mistral.",
    ] {
        if let Some(rest) = s.strip_prefix(region_prefix) {
            if !rest.is_empty() {
                s = rest.to_owned();
                break;
            }
        }
    }

    // 去掉 Bedrock 版本尾缀（如 -v1:0 / -v2:0）。
    if let Some(idx) = s.rfind("-v") {
        if let Some(tail) = s.get(idx + 2..) {
            if tail.contains(':') && tail.chars().all(|c| c.is_ascii_digit() || c == ':') {
                s.truncate(idx);
            }
        }
    }

    s.trim().to_owned()
}

fn is_known_vendor_prefix(prefix: &str) -> bool {
    let last = prefix.rsplit('/').next().unwrap_or(prefix);
    matches!(
        last,
        "anthropic"
            | "openai"
            | "google"
            | "gemini"
            | "deepseek"
            | "x-ai"
            | "xai"
            | "moonshotai"
            | "moonshot"
            | "z-ai"
            | "zai"
            | "zhipu"
            | "minimax"
            | "qwen"
            | "alibaba"
            | "meta-llama"
            | "meta"
            | "mistralai"
            | "mistral"
            | "cohere"
            | "perplexity"
            | "amazon"
            | "bedrock"
            | "bedrock_converse"
            | "vertex_ai"
            | "azure"
            | "azure_ai"
            | "openrouter"
            | "groq"
            | "fireworks_ai"
            | "together_ai"
            | "github"
            | "github_copilot"
            | "nvidia"
            | "stepfun"
            | "bytedance"
            | "tencent"
            | "baidu"
    )
}

/// 将第三方厂商标识归一化到轻芽统一提供商命名空间。
pub fn normalize_provider(raw: &str, model_id: &str) -> Option<String> {
    let p = raw.trim().to_ascii_lowercase();
    let mapped = match p.as_str() {
        "anthropic" => Some("anthropic"),
        "openai" => Some("openai"),
        "google" | "gemini" | "google-ai-studio" | "vertex_ai" | "vertex_ai-language-models" => {
            Some("google")
        }
        "deepseek" => Some("deepseek"),
        "x-ai" | "xai" => Some("xai"),
        "moonshotai" | "moonshot" | "kimi" => Some("moonshot"),
        "z-ai" | "zai" | "zhipu" | "zhipuai" => Some("zai"),
        "minimax" => Some("minimax"),
        "qwen" | "dashscope" | "alibaba" => Some("qwen"),
        "meta-llama" | "meta" => Some("meta"),
        "mistralai" | "mistral" => Some("mistral"),
        "cohere" => Some("cohere"),
        "amazon" => Some("amazon"),
        "perplexity" => Some("perplexity"),
        _ => None,
    };
    if let Some(val) = mapped {
        return Some(val.to_owned());
    }
    infer_provider_from_model_id(model_id).map(str::to_owned)
}

fn infer_provider_from_model_id(model_id: &str) -> Option<&'static str> {
    let id = model_id.to_ascii_lowercase();
    if id.contains("claude") {
        Some("anthropic")
    } else if id.starts_with("gpt-")
        || id.starts_with("o1")
        || id.starts_with("o3")
        || id.starts_with("o4")
        || id.contains("codex")
        || id.starts_with("chatgpt")
    {
        Some("openai")
    } else if id.starts_with("gemini") || id.starts_with("gemma") {
        Some("google")
    } else if id.starts_with("deepseek") {
        Some("deepseek")
    } else if id.starts_with("grok") {
        Some("xai")
    } else if id.starts_with("kimi") || id.starts_with("moonshot") {
        Some("moonshot")
    } else if id.starts_with("glm") {
        Some("zai")
    } else if id.starts_with("minimax") {
        Some("minimax")
    } else if id.starts_with("qwen") || id.starts_with("qwq") {
        Some("qwen")
    } else if id.starts_with("mistral") || id.starts_with("codestral") || id.starts_with("devstral")
    {
        Some("mistral")
    } else if id.starts_with("llama") {
        Some("meta")
    } else {
        None
    }
}

fn normalize_capabilities(caps: impl IntoIterator<Item = String>) -> Vec<String> {
    let set: BTreeSet<String> = caps
        .into_iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect();
    set.into_iter().collect()
}

fn flex_f64(val: Option<&Value>) -> Option<f64> {
    let v = val?;
    let parsed = match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse::<f64>().ok(),
        _ => None,
    }?;
    if parsed.is_finite() {
        Some(parsed)
    } else {
        None
    }
}

fn flex_i64(val: Option<&Value>) -> Option<i64> {
    let v = val?;
    match v {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
        Value::String(s) => s
            .trim()
            .parse::<i64>()
            .ok()
            .or_else(|| s.trim().parse::<f64>().ok().map(|f| f as i64)),
        _ => None,
    }
}

fn flex_bool(val: Option<&Value>) -> bool {
    let Some(v) = val else {
        return false;
    };
    match v {
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_i64().is_some_and(|i| i != 0),
        Value::String(s) => matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "true" | "1" | "yes"
        ),
        _ => false,
    }
}

fn score_litellm_candidate(raw_key: &str, raw_provider: &str, price: &ModelPriceInfo) -> i32 {
    let mut score = 0_i32;
    let key_lower = raw_key.to_ascii_lowercase();
    let prov_lower = raw_provider.to_ascii_lowercase();

    // 优先直连官方键名，降低云代销/区域前缀/微调路由条目的权重。
    if !key_lower.contains('/') && !key_lower.starts_with("us.") && !key_lower.starts_with("eu.") {
        score += 40;
    }
    if matches!(
        prov_lower.as_str(),
        "anthropic"
            | "openai"
            | "gemini"
            | "google"
            | "deepseek"
            | "xai"
            | "moonshot"
            | "zai"
            | "minimax"
            | "mistral"
    ) {
        score += 30;
    }
    if prov_lower.contains("bedrock")
        || prov_lower.contains("vertex")
        || prov_lower.contains("azure")
        || prov_lower.contains("openrouter")
        || key_lower.contains("ft:")
        || key_lower.contains("batch")
        || key_lower.contains("flex")
        || key_lower.contains("priority")
    {
        score -= 35;
    }
    if price.cache_read_per_mtok > 0.0 {
        score += 10;
    }
    if price.cache_write_per_mtok > 0.0 {
        score += 8;
    }
    if price.cache_write_1h_per_mtok.is_some() {
        score += 6;
    }
    if price.long_ctx_threshold.is_some() {
        score += 10;
    }
    if price.context_window.is_some() {
        score += 4;
    }
    score
}

/// 解析 `LiteLLM` 官方 `model_prices_and_context_window.json` 为归一化价表列表。
pub fn parse_litellm_json(bytes: &[u8]) -> Result<Vec<ModelPriceInfo>, String> {
    let root: Value = serde_json::from_slice(bytes).map_err(|e| format!("litellm json: {e}"))?;
    let Some(obj) = root.as_object() else {
        return Err(String::from("litellm root is not an object"));
    };

    let now_ms = now_timestamp_ms();
    let mut best: HashMap<String, (i32, ModelPriceInfo)> = HashMap::default();

    for (raw_key, entry) in obj {
        if raw_key == "sample_spec" {
            continue;
        }
        let Some(map) = entry.as_object() else {
            continue;
        };

        // 仅保留对话/推理类模型，过滤向量、绘图、音频转写等非对话条目。
        let mode = map
            .get("mode")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if !mode.is_empty() && mode != "chat" && mode != "responses" {
            continue;
        }

        let Some(input_tok) = flex_f64(map.get("input_cost_per_token")) else {
            continue;
        };
        let Some(output_tok) = flex_f64(map.get("output_cost_per_token")) else {
            continue;
        };
        if input_tok < 0.0 || output_tok < 0.0 || (input_tok == 0.0 && output_tok == 0.0) {
            continue;
        }

        let model_id = normalize_model_id(raw_key);
        if model_id.is_empty() {
            continue;
        }

        let raw_provider = map
            .get("litellm_provider")
            .and_then(Value::as_str)
            .unwrap_or("");
        let provider = normalize_provider(raw_provider, &model_id);

        let cache_read_per_mtok = flex_f64(map.get("cache_read_input_token_cost"))
            .filter(|v| *v >= 0.0)
            .map_or(0.0, |v| v * ONE_MILLION);
        let cache_write_per_mtok = flex_f64(map.get("cache_creation_input_token_cost"))
            .filter(|v| *v >= 0.0)
            .map_or(0.0, |v| v * ONE_MILLION);
        let cache_write_1h_per_mtok = flex_f64(
            map.get("cache_creation_input_token_cost_above_1hr")
                .or_else(|| map.get("cache_creation_input_token_cost_1h")),
        )
        .filter(|v| *v > 0.0)
        .map(|v| v * ONE_MILLION);

        // 长上下文分层计费：优先识别 200k 档，其次 128k 档。
        let (
            long_ctx_threshold,
            input_above_per_mtok,
            output_above_per_mtok,
            cache_read_above_per_mtok,
            cache_write_above_per_mtok,
        ) = if let Some(in200) = flex_f64(map.get("input_cost_per_token_above_200k_tokens"))
            .filter(|v| *v > 0.0)
        {
            (
                Some(200_000),
                Some(in200 * ONE_MILLION),
                flex_f64(map.get("output_cost_per_token_above_200k_tokens"))
                    .filter(|v| *v > 0.0)
                    .map(|v| v * ONE_MILLION),
                flex_f64(map.get("cache_read_input_token_cost_above_200k_tokens"))
                    .filter(|v| *v >= 0.0)
                    .map(|v| v * ONE_MILLION),
                flex_f64(map.get("cache_creation_input_token_cost_above_200k_tokens"))
                    .filter(|v| *v >= 0.0)
                    .map(|v| v * ONE_MILLION),
            )
        } else if let Some(in128) = flex_f64(map.get("input_cost_per_token_above_128k_tokens"))
            .filter(|v| *v > 0.0)
        {
            (
                Some(128_000),
                Some(in128 * ONE_MILLION),
                flex_f64(map.get("output_cost_per_token_above_128k_tokens"))
                    .filter(|v| *v > 0.0)
                    .map(|v| v * ONE_MILLION),
                flex_f64(map.get("cache_read_input_token_cost_above_128k_tokens"))
                    .filter(|v| *v >= 0.0)
                    .map(|v| v * ONE_MILLION),
                flex_f64(map.get("cache_creation_input_token_cost_above_128k_tokens"))
                    .filter(|v| *v >= 0.0)
                    .map(|v| v * ONE_MILLION),
            )
        } else {
            (None, None, None, None, None)
        };

        let context_window = flex_i64(map.get("max_input_tokens"))
            .or_else(|| flex_i64(map.get("max_tokens")))
            .filter(|v| *v > 0);
        let max_output_tokens = flex_i64(map.get("max_output_tokens")).filter(|v| *v > 0);
        let deprecation_date = map
            .get("deprecation_date")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);

        let mut caps = Vec::new();
        if flex_bool(map.get("supports_vision")) {
            caps.push(String::from("vision"));
        }
        if flex_bool(map.get("supports_reasoning")) {
            caps.push(String::from("reasoning"));
        }
        if flex_bool(map.get("supports_function_calling")) {
            caps.push(String::from("tools"));
        }
        if flex_bool(map.get("supports_prompt_caching")) || cache_read_per_mtok > 0.0 {
            caps.push(String::from("caching"));
        }
        if flex_bool(map.get("supports_web_search")) {
            caps.push(String::from("web_search"));
        }
        if flex_bool(map.get("supports_pdf_input")) {
            caps.push(String::from("pdf"));
        }

        let info = ModelPriceInfo {
            model_id: model_id.clone(),
            display_name: None,
            provider,
            input_per_mtok: input_tok * ONE_MILLION,
            output_per_mtok: output_tok * ONE_MILLION,
            cache_read_per_mtok,
            cache_write_per_mtok,
            cache_write_1h_per_mtok,
            long_ctx_threshold,
            input_above_per_mtok,
            output_above_per_mtok,
            cache_read_above_per_mtok,
            cache_write_above_per_mtok,
            context_window,
            max_output_tokens,
            released_at: None,
            deprecation_date,
            capabilities: normalize_capabilities(caps),
            source: Some(String::from("litellm")),
            updated_at_ms: Some(now_ms),
        };

        let score = score_litellm_candidate(raw_key, raw_provider, &info);
        match best.get(&model_id) {
            Some((existing_score, _)) if *existing_score >= score => {}
            _ => {
                best.insert(model_id, (score, info));
            }
        }
    }

    let mut items: Vec<ModelPriceInfo> = best.into_values().map(|(_, item)| item).collect();
    items.sort_by(|a, b| a.model_id.cmp(&b.model_id));
    Ok(items)
}

fn strip_vendor_display_prefix(raw_name: &str) -> Option<String> {
    let trimmed = raw_name.trim();
    if trimmed.is_empty() {
        return None;
    }
    let clean = trimmed
        .split_once(": ")
        .map_or(trimmed, |(_, rest)| rest.trim());
    if clean.is_empty() {
        None
    } else {
        Some(clean.to_owned())
    }
}

fn is_openrouter_billing_variant(raw_id: &str) -> bool {
    raw_id.split_once(':').is_some_and(|(_, suffix)| {
        matches!(
            suffix,
            "batch" | "free" | "flex" | "priority" | "nitro" | "floor" | "online" | "exacto"
        )
    })
}

/// 解析 `OpenRouter` `/api/v1/models` 响应为归一化价表列表。
pub fn parse_openrouter_json(bytes: &[u8]) -> Result<Vec<ModelPriceInfo>, String> {
    let root: Value =
        serde_json::from_slice(bytes).map_err(|e| format!("openrouter json: {e}"))?;
    let Some(data) = root.get("data").and_then(Value::as_array) else {
        return Err(String::from("openrouter response missing data array"));
    };

    let now_ms = now_timestamp_ms();
    let mut best: HashMap<String, (i32, ModelPriceInfo)> = HashMap::default();

    for entry in data {
        let Some(map) = entry.as_object() else {
            continue;
        };
        let Some(raw_id) = map.get("id").and_then(Value::as_str) else {
            continue;
        };
        let raw_lower = raw_id.trim().to_ascii_lowercase();
        // 跳过批处理/免费/路由等特殊计费变体，防止入库剥离冒号后缀后覆盖标准单价。
        if is_openrouter_billing_variant(&raw_lower) {
            continue;
        }
        let model_id = normalize_model_id(&raw_lower);
        if model_id.is_empty() {
            continue;
        }

        let Some(pricing) = map.get("pricing").and_then(Value::as_object) else {
            continue;
        };
        let Some(prompt_tok) = flex_f64(pricing.get("prompt")) else {
            continue;
        };
        let Some(completion_tok) = flex_f64(pricing.get("completion")) else {
            continue;
        };
        if prompt_tok < 0.0 || completion_tok < 0.0 {
            continue;
        }
        // 过滤非正价的路由占位条目（如 :free 镜像或未标价模型）。
        if prompt_tok == 0.0 && completion_tok == 0.0 {
            continue;
        }

        let raw_vendor = raw_lower.split_once('/').map_or("", |(v, _)| v);
        let provider = normalize_provider(raw_vendor, &model_id);
        let display_name = map
            .get("name")
            .and_then(Value::as_str)
            .and_then(strip_vendor_display_prefix);

        let cache_read_per_mtok = flex_f64(pricing.get("input_cache_read"))
            .filter(|v| *v >= 0.0)
            .map_or(0.0, |v| v * ONE_MILLION);
        let cache_write_per_mtok = flex_f64(pricing.get("input_cache_write"))
            .filter(|v| *v >= 0.0)
            .map_or(0.0, |v| v * ONE_MILLION);

        let context_window = flex_i64(map.get("context_length")).filter(|v| *v > 0);
        let max_output_tokens = map
            .get("top_provider")
            .and_then(Value::as_object)
            .and_then(|tp| flex_i64(tp.get("max_completion_tokens")))
            .filter(|v| *v > 0);

        let released_at = flex_i64(map.get("created"))
            .filter(|ts| *ts > 1_000_000_000)
            .and_then(|ts| DateTime::<Utc>::from_timestamp(ts, 0))
            .map(|dt| dt.format("%Y-%m-%d").to_string());

        let mut caps = Vec::new();
        if let Some(modalities) = map
            .get("architecture")
            .and_then(Value::as_object)
            .and_then(|a| a.get("input_modalities"))
            .and_then(Value::as_array)
        {
            for m in modalities {
                if let Some(s) = m.as_str() {
                    match s.to_ascii_lowercase().as_str() {
                        "image" => caps.push(String::from("vision")),
                        "file" => caps.push(String::from("pdf")),
                        "audio" => caps.push(String::from("audio")),
                        _ => {}
                    }
                }
            }
        }
        if let Some(params) = map.get("supported_parameters").and_then(Value::as_array) {
            for p in params {
                if let Some(s) = p.as_str() {
                    match s.to_ascii_lowercase().as_str() {
                        "tools" | "tool_choice" => caps.push(String::from("tools")),
                        "reasoning" | "include_reasoning" => caps.push(String::from("reasoning")),
                        _ => {}
                    }
                }
            }
        }
        if cache_read_per_mtok > 0.0 || cache_write_per_mtok > 0.0 {
            caps.push(String::from("caching"));
        }

        let is_variant = raw_lower.contains(':');
        let mut score = if is_variant { 0 } else { 50 };
        if cache_read_per_mtok > 0.0 {
            score += 10;
        }
        if context_window.is_some() {
            score += 5;
        }

        let info = ModelPriceInfo {
            model_id: model_id.clone(),
            display_name,
            provider,
            input_per_mtok: prompt_tok * ONE_MILLION,
            output_per_mtok: completion_tok * ONE_MILLION,
            cache_read_per_mtok,
            cache_write_per_mtok,
            cache_write_1h_per_mtok: None,
            long_ctx_threshold: None,
            input_above_per_mtok: None,
            output_above_per_mtok: None,
            cache_read_above_per_mtok: None,
            cache_write_above_per_mtok: None,
            context_window,
            max_output_tokens,
            released_at,
            deprecation_date: None,
            capabilities: normalize_capabilities(caps),
            source: Some(String::from("openrouter")),
            updated_at_ms: Some(now_ms),
        };

        match best.get(&model_id) {
            Some((existing_score, _)) if *existing_score >= score => {}
            _ => {
                best.insert(model_id, (score, info));
            }
        }
    }

    let mut items: Vec<ModelPriceInfo> = best.into_values().map(|(_, item)| item).collect();
    items.sort_by(|a, b| a.model_id.cmp(&b.model_id));
    Ok(items)
}

async fn fetch_bounded_bytes(client: &reqwest::Client, url: &str) -> Result<Vec<u8>, String> {
    let resp = client
        .get(url)
        .timeout(PRICING_FETCH_TIMEOUT)
        .send()
        .await
        .map_err(|e| format!("fetch {url}: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("fetch {url}: HTTP {}", resp.status()));
    }
    if let Some(len) = resp.content_length() {
        if len as usize > MAX_PRICING_BODY_BYTES {
            return Err(format!("fetch {url}: body exceeds limit ({len} bytes)"));
        }
    }
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| format!("read body {url}: {e}"))?;
    if bytes.len() > MAX_PRICING_BODY_BYTES {
        return Err(format!(
            "fetch {url}: body exceeds limit ({} bytes)",
            bytes.len()
        ));
    }
    Ok(bytes.to_vec())
}

/// 优先从 jsDelivr 加速节点拉取 LiteLLM 价表，失败时自动回退 GitHub 源站。
async fn fetch_litellm_bytes(client: &reqwest::Client) -> Result<Vec<u8>, String> {
    let mut errs = Vec::with_capacity(2);
    for url in [LITELLM_CDN_URL, LITELLM_PRICES_URL] {
        match fetch_bounded_bytes(client, url).await {
            Ok(bytes) => return Ok(bytes),
            Err(err) => errs.push(err),
        }
    }
    Err(errs.join(" | "))
}

/// 执行单次 LiteLLM + OpenRouter 公开价表拉取并落库；仅在费率变化时于阻塞线程重建 1 次汇总。
pub async fn sync_pricing_once(
    store: Arc<dyn QingyaStore>,
    client: &reqwest::Client,
    enable_openrouter: bool,
    enable_litellm: bool,
) -> PricingSyncReport {
    let mut report = PricingSyncReport::default();
    let mut any_rate_change = false;

    if enable_litellm {
        match fetch_litellm_bytes(client).await {
            Ok(bytes) => match parse_litellm_json(&bytes) {
                Ok(models) => {
                    let s = Arc::clone(&store);
                    match tokio::task::spawn_blocking(move || {
                        s.upsert_model_prices_batch_no_rebuild(&models, "litellm")
                    })
                    .await
                    {
                        Ok(Ok((count, changed))) => {
                            report.litellm_upserted = count;
                            any_rate_change |= changed;
                        }
                        Ok(Err(err)) => report.errors.push(format!("litellm upsert: {err}")),
                        Err(err) => report.errors.push(format!("litellm upsert task: {err}")),
                    }
                }
                Err(err) => report.errors.push(err),
            },
            Err(err) => report.errors.push(err),
        }
    }

    if enable_openrouter {
        match fetch_bounded_bytes(client, OPENROUTER_MODELS_URL).await {
            Ok(bytes) => match parse_openrouter_json(&bytes) {
                Ok(models) => {
                    let s = Arc::clone(&store);
                    match tokio::task::spawn_blocking(move || {
                        s.upsert_model_prices_batch_no_rebuild(&models, "openrouter")
                    })
                    .await
                    {
                        Ok(Ok((count, changed))) => {
                            report.openrouter_upserted = count;
                            any_rate_change |= changed;
                        }
                        Ok(Err(err)) => report.errors.push(format!("openrouter upsert: {err}")),
                        Err(err) => report
                            .errors
                            .push(format!("openrouter upsert task: {err}")),
                    }
                }
                Err(err) => report.errors.push(err),
            },
            Err(err) => report.errors.push(err),
        }
    }

    if any_rate_change {
        let s = Arc::clone(&store);
        match tokio::task::spawn_blocking(move || s.rebuild_session_rollups()).await {
            Ok(Ok(())) => report.rollups_rebuilt = true,
            Ok(Err(err)) => report.errors.push(format!("rebuild rollups: {err}")),
            Err(err) => report.errors.push(format!("rebuild rollups task: {err}")),
        }
    }

    report
}

/// 后台周期性同步公开价表；收到关闭信号时立即中断在途网络拉取并退出。
pub async fn run_pricing_sync_loop(state: Arc<AppState>, mut shutdown_rx: watch::Receiver<bool>) {
    if !state.config.pricing_sync_openrouter && !state.config.pricing_sync_litellm {
        return;
    }

    let interval = if state.config.pricing_sync_interval.is_zero() {
        Duration::from_secs(24 * 3600)
    } else {
        state.config.pricing_sync_interval
    };
    let retry_interval = PRICING_RETRY_INTERVAL.min(interval);
    let mut next_wait = interval;

    if state.config.pricing_sync_on_start {
        tokio::select! {
            changed = shutdown_rx.changed() => {
                if changed.is_err() || *shutdown_rx.borrow() {
                    return;
                }
            }
            had_error = run_one_cycle(&state) => {
                next_wait = if had_error { retry_interval } else { interval };
            }
        }
        if *shutdown_rx.borrow() {
            return;
        }
    }

    loop {
        let timer = tokio::time::sleep(next_wait);
        tokio::select! {
            changed = shutdown_rx.changed() => {
                if changed.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            () = timer => {
                tokio::select! {
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    had_error = run_one_cycle(&state) => {
                        next_wait = if had_error { retry_interval } else { interval };
                    }
                }
            }
        }
    }
}

async fn run_one_cycle(state: &AppState) -> bool {
    let report = sync_pricing_once(
        Arc::clone(&state.store),
        &state.http_client,
        state.config.pricing_sync_openrouter,
        state.config.pricing_sync_litellm,
    )
    .await;
    if !report.errors.is_empty() {
        tracing::warn!(
            litellm = report.litellm_upserted,
            openrouter = report.openrouter_upserted,
            errors = ?report.errors,
            "公开模型价表同步存在部分错误，将在短间隔后重试"
        );
        true
    } else {
        tracing::info!(
            litellm = report.litellm_upserted,
            openrouter = report.openrouter_upserted,
            rebuilt = report.rollups_rebuilt,
            "公开模型价表同步完成"
        );
        false
    }
}

#[cfg(test)]
mod tests {
    use super::{normalize_model_id, parse_litellm_json, parse_openrouter_json};

    #[test]
    fn normalizes_vendor_prefixes_and_openrouter_suffixes() {
        assert_eq!(
            normalize_model_id("anthropic/claude-sonnet-4-5:thinking"),
            "claude-sonnet-4-5"
        );
        assert_eq!(
            normalize_model_id("us.anthropic.claude-opus-4-6-v1:0"),
            "claude-opus-4-6"
        );
        assert_eq!(normalize_model_id("openai/gpt-5.4:free"), "gpt-5.4");
        assert_eq!(normalize_model_id("gemini/gemini-helium"), "gemini-helium");
        assert_eq!(normalize_model_id("google/gemini-helium"), "gemini-helium");
    }

    #[test]
    fn parses_litellm_tiered_and_1h_cache_prices_while_filtering_non_chat() {
        let sample = br#"{
            "sample_spec": {"mode": "chat"},
            "text-embedding-3-large": {
                "mode": "embedding",
                "input_cost_per_token": 0.00000013,
                "output_cost_per_token": 0
            },
            "bedrock/anthropic.claude-sonnet-4-5": {
                "mode": "chat",
                "litellm_provider": "bedrock",
                "input_cost_per_token": 0.0000035,
                "output_cost_per_token": 0.000016
            },
            "claude-sonnet-4-5": {
                "mode": "chat",
                "litellm_provider": "anthropic",
                "max_input_tokens": "200000",
                "max_output_tokens": 64000,
                "input_cost_per_token": 0.000003,
                "output_cost_per_token": 0.000015,
                "cache_read_input_token_cost": 0.0000003,
                "cache_creation_input_token_cost": 0.00000375,
                "cache_creation_input_token_cost_above_1hr": 0.000006,
                "input_cost_per_token_above_200k_tokens": 0.000006,
                "output_cost_per_token_above_200k_tokens": 0.0000225,
                "supports_vision": "true",
                "supports_reasoning": true
            }
        }"#;

        let parsed = parse_litellm_json(sample);
        assert!(parsed.is_ok());
        let list = parsed.unwrap_or_default();
        assert_eq!(list.len(), 1);
        let item = list.first();
        assert!(item.is_some());
        if let Some(m) = item {
            assert_eq!(m.model_id, "claude-sonnet-4-5");
            assert_eq!(m.provider.as_deref(), Some("anthropic"));
            assert!((m.input_per_mtok - 3.0).abs() < 1e-6);
            assert!((m.output_per_mtok - 15.0).abs() < 1e-6);
            assert!((m.cache_read_per_mtok - 0.3).abs() < 1e-6);
            assert!((m.cache_write_per_mtok - 3.75).abs() < 1e-6);
            assert_eq!(m.cache_write_1h_per_mtok, Some(6.0));
            assert_eq!(m.long_ctx_threshold, Some(200_000));
            assert_eq!(m.input_above_per_mtok, Some(6.0));
            assert_eq!(m.context_window, Some(200_000));
            assert!(m.capabilities.contains(&String::from("vision")));
            assert!(m.capabilities.contains(&String::from("reasoning")));
        }
    }

    #[test]
    fn parses_openrouter_models_and_strips_vendor_display_prefix() {
        let sample = br#"{
            "data": [
                {
                    "id": "anthropic/claude-opus-4-6",
                    "name": "Anthropic: Claude Opus 4.6",
                    "created": 1767225600,
                    "context_length": 200000,
                    "top_provider": {"max_completion_tokens": 32000},
                    "pricing": {
                        "prompt": "0.000005",
                        "completion": "0.000025",
                        "input_cache_read": "0.0000005",
                        "input_cache_write": "0.00000625"
                    },
                    "architecture": {"input_modalities": ["text", "image"]},
                    "supported_parameters": ["tools", "reasoning"]
                },
                {
                    "id": "anthropic/claude-opus-4-6:free",
                    "name": "Anthropic: Claude Opus 4.6 (free)",
                    "pricing": {"prompt": "0", "completion": "0"}
                }
            ]
        }"#;

        let parsed = parse_openrouter_json(sample);
        assert!(parsed.is_ok());
        let list = parsed.unwrap_or_default();
        assert_eq!(list.len(), 1);
        if let Some(m) = list.first() {
            assert_eq!(m.model_id, "claude-opus-4-6");
            assert_eq!(m.display_name.as_deref(), Some("Claude Opus 4.6"));
            assert_eq!(m.provider.as_deref(), Some("anthropic"));
            assert!((m.input_per_mtok - 5.0).abs() < 1e-6);
            assert!((m.output_per_mtok - 25.0).abs() < 1e-6);
            assert_eq!(m.released_at.as_deref(), Some("2026-01-01"));
            assert!(m.capabilities.contains(&String::from("vision")));
            assert!(m.capabilities.contains(&String::from("tools")));
        }
    }

    #[test]
    fn openrouter_batch_variant_does_not_override_standard_price() {
        let sample = br#"{
            "data": [
                {
                    "id": "google/gemini-helium",
                    "name": "Google: Gemini Helium",
                    "context_length": 1048576,
                    "pricing": {
                        "prompt": "0.0000015",
                        "completion": "0.0000075",
                        "input_cache_read": "0.000000075"
                    }
                },
                {
                    "id": "google/gemini-helium:batch",
                    "name": "Google: Gemini Helium (batch)",
                    "context_length": 1048576,
                    "pricing": {
                        "prompt": "0.00000075",
                        "completion": "0.00000375",
                        "input_cache_read": "0.0000000375"
                    }
                }
            ]
        }"#;

        let list = parse_openrouter_json(sample).unwrap_or_default();
        assert_eq!(list.len(), 1);
        if let Some(m) = list.first() {
            assert_eq!(m.model_id, "gemini-helium");
            assert!((m.input_per_mtok - 1.5).abs() < 1e-6);
            assert!((m.output_per_mtok - 7.5).abs() < 1e-6);
            assert!((m.cache_read_per_mtok - 0.075).abs() < 1e-6);
        }
    }
}
