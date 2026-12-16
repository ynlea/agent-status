//! 模型公开价表、内存缓存、五维计费（含 1h 缓存写与长上下文阶梯）及价表合并守卫。

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::usage::{ModelPriceInfo, UsageMetrics};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{params, Connection};

use crate::StoreError;

pub const SOURCE_BUNDLED: &str = "bundled";
pub const SOURCE_OVERRIDE: &str = "override";
pub const SOURCE_OPENROUTER: &str = "openrouter";
pub const SOURCE_LITELLM: &str = "litellm";

#[derive(Debug, Clone, Default)]
pub struct PriceCache {
    by_id: HashMap<String, ModelPriceInfo>,
    order: Vec<String>,
}

impl PriceCache {
    pub fn new() -> Self {
        Self {
            by_id: HashMap::new(),
            order: Vec::new(),
        }
    }

    pub fn load_all(&mut self, rows: Vec<ModelPriceInfo>) {
        self.by_id.clear();
        self.order.clear();
        for mut row in rows {
            let id = normalize_model_id(&row.model_id);
            if id.is_empty() {
                continue;
            }
            sanitize_model_price(&mut row);
            row.model_id = id.clone();
            if !self.by_id.contains_key(&id) {
                self.order.push(id.clone());
            }
            self.by_id.insert(id, row);
        }
    }

    pub fn exact(&self, model: &str) -> Option<ModelPriceInfo> {
        let id = normalize_model_id(model);
        if id.is_empty() {
            return None;
        }
        self.by_id.get(&id).cloned()
    }

    /// 优先精确命中，回退采用最长前缀/包含匹配（长度相同时按字典序稳定决胜）。
    pub fn lookup(&self, model: &str) -> Option<ModelPriceInfo> {
        let id = normalize_model_id(model);
        if id.is_empty() {
            return None;
        }
        if let Some(exact) = self.by_id.get(&id) {
            return Some(exact.clone());
        }
        let mut best: Option<(&str, &ModelPriceInfo)> = None;
        for (mid, price) in &self.by_id {
            if mid.len() < 3 {
                continue;
            }
            if id.starts_with(mid.as_str()) || id.contains(mid.as_str()) {
                match best {
                    None => best = Some((mid.as_str(), price)),
                    Some((prev_mid, _)) => {
                        if mid.len() > prev_mid.len()
                            || (mid.len() == prev_mid.len() && mid.as_str() < prev_mid)
                        {
                            best = Some((mid.as_str(), price));
                        }
                    }
                }
            }
        }
        best.map(|(_, p)| p.clone())
    }

    pub fn upsert_in_memory(&mut self, incoming: ModelPriceInfo, source: &str) -> bool {
        let Some(merged) = prepare_merged_price(
            self.by_id
                .get(&normalize_model_id(&incoming.model_id))
                .cloned(),
            incoming,
            source,
        ) else {
            return false;
        };
        let id = merged.model_id.clone();
        if !self.by_id.contains_key(&id) {
            self.order.push(id.clone());
        }
        self.by_id.insert(id, merged);
        true
    }

    pub fn snapshot(&self) -> Vec<ModelPriceInfo> {
        let mut out = Vec::with_capacity(self.by_id.len());
        let mut seen = HashSet::with_capacity(self.by_id.len());
        for id in &self.order {
            if let Some(p) = self.by_id.get(id) {
                if seen.insert(id.as_str()) {
                    out.push(p.clone());
                }
            }
        }
        for (id, p) in &self.by_id {
            if seen.insert(id.as_str()) {
                out.push(p.clone());
            }
        }
        out
    }
}

pub fn is_valid_price_float(v: f64) -> bool {
    v.is_finite() && v >= 0.0
}

pub fn sanitize_price_float(v: f64) -> f64 {
    if is_valid_price_float(v) {
        v
    } else {
        0.0
    }
}

pub fn validate_model_price_floats(p: &ModelPriceInfo) -> Result<(), StoreError> {
    let checks: [(&str, f64); 9] = [
        ("input_per_mtok", p.input_per_mtok),
        ("output_per_mtok", p.output_per_mtok),
        ("cache_read_per_mtok", p.cache_read_per_mtok),
        ("cache_write_per_mtok", p.cache_write_per_mtok),
        (
            "cache_write_1h_per_mtok",
            p.cache_write_1h_per_mtok.unwrap_or(0.0),
        ),
        (
            "input_above_per_mtok",
            p.input_above_per_mtok.unwrap_or(0.0),
        ),
        (
            "output_above_per_mtok",
            p.output_above_per_mtok.unwrap_or(0.0),
        ),
        (
            "cache_read_above_per_mtok",
            p.cache_read_above_per_mtok.unwrap_or(0.0),
        ),
        (
            "cache_write_above_per_mtok",
            p.cache_write_above_per_mtok.unwrap_or(0.0),
        ),
    ];
    for (name, val) in checks {
        if !is_valid_price_float(val) {
            return Err(StoreError::InvalidInput(format!(
                "invalid price float {name}: {val}"
            )));
        }
    }
    Ok(())
}

