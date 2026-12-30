//! 用量聚合、五维计费、阶梯/1h缓存定价、计时统计与 OTel 补丁、小时物化一致性、全 15 种分组、7 种下钻洞察、会话上下文轨迹、FTS5 Trigram 与游标分页测试。

use core_types::session::{SessionHistoryQuery, SessionHistorySort};
use core_types::usage::{
    ContextBreakdownSource, CostSource, ModelPriceInfo, SessionContextBreakdown, SessionUsageQuery,
    TpsMode, UsageEvent, UsageEventsQuery, UsageGroupBy, UsageHeatmapQuery, UsageInsightKind,
    UsageInsightQuery, UsagePeriod, UsageQuery, UsageRankingDim, UsageRankingsQuery,
    UsageReportRequest, UsageRhythmQuery, UsageTimingPatch, UsageTrendsQuery,
};
use store::devices::pick_best_session_title;
use store::pricing::{
    estimate_bucket_cache_saved_usd, estimate_bucket_cost_usd, normalize_model_id,
    prompt_context_tier,
};
use store::timing::{
    is_buffered_tail_flush, merge_timing_triple, normalize_timing_triple, TimingAggregator,
};
use store::usage::plan_hourly_window;
use store::{SessionStore, SqliteStore, StoreError, UsageStore};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const HOUR_MS: i64 = 3_600_000;
const DAY_MS: i64 = 86_400_000;

fn base_event(key: &str, occurred_at_ms: i64) -> UsageEvent {
    UsageEvent {
        dedupe_key: key.to_owned(),
        machine_id: None,
        agent: String::from("claude"),
        account_key: None,
        model: Some(String::from("claude-sonnet-4-6")),
        response_model: None,
        thinking_level: None,
        session_id: Some(String::from("sess-main")),
        parent_session_id: None,
        session_title: Some(String::from("核心存储性能优化方案")),
        cwd: Some(String::from("/work/qingya")),
        occurred_at_ms,
        input_tokens: 1_000,
        output_tokens: 400,
        reasoning_tokens: 200,
        cache_write_tokens: 500,
        cache_write_1h_tokens: 0,
        cache_read_tokens: 2_000,
        reported_cost_usd: None,
        duration_ms: 2_500,
        ttft_ms: 500,
        streaming_ms: 2_000,
        is_turn_start: true,
    }
}

