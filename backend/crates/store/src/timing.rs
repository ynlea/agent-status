//! 单次调用三元计时规范化、缓冲瞬发检测、IQR 稳健峰值吞吐、上下文轨迹与 OTel 计时补丁匹配。

use core_types::common::TimestampMs;
use core_types::usage::{
    timing_session_ids_compatible, SessionContextPoint, TpsMode, UsageEvent, UsageMetrics,
    UsageTimingPatch,
};
use foldhash::{HashMap, HashMapExt};

pub const MIN_STREAM_DURATION_MS: i64 = 500;
pub const MIN_STREAM_OUTPUT_TOKENS: i64 = 20;
pub const BUFFERED_TAIL_MAX_STREAM_MS: i64 = 1_500;
pub const BUFFERED_TAIL_MAX_RATIO: f64 = 0.06;
pub const BUFFERED_TAIL_MIN_OUTPUT: i64 = 500;
pub const ROBUST_PEAK_MIN_STREAM_MS: i64 = 3_000;
pub const ROBUST_PEAK_MIN_OUTPUT: i64 = 100;
pub const ROBUST_PEAK_MIN_FENCE_COUNT: usize = 5;
pub const ROBUST_PEAK_IQR_FACTOR: f64 = 1.5;
pub const MAX_REASONABLE_TIMING_MS: i64 = 3_600_000;
pub const CACHE_ANOMALY_MAX_GAP_MS: i64 = 180_000;
pub const CACHE_ANOMALY_MIN_PREV_HIT: i64 = 4_000;
pub const CACHE_ANOMALY_MIN_PREV_RATE: f64 = 0.50;
pub const CACHE_ANOMALY_MIN_NEW_INPUT: i64 = 16_000;
pub const CACHE_ANOMALY_MAX_KEEP_RATIO: f64 = 0.60;
pub const MAX_SESSION_CONTEXT_POINTS: usize = 240;
pub const TIMING_PATCH_MATCH_WINDOW_MS: i64 = 15_000;
pub const MAX_EXACT_TIMING_SCAN_ROWS: i64 = 2_000;
pub const BOUNDED_TIMING_SAMPLE_LIMIT: usize = 400;

#[derive(Debug, Clone, Copy, Default)]
pub struct SingleCallSpeed {
    pub effective_output: i64,
    pub duration_ms: i64,
    pub ttft_ms: i64,
    pub streaming_ms: i64,
    pub tps_duration_ms: i64,
    pub tps: Option<f64>,
    pub whole_tps: Option<f64>,
    pub tps_mode: Option<TpsMode>,
    pub buffered_tail: bool,
}