pub fn sanitize_model_price(p: &mut ModelPriceInfo) {
    p.input_per_mtok = sanitize_price_float(p.input_per_mtok);
    p.output_per_mtok = sanitize_price_float(p.output_per_mtok);
    p.cache_read_per_mtok = sanitize_price_float(p.cache_read_per_mtok);
    p.cache_write_per_mtok = sanitize_price_float(p.cache_write_per_mtok);
    p.cache_write_1h_per_mtok = p
        .cache_write_1h_per_mtok
        .map(sanitize_price_float)
        .filter(|&v| v > 0.0);
    p.input_above_per_mtok = p
        .input_above_per_mtok
        .map(sanitize_price_float)
        .filter(|&v| v > 0.0);
    p.output_above_per_mtok = p
        .output_above_per_mtok
        .map(sanitize_price_float)
        .filter(|&v| v > 0.0);
    p.cache_read_above_per_mtok = p
        .cache_read_above_per_mtok
        .map(sanitize_price_float)
        .filter(|&v| v > 0.0);
    p.cache_write_above_per_mtok = p
        .cache_write_above_per_mtok
        .map(sanitize_price_float)
        .filter(|&v| v > 0.0);
    p.long_ctx_threshold = p.long_ctx_threshold.filter(|&v| v > 0);
    p.context_window = p.context_window.filter(|&v| v > 0);
    p.max_output_tokens = p.max_output_tokens.filter(|&v| v > 0);
    p.capabilities = normalize_capabilities(&p.capabilities);
    if let Some(prov) = p.provider.as_deref() {
        let norm = normalize_provider(prov);
        p.provider = if norm.is_empty() { None } else { Some(norm) };
    }
}

pub fn normalize_provider(raw: &str) -> String {
    let mut s = raw.trim().to_ascii_lowercase();
    if s.is_empty() {
        return String::new();
    }
    if let Some((prefix, _)) = s.split_once('/') {
        if !prefix.is_empty() {
            s = prefix.to_owned();
        }
    }
    if s.contains("anthropic") || s.contains("claude") {
        String::from("anthropic")
    } else if s == "openai"
        || s.starts_with("openai")
        || s == "azure"
        || s.starts_with("gpt")
        || s.starts_with("codex")
    {
        String::from("openai")
    } else if s.contains("google") || s.contains("gemini") || s.contains("vertex") {
        String::from("google")
    } else if s.contains("deepseek") {
        String::from("deepseek")
    } else if s.contains("moonshot") || s.contains("kimi") {
        String::from("moonshot")
    } else if s.contains("qwen") || s.contains("dashscope") || s.contains("alibaba") {
        String::from("qwen")
    } else if s.contains("zhipu")
        || s.contains("z-ai")
        || s.contains("zai")
        || s.contains("glm")
    {
        String::from("zhipu")
    } else if s.contains("x-ai") || s == "xai" || s.contains("grok") {
        String::from("xai")
    } else if s.contains("mistral") {
        String::from("mistral")
    } else if s.contains("meta") || s.contains("llama") {
        String::from("meta")
    } else if s.contains("minimax") {
        String::from("minimax")
    } else {
        s
    }
}

pub fn normalize_capabilities(input: &[String]) -> Vec<String> {
    if input.is_empty() {
        return Vec::new();
    }
    let mut seen = HashSet::with_capacity(input.len());
    let mut out = Vec::with_capacity(input.len());
    for raw in input {
        let trimmed = raw.trim().to_ascii_lowercase();
        let tag = if trimmed == "prompt_caching" {
            String::from("caching")
        } else {
            trimmed
        };
        if tag.is_empty() {
            continue;
        }
        if seen.insert(tag.clone()) {
            out.push(tag);
        }
    }
    let rank = |tag: &str| -> u8 {
        match tag {
            "reasoning" => 1,
            "vision" => 2,
            "tools" => 3,
            "caching" => 4,
            _ => 99,
        }
    };
    out.sort_by(|a, b| rank(a).cmp(&rank(b)).then_with(|| a.cmp(b)));
    out
}

/// 规范化模型标识：去厂商前缀、冒号变体、`[1m]` 与末尾 8 位日期戳，折叠重复连字符。
pub fn normalize_model_id(raw: &str) -> String {
    let mut s = raw.trim().to_ascii_lowercase();
    if s.is_empty() || s == "unknown" || s == "<synthetic>" {
        return String::new();
    }
    if let Some((_, after_slash)) = s.rsplit_once('/') {
        s = after_slash.to_owned();
    }
    if let Some((before_colon, _)) = s.split_once(':') {
        s = before_colon.to_owned();
    }
    s = s.replace(['@', '.'], "-");
    if let Some(stripped) = s.strip_suffix("[1m]") {
        s = stripped.to_owned();
    }
    let parts: Vec<&str> = s.split('-').collect();
    if parts.len() >= 2 {
        if let Some(&last) = parts.last() {
            if last.len() == 8 && last.bytes().all(|b| b.is_ascii_digit()) {
                if let Some(head) = parts.get(..parts.len() - 1) {
                    s = head.join("-");
                }
            }
        }
    }
    while s.contains("--") {
        s = s.replace("--", "-");
    }
    s.trim_matches('-').to_owned()
}

pub fn can_replace(existing_source: &str, incoming_source: &str) -> bool {
    if existing_source.is_empty() {
        return true;
    }
    if existing_source == SOURCE_OVERRIDE && incoming_source != SOURCE_OVERRIDE {
        return false;
    }
    true
}

pub fn is_external_price_sync(source: &str) -> bool {
    matches!(source, SOURCE_OPENROUTER | SOURCE_LITELLM)
}

pub fn is_zero_price(p: &ModelPriceInfo) -> bool {
    p.input_per_mtok == 0.0
        && p.output_per_mtok == 0.0
        && p.cache_read_per_mtok == 0.0
        && p.cache_write_per_mtok == 0.0
}