#[test]
fn pricing_seed_override_protection_tiers_and_5part_token_math() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    let seeded = store.list_model_prices()?;
    assert!(seeded.len() >= 40, "内置价表应包含 40+ 常见模型");
    assert_eq!(normalize_model_id("claude-sonnet-4-6-20260201"), "claude-sonnet-4-6");
    assert_eq!(normalize_model_id("anthropic/claude-opus-4.6"), "claude-opus-4-6");

    // 1. 阶梯上下文分档：<=128k => 0, (128k, 200k] => 1, >200k => 2
    assert_eq!(prompt_context_tier(100_000, 20_000, 8_000), 0);
    assert_eq!(prompt_context_tier(100_000, 30_000, 0), 1);
    assert_eq!(prompt_context_tier(100_000, 100_001, 0), 2);

    // 2. 五维口径验证：real_usage 不含 reasoning_tokens，但 output 计费包含 (output + reasoning)
    let custom_price = ModelPriceInfo {
        model_id: String::from("test-tiered-model"),
        display_name: Some(String::from("Test Tiered")),
        provider: Some(String::from("test")),
        input_per_mtok: 2.0,
        output_per_mtok: 10.0,
        cache_read_per_mtok: 0.2,
        cache_write_per_mtok: 2.5,
        cache_write_1h_per_mtok: Some(4.0),
        long_ctx_threshold: Some(200_000),
        input_above_per_mtok: Some(4.0),
        output_above_per_mtok: Some(20.0),
        cache_read_above_per_mtok: Some(0.4),
        cache_write_above_per_mtok: Some(5.0),
        context_window: Some(1_000_000),
        max_output_tokens: Some(64_000),
        released_at: None,
        deprecation_date: None,
        capabilities: vec![String::from("reasoning")],
        source: Some(String::from("override")),
        updated_at_ms: None,
    };
    let lookup = |m: &str| {
        if m == "test-tiered-model" {
            Some(custom_price.clone())
        } else {
            None
        }
    };

    // 标准档 (tier=0): in=1M($2) + (out 0.5M + reas 0.5M)*$10($10) + cw5m 0.5M*$2.5($1.25) + cw1h 0.5M*$4($2) + cr 1M*$0.2($0.2) = $15.45
    let m_std = core_types::usage::UsageMetrics {
        input_tokens: 1_000_000,
        output_tokens: 500_000,
        reasoning_tokens: 500_000,
        cache_write_tokens: 1_000_000,
        cache_read_tokens: 1_000_000,
        real_usage: 3_500_000,
        ..Default::default()
    };
    let cost_std =
        estimate_bucket_cost_usd(&lookup, "test-tiered-model", 0, 500_000, false, 0.0, &m_std)
            .ok_or("standard tier should be priced")?;
    assert!((cost_std - 15.45).abs() < 1e-6, "got {cost_std}");

    // 长上下文档 (tier=2, >200k): 所有单价翻倍，1h 写入按比例从 4.0 -> 8.0 => 总计 $30.90
    let cost_long =
        estimate_bucket_cost_usd(&lookup, "test-tiered-model", 2, 500_000, false, 0.0, &m_std)
            .ok_or("long tier should be priced")?;
    assert!((cost_long - 30.90).abs() < 1e-6, "got {cost_long}");

    // 缓存节省: (in_rate - cr_rate) * cr = (2.0 - 0.2) * 1M = $1.80
    let saved = estimate_bucket_cache_saved_usd(&lookup, "test-tiered-model", 0, 1_000_000)
        .ok_or("cache savings should be priced")?;
    assert!((saved - 1.80).abs() < 1e-6);

    // 3. upsert_model_price 写入 override；负数或 NaN 单价必须拒绝；外部同步不得用零价覆盖付费模型或覆盖 override
    store.upsert_model_price(&custom_price, "override")?;
    let mut bad_neg = custom_price.clone();
    bad_neg.model_id = String::from("bad-neg-model");
    bad_neg.input_per_mtok = -1.0;
    assert!(matches!(
        store.upsert_model_price(&bad_neg, "override"),
        Err(StoreError::InvalidInput(_))
    ));
    let mut bad_nan = custom_price.clone();
    bad_nan.model_id = String::from("bad-nan-model");
    bad_nan.output_per_mtok = f64::NAN;
    assert!(matches!(
        store.upsert_model_price(&bad_nan, "override"),
        Err(StoreError::InvalidInput(_))
    ));

    // 同步外部价表尝试改低 override 模型价格 -> 必须保留 override 价格，仅合并缺失元信息
    let mut remote_override_attempt = custom_price.clone();
    remote_override_attempt.input_per_mtok = 0.01;
    remote_override_attempt.source = Some(String::from("openrouter"));
    remote_override_attempt.released_at = Some(String::from("2026-01-15"));
    let new_remote = ModelPriceInfo {
        model_id: String::from("new-remote-model"),
        display_name: Some(String::from("New Remote")),
        provider: Some(String::from("openrouter")),
        input_per_mtok: 1.0,
        output_per_mtok: 3.0,
        cache_read_per_mtok: 0.1,
        cache_write_per_mtok: 1.25,
        cache_write_1h_per_mtok: None,
        long_ctx_threshold: None,
        input_above_per_mtok: None,
        output_above_per_mtok: None,
        cache_read_above_per_mtok: None,
        cache_write_above_per_mtok: None,
        context_window: Some(128_000),
        max_output_tokens: Some(16_000),
        released_at: None,
        deprecation_date: None,
        capabilities: Vec::new(),
        source: Some(String::from("openrouter")),
        updated_at_ms: None,
    };
    let synced = store.upsert_model_prices_batch(&[remote_override_attempt, new_remote.clone()], "openrouter")?;
    assert!(synced >= 1);

    // 外部同步零价包装项不得覆盖已有付费模型单价
    let mut zero_wrap = new_remote;
    zero_wrap.input_per_mtok = 0.0;
    zero_wrap.output_per_mtok = 0.0;
    zero_wrap.cache_read_per_mtok = 0.0;
    zero_wrap.cache_write_per_mtok = 0.0;
    store.upsert_model_prices_batch(&[zero_wrap], "openrouter")?;
    let remote_after_zero = store
        .lookup_model_price("new-remote-model")?
        .ok_or("new-remote-model missing")?;
    assert!((remote_after_zero.input_per_mtok - 1.0).abs() < 1e-9, "零价同步不得覆盖已有付费单价");

    let kept = store
        .lookup_model_price("test-tiered-model")?
        .ok_or("test-tiered-model missing")?;
    assert!((kept.input_per_mtok - 2.0).abs() < 1e-9, "override 价格不可被外部同步覆盖");
    assert_eq!(kept.source.as_deref(), Some("override"));
    assert!(store.lookup_model_price("new-remote-model")?.is_some());

    // 同步外部价表更新 bundled 模型且省略扩展字段时，应通过 merge_price_extras 保留既有长上下文与 1h 缓存配置
    let partial_sonnet = ModelPriceInfo {
        model_id: String::from("claude-sonnet-4-6"),
        display_name: None,
        provider: Some(String::from("anthropic")),
        input_per_mtok: 3.0,
        output_per_mtok: 15.0,
        cache_read_per_mtok: 0.3,
        cache_write_per_mtok: 3.75,
        cache_write_1h_per_mtok: None,
        long_ctx_threshold: None,
        input_above_per_mtok: None,
        output_above_per_mtok: None,
        cache_read_above_per_mtok: None,
        cache_write_above_per_mtok: None,
        context_window: None,
        max_output_tokens: None,
        released_at: None,
        deprecation_date: None,
        capabilities: Vec::new(),
        source: Some(String::from("openrouter")),
        updated_at_ms: None,
    };
    store.upsert_model_prices_batch(&[partial_sonnet], "openrouter")?;
    let merged_sonnet = store
        .lookup_model_price("claude-sonnet-4-6")?
        .ok_or("claude-sonnet-4-6 missing")?;
    assert!(
        merged_sonnet.long_ctx_threshold.is_some() && merged_sonnet.context_window.is_some(),
        "merge_price_extras 应继承 bundled 已有的长上下文阈值与窗口大小"
    );

    // 4. 上报用量后调价，验证 session_rollups 自动重算 estimated_cost_usd（input=100k 落在标准档：$0.20 -> $0.40）
    let t0 = 1_770_300_000_000_i64;
    let mut ev = base_event("price-recalc-1", t0);
    ev.model = Some(String::from("test-tiered-model"));
    ev.input_tokens = 100_000;
    ev.output_tokens = 0;
    ev.reasoning_tokens = 0;
    ev.cache_write_tokens = 0;
    ev.cache_read_tokens = 0;
    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-p"),
        machine_name: String::from("Price Host"),
        platform: String::from("linux"),
        reported_at_ms: t0,
        events: vec![ev],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;
    let hist_before = store.list_session_history(&SessionHistoryQuery::default())?;
    let cost_before = hist_before
        .items
        .first()
        .and_then(|s| s.metrics.estimated_cost_usd)
        .ok_or("missing cost before")?;
    assert!((cost_before - 0.2).abs() < 1e-6, "got {cost_before}");

    let mut doubled = custom_price.clone();
    doubled.input_per_mtok = 4.0;
    store.upsert_model_price(&doubled, "override")?;
    let hist_after = store.list_session_history(&SessionHistoryQuery::default())?;
    let cost_after = hist_after
        .items
        .first()
        .and_then(|s| s.metrics.estimated_cost_usd)
        .ok_or("missing cost after")?;
    assert!((cost_after - 0.4).abs() < 1e-6, "调价后 session_rollups 费用应自动重算，got {cost_after}");
    Ok(())
}

