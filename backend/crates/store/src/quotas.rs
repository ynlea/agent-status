//! 15 渠道订阅额度快照持久化、瞬时故障旧桶保护与限额窗口本地用量核对。

use std::collections::BTreeMap;

use chrono::{Datelike, NaiveDate, TimeZone, Utc};
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{
    AgentQuotaSnapshot, QuotaBucket, QuotaDiagnostic, QuotaListResponse, QuotaQuery,
    QuotaReportRequest, QuotaStatus, QuotaWindowBucketUsage, QuotaWindowKind,
    QuotaWindowUsageBucketSpec, QuotaWindowUsageRequest, QuotaWindowUsageResponse,
};
use core_types::usage::UsageEvent;
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rusqlite::{params, OptionalExtension};

use crate::sqlite::SqliteStore;
use crate::usage::{add_event_to_cost_map, finalize_metrics_from_cost_map, UsageCostBucket, UsageCostKey};
use crate::{QuotaStore, StoreError};

fn normalize_quota_account_key(raw: &str) -> String {
    let k = raw.trim();
    if k.is_empty() {
        String::from("default")
    } else {
        k.to_owned()
    }
}

fn quota_status_to_str(status: QuotaStatus) -> &'static str {
    match status {
        QuotaStatus::Ok => "ok",
        QuotaStatus::Stale => "stale",
        QuotaStatus::AuthExpired => "auth_expired",
        QuotaStatus::RateLimited => "rate_limited",
        QuotaStatus::Unauthenticated => "unauthenticated",
        QuotaStatus::NotInstalled => "not_installed",
        QuotaStatus::NotLoggedIn => "not_logged_in",
        QuotaStatus::Disabled => "disabled",
        QuotaStatus::Unavailable => "unavailable",
        QuotaStatus::Error => "error",
    }
}

fn parse_quota_status(raw: &str) -> QuotaStatus {
    match raw.trim().to_ascii_lowercase().as_str() {
        "ok" => QuotaStatus::Ok,
        "stale" => QuotaStatus::Stale,
        "auth_expired" => QuotaStatus::AuthExpired,
        "rate_limited" => QuotaStatus::RateLimited,
        "unauthenticated" => QuotaStatus::Unauthenticated,
        "not_installed" => QuotaStatus::NotInstalled,
        "not_logged_in" => QuotaStatus::NotLoggedIn,
        "disabled" => QuotaStatus::Disabled,
        "unavailable" => QuotaStatus::Unavailable,
        _ => QuotaStatus::Error,
    }
}

struct ResolvedQuotaWindow<'a> {
    spec: &'a QuotaWindowUsageBucketSpec,
    start_ms: TimestampMs,
    end_ms: TimestampMs,
    supported: bool,
    idle: bool,
}

fn subtract_one_calendar_month_ms(ts_ms: TimestampMs) -> TimestampMs {
    let Some(dt) = Utc.timestamp_millis_opt(ts_ms).single() else {
        return ts_ms.saturating_sub(30 * 86_400_000);
    };
    let (year, month) = if dt.month() == 1 {
        (dt.year() - 1, 12)
    } else {
        (dt.year(), dt.month() - 1)
    };
    let mut day = dt.day();
    let prev_date = loop {
        if let Some(d) = NaiveDate::from_ymd_opt(year, month, day) {
            break d;
        }
        day = day.saturating_sub(1);
        if day == 0 {
            return ts_ms.saturating_sub(30 * 86_400_000);
        }
    };
    let naive = prev_date.and_time(dt.time());
    naive.and_utc().timestamp_millis()
}