/// 当外部同步源省略 1h 缓存、长上下文阶梯或目录元数据时，继承已有非零字段。
pub fn merge_price_extras(dst: &mut ModelPriceInfo, old: &ModelPriceInfo) {
    if dst.cache_read_per_mtok == 0.0 && old.cache_read_per_mtok != 0.0 {
        dst.cache_read_per_mtok = old.cache_read_per_mtok;
    }
    if dst.cache_write_per_mtok == 0.0 && old.cache_write_per_mtok != 0.0 {
        dst.cache_write_per_mtok = old.cache_write_per_mtok;
    }
    if dst.cache_write_1h_per_mtok.unwrap_or(0.0) == 0.0
        && old.cache_write_1h_per_mtok.unwrap_or(0.0) > 0.0
    {
        dst.cache_write_1h_per_mtok = old.cache_write_1h_per_mtok;
    }
    if dst.long_ctx_threshold.unwrap_or(0) == 0 && old.long_ctx_threshold.unwrap_or(0) > 0 {
        dst.long_ctx_threshold = old.long_ctx_threshold;
        dst.input_above_per_mtok = old.input_above_per_mtok;
        dst.output_above_per_mtok = old.output_above_per_mtok;
        dst.cache_read_above_per_mtok = old.cache_read_above_per_mtok;
        dst.cache_write_above_per_mtok = old.cache_write_above_per_mtok;
    }
    if dst
        .display_name
        .as_deref()
        .map_or(true, |v| v.trim().is_empty())
        && old
            .display_name
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
    {
        dst.display_name = old.display_name.clone();
    }
    if dst
        .provider
        .as_deref()
        .map_or(true, |v| v.trim().is_empty())
        && old
            .provider
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
    {
        dst.provider = old.provider.clone();
    }
    if dst.context_window.unwrap_or(0) == 0 && old.context_window.unwrap_or(0) > 0 {
        dst.context_window = old.context_window;
    }
    if dst.max_output_tokens.unwrap_or(0) == 0 && old.max_output_tokens.unwrap_or(0) > 0 {
        dst.max_output_tokens = old.max_output_tokens;
    }
    if dst
        .released_at
        .as_deref()
        .map_or(true, |v| v.trim().is_empty())
        && old
            .released_at
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
    {
        dst.released_at = old.released_at.clone();
    }
    if dst
        .deprecation_date
        .as_deref()
        .map_or(true, |v| v.trim().is_empty())
        && old
            .deprecation_date
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
    {
        dst.deprecation_date = old.deprecation_date.clone();
    }
    if !old.capabilities.is_empty() {
        let mut combined = Vec::with_capacity(dst.capabilities.len() + old.capabilities.len());
        combined.extend(dst.capabilities.iter().cloned());
        combined.extend(old.capabilities.iter().cloned());
        dst.capabilities = normalize_capabilities(&combined);
    } else {
        dst.capabilities = normalize_capabilities(&dst.capabilities);
    }
}

pub fn prepare_merged_price(
    existing: Option<ModelPriceInfo>,
    mut incoming: ModelPriceInfo,
    source: &str,
) -> Option<ModelPriceInfo> {
    let id = normalize_model_id(&incoming.model_id);
    if id.is_empty() {
        return None;
    }
    if validate_model_price_floats(&incoming).is_err() {
        return None;
    }
    sanitize_model_price(&mut incoming);
    incoming.model_id = id;
    let src = if source.trim().is_empty() {
        SOURCE_BUNDLED
    } else {
        source.trim()
    };
    incoming.source = Some(src.to_owned());

    if let Some(old) = existing {
        let old_src = old.source.as_deref().unwrap_or("");
        if !can_replace(old_src, src) {
            return None;
        }
        // 避免外部同步源里的免费/订阅包装条目把已有付费单价覆盖成 0。
        if is_external_price_sync(src) && is_zero_price(&incoming) && !is_zero_price(&old) {
            return None;
        }
        if is_external_price_sync(src) {
            merge_price_extras(&mut incoming, &old);
        }
    }
    Some(incoming)
}

/// 根据单次调用总输入上下文划分长上下文档位：0=常规，1=>128k，2=>200k。
pub fn prompt_context_tier(input: i64, cache_read: i64, cache_write: i64) -> u8 {
    let ctx = input
        .saturating_add(cache_read)
        .saturating_add(cache_write);
    if ctx > 200_000 {
        2
    } else if ctx > 128_000 {
        1
    } else {
        0
    }
}

fn non_zero_f64(v: Option<f64>, fallback: f64) -> f64 {
    match v {
        Some(x) if x > 0.0 => x,
        _ => fallback,
    }
}

/// 按五维计数、1h/5m 缓存写分拆与长上下文阶梯估算桶费用；推理词元计入输出计费但不计入 `real_usage`。
pub fn estimate_bucket_cost_usd<F>(
    lookup: &F,
    model: &str,
    prompt_tier: u8,
    cw1h_raw: i64,
    has_reported: bool,
    reported_cost: f64,
    m: &UsageMetrics,
) -> Option<f64>
where
    F: Fn(&str) -> Option<ModelPriceInfo>,
{
    if has_reported && reported_cost > 0.0 && is_valid_price_float(reported_cost) {
        return Some(reported_cost);
    }
    let p = lookup(model)?;
    if p.input_per_mtok == 0.0 && p.output_per_mtok == 0.0 {
        return None;
    }
    let threshold = p.long_ctx_threshold.unwrap_or(0);
    let use_above = threshold > 0
        && ((threshold <= 128_000 && prompt_tier >= 1)
            || (threshold <= 200_000 && prompt_tier >= 2));

    let in_rate = if use_above {
        non_zero_f64(p.input_above_per_mtok, p.input_per_mtok)
    } else {
        p.input_per_mtok
    };
    let out_rate = if use_above {
        non_zero_f64(p.output_above_per_mtok, p.output_per_mtok)
    } else {
        p.output_per_mtok
    };
    let cr_rate = if use_above {
        non_zero_f64(p.cache_read_above_per_mtok, p.cache_read_per_mtok)
    } else {
        p.cache_read_per_mtok
    };
    let cw5m_base = if p.cache_write_per_mtok > 0.0 {
        p.cache_write_per_mtok
    } else {
        in_rate
    };
    let cw5m_rate = if use_above {
        non_zero_f64(p.cache_write_above_per_mtok, cw5m_base)
    } else {
        cw5m_base
    };
    let cw1h_base = non_zero_f64(p.cache_write_1h_per_mtok, cw5m_rate);
    let cw1h_rate = if use_above
        && p.cache_write_1h_per_mtok.unwrap_or(0.0) > 0.0
        && p.input_per_mtok > 0.0
        && in_rate > p.input_per_mtok
    {
        // 长上下文档位下 1h 缓存写单价按输入倍率同步上浮。
        cw1h_base * (in_rate / p.input_per_mtok)
    } else {
        cw1h_base
    };

    let cw_total = m.cache_write_tokens.max(0);
    let cw1h = cw1h_raw.clamp(0, cw_total);
    let cw5m = cw_total.saturating_sub(cw1h);

    let billed_out = m.output_tokens.max(0).saturating_add(m.reasoning_tokens.max(0));
    let total = (m.input_tokens.max(0) as f64 * in_rate
        + billed_out as f64 * out_rate
        + m.cache_read_tokens.max(0) as f64 * cr_rate
        + cw5m as f64 * cw5m_rate
        + cw1h as f64 * cw1h_rate)
        / 1_000_000.0;
    if is_valid_price_float(total) {
        Some(total)
    } else {
        None
    }
}