#[test]
fn timing_normalization_buffered_tail_iqr_peak_and_otel_patch_matching() -> TestResult {
    // 1. normalize_timing_triple & merge_timing_triple（ttft > dur 时将 dur 抬升至 ttft 并清零 stream）
    assert_eq!(normalize_timing_triple(1_000, 1_500, 0), (1_500, 1_500, 0));
    assert_eq!(normalize_timing_triple(2_000, 500, 0), (2_000, 500, 1_500));
    let (d, t, s, changed) = merge_timing_triple(1_000, 0, 0, 2_000, 400, 1_600);
    assert!(changed);
    assert_eq!((d, t, s), (2_000, 400, 1_600));

    // 2. is_buffered_tail_flush 区分缓冲尾刷与真实流式样本（阈值：stream < 1500ms, stream/dur < 0.06, eff_out >= 500）
    assert!(is_buffered_tail_flush(800, 100, 10_000));
    assert!(!is_buffered_tail_flush(800, 3_000, 10_000));

    // 3. TimingAggregator：真实 TTFT 池优先、流式 TPS、IQR 离群尖刺剔除（主池要求 streaming_ms >= 3000ms, eff_out >= 100）
    let mut agg = TimingAggregator::default();
    for i in 0_i64..6 {
        // 真实流式样本：有效输出 200 tok / 4000ms = 50 tok/s，TTFT 300..550ms
        agg.add(200, 0, 4_300 + i * 50, 300 + i * 50, 4_000);
    }
    // 注入 1 个缓冲尾刷样本（eff_out=800, TTFT 9900ms, stream 100ms）+ 1 个长思考后尾刷尖刺（dur=30s, ttft=26.5s, stream=3.5s => stream_tps=2857 但 whole_tps=333 < 0.5*stream_tps）
    agg.add(800, 0, 10_000, 9_900, 100);
    agg.add(10_000, 0, 30_000, 26_500, 3_500);
    let mut metrics = core_types::usage::UsageMetrics::default();
    agg.apply_to(&mut metrics);
    assert_eq!(metrics.tps_mode, Some(TpsMode::Stream));
    let avg_ttft = metrics.avg_ttft_ms.ok_or("missing avg_ttft_ms")?;
    assert!(avg_ttft < 5_000, "缓冲尾刷不应污染真实 TTFT 均值，got {avg_ttft}");
    let peak = metrics.peak_tps.ok_or("missing peak_tps")?;
    assert!(peak < 200.0, "IQR 护栏应剔除无 whole_tps 支撑的 2857 tok/s 离群尖刺，got {peak}");

    // 4. 重复 dedupe_key 保持五维词元不可变但允许升级元数据/计时 + OTel 15s 打分回填
    let store = SqliteStore::open_in_memory()?;
    let t0 = 1_770_400_000_000_i64;
    let mut ev1 = base_event("dup-upgrade", t0);
    ev1.model = Some(String::from("unknown"));
    ev1.duration_ms = 0;
    ev1.ttft_ms = 0;
    ev1.streaming_ms = 0;
    ev1.reported_cost_usd = None;
    let r1 = store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-t"),
        machine_name: String::from("Timing Host"),
        platform: String::from("linux"),
        reported_at_ms: t0,
        events: vec![ev1.clone()],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;
    assert_eq!(r1.accepted, 1);

    // 第二次重复 dedupe_key：尝试改大 input_tokens（应被忽略），同时补全 model 与 reported_cost_usd（应升级）
    let mut ev1_dup = ev1.clone();
    ev1_dup.input_tokens = 999_999;
    ev1_dup.model = Some(String::from("claude-sonnet-4-6"));
    ev1_dup.reported_cost_usd = Some(0.123);
    let r2 = store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-t"),
        machine_name: String::from("Timing Host"),
        platform: String::from("linux"),
        reported_at_ms: t0 + 1_000,
        events: vec![ev1_dup.clone()],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;
    assert_eq!(r2.accepted, 1);

    // 第三次完全一致重复 -> duplicates == 1
    let r3 = store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-t"),
        machine_name: String::from("Timing Host"),
        platform: String::from("linux"),
        reported_at_ms: t0 + 2_000,
        events: vec![ev1_dup],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;
    assert_eq!(r3.duplicates, 1);

    // 下发 OTel timing_patch（偏差 2s 在 15s 窗口内，output+reasoning=600 精确命中）
    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-t"),
        machine_name: String::from("Timing Host"),
        platform: String::from("linux"),
        reported_at_ms: t0 + 5_000,
        events: Vec::new(),
        timing_patches: vec![UsageTimingPatch {
            agent: String::from("claude"),
            model: Some(String::from("claude-sonnet-4-6")),
            response_model: Some(String::from("claude-sonnet-4-6-20260201")),
            session_id: Some(String::from("sess-main")),
            occurred_at_ms: t0 + 2_000,
            input_tokens: 1_000,
            output_tokens: 600,
            duration_ms: 4_000,
            ttft_ms: 600,
            streaming_ms: 3_400,
        }],
        context_snapshots: Vec::new(),
    })?;

    let ev_resp = store.list_usage_events(&UsageEventsQuery {
        machine_id: Some(String::from("m-t")),
        ..UsageEventsQuery::default()
    })?;
    let item = ev_resp.items.first().ok_or("event missing")?;
    assert_eq!(item.input_tokens, 1_000, "重复 dedupe_key 绝不可篡改原词元数");
    assert_eq!(item.model, "claude-sonnet-4-6");
    assert_eq!(item.cost_source, Some(CostSource::Reported));
    assert_eq!(item.response_model.as_deref(), Some("claude-sonnet-4-6-20260201"));
    assert_eq!(item.duration_ms, 4_000);
    assert_eq!(item.ttft_ms, 600);
    assert_eq!(item.streaming_ms, 3_400);
    Ok(())
}

