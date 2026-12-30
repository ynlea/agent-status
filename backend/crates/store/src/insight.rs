//! 7 类洞察下钻抽屉聚合引擎（`model`/`agent`/`project`/`machine`/`day`/`rhythm`/`mover` 三因子异动归因）。

use chrono::{Datelike, NaiveDate, TimeZone, Timelike, Utc};
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::session::{Machine, SessionHistoryItem};
use core_types::usage::{
    ModelPriceInfo, UsageBreakdownGroup, UsageEvent, UsageGroupBy, UsageInsightExtra,
    UsageInsightKind, UsageInsightQuery, UsageInsightResponse, UsageMetrics, UsageMoverFactors,
    UsagePromptTierStat, UsageQuery,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};

use crate::devices::{cwd_base_name, fallback_session_title, load_machine_name_map};
use crate::pricing::{normalize_model_id, prompt_context_tier};
use crate::sqlite::SqliteStore;
use crate::timing::{
    build_session_context_trace, is_unknown_usage_model, resolve_call_speed, round1,
    TimingAggregator,
};
use crate::usage::{
    add_event_to_cost_map, append_common_usage_filters, empty_metrics,
    finalize_breakdown_from_cost_map, finalize_metrics_from_cost_map, format_local_day,
    format_local_hour, load_session_meta_maps, project_group_key, RollupTargetKey, UsageCostBucket,
    UsageCostKey, DAY_MS, HOUR_MS, PROJECT_KEY_SEP,
};
use crate::{DeviceStore, StoreError, UsageStore};

const MAX_INSIGHT_SPAN_MS: i64 = 366 * DAY_MS;
const ZH_WEEKDAYS: [&str; 7] = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"];

const CURATED_COMPARE_ORDER: [&str; 15] = [
    "claude-opus-4-6",
    "claude-sonnet-4-6",
    "claude-sonnet-4-5",
    "claude-haiku-4-5",
    "gpt-5-4",
    "gpt-5-4-mini",
    "gpt-5-codex",
    "gemini-2-5-pro",
    "gemini-2-5-flash",
    "gemini-3-pro-preview",
    "deepseek-chat",
    "deepseek-reasoner",
    "kimi-k2-5",
    "qwen3-coder",
    "glm-5",
];

struct InsightEventRow {
    event: UsageEvent,
    machine_name: String,
    cwd: String,
    session_title: String,
    root_sid: String,
    project_key: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum EntityDim {
    Model,
    Agent,
    Project,
    Machine,
    None,
}

impl EntityDim {
    fn as_str(self) -> &'static str {
        match self {
            Self::Model => "model",
            Self::Agent => "agent",
            Self::Project => "project",
            Self::Machine => "machine",
            Self::None => "",
        }
    }
}

fn normalize_mover_dim(raw: Option<&str>) -> EntityDim {
    match raw.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("agent") => EntityDim::Agent,
        Some("project") => EntityDim::Project,
        Some("machine") => EntityDim::Machine,
        _ => EntityDim::Model,
    }
}

fn resolve_insight_window(q: &UsageInsightQuery) -> (TimestampMs, TimestampMs, TimestampMs, TimestampMs) {
    let now_ms = now_timestamp_ms();
    let tz_off_ms = i64::from(q.tz_offset_min.clamp(-720, 840)) * 60_000;

    if q.kind == UsageInsightKind::Day {
        let day_str = q.key.trim();
        if let Ok(d) = NaiveDate::parse_from_str(day_str, "%Y-%m-%d") {
            if let Some(dt) = d.and_hms_opt(0, 0, 0) {
                let from_ms = dt.and_utc().timestamp_millis().saturating_sub(tz_off_ms);
                let to_ms = from_ms.saturating_add(DAY_MS).saturating_sub(1);
                let prev_from = from_ms.saturating_sub(DAY_MS);
                let prev_to = from_ms.saturating_sub(1);
                return (from_ms, to_ms, prev_from, prev_to);
            }
        }
        let to_ms = now_ms;
        let from_ms = to_ms.saturating_sub(DAY_MS);
        return (
            from_ms,
            to_ms,
            from_ms.saturating_sub(DAY_MS),
            from_ms.saturating_sub(1),
        );
    }

    let mut from_ms = q.from_ms;
    let mut to_ms = q.to_ms;
    if q.kind == UsageInsightKind::Rhythm && from_ms <= 0 && to_ms <= 0 {
        to_ms = now_ms;
        from_ms = to_ms.saturating_sub(14 * DAY_MS);
    } else if from_ms <= 0 && to_ms <= 0 {
        to_ms = now_ms;
        from_ms = to_ms.saturating_sub(DAY_MS);
    } else if to_ms <= 0 {
        to_ms = now_ms;
    } else if from_ms <= 0 {
        from_ms = to_ms.saturating_sub(DAY_MS);
    }

    if to_ms.saturating_sub(from_ms) > MAX_INSIGHT_SPAN_MS {
        from_ms = to_ms.saturating_sub(MAX_INSIGHT_SPAN_MS);
    }

    let mut prev_from = 0;
    let mut prev_to = 0;
    if q.kind == UsageInsightKind::Mover {
        let pf = q.prev_from_ms.unwrap_or(0);
        let pt = q.prev_to_ms.unwrap_or(0);
        if pf <= 0 || pt <= 0 {
            let span = (to_ms - from_ms).max(DAY_MS);
            prev_to = from_ms.saturating_sub(1);
            prev_from = prev_to.saturating_sub(span);
        } else {
            prev_from = pf;
            prev_to = if pt == from_ms && pf < from_ms {
                from_ms.saturating_sub(1)
            } else {
                pt
            };
        }
    }
    (from_ms, to_ms, prev_from, prev_to)
}

fn split_project_key(key: &str) -> (&str, &str, bool) {
    match key.split_once(PROJECT_KEY_SEP) {
        Some((h, p)) => (h.trim(), p.trim(), true),
        None => ("", key.trim(), false),
    }
}