/// 计算缓存命中相对于同档位普通输入的节省金额（美元）。
pub fn estimate_bucket_cache_saved_usd<F>(
    lookup: &F,
    model: &str,
    prompt_tier: u8,
    cache_read_tokens: i64,
) -> Option<f64>
where
    F: Fn(&str) -> Option<ModelPriceInfo>,
{
    let p = lookup(model)?;
    if p.input_per_mtok == 0.0 && p.output_per_mtok == 0.0 {
        return None;
    }
    if cache_read_tokens <= 0 {
        return Some(0.0);
    }
    let threshold = p.long_ctx_threshold.unwrap_or(0);
    let use_above = threshold > 0
        && ((threshold <= 128_000 && prompt_tier >= 1)
            || (threshold <= 200_000 && prompt_tier >= 2));
    let in_rate = if use_above {
        non_zero_f64(p.input_above_per_mtok, p.input_per_mtok)
    } else {
        p.input_per_mtok
    };
    let cr_rate = if use_above {
        non_zero_f64(p.cache_read_above_per_mtok, p.cache_read_per_mtok)
    } else {
        p.cache_read_per_mtok
    };
    let diff = in_rate - cr_rate;
    if diff <= 0.0 {
        return Some(0.0);
    }
    let saved = (cache_read_tokens as f64 / 1_000_000.0) * diff;
    if is_valid_price_float(saved) {
        Some(saved)
    } else {
        None
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "静态价表目录构造函数需要完整映射全部阶梯单价与目录字段"
)]
fn make_price(
    model_id: &str,
    display_name: &str,
    provider: &str,
    input: f64,
    output: f64,
    cache_read: f64,
    cache_write: f64,
    cache_write_1h: Option<f64>,
    long_ctx_threshold: Option<i64>,
    above: Option<(f64, f64, f64, f64)>,
    context_window: i64,
    max_output_tokens: i64,
    released_at: Option<&str>,
    caps: &[&str],
    source: &str,
) -> ModelPriceInfo {
    let (in_ab, out_ab, cr_ab, cw_ab) = match above {
        Some((i, o, cr, cw)) => (
            (i > 0.0).then_some(i),
            (o > 0.0).then_some(o),
            (cr > 0.0).then_some(cr),
            (cw > 0.0).then_some(cw),
        ),
        None => (None, None, None, None),
    };
    ModelPriceInfo {
        model_id: model_id.to_owned(),
        display_name: Some(display_name.to_owned()),
        provider: Some(provider.to_owned()),
        input_per_mtok: input,
        output_per_mtok: output,
        cache_read_per_mtok: cache_read,
        cache_write_per_mtok: cache_write,
        cache_write_1h_per_mtok: cache_write_1h,
        long_ctx_threshold,
        input_above_per_mtok: in_ab,
        output_above_per_mtok: out_ab,
        cache_read_above_per_mtok: cr_ab,
        cache_write_above_per_mtok: cw_ab,
        context_window: (context_window > 0).then_some(context_window),
        max_output_tokens: (max_output_tokens > 0).then_some(max_output_tokens),
        released_at: released_at.map(str::to_owned),
        deprecation_date: None,
        capabilities: caps.iter().map(|s| (*s).to_owned()).collect(),
        source: Some(source.to_owned()),
        updated_at_ms: None,
    }
}