#[test]
fn hourly_rollup_parity_all_15_breakdowns_and_non_hour_tz() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    // 对齐整点基线：2026-02-10T18:00:00Z（在 +05:30 IST 时区下跨 23:30 -> 次日 00:30 午夜！）
    let h0 = 1_770_746_400_000_i64;
    assert_eq!(h0 % HOUR_MS, 0);

    let events = vec![
        // start edge: h0 + 20m (IST 23:50 Day 1)
        {
            let mut e = base_event("e1", h0 + 20 * 60_000);
            e.agent = String::from("claude");
            e.model = Some(String::from("claude-sonnet-4-6"));
            e.cwd = Some(String::from("/work/alpha"));
            e.input_tokens = 1_000;
            e.output_tokens = 200;
            e.reasoning_tokens = 100;
            e.cache_write_tokens = 300;
            e.cache_read_tokens = 500;
            e
        },
        // full hour 1: h0 + 1h10m (IST 00:40 Day 2)
        {
            let mut e = base_event("e2", h0 + HOUR_MS + 10 * 60_000);
            e.agent = String::from("codex");
            e.model = Some(String::from("gpt-5.4"));
            e.session_id = Some(String::from("sess-2"));
            e.cwd = Some(String::from("/work/beta"));
            e.input_tokens = 2_000;
            e.output_tokens = 500;
            e.reasoning_tokens = 300;
            e.cache_write_tokens = 0;
            e.cache_read_tokens = 1_500;
            e
        },
        // full hour 2: h0 + 2h25m (IST 01:55 Day 2)
        {
            let mut e = base_event("e3", h0 + 2 * HOUR_MS + 25 * 60_000);
            e.agent = String::from("claude");
            e.model = Some(String::from("claude-opus-4-6"));
            e.session_id = Some(String::from("sess-main"));
            e.cwd = Some(String::from("/work/alpha"));
            e.input_tokens = 3_000;
            e.output_tokens = 800;
            e.reasoning_tokens = 0;
            e.cache_write_tokens = 200;
            e.cache_read_tokens = 4_000;
            e
        },
        // end edge: h0 + 3h15m (IST 02:45 Day 2)
        {
            let mut e = base_event("e4", h0 + 3 * HOUR_MS + 15 * 60_000);
            e.agent = String::from("codex");
            e.model = Some(String::from("gpt-5.4"));
            e.session_id = Some(String::from("sess-2"));
            e.cwd = Some(String::from("/work/beta"));
            e.input_tokens = 500;
            e.output_tokens = 100;
            e.reasoning_tokens = 50;
            e.cache_write_tokens = 0;
            e.cache_read_tokens = 400;
            e
        },
    ];

    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-hr"),
        machine_name: String::from("MacBook"),
        platform: String::from("darwin"),
        reported_at_ms: h0 + 4 * HOUR_MS,
        events,
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    // 验证跨边界窗口启用了小时物化快路径（首尾边角 + 中间整小时）
    let from_ms = h0 + 10 * 60_000;
    let to_ms = h0 + 3 * HOUR_MS + 30 * 60_000;
    let plan = plan_hourly_window(from_ms, to_ms);
    assert!(plan.use_rollup && plan.has_start_edge && plan.has_end_edge);

    // 对比 usage_summary（走小时物化快路径）与 list_usage_events.summary（扫描原始 usage_events）精确一致
    let sum_fast = store.usage_summary(&UsageQuery {
        from_ms,
        to_ms,
        tz_offset_min: 330,
        ..UsageQuery::default()
    })?;
    let raw_events = store.list_usage_events(&UsageEventsQuery {
        from_ms: Some(from_ms),
        to_ms: Some(to_ms),
        ..UsageEventsQuery::default()
    })?;
    let raw_sum = raw_events.summary.ok_or("missing raw summary")?;
    assert_eq!(sum_fast.metrics.event_count, 4);
    assert_eq!(sum_fast.metrics.input_tokens, raw_sum.input_tokens);
    assert_eq!(sum_fast.metrics.output_tokens, raw_sum.output_tokens);
    assert_eq!(sum_fast.metrics.reasoning_tokens, raw_sum.reasoning_tokens);
    assert_eq!(sum_fast.metrics.cache_write_tokens, raw_sum.cache_write_tokens);
    assert_eq!(sum_fast.metrics.cache_read_tokens, raw_sum.cache_read_tokens);
    assert_eq!(sum_fast.metrics.real_usage, raw_sum.real_usage);
    let c_fast = sum_fast.metrics.estimated_cost_usd.ok_or("missing fast cost")?;
    let c_raw = raw_sum.estimated_cost_usd.ok_or("missing raw cost")?;
    assert!((c_fast - c_raw).abs() < 1e-6, "快路径与原始事件费用必须一致: {c_fast} vs {c_raw}");

    // 全 15 种 UsageGroupBy 全部走通，且每种分组总 real_usage 均精确等于 15,000
    let expected_real = raw_sum.real_usage;
    let all_groups = [
        UsageGroupBy::Model,
        UsageGroupBy::Agent,
        UsageGroupBy::Machine,
        UsageGroupBy::Day,
        UsageGroupBy::Hour,
        UsageGroupBy::Project,
        UsageGroupBy::Session,
        UsageGroupBy::DayAgent,
        UsageGroupBy::HourAgent,
        UsageGroupBy::DayModel,
        UsageGroupBy::HourModel,
        UsageGroupBy::DayProject,
        UsageGroupBy::HourProject,
        UsageGroupBy::DayMachine,
        UsageGroupBy::HourMachine,
    ];
    for gb in all_groups {
        let bd = store.usage_breakdown(&UsageQuery {
            from_ms,
            to_ms,
            group_by: gb,
            tz_offset_min: 330,
            ..UsageQuery::default()
        })?;
        assert!(!bd.groups.is_empty(), "group_by {gb:?} should not be empty");
        let sum_real: i64 = bd.groups.iter().map(|g| g.metrics.real_usage).sum();
        assert_eq!(sum_real, expected_real, "group_by {gb:?} sum mismatch");
        if gb == UsageGroupBy::Day {
            // +05:30 IST 下 e1 落在 2026-02-10 23:50，其余落在 2026-02-11 -> 必须分成 2 天！
            assert_eq!(bd.groups.len(), 2, "非整点时区 +330 应正确切分本地跨日");
        }
        if gb == UsageGroupBy::DayAgent {
            assert!(bd.groups.iter().all(|g| g.key.contains('|')));
        }
        if gb == UsageGroupBy::Project {
            assert!(bd.groups.iter().all(|g| g.key.contains('\x1f')));
        }
    }
    Ok(())
}