fn resolve_machine_targets(key: &str, machines: &[Machine]) -> (Vec<String>, String, Option<Machine>) {
    let k = key.trim();
    if k.is_empty() {
        return (Vec::new(), String::new(), None);
    }
    let mut sorted: Vec<&Machine> = machines.iter().collect();
    sorted.sort_by(|a, b| a.machine_id.cmp(&b.machine_id));

    let passes: [fn(&Machine, &str) -> bool; 4] = [
        |m, q| m.machine_id == q,
        |m, q| m.machine_name == q,
        |m, q| m.machine_id.eq_ignore_ascii_case(q),
        |m, q| m.machine_name.eq_ignore_ascii_case(q),
    ];
    for pred in passes {
        let hits: Vec<&Machine> = sorted.iter().copied().filter(|m| pred(m, k)).collect();
        if hits.is_empty() {
            continue;
        }
        let ids: Vec<String> = hits.iter().map(|m| m.machine_id.clone()).collect();
        if hits.len() == 1 {
            if let Some(&first) = hits.first() {
                return (ids, first.machine_id.clone(), Some(first.clone()));
            }
        }
        return (ids, String::new(), None);
    }
    (Vec::new(), String::new(), None)
}

fn insight_entity_match(
    row: &InsightEventRow,
    dim: EntityDim,
    key: &str,
    target_machine_ids: &[String],
) -> bool {
    let k = key.trim();
    match dim {
        EntityDim::Model => {
            let ev_model = row.event.model.as_deref().unwrap_or("");
            if ev_model == k {
                return true;
            }
            let nk = normalize_model_id(k);
            !nk.is_empty() && normalize_model_id(ev_model) == nk
        }
        EntityDim::Agent => row.event.agent.eq_ignore_ascii_case(k),
        EntityDim::Machine => {
            let ev_mid = row.event.machine_id.as_deref().unwrap_or("");
            if !target_machine_ids.is_empty() {
                return target_machine_ids.iter().any(|id| id == ev_mid);
            }
            ev_mid.eq_ignore_ascii_case(k) || row.machine_name.eq_ignore_ascii_case(k)
        }
        EntityDim::Project => {
            if row.project_key == k {
                return true;
            }
            let (host, path, has_host) = split_project_key(k);
            if !has_host {
                return row.cwd.trim() == path;
            }
            let (row_host, row_path, _) = split_project_key(&row.project_key);
            if row_path != path {
                return false;
            }
            let ev_mid = row.event.machine_id.as_deref().unwrap_or("");
            if row_host.eq_ignore_ascii_case(host) || ev_mid.eq_ignore_ascii_case(host) {
                return true;
            }
            target_machine_ids.iter().any(|id| id == ev_mid)
        }
        EntityDim::None => true,
    }
}

fn load_insight_event_rows(
    store: &SqliteStore,
    q: &UsageQuery,
) -> Result<Vec<InsightEventRow>, StoreError> {
    let conn = store.borrow_reader()?;
    let machine_names = load_machine_name_map(&conn)?;
    let (proj_meta, live_meta) = load_session_meta_maps(&conn)?;

    let mut where_parts: Vec<&'static str> = Vec::new();
    let mut args: Vec<rusqlite::types::Value> = Vec::new();
    if q.from_ms > 0 {
        where_parts.push("occurred_at_ms >= ?");
        args.push(rusqlite::types::Value::Integer(q.from_ms));
    }
    if q.to_ms > 0 {
        where_parts.push("occurred_at_ms <= ?");
        args.push(rusqlite::types::Value::Integer(q.to_ms));
    }
    append_common_usage_filters(&mut where_parts, &mut args, q);
    let where_clause = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    let sql = format!(
        "SELECT dedupe_key, machine_id, agent, session_id, parent_session_id,
                cwd, model, occurred_at_ms,
                input_tokens, output_tokens, reasoning_tokens,
                cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                reported_cost_usd, duration_ms, ttft_ms, streaming_ms, is_turn_start
         FROM usage_events{where_clause}
         ORDER BY occurred_at_ms DESC, dedupe_key DESC"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
        let rep: Option<f64> = row.get(14)?;
        let is_turn: i64 = row.get(18)?;
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, String>(5)?,
            row.get::<_, String>(6)?,
            row.get::<_, i64>(7)?,
            row.get::<_, i64>(8)?,
            row.get::<_, i64>(9)?,
            row.get::<_, i64>(10)?,
            row.get::<_, i64>(11)?,
            row.get::<_, i64>(12)?,
            row.get::<_, i64>(13)?,
            rep.filter(|&v| v > 0.0),
            row.get::<_, i64>(15)?,
            row.get::<_, i64>(16)?,
            row.get::<_, i64>(17)?,
            is_turn != 0,
        ))
    })?;

    let mut out = Vec::new();
    for item in rows {
        let (
            dk,
            mid,
            agent,
            sid,
            mut psid,
            ev_cwd,
            model,
            at_ms,
            in_t,
            out_t,
            reas_t,
            cw_t,
            cw1h_t,
            cr_t,
            rep_opt,
            dur,
            ttft,
            strm,
            is_turn,
        ) = item?;
        let rk = RollupTargetKey {
            machine_id: mid.clone(),
            agent: agent.clone(),
            session_id: sid.clone(),
        };
        if psid.is_empty() && !sid.is_empty() {
            if let Some(lm) = live_meta.get(&rk) {
                if !lm.parent_session_id.is_empty() {
                    psid = lm.parent_session_id.clone();
                }
            }
        }
        if psid == sid {
            psid.clear();
        }
        let root_sid = if psid.is_empty() {
            sid.clone()
        } else {
            psid.clone()
        };

        let sp = proj_meta.get(&rk);
        let ls = live_meta.get(&rk);
        let mut cwd = if !ev_cwd.is_empty() {
            ev_cwd
        } else {
            sp.map(|m| m.cwd.clone())
                .filter(|c| !c.is_empty())
                .or_else(|| ls.map(|m| m.cwd.clone()).filter(|c| !c.is_empty()))
                .unwrap_or_default()
        };
        let mut title = sp
            .map(|m| m.title.clone())
            .filter(|t| !t.is_empty())
            .or_else(|| ls.map(|m| m.title.clone()).filter(|t| !t.is_empty()))
            .unwrap_or_default();

        if !root_sid.is_empty() && root_sid != sid {
            let rrk = RollupTargetKey {
                machine_id: mid.clone(),
                agent: agent.clone(),
                session_id: root_sid.clone(),
            };
            if cwd.is_empty() {
                cwd = proj_meta
                    .get(&rrk)
                    .map(|m| m.cwd.clone())
                    .filter(|c| !c.is_empty())
                    .or_else(|| live_meta.get(&rrk).map(|m| m.cwd.clone()).filter(|c| !c.is_empty()))
                    .unwrap_or_default();
            }
            if title.is_empty() {
                title = proj_meta
                    .get(&rrk)
                    .map(|m| m.title.clone())
                    .filter(|t| !t.is_empty())
                    .or_else(|| {
                        live_meta
                            .get(&rrk)
                            .map(|m| m.title.clone())
                            .filter(|t| !t.is_empty())
                    })
                    .unwrap_or_default();
            }
        }

        let mname = machine_names
            .get(&mid)
            .filter(|s| !s.is_empty())
            .or_else(|| sp.map(|m| &m.machine_name).filter(|s| !s.is_empty()))
            .or_else(|| ls.map(|m| &m.machine_name).filter(|s| !s.is_empty()))
            .cloned()
            .unwrap_or_else(|| mid.clone());

        let pkey = project_group_key(&mid, &mname, &cwd);
        let ev = UsageEvent {
            dedupe_key: dk,
            machine_id: Some(mid),
            agent,
            account_key: None,
            model: Some(model),
            response_model: None,
            thinking_level: None,
            session_id: (!sid.is_empty()).then_some(sid),
            parent_session_id: (!psid.is_empty()).then_some(psid),
            session_title: (!title.is_empty()).then_some(title.clone()),
            cwd: (!cwd.is_empty()).then_some(cwd.clone()),
            occurred_at_ms: at_ms,
            input_tokens: in_t,
            output_tokens: out_t,
            reasoning_tokens: reas_t,
            cache_write_tokens: cw_t,
            cache_write_1h_tokens: cw1h_t,
            cache_read_tokens: cr_t,
            reported_cost_usd: rep_opt,
            duration_ms: dur,
            ttft_ms: ttft,
            streaming_ms: strm,
            is_turn_start: is_turn,
        };
        out.push(InsightEventRow {
            event: ev,
            machine_name: mname,
            cwd,
            session_title: title,
            root_sid,
            project_key: pkey,
        });
    }
    Ok(out)
}