/// 43 个内置冷启动兜底模型价表（与 `internal/store/pricing.go` 保持 1:1 对齐）。
pub fn bundled_public_prices() -> Vec<ModelPriceInfo> {
    const RVTC: &[&str] = &["reasoning", "vision", "tools", "caching"];
    const VTC: &[&str] = &["vision", "tools", "caching"];
    const RTC: &[&str] = &["reasoning", "tools", "caching"];
    const TC: &[&str] = &["tools", "caching"];

    vec![
        // Claude (13)
        make_price("claude-opus-4", "Claude Opus 4", "anthropic", 15.0, 75.0, 1.50, 18.75, None, None, None, 200_000, 32_000, Some("2025-05-22"), RVTC, SOURCE_BUNDLED),
        make_price("claude-opus-4-1", "Claude Opus 4.1", "anthropic", 15.0, 75.0, 1.50, 18.75, None, None, None, 200_000, 32_000, Some("2025-08-05"), RVTC, SOURCE_BUNDLED),
        make_price("claude-opus-4-5", "Claude Opus 4.5", "anthropic", 5.0, 25.0, 0.50, 6.25, None, None, None, 200_000, 64_000, Some("2025-11-24"), RVTC, SOURCE_BUNDLED),
        make_price("claude-opus-4-6", "Claude Opus 4.6", "anthropic", 5.0, 25.0, 0.50, 6.25, None, None, None, 1_000_000, 128_000, Some("2026-02-05"), RVTC, SOURCE_BUNDLED),
        make_price("claude-opus-4-7", "Claude Opus 4.7", "anthropic", 5.0, 25.0, 0.50, 6.25, None, None, None, 1_000_000, 128_000, Some("2026-04-16"), RVTC, SOURCE_BUNDLED),
        make_price("claude-opus-4-8", "Claude Opus 4.8", "anthropic", 5.0, 25.0, 0.50, 6.25, None, None, None, 1_000_000, 128_000, None, RVTC, SOURCE_BUNDLED),
        make_price("claude-sonnet-4", "Claude Sonnet 4", "anthropic", 3.0, 15.0, 0.30, 3.75, None, None, None, 1_000_000, 64_000, Some("2025-05-22"), RVTC, SOURCE_BUNDLED),
        make_price("claude-sonnet-4-5", "Claude Sonnet 4.5", "anthropic", 3.0, 15.0, 0.30, 3.75, None, None, None, 1_000_000, 64_000, Some("2025-09-29"), RVTC, SOURCE_BUNDLED),
        make_price("claude-sonnet-4-6", "Claude Sonnet 4.6", "anthropic", 3.0, 15.0, 0.30, 3.75, None, None, None, 1_000_000, 64_000, Some("2026-02-17"), RVTC, SOURCE_BUNDLED),
        make_price("claude-sonnet-5", "Claude Sonnet 5", "anthropic", 2.0, 10.0, 0.20, 2.50, None, None, None, 1_000_000, 64_000, None, RVTC, SOURCE_BUNDLED),
        make_price("claude-haiku-4-5", "Claude Haiku 4.5", "anthropic", 1.0, 5.0, 0.10, 1.25, None, None, None, 200_000, 64_000, Some("2025-10-15"), RVTC, SOURCE_BUNDLED),
        make_price("claude-3-5-sonnet", "Claude 3.5 Sonnet", "anthropic", 3.0, 15.0, 0.30, 3.75, None, None, None, 200_000, 8_192, Some("2024-10-22"), VTC, SOURCE_BUNDLED),
        make_price("claude-3-5-haiku", "Claude 3.5 Haiku", "anthropic", 0.80, 4.0, 0.08, 1.00, None, None, None, 200_000, 8_192, Some("2024-11-04"), TC, SOURCE_BUNDLED),
        // OpenAI / Codex (13)
        make_price("gpt-5", "GPT-5", "openai", 1.25, 10.0, 0.125, 0.0, None, None, None, 400_000, 128_000, Some("2025-08-07"), RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-1", "GPT-5.1", "openai", 1.25, 10.0, 0.125, 0.0, None, None, None, 400_000, 128_000, Some("2025-11-13"), RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-2", "GPT-5.2", "openai", 1.75, 14.0, 0.175, 0.0, None, None, None, 400_000, 128_000, Some("2025-12-11"), RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-4", "GPT-5.4", "openai", 2.50, 15.0, 0.25, 0.0, None, None, None, 1_050_000, 128_000, Some("2026-03-05"), RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-4-mini", "GPT-5.4 Mini", "openai", 0.75, 4.50, 0.075, 0.0, None, None, None, 400_000, 128_000, Some("2026-03-17"), RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-4-nano", "GPT-5.4 Nano", "openai", 0.20, 1.25, 0.02, 0.0, None, None, None, 400_000, 128_000, Some("2026-03-17"), RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-5", "GPT-5.5", "openai", 5.0, 30.0, 0.50, 0.0, None, None, None, 1_000_000, 128_000, None, RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-6", "GPT-5.6", "openai", 1.25, 10.0, 0.125, 0.0, None, None, None, 1_000_000, 128_000, None, RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-6-sol", "GPT-5.6 Sol", "openai", 5.0, 30.0, 0.50, 0.0, None, None, None, 1_000_000, 128_000, None, RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-6-terra", "GPT-5.6 Terra", "openai", 2.50, 15.0, 0.25, 0.0, None, None, None, 1_000_000, 128_000, None, RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-6-luna", "GPT-5.6 Luna", "openai", 1.0, 6.0, 0.10, 0.0, None, None, None, 400_000, 128_000, None, RVTC, SOURCE_BUNDLED),
        make_price("gpt-5-codex", "GPT-5 Codex", "openai", 1.25, 10.0, 0.125, 0.0, None, None, None, 400_000, 128_000, Some("2025-09-15"), RVTC, SOURCE_BUNDLED),
        make_price("codex-mini-latest", "Codex Mini", "openai", 1.50, 6.0, 0.375, 0.0, None, None, None, 200_000, 100_000, Some("2025-05-16"), RTC, SOURCE_BUNDLED),
        // Gemini (4)
        make_price("gemini-2-5-pro", "Gemini 2.5 Pro", "google", 1.25, 10.0, 0.125, 0.0, None, Some(200_000), Some((2.50, 15.0, 0.25, 0.0)), 1_048_576, 65_536, Some("2025-03-25"), RVTC, SOURCE_BUNDLED),
        make_price("gemini-2-5-flash", "Gemini 2.5 Flash", "google", 0.30, 2.50, 0.03, 0.0, None, None, None, 1_048_576, 65_536, Some("2025-04-17"), RVTC, SOURCE_BUNDLED),
        make_price("gemini-3-pro-preview", "Gemini 3 Pro Preview", "google", 2.00, 12.0, 0.20, 0.0, None, Some(200_000), Some((4.00, 18.0, 0.40, 0.0)), 1_048_576, 65_536, Some("2025-11-18"), RVTC, SOURCE_BUNDLED),
        make_price("gemini-3-flash-preview", "Gemini 3 Flash Preview", "google", 0.50, 3.00, 0.05, 0.0, None, None, None, 1_048_576, 65_536, Some("2025-12-17"), RVTC, SOURCE_BUNDLED),
        // DeepSeek (5)
        make_price("deepseek-chat", "DeepSeek Chat", "deepseek", 0.28, 0.42, 0.028, 0.0, None, None, None, 128_000, 8_192, Some("2025-01-20"), TC, SOURCE_BUNDLED),
        make_price("deepseek-reasoner", "DeepSeek Reasoner", "deepseek", 0.28, 0.42, 0.028, 0.0, None, None, None, 128_000, 64_000, Some("2025-01-20"), RTC, SOURCE_BUNDLED),
        make_price("deepseek-v3", "DeepSeek V3", "deepseek", 0.28, 0.42, 0.028, 0.0, None, None, None, 128_000, 8_192, Some("2024-12-26"), TC, SOURCE_BUNDLED),
        make_price("deepseek-v4-flash", "DeepSeek V4 Flash", "deepseek", 0.14, 0.28, 0.028, 0.0, None, None, None, 128_000, 64_000, None, RTC, SOURCE_BUNDLED),
        make_price("deepseek-v4-pro", "DeepSeek V4 Pro", "deepseek", 1.65, 3.30, 0.14, 0.0, None, None, None, 256_000, 64_000, None, RTC, SOURCE_BUNDLED),
        // Kimi / Moonshot (4)
        make_price("kimi-k2", "Kimi K2", "moonshot", 0.60, 2.50, 0.15, 0.0, None, None, None, 131_072, 32_768, Some("2025-07-11"), TC, SOURCE_BUNDLED),
        make_price("kimi-k2-5", "Kimi K2.5", "moonshot", 0.60, 3.00, 0.10, 0.0, None, None, None, 262_144, 32_768, Some("2026-01-27"), RVTC, SOURCE_BUNDLED),
        make_price("kimi-k2-thinking", "Kimi K2 Thinking", "moonshot", 0.60, 2.50, 0.15, 0.0, None, None, None, 262_144, 32_768, Some("2025-11-06"), RTC, SOURCE_BUNDLED),
        make_price("kimi-for-coding", "Kimi for Coding", "moonshot", 0.60, 2.50, 0.15, 0.0, None, None, None, 262_144, 32_768, None, RTC, SOURCE_BUNDLED),
        // Qwen (2)
        make_price("qwen3-coder", "Qwen3 Coder", "qwen", 0.30, 1.20, 0.06, 0.0, None, None, None, 262_144, 65_536, Some("2025-07-23"), TC, SOURCE_BUNDLED),
        make_price("qwen3-coder-plus", "Qwen3 Coder Plus", "qwen", 1.00, 5.00, 0.20, 0.0, None, None, None, 1_000_000, 65_536, Some("2025-07-23"), TC, SOURCE_BUNDLED),
        // GLM / Z.ai (2)
        make_price("glm-4-7", "GLM-4.7", "zhipu", 0.40, 1.50, 0.08, 0.0, None, None, None, 200_000, 128_000, Some("2025-12-22"), RTC, SOURCE_BUNDLED),
        make_price("glm-5", "GLM-5", "zhipu", 0.80, 2.56, 0.16, 0.0, None, None, None, 200_000, 128_000, Some("2026-02-11"), RTC, SOURCE_BUNDLED),
    ]
}