#[test]
fn trends_heatmap_rhythm_rankings_and_all_7_insights() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    let day0 = 1_770_681_600_000_i64; // 2026-02-10T00:00:00Z
    let prev_day = day0 - 3 * DAY_MS;

    // 构造前周期（低量高缓存）与当前周期（高量 + 缓存下降），便于验证 Mover 三因子归因
    let mut events = Vec::new();
    for i in 0_i64..3 {
        let mut e = base_event(&format!("prev-{i}"), prev_day + i * DAY_MS + 10 * HOUR_MS);
        e.model = Some(String::from("claude-sonnet-4-6"));
        e.input_tokens = 2_000;
        e.output_tokens = 500;
        e.cache_read_tokens = 10_000;
        e.cache_write_tokens = 200;
        e.cwd = Some(String::from("/work/proj-a"));
        events.push(e);
    }
    for i in 0_i64..6 {
        let mut e = base_event(&format!("curr-{i}"), day0 + (i % 3) * DAY_MS + (9 + i) * HOUR_MS);
        e.model = Some(if i % 2 == 0 {
            String::from("claude-opus-4-6")
        } else {
            String::from("claude-sonnet-4-6")
        });
        e.input_tokens = 8_000;
        e.output_tokens = 2_000;
        e.cache_read_tokens = 1_000;
        e.cache_write_tokens = 1_000;
        e.cwd = Some(String::from("/work/proj-a"));
        events.push(e);
    }

    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-ins"),
        machine_name: String::from("Insight Host"),
        platform: String::from("linux"),
        reported_at_ms: day0 + 3 * DAY_MS,
        events,
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    let from_ms = day0;
    let to_ms = day0 + 3 * DAY_MS;

    // 1. usage_trends (include_previous = true)
    let trends = store.usage_trends(&UsageTrendsQuery {
        period: UsagePeriod::Days7,
        from_ms: Some(from_ms),
        to_ms: Some(to_ms),
        group_by: UsageGroupBy::Day,
        include_previous: true,
        ..UsageTrendsQuery::default()
    })?;
    assert!(trends.series.len() >= 3);
    assert!(!trends.previous_series.is_empty());

    // 2. usage_heatmap (24 周 = 168 天)
    let hm = store.usage_heatmap(&UsageHeatmapQuery {
        weeks: Some(24),
        end_ms: Some(to_ms),
        ..UsageHeatmapQuery::default()
    })?;
    assert_eq!(hm.cells.len(), 168);
    assert!(hm.active_days >= 3);

    // 3. usage_rhythm (7x24 = 168 格)
    let rhythm = store.usage_rhythm(&UsageRhythmQuery {
        from_ms,
        to_ms,
        ..UsageRhythmQuery::default()
    })?;
    assert_eq!(rhythm.cells.len(), 168);
    assert!(rhythm.peak_weekday.is_some() && rhythm.peak_hour.is_some());

    // 4. usage_rankings（遍历 4 维）
    for dim in [
        UsageRankingDim::Model,
        UsageRankingDim::Agent,
        UsageRankingDim::Project,
        UsageRankingDim::Machine,
    ] {
        let rank = store.usage_rankings(&UsageRankingsQuery {
            from_ms,
            to_ms,
            dimension: dim,
            limit: Some(5),
            ..UsageRankingsQuery::default()
        })?;
        assert!(!rank.items.is_empty(), "ranking dim {dim:?} should not be empty");
    }

    // 5. 全 7 种 usage_insight（含 Rhythm 星期/小时两种剖面）
    let cases = [
        (UsageInsightKind::Model, "claude-opus-4-6", None, None, None),
        (UsageInsightKind::Agent, "claude", None, None, None),
        (UsageInsightKind::Project, "/work/proj-a", None, None, None),
        (UsageInsightKind::Machine, "m-ins", None, None, None),
        (UsageInsightKind::Day, "2026-02-10", None, None, None),
        (UsageInsightKind::Rhythm, "rhythm-wd", None, Some(1), None),
        (UsageInsightKind::Rhythm, "rhythm-hr", None, None, Some(9)),
        (UsageInsightKind::Mover, "claude-sonnet-4-6", Some("model"), None, None),
    ];
    for (kind, key, mover_dim, wd, hr) in cases {
        let resp = store.usage_insight(&UsageInsightQuery {
            kind,
            key: key.to_owned(),
            mover_dim: mover_dim.map(str::to_owned),
            weekday: wd,
            hour: hr,
            from_ms,
            to_ms,
            prev_from_ms: Some(prev_day),
            prev_to_ms: Some(day0),
            machine_id: None,
            agent: None,
            tz_offset_min: 0,
        })?;
        assert_eq!(resp.kind, kind);
        if kind == UsageInsightKind::Model {
            assert!(!resp.prompt_tiers.is_empty());
            assert!(!resp.compare_models.is_empty());
        }
        if kind == UsageInsightKind::Day {
            assert_eq!(resp.hour_profile.len(), 24);
        }
        if kind == UsageInsightKind::Rhythm && wd.is_some() && hr.is_none() {
            assert_eq!(resp.hour_profile.len(), 24);
        }
        if kind == UsageInsightKind::Rhythm && wd.is_none() && hr.is_some() {
            assert_eq!(resp.weekday_profile.len(), 7);
        }
        if kind == UsageInsightKind::Mover {
            let factors = resp
                .extra
                .as_ref()
                .and_then(|ex| ex.mover_factors.as_ref())
                .ok_or("mover_factors missing")?;
            assert!(factors.primary_driver.is_some());
        }
    }
    Ok(())
}