fn quota_window_fallback_ms(window: QuotaWindowKind, window_minutes: Option<u32>) -> i64 {
    if let Some(mins) = window_minutes.filter(|&m| m > 0) {
        return i64::from(mins) * 60_000;
    }
    match window {
        QuotaWindowKind::FiveHours => 5 * 3_600_000,
        QuotaWindowKind::Daily => 24 * 3_600_000,
        QuotaWindowKind::Weekly => 7 * 24 * 3_600_000,
        QuotaWindowKind::Monthly => 30 * 24 * 3_600_000,
        QuotaWindowKind::Credits | QuotaWindowKind::Other => 0,
    }
}

fn resolve_quota_bucket_window<'a>(
    agent: &str,
    b: &'a QuotaWindowUsageBucketSpec,
    now_ms: TimestampMs,
) -> ResolvedQuotaWindow<'a> {
    let mut res = ResolvedQuotaWindow {
        spec: b,
        start_ms: 0,
        end_ms: 0,
        supported: false,
        idle: b.idle,
    };
    let ag = agent.trim().to_ascii_lowercase();
    let lid = b.id.trim().to_ascii_lowercase();
    let llabel = b
        .label
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();

    // ZCode 的 TIME_LIMIT 仅计量 MCP 工具调用次数，不对应 token 消耗窗口。
    if ag == "zcode" && (lid.contains("time_limit") || llabel.contains("mcp")) {
        return res;
    }
    if b.idle {
        res.supported = true;
        return res;
    }

    let win_mins = b.window_minutes.unwrap_or(0);
    let fallback_ms = quota_window_fallback_ms(b.window, b.window_minutes);
    let is_monthly = b.window == QuotaWindowKind::Monthly || win_mins >= 40_000;

    if let Some(reset_ms) = b.resets_at_ms.filter(|&v| v > 0) {
        let mut start_ms = if is_monthly {
            subtract_one_calendar_month_ms(reset_ms)
        } else if win_mins > 0 {
            reset_ms.saturating_sub(i64::from(win_mins) * 60_000)
        } else if fallback_ms > 0 {
            reset_ms.saturating_sub(fallback_ms)
        } else {
            return res;
        };
        let end_ms = now_ms.min(reset_ms);
        if end_ms <= start_ms {
            if fallback_ms > 0 {
                start_ms = end_ms.saturating_sub(fallback_ms);
            } else {
                return res;
            }
        }
        res.start_ms = start_ms;
        res.end_ms = end_ms;
        res.supported = true;
        return res;
    }

    if b.window == QuotaWindowKind::Credits {
        return res;
    }
    let start_ms = if is_monthly {
        subtract_one_calendar_month_ms(now_ms)
    } else if fallback_ms > 0 {
        now_ms.saturating_sub(fallback_ms)
    } else {
        return res;
    };
    res.start_ms = start_ms;
    res.end_ms = now_ms;
    res.supported = true;
    res
}

fn is_third_party_antigravity_model(model: &str) -> bool {
    let m = model.trim().to_ascii_lowercase();
    if m.is_empty() {
        return false;
    }
    for tok in ["claude", "opus", "sonnet", "haiku", "gpt", "openai", "codex"] {
        if m.contains(tok) {
            return true;
        }
    }
    for prefix in ["o1", "o3", "o4"] {
        if m == prefix
            || m.starts_with(&format!("{prefix}-"))
            || m.contains(&format!("/{prefix}"))
        {
            return true;
        }
    }
    false
}