/// 9 个精准锁定单价（含 1h 缓存写与 `>200k` 长上下文阶梯），外部同步绝不可覆盖。
pub fn override_public_prices() -> Vec<ModelPriceInfo> {
    const RVTC: &[&str] = &["reasoning", "vision", "tools", "caching"];
    vec![
        make_price("claude-opus-4-5", "Claude Opus 4.5", "anthropic", 5.0, 25.0, 0.50, 6.25, Some(10.0), Some(200_000), Some((10.0, 37.5, 1.00, 12.50)), 200_000, 64_000, Some("2025-11-24"), RVTC, SOURCE_OVERRIDE),
        make_price("claude-opus-4-6", "Claude Opus 4.6", "anthropic", 5.0, 25.0, 0.50, 6.25, Some(10.0), Some(200_000), Some((10.0, 37.5, 1.00, 12.50)), 1_000_000, 128_000, Some("2026-02-05"), RVTC, SOURCE_OVERRIDE),
        make_price("claude-opus-4-7", "Claude Opus 4.7", "anthropic", 5.0, 25.0, 0.50, 6.25, Some(10.0), Some(200_000), Some((10.0, 37.5, 1.00, 12.50)), 1_000_000, 128_000, Some("2026-04-16"), RVTC, SOURCE_OVERRIDE),
        make_price("claude-opus-4-8", "Claude Opus 4.8", "anthropic", 5.0, 25.0, 0.50, 6.25, Some(10.0), Some(200_000), Some((10.0, 37.5, 1.00, 12.50)), 1_000_000, 128_000, None, RVTC, SOURCE_OVERRIDE),
        make_price("claude-sonnet-4", "Claude Sonnet 4", "anthropic", 3.0, 15.0, 0.30, 3.75, Some(6.0), Some(200_000), Some((6.0, 22.5, 0.60, 7.50)), 1_000_000, 64_000, Some("2025-05-22"), RVTC, SOURCE_OVERRIDE),
        make_price("claude-sonnet-4-5", "Claude Sonnet 4.5", "anthropic", 3.0, 15.0, 0.30, 3.75, Some(6.0), Some(200_000), Some((6.0, 22.5, 0.60, 7.50)), 1_000_000, 64_000, Some("2025-09-29"), RVTC, SOURCE_OVERRIDE),
        make_price("claude-sonnet-4-6", "Claude Sonnet 4.6", "anthropic", 3.0, 15.0, 0.30, 3.75, Some(6.0), Some(200_000), Some((6.0, 22.5, 0.60, 7.50)), 1_000_000, 64_000, Some("2026-02-17"), RVTC, SOURCE_OVERRIDE),
        make_price("claude-sonnet-5", "Claude Sonnet 5", "anthropic", 2.0, 10.0, 0.20, 2.50, Some(4.0), Some(200_000), Some((4.0, 15.0, 0.40, 5.00)), 1_000_000, 64_000, None, RVTC, SOURCE_OVERRIDE),
        make_price("claude-haiku-4-5", "Claude Haiku 4.5", "anthropic", 1.0, 5.0, 0.10, 1.25, Some(2.0), None, None, 200_000, 64_000, Some("2025-10-15"), RVTC, SOURCE_OVERRIDE),
    ]
}