#[test]
fn session_usage_context_trace_fts5_trigram_and_events_cursor() -> TestResult {
    // 1. 标题质量保护函数校验
    assert_eq!(
        pick_best_session_title("核心存储性能优化方案", "agent-status", "/work/agent-status", "s1"),
        "核心存储性能优化方案"
    );
    assert_eq!(
        pick_best_session_title("Refactor store engine", "重构存储引擎", "/work/agent-status", "s1"),
        "重构存储引擎"
    );

    let store = SqliteStore::open_in_memory()?;
    let t0 = 1_770_500_000_000_i64;

    // 构造 280 条根会话事件（验证 context_trace 降采样 <=240 且保留所有缓存断崖点）+ 2 条子代理事件
    let mut events = Vec::with_capacity(285);
    for i in 0_i64..280 {
        let mut e = base_event(&format!("root-{i:04}"), t0 + i * 30_000);
        e.session_id = Some(String::from("root-sess"));
        e.session_title = Some(String::from("性能优化方案设计与落地"));
        // 在第 120 步注入一次明显缓存断崖（先前 cache_read=50_000 命中率 >90%，本步未命中 input_tokens=45_000 >= 16k 且 cache_read=500）
        e.input_tokens = if i == 120 { 45_000 } else { 2_000 };
        e.cache_read_tokens = if i == 120 { 500 } else { 50_000 };
        e.cache_write_tokens = 1_000;
        e.output_tokens = 300;
        events.push(e);
    }
    for sub in ["sub-a", "sub-b"] {
        let mut e = base_event(&format!("ev-{sub}"), t0 + 500_000);
        e.session_id = Some(sub.to_owned());
        e.parent_session_id = Some(String::from("root-sess"));
        e.session_title = Some(format!("子任务 {sub}"));
        e.input_tokens = 5_000;
        e.output_tokens = 1_000;
        e.cache_read_tokens = 2_000;
        e.cache_write_tokens = 0;
        events.push(e);
    }
    // 再加一条不同标题、无速度数据的慢会话用于验证排序（Tps NULLs last）与 FTS5 过滤
    let mut other = base_event("other-1", t0 + 10_000_000);
    other.session_id = Some(String::from("other-sess"));
    other.session_title = Some(String::from("Kubernetes Deployment Debugging"));
    other.cwd = Some(String::from("/work/k8s-ops"));
    other.duration_ms = 0;
    other.ttft_ms = 0;
    other.streaming_ms = 0;
    events.push(other);

    let ctx_snap = SessionContextBreakdown {
        agent: String::from("claude"),
        session_id: String::from("root-sess"),
        model: Some(String::from("claude-sonnet-4-6")),
        context_used: 60_000,
        context_limit: 0, // 留空 0，验证自动从 model_prices 回填 context_window
        request_budget: 0,
        source: ContextBreakdownSource::Exact,
        updated_at_ms: t0 + 280 * 30_000,
        tool_results: 30_000,
        assistant_replies: 15_000,
        subagent_notices: 0,
        system_tools: 5_000,
        user_rules: 2_000,
        system_prompt: 3_000,
        compaction_summary: 0,
        skills: 1_000,
        mcp_tools: 1_000,
        user_messages: 2_500,
        system_overhead: 500,
    };

    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-su"),
        machine_name: String::from("Session Host"),
        platform: String::from("linux"),
        reported_at_ms: t0 + 11_000_000,
        events,
        timing_patches: Vec::new(),
        context_snapshots: vec![ctx_snap],
    })?;

    // 2. session_usage 验证：自动分桶（>2h => 15m）、子代理列表、context_trace <=240 且包含断崖点、context_limit 回填
    let su = store.session_usage(&SessionUsageQuery {
        machine_id: String::from("m-su"),
        agent: Some(String::from("claude")),
        session_id: String::from("root-sess"),
        tz_offset_min: 0,
    })?;
    assert_eq!(su.bucket_minutes, 15);
    assert_eq!(su.subagents.len(), 2);
    assert!(su.context_trace.len() <= 240 && !su.context_trace.is_empty());
    assert!(
        su.context_trace.iter().any(|p| p.cache_anomaly),
        "降采样后的 context_trace 必须保留缓存断崖点"
    );
    let cb = su.context_breakdown.ok_or("missing context_breakdown")?;
    assert!(cb.context_limit > 0, "context_limit 应从模型价表自动回填");

    // 3. list_session_history：rollup_subagents=true vs false，FTS5 trigram (>=3 CJK/EN)，短词 LIKE，5 种排序
    let rolled = store.list_session_history(&SessionHistoryQuery {
        rollup_subagents: true,
        ..SessionHistoryQuery::default()
    })?;
    assert_eq!(rolled.total, 2, "合并子代理后只有 root-sess 与 other-sess");
    let raw_list = store.list_session_history(&SessionHistoryQuery {
        rollup_subagents: false,
        ..SessionHistoryQuery::default()
    })?;
    assert_eq!(raw_list.total, 4, "展开子代理应有 4 条会话");

    // FTS5 trigram 中文 3+ 字检索
    let cjk_fts = store.list_session_history(&SessionHistoryQuery {
        query: Some(String::from("性能优化方案")),
        rollup_subagents: true,
        ..SessionHistoryQuery::default()
    })?;
    assert_eq!(cjk_fts.total, 1);
    assert_eq!(
        cjk_fts.items.first().map(|s| s.session_id.as_str()),
        Some("root-sess")
    );

    // FTS5 trigram 英文 3+ 字符检索
    let en_fts = store.list_session_history(&SessionHistoryQuery {
        query: Some(String::from("Kubernetes")),
        rollup_subagents: true,
        ..SessionHistoryQuery::default()
    })?;
    assert_eq!(en_fts.total, 1);
    assert_eq!(
        en_fts.items.first().map(|s| s.session_id.as_str()),
        Some("other-sess")
    );

    // 短词 1..=2 字走 LIKE 回退
    let short_like = store.list_session_history(&SessionHistoryQuery {
        query: Some(String::from("优化")),
        rollup_subagents: true,
        ..SessionHistoryQuery::default()
    })?;
    assert_eq!(short_like.total, 1);

    // 全部 5 种排序模式 + Tps NULLs last 校验
    for sort in [
        SessionHistorySort::LastAt,
        SessionHistorySort::RealUsage,
        SessionHistorySort::Cost,
        SessionHistorySort::Duration,
        SessionHistorySort::Tps,
    ] {
        let sorted = store.list_session_history(&SessionHistoryQuery {
            sort,
            rollup_subagents: true,
            ..SessionHistoryQuery::default()
        })?;
        assert_eq!(sorted.items.len(), 2);
        if sort == SessionHistorySort::Tps {
            // root-sess 有 avg_tps，other-sess 为 None -> root-sess 必须排第一
            assert_eq!(
                sorted.items.first().map(|s| s.session_id.as_str()),
                Some("root-sess")
            );
        }
    }

    // 4. list_usage_events Base64 keyset 游标分页（无重复无遗漏）+ 非法游标报错
    let mut seen_keys = foldhash::HashSet::default();
    let mut cursor: Option<String> = None;
    loop {
        let page = store.list_usage_events(&UsageEventsQuery {
            machine_id: Some(String::from("m-su")),
            limit: Some(100),
            cursor: cursor.clone(),
            ..UsageEventsQuery::default()
        })?;
        for item in &page.items {
            assert!(
                seen_keys.insert(item.dedupe_key.clone()),
                "游标分页出现重复 dedupe_key: {}",
                item.dedupe_key
            );
        }
        if !page.has_more {
            break;
        }
        cursor = page.next_cursor;
        assert!(cursor.is_some());
    }
    assert_eq!(seen_keys.len(), 283);

    assert!(matches!(
        store.list_usage_events(&UsageEventsQuery {
            cursor: Some(String::from("bad*cursor*value")),
            ..UsageEventsQuery::default()
        }),
        Err(StoreError::InvalidInput(_))
    ));
    Ok(())
}