#[derive(Default)]
struct InsightSessionAgg {
    machine_id: String,
    machine_name: String,
    agent: String,
    root_sid: String,
    title: String,
    cwd: String,
    first_at_ms: i64,
    last_at_ms: i64,
    dur_ms: i64,
    turns: i64,
    events: i64,
    models: HashSet<String>,
    sub_ids: HashSet<String>,
    buckets: HashMap<UsageCostKey, UsageCostBucket>,
    timing: TimingAggregator,
}

#[derive(Default)]
struct InsightAgg {
    buckets: HashMap<UsageCostKey, UsageCostBucket>,
    timing: TimingAggregator,
    trend_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    trend_timing: HashMap<String, TimingAggregator>,
    hour_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    hour_timing: HashMap<String, TimingAggregator>,
    weekday_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    weekday_timing: HashMap<String, TimingAggregator>,
    model_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    model_timing: HashMap<String, TimingAggregator>,
    agent_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    agent_timing: HashMap<String, TimingAggregator>,
    project_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    project_timing: HashMap<String, TimingAggregator>,
    machine_buckets: HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    machine_timing: HashMap<String, TimingAggregator>,
    tier_buckets: HashMap<u8, HashMap<UsageCostKey, UsageCostBucket>>,
    tier_events: HashMap<u8, i64>,
    tier_cw1h: HashMap<u8, i64>,
    active_days: HashSet<String>,
    sess_events: HashMap<String, Vec<UsageEvent>>,
    sessions: HashMap<String, InsightSessionAgg>,
    max_context: i64,
    subagent_tokens: i64,
    cw1h_total: i64,
}

fn add_grouped(
    groups: &mut HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    timings: &mut HashMap<String, TimingAggregator>,
    key: &str,
    ev: &UsageEvent,
) {
    let k = if key.is_empty() { "unknown" } else { key };
    add_event_to_cost_map(groups.entry(k.to_owned()).or_default(), ev);
    timings.entry(k.to_owned()).or_default().add_event(ev);
}