/// 判断单条用量事件模型是否归属目标限额桶对应的模型池。
pub(crate) fn match_quota_bucket_model(
    agent: &str,
    b: &QuotaWindowUsageBucketSpec,
    model: &str,
    response_model: &str,
) -> bool {
    let ag = agent.trim().to_ascii_lowercase();
    let id = b.id.trim().to_ascii_lowercase();
    let group = b
        .group
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let label = b
        .label
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();

    let raw_m = model.trim().to_ascii_lowercase();
    let resp_m = response_model.trim().to_ascii_lowercase();
    let m = if resp_m.is_empty() {
        raw_m.as_str()
    } else {
        resp_m.as_str()
    };
    let contains_model = |sub: &str| m.contains(sub) || raw_m.contains(sub);

    match ag.as_str() {
        "antigravity" => {
            if id.starts_with("3p") || group.contains("claude") || group.contains("gpt") {
                is_third_party_antigravity_model(m) || is_third_party_antigravity_model(&raw_m)
            } else if id.starts_with("gemini") || group.contains("gemini") {
                if m.is_empty() && raw_m.is_empty() {
                    true
                } else {
                    !is_third_party_antigravity_model(m)
                        && !is_third_party_antigravity_model(&raw_m)
                }
            } else {
                true
            }
        }
        "claude" => {
            if group.contains("opus") || id.contains("opus") || label.contains("opus") {
                contains_model("opus")
            } else if group.contains("sonnet") || id.contains("sonnet") || label.contains("sonnet")
            {
                contains_model("sonnet")
            } else if group.contains("haiku") || id.contains("haiku") || label.contains("haiku") {
                contains_model("haiku")
            } else {
                true
            }
        }
        "gemini" => {
            if group.contains("lite") || id.contains("lite") {
                contains_model("lite")
            } else if group.contains("pro") || id.contains("pro") {
                contains_model("pro")
            } else if group.contains("flash") || id.contains("flash") {
                contains_model("flash") && !contains_model("lite")
            } else {
                true
            }
        }
        "codex" => {
            if !group.is_empty() && group != "codex" {
                contains_model(&group)
            } else {
                true
            }
        }
        "zcode" => !id.contains("time_limit") && !label.contains("mcp"),
        _ => true,
    }
}

fn match_quota_event_account(
    req_acc_key: &str,
    machine_set: &HashSet<String>,
    ev_machine_id: &str,
    ev_acc_key: &str,
) -> (bool, bool, bool) {
    let req_acc = req_acc_key.trim().to_ascii_lowercase();
    let ev_acc = ev_acc_key.trim().to_ascii_lowercase();
    let on_machine = machine_set.contains(ev_machine_id);

    if !req_acc.is_empty() && req_acc != "default" {
        if !ev_acc.is_empty() {
            if ev_acc == req_acc {
                return (true, true, false);
            }
            return (false, false, false);
        }
        if on_machine {
            return (true, false, true);
        }
        return (false, false, false);
    }

    if on_machine && (ev_acc.is_empty() || ev_acc == "default") {
        return (true, false, true);
    }
    (false, false, false)
}