#[test]
fn usage_rebuild_rollups_idempotency_and_summary_previous_period() -> TestResult {
    let store = SqliteStore::open_in_memory()?;
    let day0 = 1_770_681_600_000_i64;
    let prev_ts = day0 - 12 * HOUR_MS;
    let curr_ts = day0 + 12 * HOUR_MS;

    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-rb"),
        machine_name: String::from("Rebuild Box"),
        platform: String::from("linux"),
        reported_at_ms: curr_ts + HOUR_MS,
        events: vec![
            base_event("rb-prev", prev_ts),
            base_event("rb-curr-1", curr_ts),
            base_event("rb-curr-2", curr_ts + 60_000),
        ],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    let sum = store.usage_summary(&UsageQuery {
        from_ms: day0,
        to_ms: day0 + DAY_MS,
        ..UsageQuery::default()
    })?;
    assert_eq!(sum.metrics.event_count, 2);
    let prev = sum.previous_metrics.ok_or("expected previous_metrics")?;
    assert_eq!(prev.event_count, 1);

    let before = store.list_session_history(&SessionHistoryQuery {
        rollup_subagents: true,
        ..SessionHistoryQuery::default()
    })?;
    store.rebuild_session_rollups()?;
    let after = store.list_session_history(&SessionHistoryQuery {
        rollup_subagents: true,
        ..SessionHistoryQuery::default()
    })?;
    assert_eq!(before.total, after.total);
    assert_eq!(before.items, after.items);
    Ok(())
}