impl InsightAgg {
    fn add(&mut self, r: &InsightEventRow, tz_off_ms: i64, trend_by_hour: bool) {
        let e = &r.event;
        add_event_to_cost_map(&mut self.buckets, e);
        self.timing.add_event(e);

        let day_key = format_local_day(e.occurred_at_ms, tz_off_ms);
        let hour_key = format_local_hour(e.occurred_at_ms, tz_off_ms);
        self.active_days.insert(day_key.clone());

        if trend_by_hour {
            add_grouped(&mut self.trend_buckets, &mut self.trend_timing, &hour_key, e);
        } else {
            add_grouped(&mut self.trend_buckets, &mut self.trend_timing, &day_key, e);
        }

        let local_dt = Utc
            .timestamp_millis_opt(e.occurred_at_ms.saturating_add(tz_off_ms))
            .single()
            .unwrap_or(chrono::DateTime::UNIX_EPOCH);
        let h_bucket = format!("{:02}", local_dt.hour());
        add_grouped(&mut self.hour_buckets, &mut self.hour_timing, &h_bucket, e);

        let wd_key = local_dt.weekday().num_days_from_monday().to_string();
        add_grouped(
            &mut self.weekday_buckets,
            &mut self.weekday_timing,
            &wd_key,
            e,
        );

        let model = e.model.as_deref().unwrap_or("unknown");
        add_grouped(&mut self.model_buckets, &mut self.model_timing, model, e);
        add_grouped(&mut self.agent_buckets, &mut self.agent_timing, &e.agent, e);
        add_grouped(
            &mut self.project_buckets,
            &mut self.project_timing,
            &r.project_key,
            e,
        );
        add_grouped(
            &mut self.machine_buckets,
            &mut self.machine_timing,
            &r.machine_name,
            e,
        );

        let tier = prompt_context_tier(e.input_tokens, e.cache_read_tokens, e.cache_write_tokens);
        add_event_to_cost_map(self.tier_buckets.entry(tier).or_default(), e);
        *self.tier_events.entry(tier).or_insert(0) += 1;
        *self.tier_cw1h.entry(tier).or_insert(0) += e.cache_write_1h_tokens;
        self.cw1h_total = self.cw1h_total.saturating_add(e.cache_write_1h_tokens);

        let ctx_tok = e
            .input_tokens
            .saturating_add(e.cache_read_tokens)
            .saturating_add(e.cache_write_tokens);
        if ctx_tok > self.max_context {
            self.max_context = ctx_tok;
        }
        let sid = e.session_id.as_deref().unwrap_or("");
        let psid = e.parent_session_id.as_deref().unwrap_or("");
        if !psid.is_empty() && !sid.is_empty() && sid != psid {
            self.subagent_tokens = self.subagent_tokens.saturating_add(
                e.input_tokens
                    .saturating_add(e.output_tokens)
                    .saturating_add(e.cache_write_tokens)
                    .saturating_add(e.cache_read_tokens),
            );
        }

        let root_sid = if !r.root_sid.is_empty() {
            r.root_sid.as_str()
        } else {
            sid
        };
        let mid = e.machine_id.as_deref().unwrap_or("");
        if !root_sid.is_empty() {
            let skey = format!("{mid}\x00{}\x00{root_sid}", e.agent);
            let sa = self
                .sessions
                .entry(skey)
                .or_insert_with(|| InsightSessionAgg {
                    machine_id: mid.to_owned(),
                    machine_name: r.machine_name.clone(),
                    agent: e.agent.clone(),
                    root_sid: root_sid.to_owned(),
                    title: r.session_title.clone(),
                    cwd: r.cwd.clone(),
                    first_at_ms: i64::MAX,
                    last_at_ms: i64::MIN,
                    ..InsightSessionAgg::default()
                });
            if sa.title.is_empty() && !r.session_title.is_empty() {
                sa.title = r.session_title.clone();
            }
            if sa.cwd.is_empty() && !r.cwd.is_empty() {
                sa.cwd = r.cwd.clone();
            }
            if e.occurred_at_ms < sa.first_at_ms {
                sa.first_at_ms = e.occurred_at_ms;
            }
            if e.occurred_at_ms > sa.last_at_ms {
                sa.last_at_ms = e.occurred_at_ms;
            }
            let sp = resolve_call_speed(
                e.output_tokens,
                e.reasoning_tokens,
                e.duration_ms,
                e.ttft_ms,
                e.streaming_ms,
            );
            sa.dur_ms = sa.dur_ms.saturating_add(sp.duration_ms);
            if e.is_turn_start {
                sa.turns = sa.turns.saturating_add(1);
            }
            sa.events = sa.events.saturating_add(1);
            if !is_unknown_usage_model(model) {
                sa.models.insert(model.to_owned());
            }
            if !sid.is_empty() && sid != root_sid {
                sa.sub_ids.insert(sid.to_owned());
            }
            add_event_to_cost_map(&mut sa.buckets, e);
            sa.timing.add_event(e);

            let ev_key = format!("{mid}\x00{}\x00{sid}", e.agent);
            let list = self.sess_events.entry(ev_key).or_default();
            if list.len() < 600 {
                list.push(e.clone());
            }
        }
    }
}

fn finalize_insight_groups(
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    from_ms: TimestampMs,
    to_ms: TimestampMs,
    group_by: UsageGroupBy,
    groups: &HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    timings: &HashMap<String, TimingAggregator>,
    limit: usize,
) -> Vec<UsageBreakdownGroup> {
    let mut resp =
        finalize_breakdown_from_cost_map(lookup, from_ms, to_ms, group_by, groups, None);
    for g in &mut resp.groups {
        if let Some(ta) = timings.get(&g.key) {
            ta.apply_to(&mut g.metrics);
        }
    }
    if limit > 0 && resp.groups.len() > limit {
        resp.groups.truncate(limit);
    }
    resp.groups
}

fn finalize_fixed_buckets(
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    keys: &[String],
    groups: &HashMap<String, HashMap<UsageCostKey, UsageCostBucket>>,
    timings: &HashMap<String, TimingAggregator>,
) -> Vec<UsageBreakdownGroup> {
    let mut out = Vec::with_capacity(keys.len());
    for k in keys {
        let m = match groups
            .get(k)
            .and_then(|b| finalize_metrics_from_cost_map(lookup, b))
        {
            Some(mut metrics) => {
                if let Some(ta) = timings.get(k) {
                    ta.apply_to(&mut metrics);
                }
                metrics
            }
            None => empty_metrics(),
        };
        out.push(UsageBreakdownGroup {
            key: k.clone(),
            session_meta: None,
            metrics: m,
        });
    }
    out
}

fn build_top_sessions(
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    sessions: &HashMap<String, InsightSessionAgg>,
    limit: usize,
) -> (Vec<SessionHistoryItem>, f64, i64) {
    if sessions.is_empty() {
        return (Vec::new(), 0.0, 0);
    }
    let mut list = Vec::with_capacity(sessions.len());
    let mut turn_sum = 0_i64;
    let mut dur_sum = 0_i64;

    for sa in sessions.values() {
        let mut sm = finalize_metrics_from_cost_map(lookup, &sa.buckets).unwrap_or_default();
        sa.timing.apply_to(&mut sm);
        let turns = if sa.turns > 0 { sa.turns } else { sa.events };
        let dur_sec = if sa.dur_ms > 0 {
            (sa.dur_ms + 500) / 1_000
        } else if sa.last_at_ms > sa.first_at_ms {
            (sa.last_at_ms - sa.first_at_ms) / 1_000
        } else {
            0
        };
        turn_sum = turn_sum.saturating_add(turns);
        dur_sum = dur_sum.saturating_add(dur_sec);
        let mut models: Vec<String> = sa.models.iter().cloned().collect();
        models.sort();
        list.push(SessionHistoryItem {
            machine_id: sa.machine_id.clone(),
            machine_name: sa.machine_name.clone(),
            agent: sa.agent.clone(),
            session_id: sa.root_sid.clone(),
            parent_session_id: None,
            title: fallback_session_title(&sa.title, &sa.cwd, &sa.root_sid),
            cwd: (!sa.cwd.is_empty()).then_some(sa.cwd.clone()),
            models,
            first_at_ms: sa.first_at_ms,
            last_at_ms: sa.last_at_ms,
            duration_sec: dur_sec,
            turn_count: turns,
            subagent_count: sa.sub_ids.len() as i64,
            metrics: sm,
        });
    }

    let avg_turns = round1(turn_sum as f64 / list.len() as f64);
    let avg_dur_sec = dur_sum / list.len() as i64;
    list.sort_by(|a, b| {
        let ca = a.metrics.estimated_cost_usd.unwrap_or(0.0);
        let cb = b.metrics.estimated_cost_usd.unwrap_or(0.0);
        if (ca - cb).abs() > 1e-6 {
            cb.total_cmp(&ca)
        } else {
            b.metrics
                .real_usage
                .cmp(&a.metrics.real_usage)
                .then_with(|| b.last_at_ms.cmp(&a.last_at_ms))
        }
    });
    if limit > 0 && list.len() > limit {
        list.truncate(limit);
    }
    (list, avg_turns, avg_dur_sec)
}