fn parse_released_at_ms(released_at: Option<&str>) -> TimestampMs {
    let Some(s) = released_at.map(str::trim).filter(|s| !s.is_empty()) else {
        return 0;
    };
    if let Ok(date) = chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d") {
        if let Some(dt) = date.and_hms_opt(0, 0, 0) {
            return dt.and_utc().timestamp_millis();
        }
    }
    0
}

pub fn write_price_row(
    conn: &Connection,
    p: &ModelPriceInfo,
    now_ms: TimestampMs,
) -> Result<(), StoreError> {
    let caps_json = serde_json::to_string(&p.capabilities)?;
    let supports_tools = i64::from(p.capabilities.iter().any(|c| c == "tools"));
    let supports_reasoning = i64::from(p.capabilities.iter().any(|c| c == "reasoning"));
    let supports_vision = i64::from(p.capabilities.iter().any(|c| c == "vision"));
    let supports_cache = i64::from(p.capabilities.iter().any(|c| c == "caching"));
    let released_str = p.released_at.as_deref().unwrap_or("");
    let released_ms = parse_released_at_ms(p.released_at.as_deref());

    conn.execute(
        "INSERT INTO model_prices(
           model_id, display_name, vendor,
           input_per_m, output_per_m, cache_read_per_m, cache_write_per_m, cache_write_1h_per_m,
           above_threshold_tokens, input_above_per_m, output_above_per_m,
           cache_read_above_per_m, cache_write_above_per_m,
           context_window, max_output_tokens,
           modalities_json, capabilities_json,
           supports_tools, supports_reasoning, supports_vision, supports_prompt_cache,
           released_at, released_at_ms, deprecation_date, source, updated_at_ms
         ) VALUES(
           ?1, ?2, ?3,
           ?4, ?5, ?6, ?7, ?8,
           ?9, ?10, ?11,
           ?12, ?13,
           ?14, ?15,
           '[]', ?16,
           ?17, ?18, ?19, ?20,
           ?21, ?22, ?23, ?24, ?25
         )
         ON CONFLICT(model_id) DO UPDATE SET
           display_name = excluded.display_name,
           vendor = excluded.vendor,
           input_per_m = excluded.input_per_m,
           output_per_m = excluded.output_per_m,
           cache_read_per_m = excluded.cache_read_per_m,
           cache_write_per_m = excluded.cache_write_per_m,
           cache_write_1h_per_m = excluded.cache_write_1h_per_m,
           above_threshold_tokens = excluded.above_threshold_tokens,
           input_above_per_m = excluded.input_above_per_m,
           output_above_per_m = excluded.output_above_per_m,
           cache_read_above_per_m = excluded.cache_read_above_per_m,
           cache_write_above_per_m = excluded.cache_write_above_per_m,
           context_window = excluded.context_window,
           max_output_tokens = excluded.max_output_tokens,
           capabilities_json = excluded.capabilities_json,
           supports_tools = excluded.supports_tools,
           supports_reasoning = excluded.supports_reasoning,
           supports_vision = excluded.supports_vision,
           supports_prompt_cache = excluded.supports_prompt_cache,
           released_at = excluded.released_at,
           released_at_ms = excluded.released_at_ms,
           deprecation_date = excluded.deprecation_date,
           source = excluded.source,
           updated_at_ms = excluded.updated_at_ms",
        params![
            p.model_id,
            p.display_name.as_deref().unwrap_or(""),
            p.provider.as_deref().unwrap_or(""),
            p.input_per_mtok,
            p.output_per_mtok,
            p.cache_read_per_mtok,
            p.cache_write_per_mtok,
            p.cache_write_1h_per_mtok.unwrap_or(0.0),
            p.long_ctx_threshold.unwrap_or(0),
            p.input_above_per_mtok.unwrap_or(0.0),
            p.output_above_per_mtok.unwrap_or(0.0),
            p.cache_read_above_per_mtok.unwrap_or(0.0),
            p.cache_write_above_per_mtok.unwrap_or(0.0),
            p.context_window.unwrap_or(0),
            p.max_output_tokens.unwrap_or(0),
            caps_json,
            supports_tools,
            supports_reasoning,
            supports_vision,
            supports_cache,
            released_str,
            released_ms,
            p.deprecation_date.as_deref().unwrap_or(""),
            p.source.as_deref().unwrap_or(SOURCE_BUNDLED),
            now_ms,
        ],
    )?;
    Ok(())
}