#[test]
fn thinking_level_persists_backfills_and_derives_for_antigravity(
) -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let store = SqliteStore::open(&dir.path().join("thinking.db"))?;
    let t0 = 1_765_700_000_000_i64;

    let mut codex_empty = base_event("tl-cx-1", t0);
    codex_empty.agent = String::from("codex");
    codex_empty.model = Some(String::from("gpt-6.3-astra"));
    codex_empty.thinking_level = None;

    let mut ag_suffix = base_event("tl-ag-1", t0 + 1_000);
    ag_suffix.agent = String::from("antigravity");
    ag_suffix.model = Some(String::from("gemini-helium-xhigh"));
    ag_suffix.thinking_level = None;

    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-tl"),
        machine_name: String::from("TL Host"),
        platform: String::from("linux"),
        reported_at_ms: t0 + 2_000,
        events: vec![codex_empty.clone(), ag_suffix],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    // 重复 dedupe_key 仅回填空的 thinking_level，不修改词元。
    codex_empty.thinking_level = Some(String::from("XHigh"));
    store.apply_usage_report(&UsageReportRequest {
        machine_id: String::from("m-tl"),
        machine_name: String::from("TL Host"),
        platform: String::from("linux"),
        reported_at_ms: t0 + 3_000,
        events: vec![codex_empty],
        timing_patches: Vec::new(),
        context_snapshots: Vec::new(),
    })?;

    let resp = store.list_usage_events(&UsageEventsQuery {
        machine_id: Some(String::from("m-tl")),
        ..UsageEventsQuery::default()
    })?;
    assert_eq!(resp.items.len(), 2);
    let ag = resp
        .items
        .iter()
        .find(|i| i.agent == "antigravity")
        .ok_or("missing ag")?;
    let cx = resp
        .items
        .iter()
        .find(|i| i.agent == "codex")
        .ok_or("missing cx")?;
    assert_eq!(ag.thinking_level.as_deref(), Some("xhigh"));
    assert_eq!(cx.thinking_level.as_deref(), Some("xhigh"));

    // 校验旧库升级：缺少 thinking_level 列时 init_schema 会幂等补列。
    let legacy_conn = rusqlite::Connection::open_in_memory()?;
    legacy_conn.execute_batch(
        "CREATE TABLE usage_events (
           dedupe_key TEXT PRIMARY KEY,
           machine_id TEXT NOT NULL,
           agent TEXT NOT NULL,
           account_key TEXT NOT NULL DEFAULT '',
           model TEXT NOT NULL DEFAULT 'unknown',
           response_model TEXT NOT NULL DEFAULT '',
           session_id TEXT NOT NULL DEFAULT '',
           parent_session_id TEXT NOT NULL DEFAULT '',
           cwd TEXT NOT NULL DEFAULT '',
           occurred_at_ms INTEGER NOT NULL,
           input_tokens INTEGER NOT NULL DEFAULT 0,
           output_tokens INTEGER NOT NULL DEFAULT 0,
           reasoning_tokens INTEGER NOT NULL DEFAULT 0,
           cache_write_tokens INTEGER NOT NULL DEFAULT 0,
           cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
           cache_read_tokens INTEGER NOT NULL DEFAULT 0,
           reported_cost_usd REAL,
           prompt_tier INTEGER NOT NULL DEFAULT 0,
           duration_ms INTEGER NOT NULL DEFAULT 0,
           ttft_ms INTEGER NOT NULL DEFAULT 0,
           streaming_ms INTEGER NOT NULL DEFAULT 0,
           is_turn_start INTEGER NOT NULL DEFAULT 0
         );",
    )?;
    store::schema::init_schema(&legacy_conn)?;
    store::schema::init_schema(&legacy_conn)?;
    let has_col: bool = legacy_conn
        .prepare("PRAGMA table_info('usage_events')")?
        .query_map([], |row| row.get::<_, String>(1))?
        .collect::<Result<Vec<_>, _>>()?
        .iter()
        .any(|c| c == "thinking_level");
    assert!(has_col);
    Ok(())
}