impl QuotaStore for SqliteStore {
    fn apply_quota_report(&self, req: &QuotaReportRequest) -> Result<usize, StoreError> {
        let mid = req.machine_id.trim();
        if mid.is_empty() {
            return Ok(0);
        }
        let now_ms = if req.reported_at_ms > 0 {
            req.reported_at_ms
        } else {
            now_timestamp_ms()
        };

        self.with_immediate_tx(|tx| {
            let mut machine_name = req.machine_name.trim().to_owned();
            let prev: Option<(String, i64)> = tx
                .query_row(
                    "SELECT machine_name, name_locked FROM machines WHERE machine_id = ?1",
                    params![mid],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional()?;

            if let Some((prev_name, locked)) = prev {
                if (locked == 1 && !prev_name.is_empty()) || machine_name.is_empty() {
                    machine_name = prev_name;
                }
                tx.execute(
                    "UPDATE machines SET last_seen_at_ms = ?1, online = 1 WHERE machine_id = ?2",
                    params![now_ms, mid],
                )?;
            } else {
                if machine_name.is_empty() {
                    machine_name = mid.to_owned();
                }
                let plat = if req.platform.trim().is_empty() {
                    "linux"
                } else {
                    req.platform.trim()
                };
                tx.execute(
                    "INSERT INTO machines(
                       machine_id, machine_name, name_locked, platform, arch, version, binary_sha256, online, last_seen_at_ms
                     ) VALUES(?1, ?2, 0, ?3, '', '', '', 1, ?4)
                     ON CONFLICT(machine_id) DO UPDATE SET
                       last_seen_at_ms = excluded.last_seen_at_ms,
                       online = 1",
                    params![mid, machine_name, plat, now_ms],
                )?;
            }

            let mut keep: HashSet<(String, String)> = HashSet::with_capacity(req.snapshots.len());
            let mut updated = 0_usize;

            for snap in &req.snapshots {
                let agent = snap.agent.trim().to_ascii_lowercase();
                if agent.is_empty() {
                    continue;
                }
                let acc_key = normalize_quota_account_key(&snap.account_key);
                keep.insert((agent.clone(), acc_key.clone()));

                let mut captured_at_ms = if snap.captured_at_ms > 0 {
                    snap.captured_at_ms
                } else {
                    now_ms
                };
                let mut buckets = snap.buckets.clone();
                let mut account_label = snap
                    .account_label
                    .as_deref()
                    .unwrap_or("")
                    .trim()
                    .to_owned();
                let mut plan_tier = snap.plan_tier.as_deref().unwrap_or("").trim().to_owned();
                let mut source = snap.source.trim().to_owned();

                // 瞬时错误或限流导致空桶时，保留上次成功抓到的桶与订阅档位，避免 UI 进度条瞬间清空。
                if buckets.is_empty() && snap.status != QuotaStatus::Ok {
                    let mut prev_row: Option<(String, String, String, String, i64)> = tx
                        .query_row(
                            "SELECT buckets_json, account_label, plan_tier, source, captured_at_ms
                             FROM quota_snapshots
                             WHERE machine_id = ?1 AND agent = ?2 AND account_key = ?3",
                            params![mid, agent, acc_key],
                            |row| {
                                Ok((
                                    row.get(0)?,
                                    row.get(1)?,
                                    row.get(2)?,
                                    row.get(3)?,
                                    row.get(4)?,
                                ))
                            },
                        )
                        .optional()?;
                    if prev_row.is_none() && acc_key != "default" {
                        prev_row = tx
                            .query_row(
                                "SELECT buckets_json, account_label, plan_tier, source, captured_at_ms
                                 FROM quota_snapshots
                                 WHERE machine_id = ?1 AND agent = ?2 AND account_key = 'default'",
                                params![mid, agent],
                                |row| {
                                    Ok((
                                        row.get(0)?,
                                        row.get(1)?,
                                        row.get(2)?,
                                        row.get(3)?,
                                        row.get(4)?,
                                    ))
                                },
                            )
                            .optional()?;
                    }
                    if let Some((prev_b_json, prev_label, prev_plan, prev_src, prev_cap)) = prev_row
                    {
                        if let Ok(prev_buckets) =
                            serde_json::from_str::<Vec<QuotaBucket>>(&prev_b_json)
                        {
                            if !prev_buckets.is_empty() {
                                buckets = prev_buckets;
                                if prev_cap > 0 {
                                    captured_at_ms = prev_cap;
                                }
                            }
                        }
                        if account_label.is_empty() {
                            account_label = prev_label;
                        }
                        if plan_tier.is_empty() {
                            plan_tier = prev_plan;
                        }
                        if source.is_empty() {
                            source = prev_src;
                        }
                    }
                }

                let buckets_json = serde_json::to_string(&buckets)?;
                tx.execute(
                    "INSERT INTO quota_snapshots(
                       machine_id, agent, account_key, machine_name, account_label,
                       plan_tier, status, source, error_message, buckets_json,
                       captured_at_ms, updated_at_ms
                     ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
                     ON CONFLICT(machine_id, agent, account_key) DO UPDATE SET
                       machine_name = excluded.machine_name,
                       account_label = excluded.account_label,
                       plan_tier = excluded.plan_tier,
                       status = excluded.status,
                       source = excluded.source,
                       error_message = excluded.error_message,
                       buckets_json = excluded.buckets_json,
                       captured_at_ms = excluded.captured_at_ms,
                       updated_at_ms = excluded.updated_at_ms",
                    params![
                        mid,
                        agent,
                        acc_key,
                        machine_name,
                        account_label,
                        plan_tier,
                        quota_status_to_str(snap.status),
                        source,
                        snap.error_reason.as_deref().unwrap_or("").trim(),
                        buckets_json,
                        captured_at_ms,
                        now_ms,
                    ],
                )?;

                // 解析出真实账号键后立即清理遗留的 default 占位行，避免重复卡片并存。
                if acc_key != "default" {
                    tx.execute(
                        "DELETE FROM quota_snapshots
                         WHERE machine_id = ?1 AND agent = ?2 AND account_key = 'default'",
                        params![mid, agent],
                    )?;
                }
                updated += 1;
            }

            if req.full_snapshot {
                let mut stmt = tx.prepare(
                    "SELECT agent, account_key FROM quota_snapshots WHERE machine_id = ?1",
                )?;
                let existing_keys: Vec<(String, String)> = stmt
                    .query_map(params![mid], |row| Ok((row.get(0)?, row.get(1)?)))?
                    .collect::<Result<Vec<_>, _>>()?;
                drop(stmt);
                for (ag, ak) in existing_keys {
                    if !keep.contains(&(ag.clone(), ak.clone())) {
                        tx.execute(
                            "DELETE FROM quota_snapshots
                             WHERE machine_id = ?1 AND agent = ?2 AND account_key = ?3",
                            params![mid, ag, ak],
                        )?;
                    }
                }
            }

            if !req.diagnostics.is_empty() {
                if req.full_snapshot {
                    tx.execute(
                        "DELETE FROM quota_diagnostics WHERE machine_id = ?1",
                        params![mid],
                    )?;
                }
                for diag in &req.diagnostics {
                    let ag = diag.agent.trim().to_ascii_lowercase();
                    if ag.is_empty() {
                        continue;
                    }
                    let mut norm_diag = diag.clone();
                    norm_diag.agent = ag.clone();
                    let diag_json = serde_json::to_string(&norm_diag)?;
                    tx.execute(
                        "INSERT INTO quota_diagnostics(
                           machine_id, agent, status, source, detail, diag_json, updated_at_ms
                         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
                         ON CONFLICT(machine_id, agent) DO UPDATE SET
                           status = excluded.status,
                           source = excluded.source,
                           detail = excluded.detail,
                           diag_json = excluded.diag_json,
                           updated_at_ms = excluded.updated_at_ms",
                        params![
                            mid,
                            ag,
                            quota_status_to_str(norm_diag.status),
                            norm_diag.source.as_deref().unwrap_or(""),
                            norm_diag.message.as_deref().unwrap_or(""),
                            diag_json,
                            now_ms,
                        ],
                    )?;
                }
            }

            Ok(updated)
        })
    }