fn count_cache_anomalies(sess_events: &mut HashMap<String, Vec<UsageEvent>>) -> usize {
    let mut total = 0_usize;
    for evs in sess_events.values_mut() {
        if evs.len() < 2 {
            continue;
        }
        evs.sort_by(|a, b| {
            a.occurred_at_ms
                .cmp(&b.occurred_at_ms)
                .then_with(|| a.dedupe_key.cmp(&b.dedupe_key))
        });
        let (_, cnt) = build_session_context_trace(evs);
        total = total.saturating_add(cnt);
    }
    total
}

fn build_prompt_tier_stats(
    lookup: &impl Fn(&str) -> Option<ModelPriceInfo>,
    agg: &InsightAgg,
) -> Vec<UsagePromptTierStat> {
    let labels = [(0_u8, "常规上下文"), (1_u8, ">128k 阶梯"), (2_u8, ">200k 阶梯")];
    let mut out = Vec::new();
    for (tier, label) in labels {
        let Some(b) = agg.tier_buckets.get(&tier) else {
            continue;
        };
        if b.is_empty() {
            continue;
        }
        let m = finalize_metrics_from_cost_map(lookup, b).unwrap_or_default();
        out.push(UsagePromptTierStat {
            tier,
            label: label.to_owned(),
            event_count: agg.tier_events.get(&tier).copied().unwrap_or(0),
            real_usage: m.real_usage,
            input_tokens: m.input_tokens,
            output_tokens: m.output_tokens,
            reasoning_tokens: m.reasoning_tokens,
            cache_write_tokens: m.cache_write_tokens,
            cache_write_1h_tokens: agg.tier_cw1h.get(&tier).copied().unwrap_or(0),
            cache_read_tokens: m.cache_read_tokens,
            estimated_cost_usd: m.estimated_cost_usd,
        });
    }
    out
}

fn compute_mover_factors(curr: &UsageMetrics, prev: &UsageMetrics) -> UsageMoverFactors {
    let tpe_curr = if curr.event_count > 0 {
        round1(curr.real_usage as f64 / curr.event_count as f64)
    } else {
        0.0
    };
    let tpe_prev = if prev.event_count > 0 {
        round1(prev.real_usage as f64 / prev.event_count as f64)
    } else {
        0.0
    };
    let events_delta_pct = (prev.event_count > 0)
        .then(|| round1((curr.event_count - prev.event_count) as f64 * 100.0 / prev.event_count as f64));
    let tpe_delta_pct = (tpe_prev > 0.0).then(|| round1((tpe_curr - tpe_prev) * 100.0 / tpe_prev));
    let cache_delta_pp = match (curr.cache_hit_rate, prev.cache_hit_rate) {
        (Some(c), Some(p)) => Some(round1((c - p) * 100.0)),
        _ => None,
    };
    let (cost_delta_usd, cost_delta_pct) = match (curr.estimated_cost_usd, prev.estimated_cost_usd)
    {
        (Some(c), Some(p)) => {
            let d = c - p;
            let pct = (p > 0.0).then(|| round1(d * 100.0 / p));
            (Some(d), pct)
        }
        _ => (None, None),
    };

    let primary_driver = if prev.event_count == 0 && curr.event_count > 0 {
        "本期新增活跃"
    } else if curr.event_count == 0 && prev.event_count > 0 {
        "本期暂停使用"
    } else {
        let ev_abs = events_delta_pct.map(f64::abs).unwrap_or(0.0);
        let tpe_abs = tpe_delta_pct.map(f64::abs).unwrap_or(0.0);
        let cr_drop = cache_delta_pp.map(|v| -v).unwrap_or(0.0);
        let rising = curr.real_usage >= prev.real_usage;
        if cr_drop >= 8.0 && cost_delta_usd.is_some_and(|d| d > 0.0) {
            "缓存命中下滑推高成本"
        } else if ev_abs >= tpe_abs {
            if rising {
                "调用频次增长拉动"
            } else {
                "调用频次减少回落"
            }
        } else if rising {
            "单次上下文变长拉动"
        } else {
            "单次词元精简回落"
        }
    };

    UsageMoverFactors {
        events_curr: curr.event_count,
        events_prev: prev.event_count,
        events_delta_pct,
        tokens_per_event_curr: tpe_curr,
        tokens_per_event_prev: tpe_prev,
        tokens_per_event_delta_pct: tpe_delta_pct,
        cache_rate_curr: curr.cache_hit_rate,
        cache_rate_prev: prev.cache_hit_rate,
        cache_rate_delta_pp: cache_delta_pp,
        cost_curr: curr.estimated_cost_usd,
        cost_prev: prev.estimated_cost_usd,
        cost_delta_usd,
        cost_delta_pct,
        primary_driver: Some(primary_driver.to_owned()),
    }
}