pub fn round1(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

pub fn clamp_timing_ms(ms: i64) -> i64 {
    if ms <= 0 || ms > MAX_REASONABLE_TIMING_MS {
        0
    } else {
        ms
    }
}

/// 规整单次调用的三元计时，确保 `ttft_ms <= duration_ms` 且 `ttft_ms + streaming_ms <= duration_ms`。
pub fn normalize_timing_triple(
    duration_ms: i64,
    ttft_ms: i64,
    streaming_ms: i64,
) -> (i64, i64, i64) {
    let mut dur = clamp_timing_ms(duration_ms);
    let ttft = clamp_timing_ms(ttft_ms);
    let mut stream = clamp_timing_ms(streaming_ms);

    if dur == 0 && ttft > 0 && stream > 0 {
        dur = clamp_timing_ms(ttft.saturating_add(stream));
    }
    if stream == 0 && dur > 0 && ttft > 0 && dur > ttft {
        stream = dur - ttft;
    }
    if ttft > 0 && dur > 0 && ttft > dur {
        dur = ttft;
        stream = 0;
    }
    if stream > 0 && dur > 0 && stream > dur {
        if ttft > 0 {
            let sum = clamp_timing_ms(ttft.saturating_add(stream));
            if sum > 0 {
                dur = sum;
            } else {
                stream = dur - ttft;
            }
        } else {
            dur = stream;
        }
    }
    if ttft > 0 && stream > 0 && dur > 0 && ttft.saturating_add(stream) > dur {
        stream = dur - ttft;
    }
    (dur, ttft, stream)
}

/// 将新到的计时字段或 OTel 补丁合并进已有三元组，保持严格内部自洽。
pub fn merge_timing_triple(
    old_dur: i64,
    old_ttft: i64,
    old_stream: i64,
    new_dur: i64,
    new_ttft: i64,
    new_stream: i64,
) -> (i64, i64, i64, bool) {
    let (mut dur, mut ttft, mut stream) = normalize_timing_triple(old_dur, old_ttft, old_stream);
    let (ndur, nttft, nstream) = normalize_timing_triple(new_dur, new_ttft, new_stream);

    if dur == 0 && ndur > 0 {
        dur = ndur;
    }
    if ttft == 0 && nttft > 0 {
        ttft = nttft;
    }
    if stream == 0 && nstream > 0 {
        stream = nstream;
    }
    if ttft > 0 && dur > 0 && ttft > dur {
        if ndur >= ttft {
            dur = ndur;
        } else {
            dur = ttft;
        }
    }
    if ttft > 0 && stream > 0 && dur > 0 && ttft.saturating_add(stream) > dur {
        if ndur >= ttft.saturating_add(stream) {
            dur = ndur;
        } else {
            stream = dur - ttft;
        }
    }
    let (fdur, fttft, fstream) = normalize_timing_triple(dur, ttft, stream);
    let changed = fdur != old_dur || fttft != old_ttft || fstream != old_stream;
    (fdur, fttft, fstream, changed)
}

/// 识别非流式或代理缓冲瞬发毛刺，避免 2000+ tok/s 假峰值与 TTFT 偏高污染。
pub fn is_buffered_tail_flush(eff_out: i64, streaming_ms: i64, duration_ms: i64) -> bool {
    duration_ms > 0
        && streaming_ms > 0
        && streaming_ms < BUFFERED_TAIL_MAX_STREAM_MS
        && (streaming_ms as f64 / duration_ms as f64) < BUFFERED_TAIL_MAX_RATIO
        && eff_out >= BUFFERED_TAIL_MIN_OUTPUT
}

pub fn resolve_call_speed(
    out_tokens: i64,
    reasoning_tokens: i64,
    duration_ms: i64,
    ttft_ms: i64,
    streaming_ms: i64,
) -> SingleCallSpeed {
    let eff_out = out_tokens.max(0).saturating_add(reasoning_tokens.max(0));
    let (dur, ttft, stream) = normalize_timing_triple(duration_ms, ttft_ms, streaming_ms);
    let buffered = is_buffered_tail_flush(eff_out, stream, dur);
    let is_streamed =
        stream >= MIN_STREAM_DURATION_MS && eff_out >= MIN_STREAM_OUTPUT_TOKENS && !buffered;
    let tps_dur = if is_streamed { stream } else { dur };

    let whole_tps = if eff_out > 0 && dur > 0 {
        Some(round1(eff_out as f64 * 1000.0 / dur as f64))
    } else {
        None
    };
    let (tps, tps_mode) = if eff_out > 0 && tps_dur > 0 {
        let rate = round1(eff_out as f64 * 1000.0 / tps_dur as f64);
        let mode = if is_streamed {
            TpsMode::Stream
        } else {
            TpsMode::Whole
        };
        (Some(rate), Some(mode))
    } else {
        (None, None)
    };

    SingleCallSpeed {
        effective_output: eff_out,
        duration_ms: dur,
        ttft_ms: ttft,
        streaming_ms: stream,
        tps_duration_ms: tps_dur,
        tps,
        whole_tps,
        tps_mode,
        buffered_tail: buffered,
    }
}

#[derive(Debug, Clone, Copy)]
struct PeakCandidate {
    eff_out: i64,
    streaming_ms: i64,
    tps: f64,
    whole_tps: f64,
    is_stream: bool,
}

#[derive(Debug, Clone, Default)]
pub struct TimingAggregator {
    genuine_ttft: Vec<i64>,
    buffered_ttft: Vec<i64>,
    stream_out: i64,
    stream_ms: i64,
    stream_count: i64,
    whole_out: i64,
    whole_ms: i64,
    whole_count: i64,
    total_duration_ms: i64,
    peaks: Vec<PeakCandidate>,
}

impl TimingAggregator {
    pub fn add(
        &mut self,
        out_tokens: i64,
        reasoning_tokens: i64,
        duration_ms: i64,
        ttft_ms: i64,
        streaming_ms: i64,
    ) {
        let sp = resolve_call_speed(
            out_tokens,
            reasoning_tokens,
            duration_ms,
            ttft_ms,
            streaming_ms,
        );
        self.total_duration_ms = self.total_duration_ms.saturating_add(sp.duration_ms);
        if sp.ttft_ms > 0 {
            if sp.buffered_tail {
                self.buffered_ttft.push(sp.ttft_ms);
            } else {
                self.genuine_ttft.push(sp.ttft_ms);
            }
        }
        if let (Some(tps), Some(mode)) = (sp.tps, sp.tps_mode) {
            if sp.tps_duration_ms > 0 && sp.effective_output > 0 {
                match mode {
                    TpsMode::Stream => {
                        self.stream_out = self.stream_out.saturating_add(sp.effective_output);
                        self.stream_ms = self.stream_ms.saturating_add(sp.tps_duration_ms);
                        self.stream_count = self.stream_count.saturating_add(1);
                    }
                    TpsMode::Whole => {
                        self.whole_out = self.whole_out.saturating_add(sp.effective_output);
                        self.whole_ms = self.whole_ms.saturating_add(sp.tps_duration_ms);
                        self.whole_count = self.whole_count.saturating_add(1);
                    }
                }
                self.peaks.push(PeakCandidate {
                    eff_out: sp.effective_output,
                    streaming_ms: sp.streaming_ms,
                    tps,
                    whole_tps: sp.whole_tps.unwrap_or(0.0),
                    is_stream: mode == TpsMode::Stream,
                });
            }
        }
    }

    pub fn add_event(&mut self, e: &UsageEvent) {
        self.add(
            e.output_tokens,
            e.reasoning_tokens,
            e.duration_ms,
            e.ttft_ms,
            e.streaming_ms,
        );
    }

    pub fn apply_to(&self, m: &mut UsageMetrics) {
        m.total_duration_ms = self.total_duration_ms;

        let ttft_pool = if self.genuine_ttft.is_empty() {
            &self.buffered_ttft
        } else {
            &self.genuine_ttft
        };
        if !ttft_pool.is_empty() {
            let mut sorted = ttft_pool.clone();
            sorted.sort_unstable();
            let sum: i128 = sorted.iter().map(|&v| i128::from(v)).sum();
            let avg = (sum as f64 / sorted.len() as f64).round() as i64;
            m.avg_ttft_ms = Some(avg);
            m.p50_ttft_ms = Some(percentile_i64(&sorted, 0.50));
            m.p90_ttft_ms = Some(percentile_i64(&sorted, 0.90));
            m.ttft_count = sorted.len() as i64;
        }

        if self.stream_ms > 0 && self.stream_out > 0 {
            m.avg_tps = Some(round1(
                self.stream_out as f64 * 1000.0 / self.stream_ms as f64,
            ));
            m.tps_mode = Some(TpsMode::Stream);
            m.tps_count = self.stream_count;
        } else if self.whole_ms > 0 && self.whole_out > 0 {
            m.avg_tps = Some(round1(
                self.whole_out as f64 * 1000.0 / self.whole_ms as f64,
            ));
            m.tps_mode = Some(TpsMode::Whole);
            m.tps_count = self.whole_count;
        }

        if let Some(pk) = robust_peak_tps(&self.peaks) {
            m.peak_tps = Some(round1(pk));
        }
    }

    /// 仅用有界近期样本补齐分位数与稳健峰值，保留按小时物化表已算好的全量精确均值。
    pub fn apply_quantiles_and_peak_only(&self, m: &mut UsageMetrics) {
        let ttft_pool = if self.genuine_ttft.is_empty() {
            &self.buffered_ttft
        } else {
            &self.genuine_ttft
        };
        if !ttft_pool.is_empty() {
            let mut sorted = ttft_pool.clone();
            sorted.sort_unstable();
            m.p50_ttft_ms = Some(percentile_i64(&sorted, 0.50));
            m.p90_ttft_ms = Some(percentile_i64(&sorted, 0.90));
        }
        if let Some(pk) = robust_peak_tps(&self.peaks) {
            m.peak_tps = Some(round1(pk));
        }
    }
}

pub fn percentile_i64(sorted: &[i64], p: f64) -> i64 {
    let Some(&first) = sorted.first() else {
        return 0;
    };
    if sorted.len() == 1 {
        return first;
    }
    let pos = (sorted.len() - 1) as f64 * p;
    let lo = pos.floor() as usize;
    let hi = pos.ceil() as usize;
    let lo_val = sorted.get(lo).copied().unwrap_or(first);
    if lo == hi {
        return lo_val;
    }
    let hi_val = sorted.get(hi).copied().unwrap_or(lo_val);
    let interp = lo_val as f64 + (hi_val - lo_val) as f64 * (pos - lo as f64);
    interp.round() as i64
}

pub fn quantile_f64(sorted: &[f64], p: f64) -> f64 {
    let Some(&first) = sorted.first() else {
        return 0.0;
    };
    if sorted.len() == 1 {
        return first;
    }
    let pos = (sorted.len() - 1) as f64 * p;
    let lo = pos.floor() as usize;
    let hi = pos.ceil() as usize;
    let lo_val = sorted.get(lo).copied().unwrap_or(first);
    if lo == hi {
        return lo_val;
    }
    let hi_val = sorted.get(hi).copied().unwrap_or(lo_val);
    lo_val + (hi_val - lo_val) * (pos - lo as f64)
}

fn max_candidate_tps(list: &[PeakCandidate]) -> Option<f64> {
    let mut best = 0.0_f64;
    for item in list {
        if item.tps.is_finite() && item.tps > best {
            best = item.tps;
        }
    }
    if best > 0.0 {
        Some(best)
    } else {
        None
    }
}

/// 优先筛选持续流式样本，再通过 IQR 四分位距围栏压制单次偶发尖刺。
fn robust_peak_tps(candidates: &[PeakCandidate]) -> Option<f64> {
    if candidates.is_empty() {
        return None;
    }
    let sustained: Vec<PeakCandidate> = candidates
        .iter()
        .copied()
        .filter(|c| {
            c.is_stream
                && c.streaming_ms >= ROBUST_PEAK_MIN_STREAM_MS
                && c.eff_out >= ROBUST_PEAK_MIN_OUTPUT
        })
        .collect();
    let pool = if sustained.is_empty() {
        candidates
    } else {
        &sustained
    };
    if pool.len() < ROBUST_PEAK_MIN_FENCE_COUNT {
        return max_candidate_tps(pool);
    }

    let mut sorted: Vec<f64> = pool.iter().map(|c| c.tps).collect();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let q1 = quantile_f64(&sorted, 0.25);
    let q3 = quantile_f64(&sorted, 0.75);
    let fence = (q3 + ROBUST_PEAK_IQR_FACTOR * (q3 - q1)).max(q3 * 1.25);

    let accepted: Vec<PeakCandidate> = pool
        .iter()
        .copied()
        .filter(|c| c.tps <= fence || (c.whole_tps > 0.0 && c.whole_tps >= c.tps * 0.5))
        .collect();
    if !accepted.is_empty() {
        return max_candidate_tps(&accepted);
    }
    sorted.last().copied().filter(|&v| v > 0.0)
}

#[derive(Debug, Clone, Copy, Default)]
pub struct HourlyTimingSums {
    pub genuine_ttft_sum_ms: i64,
    pub genuine_ttft_count: i64,
    pub buffered_ttft_sum_ms: i64,
    pub buffered_ttft_count: i64,
    pub stream_out_tokens: i64,
    pub stream_ms_sum: i64,
    pub stream_count: i64,
    pub whole_out_tokens: i64,
    pub whole_ms_sum: i64,
    pub whole_count: i64,
    pub total_duration_ms: i64,
}

impl HourlyTimingSums {
    pub fn add(&mut self, o: Self) {
        self.genuine_ttft_sum_ms = self
            .genuine_ttft_sum_ms
            .saturating_add(o.genuine_ttft_sum_ms);
        self.genuine_ttft_count = self.genuine_ttft_count.saturating_add(o.genuine_ttft_count);
        self.buffered_ttft_sum_ms = self
            .buffered_ttft_sum_ms
            .saturating_add(o.buffered_ttft_sum_ms);
        self.buffered_ttft_count = self
            .buffered_ttft_count
            .saturating_add(o.buffered_ttft_count);
        self.stream_out_tokens = self.stream_out_tokens.saturating_add(o.stream_out_tokens);
        self.stream_ms_sum = self.stream_ms_sum.saturating_add(o.stream_ms_sum);
        self.stream_count = self.stream_count.saturating_add(o.stream_count);
        self.whole_out_tokens = self.whole_out_tokens.saturating_add(o.whole_out_tokens);
        self.whole_ms_sum = self.whole_ms_sum.saturating_add(o.whole_ms_sum);
        self.whole_count = self.whole_count.saturating_add(o.whole_count);
        self.total_duration_ms = self.total_duration_ms.saturating_add(o.total_duration_ms);
    }

    pub fn add_call(
        &mut self,
        out_tokens: i64,
        reasoning_tokens: i64,
        duration_ms: i64,
        ttft_ms: i64,
        streaming_ms: i64,
    ) {
        let sp = resolve_call_speed(
            out_tokens,
            reasoning_tokens,
            duration_ms,
            ttft_ms,
            streaming_ms,
        );
        self.total_duration_ms = self.total_duration_ms.saturating_add(sp.duration_ms);
        if sp.ttft_ms > 0 {
            if sp.buffered_tail {
                self.buffered_ttft_sum_ms = self.buffered_ttft_sum_ms.saturating_add(sp.ttft_ms);
                self.buffered_ttft_count = self.buffered_ttft_count.saturating_add(1);
            } else {
                self.genuine_ttft_sum_ms = self.genuine_ttft_sum_ms.saturating_add(sp.ttft_ms);
                self.genuine_ttft_count = self.genuine_ttft_count.saturating_add(1);
            }
        }
        if let Some(mode) = sp.tps_mode {
            if sp.tps_duration_ms > 0 && sp.effective_output > 0 {
                match mode {
                    TpsMode::Stream => {
                        self.stream_out_tokens =
                            self.stream_out_tokens.saturating_add(sp.effective_output);
                        self.stream_ms_sum = self.stream_ms_sum.saturating_add(sp.tps_duration_ms);
                        self.stream_count = self.stream_count.saturating_add(1);
                    }
                    TpsMode::Whole => {
                        self.whole_out_tokens =
                            self.whole_out_tokens.saturating_add(sp.effective_output);
                        self.whole_ms_sum = self.whole_ms_sum.saturating_add(sp.tps_duration_ms);
                        self.whole_count = self.whole_count.saturating_add(1);
                    }
                }
            }
        }
    }

    pub fn total_timed_samples(&self) -> i64 {
        let ttft = self
            .genuine_ttft_count
            .saturating_add(self.buffered_ttft_count);
        let tps = self.stream_count.saturating_add(self.whole_count);
        ttft.max(tps)
    }

    pub fn apply_averages_to(&self, m: &mut UsageMetrics) {
        if self.total_duration_ms > 0 && m.total_duration_ms == 0 {
            m.total_duration_ms = self.total_duration_ms;
        }
        if m.avg_ttft_ms.is_none() {
            if self.genuine_ttft_count > 0 {
                m.avg_ttft_ms = Some(
                    (self.genuine_ttft_sum_ms as f64 / self.genuine_ttft_count as f64).round()
                        as i64,
                );
                m.ttft_count = self.genuine_ttft_count;
            } else if self.buffered_ttft_count > 0 {
                m.avg_ttft_ms = Some(
                    (self.buffered_ttft_sum_ms as f64 / self.buffered_ttft_count as f64).round()
                        as i64,
                );
                m.ttft_count = self.buffered_ttft_count;
            }
        }
        if m.avg_tps.is_none() {
            if self.stream_ms_sum > 0 && self.stream_out_tokens > 0 {
                m.avg_tps = Some(round1(
                    self.stream_out_tokens as f64 * 1000.0 / self.stream_ms_sum as f64,
                ));
                m.tps_mode = Some(TpsMode::Stream);
                m.tps_count = self.stream_count;
            } else if self.whole_ms_sum > 0 && self.whole_out_tokens > 0 {
                m.avg_tps = Some(round1(
                    self.whole_out_tokens as f64 * 1000.0 / self.whole_ms_sum as f64,
                ));
                m.tps_mode = Some(TpsMode::Whole);
                m.tps_count = self.whole_count;
            }
        }
    }
}

fn format_compact_token_count(n: i64) -> String {
    if n >= 1_000_000 {
        format!("{:.1}M", n as f64 / 1_000_000.0)
    } else if n >= 1_000 {
        format!("{:.1}K", n as f64 / 1_000.0)
    } else {
        n.to_string()
    }
}

/// 构建会话逐次上下文轨迹，标记短时间缓存掉崖点，并将超长会话安全下采样至 `<=240` 点（保留首尾及全部异常点）。
pub fn build_session_context_trace(events: &[UsageEvent]) -> (Vec<SessionContextPoint>, usize) {
    if events.is_empty() {
        return (Vec::new(), 0);
    }

    #[derive(Clone, Copy)]
    struct PrevState {
        at_ms: TimestampMs,
        cache_read: i64,
        rate: f64,
    }

    let mut last_by_key: HashMap<String, PrevState> = HashMap::new();
    let mut points = Vec::with_capacity(events.len());
    let mut anomalies = 0_usize;

    for e in events {
        let ctx_tok = e
            .input_tokens
            .saturating_add(e.cache_read_tokens)
            .saturating_add(e.cache_write_tokens);
        let (rate, rate_opt) = if ctx_tok > 0 {
            let r = e.cache_read_tokens as f64 / ctx_tok as f64;
            (r, Some(r))
        } else {
            (0.0, None)
        };
        let tier = crate::pricing::prompt_context_tier(
            e.input_tokens,
            e.cache_read_tokens,
            e.cache_write_tokens,
        );
        let sp = resolve_call_speed(
            e.output_tokens,
            e.reasoning_tokens,
            e.duration_ms,
            e.ttft_ms,
            e.streaming_ms,
        );
        let model = e.model.as_deref().unwrap_or("unknown").to_owned();
        let mut pt = SessionContextPoint {
            at_ms: e.occurred_at_ms,
            model: model.clone(),
            context_tokens: ctx_tok,
            input_tokens: e.input_tokens,
            cache_read_tokens: e.cache_read_tokens,
            cache_hit_rate: rate_opt,
            prompt_tier: tier,
            cache_anomaly: false,
            anomaly_reason: None,
            prev_cache_rate: None,
            ttft_ms: sp.ttft_ms,
            tps: sp.tps,
            tps_mode: sp.tps_mode,
        };

        let sid = e.session_id.as_deref().unwrap_or("");
        let track_key = format!("{sid}\x00{}", model.trim().to_ascii_lowercase());
        if ctx_tok > 0 {
            if let Some(&prev) = last_by_key.get(&track_key) {
                let gap = e.occurred_at_ms.saturating_sub(prev.at_ms);
                if (0..=CACHE_ANOMALY_MAX_GAP_MS).contains(&gap)
                    && prev.cache_read >= CACHE_ANOMALY_MIN_PREV_HIT
                    && prev.rate >= CACHE_ANOMALY_MIN_PREV_RATE
                    && e.input_tokens >= CACHE_ANOMALY_MIN_NEW_INPUT
                    && rate < prev.rate * CACHE_ANOMALY_MAX_KEEP_RATIO
                {
                    anomalies = anomalies.saturating_add(1);
                    pt.cache_anomaly = true;
                    pt.prev_cache_rate = Some(prev.rate);
                    pt.anomaly_reason = Some(format!(
                        "{:.0}% → {:.0}%（新增未命中 {}）",
                        prev.rate * 100.0,
                        rate * 100.0,
                        format_compact_token_count(e.input_tokens)
                    ));
                }
            }
            last_by_key.insert(
                track_key,
                PrevState {
                    at_ms: e.occurred_at_ms,
                    cache_read: e.cache_read_tokens,
                    rate,
                },
            );
        }
        points.push(pt);
    }

    if points.len() <= MAX_SESSION_CONTEXT_POINTS {
        return (points, anomalies);
    }

    let n = points.len();
    let mut keep = vec![false; n];
    if let Some(first) = keep.first_mut() {
        *first = true;
    }
    if let Some(last) = keep.last_mut() {
        *last = true;
    }
    for (i, pt) in points.iter().enumerate() {
        if pt.cache_anomaly {
            if let Some(slot) = keep.get_mut(i) {
                *slot = true;
            }
        }
    }
    // 先保留首尾与全部异常点；若剩余预算充足则按均匀步长补点，保证总点数不超过 240（除非异常点本身超出）。
    let fixed_count = keep.iter().filter(|&&b| b).count();
    let target = MAX_SESSION_CONTEXT_POINTS;
    if fixed_count < target {
        let step = (n - 1) as f64 / (target - 1) as f64;
        let mut current = fixed_count;
        for k in 0..target {
            if current >= target {
                break;
            }
            let idx = (k as f64 * step).round() as usize;
            if let Some(slot) = keep.get_mut(idx) {
                if !*slot {
                    *slot = true;
                    current += 1;
                }
            }
        }
    }
    let out: Vec<SessionContextPoint> = points
        .into_iter()
        .enumerate()
        .filter_map(|(i, pt)| keep.get(i).copied().filter(|&b| b).map(|_| pt))
        .collect();
    (out, anomalies)
}

pub fn is_unknown_usage_model(m: &str) -> bool {
    let t = m.trim();
    t.is_empty() || t.eq_ignore_ascii_case("unknown")
}

pub fn sanitize_response_model(raw: Option<&str>) -> String {
    let Some(s) = raw.map(str::trim) else {
        return String::new();
    };
    if s.is_empty() || is_unknown_usage_model(s) || s.eq_ignore_ascii_case("<synthetic>") {
        return String::new();
    }
    s.chars().take(160).collect()
}

pub fn sanitize_timing_patch(raw: &UsageTimingPatch) -> Option<UsageTimingPatch> {
    let agent = raw.agent.trim().to_ascii_lowercase();
    if agent.is_empty() || raw.occurred_at_ms <= 0 {
        return None;
    }
    let (dur, ttft, stream) =
        normalize_timing_triple(raw.duration_ms, raw.ttft_ms, raw.streaming_ms);
    let resp_model = sanitize_response_model(raw.response_model.as_deref());
    if dur == 0 && ttft == 0 && stream == 0 && resp_model.is_empty() {
        return None;
    }
    Some(UsageTimingPatch {
        agent,
        model: raw
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        response_model: (!resp_model.is_empty()).then_some(resp_model),
        session_id: raw
            .session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        occurred_at_ms: raw.occurred_at_ms,
        input_tokens: raw.input_tokens.max(0),
        output_tokens: raw.output_tokens.max(0),
        duration_ms: dur,
        ttft_ms: ttft,
        streaming_ms: stream,
    })
}

fn timing_models_compatible(a: &str, b: &str) -> bool {
    let mut la = a.trim().to_ascii_lowercase();
    let mut lb = b.trim().to_ascii_lowercase();
    if la.is_empty() || lb.is_empty() || is_unknown_usage_model(&la) || is_unknown_usage_model(&lb)
    {
        return true;
    }
    if la == lb {
        return true;
    }
    if let Some((_, tail)) = la.rsplit_once('/') {
        la = tail.to_owned();
    }
    if let Some((_, tail)) = lb.rsplit_once('/') {
        lb = tail.to_owned();
    }
    if la == lb || la.starts_with(&lb) || lb.starts_with(&la) {
        return true;
    }
    let na = crate::pricing::normalize_model_id(&la);
    let nb = crate::pricing::normalize_model_id(&lb);
    !na.is_empty() && !nb.is_empty() && (na == nb || na.starts_with(&nb) || nb.starts_with(&na))
}

/// 为 OTel 计时补丁候选事件打分，返回 `None` 表示拒绝匹配（避免并发调用串绑）。
#[expect(
    clippy::too_many_arguments,
    reason = "OTel 计时补丁匹配评分需同时核对候选事件的全部原始列字段"
)]
pub fn score_timing_patch_candidate(
    patch: &UsageTimingPatch,
    ev_model: &str,
    ev_response_model: &str,
    ev_session_id: &str,
    ev_occurred_at_ms: TimestampMs,
    ev_out: i64,
    ev_reason: i64,
    ev_dur: i64,
    ev_ttft: i64,
    ev_stream: i64,
) -> Option<(i32, i64)> {
    let patch_resp = patch.response_model.as_deref().unwrap_or("");
    let can_fill = (ev_dur == 0 && patch.duration_ms > 0)
        || (ev_ttft == 0 && patch.ttft_ms > 0)
        || (ev_stream == 0 && patch.streaming_ms > 0)
        || (ev_response_model.is_empty() && !patch_resp.is_empty());
    if !can_fill {
        return None;
    }
    let diff = ev_occurred_at_ms.abs_diff(patch.occurred_at_ms) as i64;
    if diff > TIMING_PATCH_MATCH_WINDOW_MS {
        return None;
    }
    let patch_sid = patch.session_id.as_deref().unwrap_or("");
    if !timing_session_ids_compatible(patch_sid, ev_session_id) {
        return None;
    }
    let patch_model = patch.model.as_deref().unwrap_or("");
    let model_match = timing_models_compatible(patch_model, ev_model)
        || (!patch_resp.is_empty() && timing_models_compatible(patch_resp, ev_model))
        || (!ev_response_model.is_empty() && timing_models_compatible(patch_model, ev_response_model));
    if !model_match {
        return None;
    }

    let mut score = 100_i32;
    if !patch_sid.is_empty()
        && !ev_session_id.is_empty()
        && patch_sid.eq_ignore_ascii_case(ev_session_id)
    {
        score += 500;
    } else if !patch_sid.is_empty()
        && !ev_session_id.is_empty()
        && timing_session_ids_compatible(patch_sid, ev_session_id)
    {
        score += 300;
    }
    if (!patch_model.is_empty()
        && !is_unknown_usage_model(patch_model)
        && patch_model.eq_ignore_ascii_case(ev_model))
        || (!patch_resp.is_empty() && patch_resp.eq_ignore_ascii_case(ev_model))
    {
        score += 300;
    }
    let eff_out = ev_out.saturating_add(ev_reason);
    if patch.output_tokens > 0 && eff_out > 0 {
        if patch.output_tokens == ev_out || patch.output_tokens == eff_out {
            score += 1000;
        } else {
            let tol = (eff_out / 10).max(10);
            let d1 = (patch.output_tokens - ev_out).abs();
            let d2 = (patch.output_tokens - eff_out).abs();
            if d1 <= tol || d2 <= tol {
                score += 200;
            } else {
                return None;
            }
        }
    }
    Some((score, diff))
}