pub fn load_all_prices(conn: &Connection) -> Result<Vec<ModelPriceInfo>, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT model_id, display_name, vendor,
                input_per_m, output_per_m, cache_read_per_m, cache_write_per_m, cache_write_1h_per_m,
                above_threshold_tokens, input_above_per_m, output_above_per_m,
                cache_read_above_per_m, cache_write_above_per_m,
                context_window, max_output_tokens, capabilities_json,
                released_at, deprecation_date, source, updated_at_ms
         FROM model_prices
         ORDER BY model_id ASC",
    )?;
    let rows = stmt.query_map([], |row| {
        let model_id: String = row.get(0)?;
        let display_name: String = row.get(1)?;
        let vendor: String = row.get(2)?;
        let input_per_m: f64 = row.get(3)?;
        let output_per_m: f64 = row.get(4)?;
        let cache_read_per_m: f64 = row.get(5)?;
        let cache_write_per_m: f64 = row.get(6)?;
        let cache_write_1h_per_m: f64 = row.get(7)?;
        let above_threshold: i64 = row.get(8)?;
        let input_above: f64 = row.get(9)?;
        let output_above: f64 = row.get(10)?;
        let cache_read_above: f64 = row.get(11)?;
        let cache_write_above: f64 = row.get(12)?;
        let context_window: i64 = row.get(13)?;
        let max_output_tokens: i64 = row.get(14)?;
        let caps_json: String = row.get(15)?;
        let released_at: String = row.get(16)?;
        let deprecation_date: String = row.get(17)?;
        let source: String = row.get(18)?;
        let updated_at_ms: i64 = row.get(19)?;
        let capabilities: Vec<String> = serde_json::from_str(&caps_json).unwrap_or_default();
        let mut info = ModelPriceInfo {
            model_id,
            display_name: (!display_name.is_empty()).then_some(display_name),
            provider: (!vendor.is_empty()).then_some(vendor),
            input_per_mtok: input_per_m,
            output_per_mtok: output_per_m,
            cache_read_per_mtok: cache_read_per_m,
            cache_write_per_mtok: cache_write_per_m,
            cache_write_1h_per_mtok: (cache_write_1h_per_m > 0.0).then_some(cache_write_1h_per_m),
            long_ctx_threshold: (above_threshold > 0).then_some(above_threshold),
            input_above_per_mtok: (input_above > 0.0).then_some(input_above),
            output_above_per_mtok: (output_above > 0.0).then_some(output_above),
            cache_read_above_per_mtok: (cache_read_above > 0.0).then_some(cache_read_above),
            cache_write_above_per_mtok: (cache_write_above > 0.0).then_some(cache_write_above),
            context_window: (context_window > 0).then_some(context_window),
            max_output_tokens: (max_output_tokens > 0).then_some(max_output_tokens),
            released_at: (!released_at.is_empty()).then_some(released_at),
            deprecation_date: (!deprecation_date.is_empty()).then_some(deprecation_date),
            capabilities,
            source: (!source.is_empty()).then_some(source),
            updated_at_ms: (updated_at_ms > 0).then_some(updated_at_ms),
        };
        sanitize_model_price(&mut info);
        Ok(info)
    })?;
    let mut out = Vec::new();
    for item in rows {
        out.push(item?);
    }
    Ok(out)
}

/// 冷启动播种 43 条内置兜底价表与 9 条锁定 `override` 价表，绝不覆盖已有更权威的同步源。
pub fn seed_model_prices(conn: &Connection) -> Result<PriceCache, StoreError> {
    let now_ms = now_timestamp_ms();
    let existing_rows = load_all_prices(conn)?;
    let mut cache = PriceCache::new();
    cache.load_all(existing_rows);

    for p in bundled_public_prices() {
        let id = normalize_model_id(&p.model_id);
        if cache.exact(&id).is_none() {
            if let Some(mut merged) = prepare_merged_price(None, p, SOURCE_BUNDLED) {
                merged.updated_at_ms = Some(now_ms);
                write_price_row(conn, &merged, now_ms)?;
                cache.upsert_in_memory(merged, SOURCE_BUNDLED);
            }
        }
    }

    for p in override_public_prices() {
        let id = normalize_model_id(&p.model_id);
        let cur = cache.exact(&id);
        if let Some(mut merged) = prepare_merged_price(cur, p, SOURCE_OVERRIDE) {
            merged.updated_at_ms = Some(now_ms);
            write_price_row(conn, &merged, now_ms)?;
            cache.upsert_in_memory(merged, SOURCE_OVERRIDE);
        }
    }

    Ok(cache)
}

/// 比较两条价表记录的核心计费单价是否发生变化，仅在费率变化时触发会话物化重算。
pub fn rates_changed(a: Option<&ModelPriceInfo>, b: &ModelPriceInfo) -> bool {
    let Some(old) = a else {
        return true;
    };
    (old.input_per_mtok - b.input_per_mtok).abs() > 1e-12
        || (old.output_per_mtok - b.output_per_mtok).abs() > 1e-12
        || (old.cache_read_per_mtok - b.cache_read_per_mtok).abs() > 1e-12
        || (old.cache_write_per_mtok - b.cache_write_per_mtok).abs() > 1e-12
        || (old.cache_write_1h_per_mtok.unwrap_or(0.0) - b.cache_write_1h_per_mtok.unwrap_or(0.0))
            .abs()
            > 1e-12
        || old.long_ctx_threshold != b.long_ctx_threshold
        || (old.input_above_per_mtok.unwrap_or(0.0) - b.input_above_per_mtok.unwrap_or(0.0)).abs()
            > 1e-12
        || (old.output_above_per_mtok.unwrap_or(0.0) - b.output_above_per_mtok.unwrap_or(0.0)).abs()
            > 1e-12
        || (old.cache_read_above_per_mtok.unwrap_or(0.0)
            - b.cache_read_above_per_mtok.unwrap_or(0.0))
        .abs()
            > 1e-12
        || (old.cache_write_above_per_mtok.unwrap_or(0.0)
            - b.cache_write_above_per_mtok.unwrap_or(0.0))
        .abs()
            > 1e-12
}