fn select_compare_models(all: &[ModelPriceInfo], target_norm: &str) -> Vec<ModelPriceInfo> {
    let mut by_id: HashMap<String, &ModelPriceInfo> = HashMap::with_capacity(all.len());
    for p in all {
        if p.input_per_mtok <= 0.0 && p.output_per_mtok <= 0.0 {
            continue;
        }
        let nid = normalize_model_id(&p.model_id);
        if !nid.is_empty() {
            by_id.insert(nid, p);
        }
    }
    let mut out = Vec::with_capacity(12);
    let mut seen: HashSet<String> = HashSet::new();
    if !target_norm.is_empty() {
        seen.insert(target_norm.to_owned());
    }
    for id in CURATED_COMPARE_ORDER {
        if out.len() >= 12 {
            break;
        }
        if seen.contains(id) {
            continue;
        }
        if let Some(&p) = by_id.get(id) {
            out.push(p.clone());
            seen.insert(id.to_owned());
        }
    }
    if out.len() < 12 {
        let mut extras: Vec<&ModelPriceInfo> = by_id
            .iter()
            .filter(|(id, _)| !seen.contains(id.as_str()))
            .map(|(_, &p)| p)
            .collect();
        extras.sort_by(|a, b| a.model_id.cmp(&b.model_id));
        for p in extras {
            if out.len() >= 12 {
                break;
            }
            out.push(p.clone());
        }
    }
    out
}