    fn list_quotas(&self, query: &QuotaQuery) -> Result<QuotaListResponse, StoreError> {
        let conn = self.borrow_reader()?;
        let mut where_parts = vec!["1=1"];
        let mut args: Vec<rusqlite::types::Value> = Vec::new();
        let mid_filter = query
            .machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let agent_filter = query
            .agent
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_lowercase);

        if let Some(mid) = mid_filter {
            where_parts.push("q.machine_id = ?");
            args.push(rusqlite::types::Value::Text(mid.to_owned()));
        }
        if let Some(ref ag) = agent_filter {
            where_parts.push("q.agent = ?");
            args.push(rusqlite::types::Value::Text(ag.clone()));
        }

        let sql = format!(
            "SELECT q.machine_id,
                    COALESCE(NULLIF(m.machine_name, ''), NULLIF(q.machine_name, ''), q.machine_id),
                    COALESCE(m.online, 0),
                    q.agent, q.account_key, q.account_label, q.plan_tier, q.source,
                    q.status, q.error_message, q.buckets_json, q.captured_at_ms, q.updated_at_ms
             FROM quota_snapshots q
             LEFT JOIN machines m ON m.machine_id = q.machine_id
             WHERE {}
             ORDER BY q.agent ASC,
                      COALESCE(NULLIF(m.machine_name, ''), NULLIF(q.machine_name, ''), q.machine_id) ASC,
                      q.account_key ASC",
            where_parts.join(" AND ")
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
            let machine_name: String = row.get(1)?;
            let online: i64 = row.get(2)?;
            let account_label: String = row.get(5)?;
            let plan_tier: String = row.get(6)?;
            let status_str: String = row.get(8)?;
            let error_msg: String = row.get(9)?;
            let buckets_json: String = row.get(10)?;
            let buckets = serde_json::from_str::<Vec<QuotaBucket>>(&buckets_json).unwrap_or_default();
            Ok(AgentQuotaSnapshot {
                machine_id: row.get(0)?,
                machine_name: (!machine_name.is_empty()).then_some(machine_name),
                machine_online: online != 0,
                agent: row.get(3)?,
                account_key: row.get(4)?,
                account_label: (!account_label.is_empty()).then_some(account_label),
                plan_tier: (!plan_tier.is_empty()).then_some(plan_tier),
                source: row.get(7)?,
                status: parse_quota_status(&status_str),
                error_reason: (!error_msg.is_empty()).then_some(error_msg),
                buckets,
                captured_at_ms: row.get(11)?,
                updated_at_ms: row.get(12)?,
            })
        })?;
        let mut quotas = Vec::new();
        for item in rows {
            quotas.push(item?);
        }

        let mut d_where = vec!["1=1"];
        let mut d_args: Vec<rusqlite::types::Value> = Vec::new();
        if let Some(mid) = mid_filter {
            d_where.push("machine_id = ?");
            d_args.push(rusqlite::types::Value::Text(mid.to_owned()));
        }
        if let Some(ref ag) = agent_filter {
            d_where.push("agent = ?");
            d_args.push(rusqlite::types::Value::Text(ag.clone()));
        }
        let d_sql = format!(
            "SELECT machine_id, agent, status, source, detail, diag_json
             FROM quota_diagnostics
             WHERE {}
             ORDER BY machine_id ASC, agent ASC",
            d_where.join(" AND ")
        );
        let mut d_stmt = conn.prepare(&d_sql)?;
        let d_rows = d_stmt.query_map(rusqlite::params_from_iter(d_args.iter()), |row| {
            let mid: String = row.get(0)?;
            let agent: String = row.get(1)?;
            let status_str: String = row.get(2)?;
            let source: String = row.get(3)?;
            let detail: String = row.get(4)?;
            let raw_json: String = row.get(5)?;
            let diag = serde_json::from_str::<QuotaDiagnostic>(&raw_json).unwrap_or_else(|_| {
                QuotaDiagnostic {
                    agent,
                    installed: false,
                    logged_in: false,
                    disabled: false,
                    source: (!source.is_empty()).then_some(source),
                    status: parse_quota_status(&status_str),
                    message: (!detail.is_empty()).then_some(detail),
                }
            });
            Ok((mid, diag))
        })?;
        let mut diagnostics: BTreeMap<String, Vec<QuotaDiagnostic>> = BTreeMap::new();
        for item in d_rows {
            let (mid, diag) = item?;
            diagnostics.entry(mid).or_default().push(diag);
        }

        Ok(QuotaListResponse {
            quotas,
            diagnostics,
        })
    }

    fn quota_window_usage(
        &self,
        req: &QuotaWindowUsageRequest,
    ) -> Result<QuotaWindowUsageResponse, StoreError> {
        let agent = req.agent.trim().to_ascii_lowercase();
        let req_acc = req
            .account_key
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .to_owned();
        let req_acc_opt = (!req_acc.is_empty()).then_some(req_acc.clone());

        if agent.is_empty() || req.buckets.is_empty() {
            return Ok(QuotaWindowUsageResponse {
                agent,
                account_key: req_acc_opt,
                buckets: Vec::new(),
            });
        }

        let now_ms = req
            .now_ms
            .filter(|&v| v > 0)
            .unwrap_or_else(now_timestamp_ms);
        let mut windows = Vec::with_capacity(req.buckets.len());
        let mut min_start = i64::MAX;
        let mut max_end = i64::MIN;
        let mut need_query = false;

        for b in &req.buckets {
            let w = resolve_quota_bucket_window(&agent, b, now_ms);
            if w.supported && !w.idle {
                if w.start_ms < min_start {
                    min_start = w.start_ms;
                }
                if w.end_ms > max_end {
                    max_end = w.end_ms;
                }
                need_query = true;
            }
            windows.push(w);
        }

        let conn = self.borrow_reader()?;
        let mut machine_set: HashSet<String> = req
            .machine_ids
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();

        if machine_set.is_empty()
            && !req_acc.is_empty()
            && !req_acc.eq_ignore_ascii_case("default")
        {
            let mut stmt = conn.prepare(
                "SELECT DISTINCT machine_id FROM quota_snapshots
                 WHERE agent = ?1 AND LOWER(account_key) = LOWER(?2)",
            )?;
            let rows = stmt.query_map(params![agent, req_acc], |row| row.get::<_, String>(0))?;
            for item in rows {
                let mid = item?;
                if !mid.trim().is_empty() {
                    machine_set.insert(mid.trim().to_owned());
                }
            }
        }

        // 检查设备上是否存在同一代理的其他显式账号，若存在其他账号则禁止把无账号标签事件盲目归入当前账号。
        let mut multi_account_machines: HashSet<String> = HashSet::new();
        if !req_acc.is_empty() && !req_acc.eq_ignore_ascii_case("default") {
            let mut stmt = conn.prepare(
                "SELECT DISTINCT machine_id FROM quota_snapshots
                 WHERE agent = ?1 AND account_key != 'default' AND LOWER(account_key) != LOWER(?2)",
            )?;
            let rows = stmt.query_map(params![agent, req_acc], |row| row.get::<_, String>(0))?;
            for item in rows {
                multi_account_machines.insert(item?);
            }
        }
        let fallback_machines: HashSet<String> = machine_set
            .iter()
            .filter(|m| !multi_account_machines.contains(m.as_str()))
            .cloned()
            .collect();

        let mut events = Vec::new();
        if need_query {
            let mut stmt = conn.prepare(
                "SELECT machine_id, account_key, model, response_model, occurred_at_ms,
                        input_tokens, output_tokens, reasoning_tokens,
                        cache_write_tokens, cache_write_1h_tokens, cache_read_tokens,
                        reported_cost_usd
                 FROM usage_events
                 WHERE agent = ?1 AND occurred_at_ms >= ?2 AND occurred_at_ms <= ?3",
            )?;
            let rows = stmt.query_map(params![agent, min_start, max_end], |row| {
                let rep_cost: Option<f64> = row.get(11)?;
                let mid: String = row.get(0)?;
                let acc: String = row.get(1)?;
                let model: String = row.get(2)?;
                let resp_model: String = row.get(3)?;
                Ok(UsageEvent {
                    dedupe_key: String::new(),
                    machine_id: Some(mid),
                    agent: agent.clone(),
                    account_key: (!acc.is_empty()).then_some(acc),
                    model: Some(model),
                    response_model: (!resp_model.is_empty()).then_some(resp_model),
                    thinking_level: None,
                    session_id: None,
                    parent_session_id: None,
                    session_title: None,
                    cwd: None,
                    occurred_at_ms: row.get(4)?,
                    input_tokens: row.get(5)?,
                    output_tokens: row.get(6)?,
                    reasoning_tokens: row.get(7)?,
                    cache_write_tokens: row.get(8)?,
                    cache_write_1h_tokens: row.get(9)?,
                    cache_read_tokens: row.get(10)?,
                    reported_cost_usd: rep_cost.filter(|&c| c > 0.0),
                    duration_ms: 0,
                    ttft_ms: 0,
                    streaming_ms: 0,
                    is_turn_start: false,
                })
            })?;
            for item in rows {
                events.push(item?);
            }
        }

        let mut cost_maps: Vec<HashMap<UsageCostKey, UsageCostBucket>> =
            (0..windows.len()).map(|_| HashMap::new()).collect();
        let mut exact_flags = vec![false; windows.len()];
        let mut fallback_flags = vec![false; windows.len()];

        for ev in &events {
            let ev_mid = ev.machine_id.as_deref().unwrap_or("");
            let ev_acc = ev.account_key.as_deref().unwrap_or("");
            let (matched, exact_acc, fallback) =
                match_quota_event_account(&req_acc, &fallback_machines, ev_mid, ev_acc);
            if !matched {
                continue;
            }
            for (i, w) in windows.iter().enumerate() {
                if !w.supported || w.idle {
                    continue;
                }
                if ev.occurred_at_ms < w.start_ms || ev.occurred_at_ms > w.end_ms {
                    continue;
                }
                if !match_quota_bucket_model(
                    &agent,
                    w.spec,
                    ev.model.as_deref().unwrap_or(""),
                    ev.response_model.as_deref().unwrap_or(""),
                ) {
                    continue;
                }
                if let Some(cmap) = cost_maps.get_mut(i) {
                    add_event_to_cost_map(cmap, ev);
                }
                if exact_acc {
                    if let Some(flag) = exact_flags.get_mut(i) {
                        *flag = true;
                    }
                }
                if fallback {
                    if let Some(flag) = fallback_flags.get_mut(i) {
                        *flag = true;
                    }
                }
            }
        }

        let lookup = |m: &str| self.lookup_price_cached(m);
        let mut out = Vec::with_capacity(windows.len());
        for (i, w) in windows.iter().enumerate() {
            let mut item = QuotaWindowBucketUsage {
                bucket_id: w.spec.id.clone(),
                window_start_ms: None,
                window_end_ms: None,
                supported: w.supported,
                real_usage: 0,
                input_tokens: 0,
                output_tokens: 0,
                reasoning_tokens: 0,
                cache_write_tokens: 0,
                cache_read_tokens: 0,
                estimated_cost_usd: None,
                priced: false,
                event_count: 0,
                account_matched: exact_flags.get(i).copied().unwrap_or(false),
                fallback_matched: fallback_flags.get(i).copied().unwrap_or(false),
            };
            if w.supported && !w.idle {
                item.window_start_ms = Some(w.start_ms);
                item.window_end_ms = Some(w.end_ms);
                if let Some(cmap) = cost_maps.get(i) {
                    if let Some(m) = finalize_metrics_from_cost_map(&lookup, cmap) {
                        item.real_usage = m.real_usage;
                        item.input_tokens = m.input_tokens;
                        item.output_tokens = m.output_tokens;
                        item.reasoning_tokens = m.reasoning_tokens;
                        item.cache_write_tokens = m.cache_write_tokens;
                        item.cache_read_tokens = m.cache_read_tokens;
                        item.estimated_cost_usd = m.estimated_cost_usd;
                        item.priced = m.priced;
                        item.event_count = m.event_count;
                    } else {
                        item.estimated_cost_usd = Some(0.0);
                        item.priced = true;
                    }
                }
            } else if w.supported && w.idle {
                item.estimated_cost_usd = Some(0.0);
                item.priced = true;
            }
            out.push(item);
        }

        Ok(QuotaWindowUsageResponse {
            agent,
            account_key: req_acc_opt,
            buckets: out,
        })
    }
}