pub(crate) fn usage_insight_impl(
    store: &SqliteStore,
    q: &UsageInsightQuery,
) -> Result<UsageInsightResponse, StoreError> {
    let (from_ms, to_ms, prev_from_ms, prev_to_ms) = resolve_insight_window(q);
    let machines = store.list_machines()?;
    let all_prices = store.list_model_prices()?;
    let lookup = |m: &str| store.lookup_price_cached(m);

    let entity_dim = match q.kind {
        UsageInsightKind::Model => EntityDim::Model,
        UsageInsightKind::Agent => EntityDim::Agent,
        UsageInsightKind::Project => EntityDim::Project,
        UsageInsightKind::Machine => EntityDim::Machine,
        UsageInsightKind::Mover => normalize_mover_dim(q.mover_dim.as_deref()),
        UsageInsightKind::Day | UsageInsightKind::Rhythm => EntityDim::None,
    };

    let (target_machine_ids, target_machine_id, matched_machine) = match entity_dim {
        EntityDim::Machine => resolve_machine_targets(&q.key, &machines),
        EntityDim::Project => {
            let (host, _, has_host) = split_project_key(&q.key);
            if has_host && !host.is_empty() {
                resolve_machine_targets(host, &machines)
            } else {
                (Vec::new(), String::new(), None)
            }
        }
        _ => (Vec::new(), String::new(), None),
    };

    let base_filter = UsageQuery {
        from_ms,
        to_ms,
        machine_id: q
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        agent: q
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        model: None,
        project: None,
        group_by: UsageGroupBy::Day,
        tz_offset_min: q.tz_offset_min,
    };
    let mut entity_query = base_filter.clone();
    match entity_dim {
        EntityDim::Agent => {
            entity_query.agent = Some(q.key.trim().to_owned());
        }
        EntityDim::Machine => {
            if target_machine_ids.len() == 1 {
                entity_query.machine_id = target_machine_ids.first().cloned();
            }
        }
        EntityDim::Project => {
            if entity_query.machine_id.is_none() && target_machine_ids.len() == 1 {
                entity_query.machine_id = target_machine_ids.first().cloned();
            }
        }
        EntityDim::Model | EntityDim::None => {}
    }

    let cur_rows = load_insight_event_rows(store, &entity_query)?;
    let prev_rows = if q.kind == UsageInsightKind::Mover {
        let mut pq = entity_query.clone();
        pq.from_ms = prev_from_ms;
        pq.to_ms = prev_to_ms;
        load_insight_event_rows(store, &pq)?
    } else {
        Vec::new()
    };

    let mut baseline_summary = match q.kind {
        UsageInsightKind::Model | UsageInsightKind::Project | UsageInsightKind::Rhythm => {
            let b = store.usage_summary(&base_filter)?.metrics;
            (b.event_count > 0).then_some(b)
        }
        UsageInsightKind::Agent => {
            let mut bq = base_filter.clone();
            bq.agent = None;
            let b = store.usage_summary(&bq)?.metrics;
            (b.event_count > 0).then_some(b)
        }
        UsageInsightKind::Machine => {
            let mut bq = base_filter.clone();
            bq.machine_id = None;
            let b = store.usage_summary(&bq)?.metrics;
            (b.event_count > 0).then_some(b)
        }
        UsageInsightKind::Day => {
            let mut bq = base_filter.clone();
            bq.from_ms = prev_from_ms;
            bq.to_ms = prev_to_ms;
            let b = store.usage_summary(&bq)?.metrics;
            (b.event_count > 0).then_some(b)
        }
        UsageInsightKind::Mover => None,
    };

    let tz_off_ms = i64::from(q.tz_offset_min.clamp(-720, 840)) * 60_000;
    let span_ms = to_ms.saturating_sub(from_ms);
    let trend_by_hour = q.kind == UsageInsightKind::Day || (0..=48 * HOUR_MS).contains(&span_ms);
    let trend_group_by = if trend_by_hour {
        UsageGroupBy::Hour
    } else {
        UsageGroupBy::Day
    };

    let mut cur_agg = InsightAgg::default();
    for r in &cur_rows {
        if matches!(
            q.kind,
            UsageInsightKind::Model
                | UsageInsightKind::Agent
                | UsageInsightKind::Project
                | UsageInsightKind::Machine
                | UsageInsightKind::Mover
        ) && !insight_entity_match(r, entity_dim, &q.key, &target_machine_ids)
        {
            continue;
        }
        if q.kind == UsageInsightKind::Rhythm {
            let local_dt = Utc
                .timestamp_millis_opt(r.event.occurred_at_ms.saturating_add(tz_off_ms))
                .single()
                .unwrap_or(chrono::DateTime::UNIX_EPOCH);
            let wd = local_dt.weekday().num_days_from_monday() as i8;
            let hr = local_dt.hour() as i8;
            if let Some(target_wd) = q.weekday.filter(|&w| (0..=6).contains(&w)) {
                if wd != target_wd {
                    continue;
                }
            }
            if let Some(target_h) = q.hour.filter(|&h| (0..=23).contains(&h)) {
                if hr != target_h {
                    continue;
                }
            }
        }
        cur_agg.add(r, tz_off_ms, trend_by_hour);
    }

    let mut summary =
        finalize_metrics_from_cost_map(&lookup, &cur_agg.buckets).unwrap_or_else(empty_metrics);
    cur_agg.timing.apply_to(&mut summary);

    let (top_sessions, avg_turns, avg_dur_sec) =
        build_top_sessions(&lookup, &cur_agg.sessions, 5);
    let mut extra = UsageInsightExtra {
        session_count: cur_agg.sessions.len() as i64,
        active_days: cur_agg.active_days.len() as i64,
        avg_session_turns: avg_turns,
        avg_session_duration_sec: avg_dur_sec,
        subagent_tokens: cur_agg.subagent_tokens,
        subagent_share: (summary.real_usage > 0 && cur_agg.subagent_tokens > 0)
            .then(|| cur_agg.subagent_tokens as f64 / summary.real_usage as f64),
        max_context_tokens: cur_agg.max_context,
        cache_write_1h_tokens: cur_agg.cw1h_total,
        ..UsageInsightExtra::default()
    };
    if matches!(
        q.kind,
        UsageInsightKind::Agent | UsageInsightKind::Project | UsageInsightKind::Model
    ) {
        extra.cache_anomaly_count = count_cache_anomalies(&mut cur_agg.sess_events);
    }

    let trend = finalize_insight_groups(
        &lookup,
        from_ms,
        to_ms,
        trend_group_by,
        &cur_agg.trend_buckets,
        &cur_agg.trend_timing,
        0,
    );
    let hour_keys: Vec<String> = (0..24).map(|h| format!("{h:02}")).collect();
    let weekday_keys: Vec<String> = (0..7).map(|w| w.to_string()).collect();

    let mut title = q.key.trim().to_owned();
    let mut subtitle: Option<String> = None;
    let mut previous_trend = Vec::new();
    let mut hour_profile = Vec::new();
    let mut weekday_profile = Vec::new();
    let mut by_model = Vec::new();
    let mut by_agent = Vec::new();
    let mut by_project = Vec::new();
    let mut by_machine = Vec::new();
    let mut model_info = None;
    let mut compare_models = Vec::new();
    let mut prompt_tiers = Vec::new();

    match q.kind {
        UsageInsightKind::Model => {
            if let Some(p) = lookup(&q.key) {
                if let Some(dn) = p.display_name.as_deref().filter(|s| !s.is_empty()) {
                    title = dn.to_owned();
                    subtitle = Some(q.key.trim().to_owned());
                }
                compare_models = select_compare_models(&all_prices, &normalize_model_id(&p.model_id));
                model_info = Some(p);
            } else {
                compare_models = select_compare_models(&all_prices, &normalize_model_id(&q.key));
            }
            prompt_tiers = build_prompt_tier_stats(&lookup, &cur_agg);
            by_agent = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Agent,
                &cur_agg.agent_buckets,
                &cur_agg.agent_timing,
                8,
            );
            by_project = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Project,
                &cur_agg.project_buckets,
                &cur_agg.project_timing,
                8,
            );
            by_machine = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Machine,
                &cur_agg.machine_buckets,
                &cur_agg.machine_timing,
                6,
            );
        }
        UsageInsightKind::Agent => {
            by_model = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Model,
                &cur_agg.model_buckets,
                &cur_agg.model_timing,
                10,
            );
            by_project = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Project,
                &cur_agg.project_buckets,
                &cur_agg.project_timing,
                8,
            );
            by_machine = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Machine,
                &cur_agg.machine_buckets,
                &cur_agg.machine_timing,
                6,
            );
        }
        UsageInsightKind::Project => {
            let (host, path, _) = split_project_key(&q.key);
            let base = cwd_base_name(path);
            title = if !base.is_empty() {
                base.to_owned()
            } else {
                q.key.trim().to_owned()
            };
            subtitle = (!host.is_empty()).then(|| host.to_owned());
            extra.project_path = (!path.is_empty()).then(|| path.to_owned());
            if let Some(ref mc) = matched_machine {
                extra.machine_id = Some(mc.machine_id.clone());
                extra.machine_name = Some(mc.machine_name.clone());
            } else if !host.is_empty() {
                extra.machine_name = Some(host.to_owned());
            }
            prompt_tiers = build_prompt_tier_stats(&lookup, &cur_agg);
            by_model = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Model,
                &cur_agg.model_buckets,
                &cur_agg.model_timing,
                10,
            );
            by_agent = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Agent,
                &cur_agg.agent_buckets,
                &cur_agg.agent_timing,
                8,
            );
        }
        UsageInsightKind::Machine => {
            if !target_machine_id.is_empty() {
                extra.machine_id = Some(target_machine_id.clone());
            }
            if let Some(ref mc) = matched_machine {
                if !mc.machine_name.is_empty() {
                    title = mc.machine_name.clone();
                }
                extra.machine_id = Some(mc.machine_id.clone());
                extra.machine_name = Some(mc.machine_name.clone());
                extra.platform = (!mc.platform.is_empty()).then(|| mc.platform.clone());
                extra.arch = mc.arch.clone();
                extra.version = mc.version.clone();
                extra.online = Some(mc.online);
                extra.last_seen_ms = (mc.last_seen_at_ms > 0).then_some(mc.last_seen_at_ms);
            } else if target_machine_ids.len() > 1 {
                extra.machine_name = Some(q.key.trim().to_owned());
            }
            hour_profile = finalize_fixed_buckets(
                &lookup,
                &hour_keys,
                &cur_agg.hour_buckets,
                &cur_agg.hour_timing,
            );
            by_agent = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Agent,
                &cur_agg.agent_buckets,
                &cur_agg.agent_timing,
                8,
            );
            by_project = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Project,
                &cur_agg.project_buckets,
                &cur_agg.project_timing,
                8,
            );
            by_model = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Model,
                &cur_agg.model_buckets,
                &cur_agg.model_timing,
                8,
            );
        }
        UsageInsightKind::Day => {
            if let Ok(d) = NaiveDate::parse_from_str(&title, "%Y-%m-%d") {
                let wd = d.weekday().num_days_from_monday() as usize;
                let wd_zh = ZH_WEEKDAYS.get(wd).copied().unwrap_or("");
                subtitle = Some(format!("{wd_zh} · 单日工作日报"));
            }
            hour_profile = finalize_fixed_buckets(
                &lookup,
                &hour_keys,
                &cur_agg.hour_buckets,
                &cur_agg.hour_timing,
            );
            by_project = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Project,
                &cur_agg.project_buckets,
                &cur_agg.project_timing,
                8,
            );
            by_model = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Model,
                &cur_agg.model_buckets,
                &cur_agg.model_timing,
                8,
            );
            by_agent = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Agent,
                &cur_agg.agent_buckets,
                &cur_agg.agent_timing,
                8,
            );
            by_machine = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Machine,
                &cur_agg.machine_buckets,
                &cur_agg.machine_timing,
                6,
            );
        }
        UsageInsightKind::Rhythm => {
            let wd_opt = q.weekday.filter(|&w| (0..=6).contains(&w)).map(|w| w as u8);
            let hr_opt = q.hour.filter(|&h| (0..=23).contains(&h)).map(|h| h as u8);
            extra.weekday = wd_opt;
            extra.hour = hr_opt;
            match (wd_opt, hr_opt) {
                (Some(wd), Some(hr)) => {
                    let wd_zh = ZH_WEEKDAYS.get(usize::from(wd)).copied().unwrap_or("");
                    title = format!("{wd_zh} {hr:02}:00");
                    subtitle = Some(String::from("近 14 天该时段习惯与响应速度"));
                }
                (Some(wd), None) => {
                    let wd_zh = ZH_WEEKDAYS.get(usize::from(wd)).copied().unwrap_or("");
                    title = format!("每{wd_zh} 汇总");
                    subtitle = Some(String::from("近 14 天全天 24 小时分布"));
                    hour_profile = finalize_fixed_buckets(
                        &lookup,
                        &hour_keys,
                        &cur_agg.hour_buckets,
                        &cur_agg.hour_timing,
                    );
                }
                (None, Some(hr)) => {
                    title = format!("每日 {hr:02}:00 汇总");
                    subtitle = Some(String::from("近 14 天周一至周日分布"));
                    weekday_profile = finalize_fixed_buckets(
                        &lookup,
                        &weekday_keys,
                        &cur_agg.weekday_buckets,
                        &cur_agg.weekday_timing,
                    );
                }
                (None, None) => {
                    title = String::from("工作节律汇总");
                    hour_profile = finalize_fixed_buckets(
                        &lookup,
                        &hour_keys,
                        &cur_agg.hour_buckets,
                        &cur_agg.hour_timing,
                    );
                }
            }
            by_project = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Project,
                &cur_agg.project_buckets,
                &cur_agg.project_timing,
                8,
            );
            by_model = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Model,
                &cur_agg.model_buckets,
                &cur_agg.model_timing,
                8,
            );
            by_agent = finalize_insight_groups(
                &lookup,
                from_ms,
                to_ms,
                UsageGroupBy::Agent,
                &cur_agg.agent_buckets,
                &cur_agg.agent_timing,
                8,
            );
        }
        UsageInsightKind::Mover => {
            extra.mover_dim = Some(entity_dim.as_str().to_owned());
            match entity_dim {
                EntityDim::Project => {
                    let (host, path, _) = split_project_key(&q.key);
                    let base = cwd_base_name(path);
                    if !base.is_empty() {
                        title = base.to_owned();
                    }
                    subtitle = (!host.is_empty()).then(|| host.to_owned());
                    extra.project_path = (!path.is_empty()).then(|| path.to_owned());
                    if let Some(ref mc) = matched_machine {
                        extra.machine_id = Some(mc.machine_id.clone());
                        extra.machine_name = Some(mc.machine_name.clone());
                    }
                }
                EntityDim::Machine => {
                    if !target_machine_id.is_empty() {
                        extra.machine_id = Some(target_machine_id.clone());
                    }
                    if let Some(ref mc) = matched_machine {
                        if !mc.machine_name.is_empty() {
                            title = mc.machine_name.clone();
                        }
                    }
                }
                EntityDim::Model => {
                    if let Some(p) = lookup(&q.key) {
                        if let Some(dn) = p.display_name.as_deref().filter(|s| !s.is_empty()) {
                            title = dn.to_owned();
                            subtitle = Some(q.key.trim().to_owned());
                        }
                        compare_models =
                            select_compare_models(&all_prices, &normalize_model_id(&p.model_id));
                        model_info = Some(p);
                    }
                }
                EntityDim::Agent | EntityDim::None => {}
            }

            let mut prev_agg = InsightAgg::default();
            for r in &prev_rows {
                if !insight_entity_match(r, entity_dim, &q.key, &target_machine_ids) {
                    continue;
                }
                prev_agg.add(r, tz_off_ms, trend_by_hour);
            }
            let mut prev_summary = finalize_metrics_from_cost_map(&lookup, &prev_agg.buckets)
                .unwrap_or_else(empty_metrics);
            prev_agg.timing.apply_to(&mut prev_summary);
            extra.mover_factors = Some(compute_mover_factors(&summary, &prev_summary));
            baseline_summary = Some(prev_summary);
            previous_trend = finalize_insight_groups(
                &lookup,
                prev_from_ms,
                prev_to_ms,
                trend_group_by,
                &prev_agg.trend_buckets,
                &prev_agg.trend_timing,
                0,
            );
            if entity_dim != EntityDim::Project {
                by_project = finalize_insight_groups(
                    &lookup,
                    from_ms,
                    to_ms,
                    UsageGroupBy::Project,
                    &cur_agg.project_buckets,
                    &cur_agg.project_timing,
                    6,
                );
            }
            if entity_dim != EntityDim::Model {
                by_model = finalize_insight_groups(
                    &lookup,
                    from_ms,
                    to_ms,
                    UsageGroupBy::Model,
                    &cur_agg.model_buckets,
                    &cur_agg.model_timing,
                    6,
                );
            }
            if entity_dim != EntityDim::Agent {
                by_agent = finalize_insight_groups(
                    &lookup,
                    from_ms,
                    to_ms,
                    UsageGroupBy::Agent,
                    &cur_agg.agent_buckets,
                    &cur_agg.agent_timing,
                    6,
                );
            }
        }
    }

    Ok(UsageInsightResponse {
        kind: q.kind,
        key: q.key.clone(),
        title,
        subtitle,
        from_ms,
        to_ms,
        summary,
        baseline_summary,
        trend_group_by: Some(trend_group_by),
        trend,
        previous_trend,
        hour_profile,
        weekday_profile,
        by_model,
        by_agent,
        by_project,
        by_machine,
        top_sessions,
        model_info,
        compare_models,
        prompt_tiers,
        extra: Some(extra),
    })
}
