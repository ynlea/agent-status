//! Phase 2 CLI / SQLite / RPC 订阅额度探针：`amp`、`kiro` 与 `grok`。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use chrono::{DateTime, Datelike, NaiveDate, Utc};
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{AgentQuotaSnapshot, QuotaBucket, QuotaStatus, QuotaWindowKind};
use regex::Regex;
use reqwest::Method;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::quota_common::{
    classify_window_by_minutes, extract_jwt_email, extract_jwt_subject, float_val_ok,
    id_string_field, make_bucket_from_remaining, make_bucket_from_used, parse_flex_time_ms,
    parse_num, resolve_quota_account, run_safe_command, strip_ansi, QuotaFetchEnv,
};
use crate::quotas::{
    add_calendar_months_ms, diag_only_outcome, first_non_empty_str, make_diag, make_snapshot,
    non_empty_opt, object_field, parse_flex_str_ms, reportable_outcome, CommandRunner,
    EnvQuotaProbe,
};
use crate::usage_common::{first_str, open_readonly_sqlite};
use crate::{BoxFuture, QuotaProbeOutcome};

// ==================== 4. Sourcegraph Amp ====================

#[derive(Default)]
pub struct AmpQuotaProbe {
    pub(crate) run_cmd: Option<CommandRunner>,
    pub(crate) api_endpoint: Option<String>,
}

#[derive(Default, Deserialize)]
struct AmpApiResponse {
    #[serde(default)]
    result: AmpApiResult,
    #[serde(default, rename = "displayText")]
    display_text: String,
}

#[derive(Default, Deserialize)]
struct AmpApiResult {
    #[serde(default, rename = "displayText")]
    display_text: String,
}

impl EnvQuotaProbe for AmpQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "amp"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let bin = env.look_path("amp");
            let api_key = env.env_var("AMP_API_KEY").unwrap_or_default();

            // 1) 优先调用本机 amp usage 命令（不触碰本地私密凭据）。
            if let Some(ref bin_path) = bin {
                let cmd_res = if let Some(runner) = &self.run_cmd {
                    runner(bin_path, &["usage"]).await
                } else {
                    run_safe_command(bin_path, &["usage"], None, Duration::from_secs(15), &[]).await
                };
                if let Ok(out) = cmd_res {
                    let stdout_text = String::from_utf8_lossy(&out.stdout);
                    if out.success && !stdout_text.trim().is_empty() {
                        if let Some(mut snap) = parse_amp_display_text(&stdout_text, now_ms) {
                            snap.source = String::from("cli");
                            return reportable_outcome(
                                snap,
                                make_diag("amp", true, true, Some("cli"), QuotaStatus::Ok, None),
                                None,
                            );
                        }
                    }
                    let combined = format!(
                        "{stdout_text}\n{}",
                        String::from_utf8_lossy(&out.stderr)
                    )
                    .to_ascii_lowercase();
                    if (combined.contains("sign in")
                        || combined.contains("not logged in")
                        || combined.contains("amp login"))
                        && api_key.is_empty()
                    {
                        return diag_only_outcome(
                            make_diag(
                                "amp",
                                true,
                                false,
                                Some("cli"),
                                QuotaStatus::NotLoggedIn,
                                Some("Amp CLI 未登录"),
                            ),
                            None,
                        );
                    }
                }
            }

            // 2) 配置了 AMP_API_KEY 时直连内部余额查询接口。
            if !api_key.is_empty() {
                let endpoint = self
                    .api_endpoint
                    .as_deref()
                    .unwrap_or("https://ampcode.com/api/internal?userDisplayBalanceInfo");
                let auth_hdr = format!("Bearer {api_key}");
                if let Ok(resp) = env
                    .http_do_request(
                        Method::POST,
                        endpoint,
                        &[
                            ("Authorization", auth_hdr.as_str()),
                            ("Accept", "application/json"),
                            ("Content-Type", "application/json"),
                        ],
                        Some(b"{}"),
                        None,
                    )
                    .await
                {
                    if resp.status == 200 {
                        let doc: AmpApiResponse =
                            serde_json::from_slice(&resp.body).unwrap_or_default();
                        let raw_body = String::from_utf8_lossy(&resp.body);
                        let txt = first_non_empty_str(&[
                            &doc.result.display_text,
                            &doc.display_text,
                            &raw_body,
                        ]);
                        if let Some(mut snap) = parse_amp_display_text(txt, now_ms) {
                            if snap.account_key.is_empty() || snap.account_key == "default" {
                                let (k, l) = resolve_quota_account("amp", "", "", "", &api_key);
                                snap.account_key = k;
                                snap.account_label = non_empty_opt(&l);
                            }
                            snap.source = String::from("api");
                            return reportable_outcome(
                                snap,
                                make_diag("amp", true, true, Some("api"), QuotaStatus::Ok, None),
                                None,
                            );
                        }
                    } else if resp.status == 401 || resp.status == 403 {
                        let (acc_key, acc_label) =
                            resolve_quota_account("amp", "", "", "", &api_key);
                        let snap = make_snapshot(
                            "amp",
                            acc_key,
                            acc_label,
                            "",
                            "api",
                            QuotaStatus::AuthExpired,
                            Some("Amp 访问令牌已失效"),
                            Vec::new(),
                            now_ms,
                            now_ms,
                        );
                        return reportable_outcome(
                            snap,
                            make_diag(
                                "amp",
                                true,
                                false,
                                Some("api"),
                                QuotaStatus::AuthExpired,
                                Some("Amp 令牌无效或已过期"),
                            ),
                            None,
                        );
                    } else if resp.status == 429 {
                        return diag_only_outcome(
                            make_diag(
                                "amp",
                                true,
                                true,
                                Some("api"),
                                QuotaStatus::RateLimited,
                                Some("Amp 接口限流"),
                            ),
                            resp.retry_after(now_ms),
                        );
                    }
                }
            }

            if bin.is_none() {
                return diag_only_outcome(
                    make_diag(
                        "amp",
                        false,
                        false,
                        None,
                        QuotaStatus::NotInstalled,
                        Some("未检测到 amp 命令"),
                    ),
                    None,
                );
            }
            diag_only_outcome(
                make_diag(
                    "amp",
                    true,
                    false,
                    Some("cli"),
                    QuotaStatus::NotLoggedIn,
                    Some("Amp 未检测到有效额度"),
                ),
                None,
            )
        })
    }
}

struct AmpRegexSet {
    signed_in: Option<&'static Regex>,
    free_dollar: Option<&'static Regex>,
    free_pct: Option<&'static Regex>,
    tier: Option<&'static Regex>,
    period: Option<&'static Regex>,
    sub_legacy: Option<&'static Regex>,
    ind_credit: Option<&'static Regex>,
}

fn amp_regexes() -> AmpRegexSet {
    static SIGNED_IN: OnceLock<Option<Regex>> = OnceLock::new();
    static FREE_DOLLAR: OnceLock<Option<Regex>> = OnceLock::new();
    static FREE_PCT: OnceLock<Option<Regex>> = OnceLock::new();
    static TIER: OnceLock<Option<Regex>> = OnceLock::new();
    static PERIOD: OnceLock<Option<Regex>> = OnceLock::new();
    static SUB_LEGACY: OnceLock<Option<Regex>> = OnceLock::new();
    static IND_CREDIT: OnceLock<Option<Regex>> = OnceLock::new();

    AmpRegexSet {
        signed_in: SIGNED_IN
            .get_or_init(|| {
                Regex::new(r"(?im)^\s*Signed in as\s+([^\s(]+)(?:\s+\(([^\r\n)]+)\))?\s*$").ok()
            })
            .as_ref(),
        free_dollar: FREE_DOLLAR
            .get_or_init(|| {
                Regex::new(r"(?im)^\s*Amp Free:\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s*/\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s+remaining").ok()
            })
            .as_ref(),
        free_pct: FREE_PCT
            .get_or_init(|| {
                Regex::new(r"(?im)^\s*Amp Free:\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*%\s+remaining").ok()
            })
            .as_ref(),
        tier: TIER
            .get_or_init(|| {
                Regex::new(r"(?im)^\s*Amp\s+([^\r\n]+?)\s+Tier:\s*agent\s+usage\s+\$([0-9][0-9,]*(?:\.[0-9]+)?)\s+of\s+\$([0-9][0-9,]*(?:\.[0-9]+)?)\s+remaining\b([^\r\n]*?)resets\s+upon\s+renewal\s+in\s+([0-9][0-9,]*)\s+(days?|months?)\b").ok()
            })
            .as_ref(),
        period: PERIOD
            .get_or_init(|| {
                Regex::new(r"\bperiod\s+(\d{4}-\d{2}-\d{2})\s+to\s+(\d{4}-\d{2}-\d{2})\b").ok()
            })
            .as_ref(),
        sub_legacy: SUB_LEGACY
            .get_or_init(|| {
                Regex::new(r"(?im)^\s*(?:Amp\s+)?(.+?)\s+Subscription:\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*%\s+other\s+usage\s+and\s+([0-9][0-9,]*(?:\.[0-9]+)?)\s*%\s+orb\s+usage\s+remaining\s*-\s*resets\s+upon\s+renewal\s+in\s+([0-9][0-9,]*)\s+(days?|months?)").ok()
            })
            .as_ref(),
        ind_credit: IND_CREDIT
            .get_or_init(|| {
                Regex::new(r"(?im)^\s*Individual credits:\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s+remaining").ok()
            })
            .as_ref(),
    }
}

pub fn parse_amp_display_text(raw: &str, now_ms: TimestampMs) -> Option<AgentQuotaSnapshot> {
    let text = strip_ansi(raw).replace("**", "");
    let re = amp_regexes();

    let acc_email = re
        .signed_in
        .and_then(|r| r.captures(&text))
        .and_then(|caps| caps.get(1))
        .map(|m| m.as_str().trim().to_owned())
        .unwrap_or_default();

    let mut plan_tier = String::new();
    let mut buckets = Vec::new();

    if let Some(caps) = re.tier.and_then(|r| r.captures(&text)) {
        if let (Some(pt), Some(rem_s), Some(lim_s), Some(mid), Some(cnt_s), Some(unit_s)) = (
            caps.get(1).map(|m| m.as_str().trim()),
            caps.get(2).map(|m| m.as_str()),
            caps.get(3).map(|m| m.as_str()),
            caps.get(4).map(|m| m.as_str()),
            caps.get(5).map(|m| m.as_str()),
            caps.get(6).map(|m| m.as_str()),
        ) {
            plan_tier = pt.to_owned();
            if let (Some(rem), Some(lim)) = (parse_num(rem_s), parse_num(lim_s)) {
                if lim > 0.0 {
                    let mut resets_at = re
                        .period
                        .and_then(|r| r.captures(mid))
                        .and_then(|pm| pm.get(2))
                        .and_then(|m| parse_flex_str_ms(m.as_str()));
                    if resets_at.is_none() {
                        resets_at = compute_amp_renewal_ms(now_ms, cnt_s, unit_s);
                    }
                    let mut b = make_bucket_from_remaining(
                        "amp-tier-agent",
                        non_empty_opt(&plan_tier),
                        "Monthly Agent",
                        QuotaWindowKind::Monthly,
                        43200,
                        (rem / lim) * 100.0,
                        resets_at,
                        Some(format!("renews in {cnt_s} {unit_s}")),
                    );
                    b.used_value = Some((lim - rem).max(0.0));
                    b.limit_value = Some(lim);
                    b.unit = Some(String::from("USD"));
                    buckets.push(b);
                }
            }
        }
    } else if let Some(caps) = re.sub_legacy.and_then(|r| r.captures(&text)) {
        if let (Some(pt), Some(other_s), Some(orb_s), Some(cnt_s), Some(unit_s)) = (
            caps.get(1).map(|m| m.as_str().trim()),
            caps.get(2).map(|m| m.as_str()),
            caps.get(3).map(|m| m.as_str()),
            caps.get(4).map(|m| m.as_str()),
            caps.get(5).map(|m| m.as_str()),
        ) {
            plan_tier = pt.to_owned();
            let resets_at = compute_amp_renewal_ms(now_ms, cnt_s, unit_s);
            if let Some(other_rem) = parse_num(other_s) {
                buckets.push(make_bucket_from_remaining(
                    "amp-sub-other",
                    non_empty_opt(&plan_tier),
                    "Agent Usage",
                    QuotaWindowKind::Monthly,
                    43200,
                    other_rem,
                    resets_at,
                    None,
                ));
            }
            if let Some(orb_rem) = parse_num(orb_s) {
                buckets.push(make_bucket_from_remaining(
                    "amp-sub-orb",
                    non_empty_opt(&plan_tier),
                    "Orb Usage",
                    QuotaWindowKind::Monthly,
                    43200,
                    orb_rem,
                    resets_at,
                    None,
                ));
            }
        }
    }

    if let Some(caps) = re.free_dollar.and_then(|r| r.captures(&text)) {
        if let (Some(rem), Some(lim)) = (
            caps.get(1).and_then(|m| parse_num(m.as_str())),
            caps.get(2).and_then(|m| parse_num(m.as_str())),
        ) {
            if lim > 0.0 {
                let mut b = make_bucket_from_remaining(
                    "amp-free",
                    None,
                    "Amp Free",
                    QuotaWindowKind::Daily,
                    1440,
                    (rem / lim) * 100.0,
                    None,
                    Some(String::from("resets daily")),
                );
                b.used_value = Some((lim - rem).max(0.0));
                b.limit_value = Some(lim);
                b.unit = Some(String::from("USD"));
                buckets.push(b);
            }
        }
    } else if let Some(caps) = re.free_pct.and_then(|r| r.captures(&text)) {
        if let Some(rem) = caps.get(1).and_then(|m| parse_num(m.as_str())) {
            buckets.push(make_bucket_from_remaining(
                "amp-free",
                None,
                "Amp Free",
                QuotaWindowKind::Daily,
                1440,
                rem,
                None,
                Some(String::from("resets daily")),
            ));
        }
    }

    if buckets.is_empty() {
        if let Some(caps) = re.ind_credit.and_then(|r| r.captures(&text)) {
            if let Some(rem) = caps.get(1).and_then(|m| parse_num(m.as_str())) {
                buckets.push(QuotaBucket {
                    id: String::from("amp-credits"),
                    group: None,
                    label: String::from("Individual Credits"),
                    window: QuotaWindowKind::Credits,
                    window_minutes: None,
                    remaining_pct: None,
                    used_pct: None,
                    used_value: None,
                    limit_value: Some(rem),
                    unit: Some(String::from("USD")),
                    resets_at_ms: None,
                    reset_text: Some(format!("${rem:.2} remaining")),
                    idle: false,
                });
            }
        }
    }

    if buckets.is_empty() {
        return None;
    }

    let (acc_key, acc_label) = resolve_quota_account("amp", "", &acc_email, "", "");
    let eff_plan = first_non_empty_str(&[&plan_tier, "Amp"]);
    Some(make_snapshot(
        "amp",
        acc_key,
        acc_label,
        eff_plan,
        "",
        QuotaStatus::Ok,
        None,
        buckets,
        now_ms,
        now_ms,
    ))
}

fn compute_amp_renewal_ms(now_ms: TimestampMs, cnt_s: &str, unit_s: &str) -> Option<TimestampMs> {
    let cnt = parse_num(cnt_s)?;
    if cnt <= 0.0 {
        return None;
    }
    let unit = unit_s.to_ascii_lowercase();
    if unit.starts_with("month") {
        let months = u32::try_from(cnt as i64).ok()?;
        Some(add_calendar_months_ms(now_ms, months))
    } else {
        let add_ms = (cnt * 86_400_000.0) as i64;
        Some(now_ms.saturating_add(add_ms))
    }
}

// ==================== 5. AWS Kiro ====================

#[derive(Default)]
pub struct KiroQuotaProbe {
    pub(crate) run_cmd: Option<CommandRunner>,
    pub(crate) api_endpoint: Option<String>,
}

pub fn kiro_db_paths(env: &QuotaFetchEnv) -> Vec<PathBuf> {
    let mut out = Vec::with_capacity(4);
    let home = env.home();
    if cfg!(target_os = "macos") {
        if let Some(ref h) = home {
            out.push(
                h.join("Library")
                    .join("Application Support")
                    .join("kiro-cli")
                    .join("data.sqlite3"),
            );
        }
    }
    if cfg!(target_os = "windows") {
        if let Some(la) = env.env_var("LOCALAPPDATA") {
            out.push(PathBuf::from(la).join("kiro-cli").join("data.sqlite3"));
        }
    }
    if let Some(xdg) = env.env_var("XDG_DATA_HOME") {
        out.push(PathBuf::from(xdg).join("kiro-cli").join("data.sqlite3"));
    }
    if let Some(h) = home {
        out.push(
            h.join(".local")
                .join("share")
                .join("kiro-cli")
                .join("data.sqlite3"),
        );
    }
    out
}

/// 只读查询 `kiro-cli` SQLite 中的 OAuth 令牌与 profile ARN（刻意保留上游 `kirocli:odic:token` 拼写）。
pub fn read_kiro_local_creds(paths: &[PathBuf]) -> (String, String, bool) {
    let mut db_found = false;
    for path in paths {
        if !fs::metadata(path).is_ok_and(|m| m.is_file()) {
            continue;
        }
        db_found = true;
        let Ok(conn) = open_readonly_sqlite(path) else {
            continue;
        };

        let mut token = String::new();
        // kiro-cli 上游在 auth_kv 表中真实落盘的键名就是 "kirocli:odic:token"（并非 oidc），绝不可改动。
        for key in ["kirocli:odic:token", "kirocli:social:token"] {
            let raw_res: Result<String, _> =
                conn.query_row("SELECT value FROM auth_kv WHERE key = ?1", [key], |row| {
                    row.get(0)
                });
            if let Ok(raw) = raw_res {
                if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(&raw) {
                    if let Some(tok) = first_str(&m, &["access_token"]) {
                        token = tok;
                        break;
                    }
                }
            }
        }

        let mut profile_arn = String::new();
        let prof_res: Result<String, _> = conn.query_row(
            "SELECT value FROM state WHERE key = 'api.codewhisperer.profile'",
            [],
            |row| row.get(0),
        );
        if let Ok(raw) = prof_res {
            if let Ok(Value::Object(pm)) = serde_json::from_str::<Value>(&raw) {
                if let Some(arn) = first_str(&pm, &["arn"]) {
                    profile_arn = arn;
                }
            }
        }

        if !token.is_empty() {
            return (token, profile_arn, true);
        }
    }
    (String::new(), String::new(), db_found)
}

pub fn kiro_endpoint_for_arn(arn: &str) -> Option<&'static str> {
    let trimmed = arn.trim();
    if trimmed.is_empty() {
        return Some("https://codewhisperer.us-east-1.amazonaws.com/");
    }
    let parts: Vec<&str> = trimmed.split(':').collect();
    match parts.get(3).copied() {
        Some("us-east-1") => Some("https://codewhisperer.us-east-1.amazonaws.com/"),
        Some("eu-central-1") => Some("https://q.eu-central-1.amazonaws.com/"),
        _ => None,
    }
}

impl KiroQuotaProbe {
    async fn query_whoami(&self, bin: &Path) -> (String, String) {
        let cmd_res = if let Some(runner) = &self.run_cmd {
            runner(bin, &["whoami"]).await
        } else {
            run_safe_command(bin, &["whoami"], None, Duration::from_secs(5), &[]).await
        };
        let Ok(out) = cmd_res else {
            return (String::new(), String::new());
        };
        if !out.success {
            return (String::new(), String::new());
        }
        let text = String::from_utf8_lossy(&out.stdout);
        if text.trim().is_empty() {
            return (String::new(), String::new());
        }
        parse_kiro_whoami_text(&text)
    }
}

impl EnvQuotaProbe for KiroQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "kiro"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let bin = env.look_path("kiro-cli");
            let db_paths = kiro_db_paths(env);
            let (token, profile_arn, db_found) =
                tokio::task::spawn_blocking(move || read_kiro_local_creds(&db_paths))
                    .await
                    .unwrap_or_else(|_| (String::new(), String::new(), false));
            let installed = bin.is_some() || db_found;

            // 1) 优先走只读 SQLite 令牌直连 CodeWhisperer GetUsageLimits（避免 CLI 创建空会话）。
            if !token.is_empty() {
                let endpoint = self
                    .api_endpoint
                    .as_deref()
                    .or_else(|| kiro_endpoint_for_arn(&profile_arn));
                if let Some(ep) = endpoint {
                    let body_vec = if profile_arn.is_empty() {
                        b"{}".to_vec()
                    } else {
                        serde_json::to_vec(&json!({ "profileArn": profile_arn }))
                            .unwrap_or_else(|_| b"{}".to_vec())
                    };
                    let auth_hdr = format!("Bearer {token}");
                    if let Ok(resp) = env
                        .http_do_request(
                            Method::POST,
                            ep,
                            &[
                                ("Authorization", auth_hdr.as_str()),
                                ("X-Amz-Target", "AmazonCodeWhispererService.GetUsageLimits"),
                                ("Content-Type", "application/x-amz-json-1.0"),
                                ("Accept", "application/json"),
                            ],
                            Some(&body_vec),
                            None,
                        )
                        .await
                    {
                        if resp.status == 200 {
                            if let Some(mut snap) = parse_kiro_usage_limits_json(&resp.body, now_ms)
                            {
                                if snap.account_label.is_none() {
                                    if let Some(ref bin_path) = bin {
                                        let (w_email, w_user) = self.query_whoami(bin_path).await;
                                        if !w_email.is_empty() || !w_user.is_empty() {
                                            let (k, l) = resolve_quota_account(
                                                "kiro",
                                                &w_email,
                                                &w_user,
                                                &profile_arn,
                                                &token,
                                            );
                                            snap.account_key = k;
                                            snap.account_label = non_empty_opt(&l);
                                        }
                                    }
                                }
                                if snap.account_key.is_empty() || snap.account_key == "default" {
                                    let (k, l) = resolve_quota_account(
                                        "kiro",
                                        "",
                                        "",
                                        &profile_arn,
                                        &token,
                                    );
                                    snap.account_key = k;
                                    snap.account_label = non_empty_opt(&l);
                                }
                                return reportable_outcome(
                                    snap,
                                    make_diag(
                                        "kiro",
                                        true,
                                        true,
                                        Some("api"),
                                        QuotaStatus::Ok,
                                        None,
                                    ),
                                    None,
                                );
                            }
                        } else if resp.status == 429 {
                            let (acc_key, acc_label) =
                                resolve_quota_account("kiro", "", "", &profile_arn, &token);
                            let snap = make_snapshot(
                                "kiro",
                                acc_key,
                                acc_label,
                                "",
                                "api",
                                QuotaStatus::RateLimited,
                                Some("Kiro 额度接口限流"),
                                Vec::new(),
                                now_ms,
                                now_ms,
                            );
                            return reportable_outcome(
                                snap,
                                make_diag(
                                    "kiro",
                                    true,
                                    true,
                                    Some("api"),
                                    QuotaStatus::RateLimited,
                                    Some("Kiro 接口限流"),
                                ),
                                resp.retry_after(now_ms),
                            );
                        }
                    }
                }
            }

            // 2) 备用：调用 kiro-cli chat --no-interactive /usage --v2（兼容无 --v2 旧版）。
            if let Some(ref bin_path) = bin {
                let first = if let Some(runner) = &self.run_cmd {
                    runner(bin_path, &["chat", "--no-interactive", "/usage", "--v2"]).await
                } else {
                    run_safe_command(
                        bin_path,
                        &["chat", "--no-interactive", "/usage", "--v2"],
                        None,
                        Duration::from_secs(20),
                        &[],
                    )
                    .await
                };

                let retry_without_v2 = first.as_ref().is_ok_and(|out| {
                    !out.success
                        && String::from_utf8_lossy(&out.stderr)
                            .to_ascii_lowercase()
                            .contains("--v2")
                });
                let final_res = if retry_without_v2 {
                    if let Some(runner) = &self.run_cmd {
                        runner(bin_path, &["chat", "--no-interactive", "/usage"]).await
                    } else {
                        run_safe_command(
                            bin_path,
                            &["chat", "--no-interactive", "/usage"],
                            None,
                            Duration::from_secs(20),
                            &[],
                        )
                        .await
                    }
                } else {
                    first
                };

                if let Ok(out) = final_res {
                    let stdout_text = String::from_utf8_lossy(&out.stdout);
                    if out.success {
                        if let Some(mut snap) = parse_kiro_cli_text(&stdout_text, now_ms) {
                            let (w_email, w_user) = self.query_whoami(bin_path).await;
                            let (k, l) = resolve_quota_account(
                                "kiro",
                                &w_email,
                                &w_user,
                                &profile_arn,
                                &token,
                            );
                            snap.account_key = k;
                            snap.account_label = non_empty_opt(&l);
                            return reportable_outcome(
                                snap,
                                make_diag("kiro", true, true, Some("cli"), QuotaStatus::Ok, None),
                                None,
                            );
                        }
                    }
                    let low = format!(
                        "{stdout_text}\n{}",
                        String::from_utf8_lossy(&out.stderr)
                    )
                    .to_ascii_lowercase();
                    if low.contains("not logged in")
                        || low.contains("kiro-cli login")
                        || low.contains("authenticate")
                    {
                        return diag_only_outcome(
                            make_diag(
                                "kiro",
                                true,
                                false,
                                Some("cli"),
                                QuotaStatus::NotLoggedIn,
                                Some("Kiro CLI 未登录"),
                            ),
                            None,
                        );
                    }
                }
            }

            if !installed {
                return diag_only_outcome(
                    make_diag(
                        "kiro",
                        false,
                        false,
                        None,
                        QuotaStatus::NotInstalled,
                        Some("未检测到 kiro-cli"),
                    ),
                    None,
                );
            }
            diag_only_outcome(
                make_diag(
                    "kiro",
                    true,
                    false,
                    None,
                    QuotaStatus::NotLoggedIn,
                    Some("未检测到 Kiro 登录态"),
                ),
                None,
            )
        })
    }
}

pub fn parse_kiro_usage_limits_json(
    raw: &[u8],
    now_ms: TimestampMs,
) -> Option<AgentQuotaSnapshot> {
    let Value::Object(doc) = serde_json::from_slice::<Value>(raw).ok()? else {
        return None;
    };
    let list = doc.get("usageBreakdownList").and_then(Value::as_array)?;
    let resets_at = doc.get("nextDateReset").and_then(parse_flex_time_ms);
    let mut buckets = Vec::new();

    for item in list {
        let Some(m) = item.as_object() else {
            continue;
        };
        let limit = float_val_ok(m, "usageLimitWithPrecision")
            .or_else(|| float_val_ok(m, "usageLimit"));
        let used_total = float_val_ok(m, "currentUsageWithPrecision")
            .or_else(|| float_val_ok(m, "currentUsage"))
            .unwrap_or(0.0);
        let mut overage_used = float_val_ok(m, "currentOveragesWithPrecision").unwrap_or(0.0);
        if overage_used == 0.0 {
            overage_used = float_val_ok(m, "currentOverages").unwrap_or(0.0);
        }
        // 必须扣除超额用量，避免超额额度被重复计入基础套餐进度条。
        let plan_used = (used_total - overage_used).max(0.0);
        if let Some(lim) = limit {
            if lim > 0.0 {
                let mut b = make_bucket_from_used(
                    "kiro-monthly",
                    None,
                    "Monthly Credits",
                    QuotaWindowKind::Monthly,
                    43200,
                    (plan_used / lim) * 100.0,
                    resets_at,
                    None,
                );
                b.used_value = Some(plan_used);
                b.limit_value = Some(lim);
                b.unit = Some(String::from("credits"));
                buckets.push(b);
            }
        }
        if let Some(cap_val) = float_val_ok(m, "overageCapWithPrecision") {
            if cap_val > 0.0 && overage_used > 0.0 {
                let mut ob = make_bucket_from_used(
                    "kiro-overage",
                    None,
                    "Overage Credits",
                    QuotaWindowKind::Monthly,
                    43200,
                    (overage_used / cap_val) * 100.0,
                    resets_at,
                    None,
                );
                ob.used_value = Some(overage_used);
                ob.limit_value = Some(cap_val);
                ob.unit = Some(String::from("credits"));
                buckets.push(ob);
            }
        }
        if let Some(bonuses) = m.get("bonuses").and_then(Value::as_array) {
            for (idx, bi) in bonuses.iter().enumerate() {
                let Some(bm) = bi.as_object() else {
                    continue;
                };
                let exp = bm.get("expiresAt").and_then(parse_flex_time_ms);
                if exp.is_some_and(|e| e < now_ms) {
                    continue;
                }
                if let Some(b_lim) = float_val_ok(bm, "usageLimit") {
                    if b_lim > 0.0 {
                        let b_used = float_val_ok(bm, "currentUsage").unwrap_or(0.0);
                        let label = first_str(bm, &["displayName"])
                            .unwrap_or_else(|| String::from("Bonus Credits"));
                        let mut bb = make_bucket_from_used(
                            format!("kiro-bonus-{idx}"),
                            None,
                            label,
                            QuotaWindowKind::Credits,
                            0,
                            (b_used / b_lim) * 100.0,
                            exp,
                            None,
                        );
                        bb.used_value = Some(b_used);
                        bb.limit_value = Some(b_lim);
                        bb.unit = Some(String::from("credits"));
                        buckets.push(bb);
                        break;
                    }
                }
            }
        }
    }

    if buckets.is_empty() {
        return None;
    }

    let sub = object_field(&doc, "subscriptionInfo");
    let plan_tier = sub
        .and_then(|s| first_str(s, &["subscriptionTitle"]))
        .or_else(|| first_str(&doc, &["subscriptionTitle"]))
        .unwrap_or_else(|| String::from("Kiro"));

    let user_info = object_field(&doc, "userInfo").or_else(|| object_field(&doc, "user_info"));
    let email = user_info
        .and_then(|u| first_str(u, &["email"]))
        .unwrap_or_default();
    let user_id = user_info
        .and_then(|u| id_string_field(u, &["userId", "user_id"]))
        .unwrap_or_default();
    let (acc_key, acc_label) = resolve_quota_account("kiro", &email, "", &user_id, "");

    Some(make_snapshot(
        "kiro",
        acc_key,
        acc_label,
        &plan_tier,
        "api",
        QuotaStatus::Ok,
        None,
        buckets,
        now_ms,
        now_ms,
    ))
}

pub fn parse_kiro_whoami_text(raw: &str) -> (String, String) {
    static EMAIL_RE: OnceLock<Option<Regex>> = OnceLock::new();
    static USER_RE: OnceLock<Option<Regex>> = OnceLock::new();

    let text = strip_ansi(raw);
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return (String::new(), String::new());
    }
    if let Some(re) = EMAIL_RE
        .get_or_init(|| Regex::new(r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}").ok())
        .as_ref()
    {
        if let Some(m) = re.find(trimmed) {
            return (m.as_str().trim().to_owned(), String::new());
        }
    }
    if let Some(re) = USER_RE
        .get_or_init(|| {
            Regex::new(r"(?im)^\s*(?:username|user|account|identity)\s*[:=]\s*([^\s\r\n]+)").ok()
        })
        .as_ref()
    {
        if let Some(m) = re.captures(trimmed).and_then(|c| c.get(1)) {
            return (String::new(), m.as_str().trim().to_owned());
        }
    }
    (String::new(), String::new())
}

pub fn parse_kiro_cli_text(raw: &str, now_ms: TimestampMs) -> Option<AgentQuotaSnapshot> {
    static PLAN_RE: OnceLock<Option<Regex>> = OnceLock::new();
    static BAR_PCT_RE: OnceLock<Option<Regex>> = OnceLock::new();
    static COVERED_RE: OnceLock<Option<Regex>> = OnceLock::new();
    static BONUS_RE: OnceLock<Option<Regex>> = OnceLock::new();

    let text = strip_ansi(raw);
    let plan = PLAN_RE
        .get_or_init(|| Regex::new(r"(?im)(?:Plan:\s*|\|\s*)(KIRO[^\r\n|┃]*)").ok())
        .as_ref()
        .and_then(|re| re.captures(&text))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str().trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| String::from("Kiro"));

    let mut buckets = Vec::new();
    if let Some(caps) = BAR_PCT_RE
        .get_or_init(|| Regex::new(r"([0-9]+(?:\.[0-9]+)?)\s*%\s*\(resets on\s+(\d{2}/\d{2})\)").ok())
        .as_ref()
        .and_then(|re| re.captures(&text))
    {
        if let (Some(pct), Some(md_str)) = (
            caps.get(1).and_then(|m| parse_num(m.as_str())),
            caps.get(2).map(|m| m.as_str()),
        ) {
            let resets_at = parse_mm_dd_next_utc_ms(md_str, now_ms);
            let mut b = make_bucket_from_used(
                "kiro-monthly",
                None,
                "Monthly Credits",
                QuotaWindowKind::Monthly,
                43200,
                pct,
                resets_at,
                Some(format!("resets on {md_str}")),
            );
            if let Some(cm) = COVERED_RE
                .get_or_init(|| {
                    Regex::new(r"(?i)\(([0-9.,]+)\s+of\s+([0-9.,]+)\s+covered in plan\)").ok()
                })
                .as_ref()
                .and_then(|re| re.captures(&text))
            {
                if let Some(u) = cm.get(1).and_then(|m| parse_num(m.as_str())) {
                    b.used_value = Some(u);
                }
                if let Some(l) = cm.get(2).and_then(|m| parse_num(m.as_str())) {
                    b.limit_value = Some(l);
                }
                b.unit = Some(String::from("credits"));
            }
            buckets.push(b);
        }
    }

    if let Some(caps) = BONUS_RE
        .get_or_init(|| Regex::new(r"(?i)([0-9.,]+)\s*/\s*([0-9.,]+)\s+credits used").ok())
        .as_ref()
        .and_then(|re| re.captures(&text))
    {
        if let (Some(u), Some(l)) = (
            caps.get(1).and_then(|m| parse_num(m.as_str())),
            caps.get(2).and_then(|m| parse_num(m.as_str())),
        ) {
            if l > 0.0 {
                let mut b = make_bucket_from_used(
                    "kiro-bonus",
                    None,
                    "Bonus Credits",
                    QuotaWindowKind::Credits,
                    0,
                    (u / l) * 100.0,
                    None,
                    None,
                );
                b.used_value = Some(u);
                b.limit_value = Some(l);
                b.unit = Some(String::from("credits"));
                buckets.push(b);
            }
        }
    }

    if buckets.is_empty() {
        return None;
    }

    Some(make_snapshot(
        "kiro",
        String::from("default"),
        String::new(),
        &plan,
        "cli",
        QuotaStatus::Ok,
        None,
        buckets,
        now_ms,
        now_ms,
    ))
}

fn parse_mm_dd_next_utc_ms(mm_dd: &str, now_ms: TimestampMs) -> Option<TimestampMs> {
    let (m_str, d_str) = mm_dd.split_once('/')?;
    let month: u32 = m_str.parse().ok()?;
    let day: u32 = d_str.parse().ok()?;
    let now_dt = DateTime::<Utc>::from_timestamp_millis(now_ms)?;
    let year = now_dt.year();
    let cand_date = NaiveDate::from_ymd_opt(year, month, day)?;
    let cand_ms = cand_date.and_hms_opt(0, 0, 0)?.and_utc().timestamp_millis();
    if cand_ms > now_ms {
        Some(cand_ms)
    } else {
        NaiveDate::from_ymd_opt(year + 1, month, day)
            .and_then(|d| d.and_hms_opt(0, 0, 0))
            .map(|dt| dt.and_utc().timestamp_millis())
    }
}

// ==================== 6. Grok Build CLI (SuperGrok) ====================

pub(crate) type GrokRpcRunner =
    Arc<dyn Fn(&Path) -> BoxFuture<'static, Result<Vec<u8>, String>> + Send + Sync>;

#[derive(Default)]
pub struct GrokQuotaProbe {
    pub(crate) run_rpc: Option<GrokRpcRunner>,
    pub(crate) api_endpoint: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct GrokAuthCreds {
    pub token: String,
    pub email: String,
    pub user_id: String,
    pub plan_hint: String,
    pub expired: bool,
}

pub(crate) fn resolve_grok_auth_path(env: &QuotaFetchEnv) -> Option<PathBuf> {
    if let Some(h) = env.env_var("GROK_HOME") {
        return Some(PathBuf::from(h).join("auth.json"));
    }
    env.home().map(|h| h.join(".grok").join("auth.json"))
}

pub(crate) fn read_grok_auth_file(path: &Path, now_ms: TimestampMs) -> Option<GrokAuthCreds> {
    let raw = fs::read(path).ok()?;
    let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
        return None;
    };
    let entry = doc
        .iter()
        .find_map(|(k, v)| k.starts_with("https://auth.x.ai").then(|| v.as_object()).flatten())
        .or_else(|| object_field(&doc, "https://accounts.x.ai/sign-in"))?;

    let token = first_str(entry, &["key"])?;
    let email = first_str(entry, &["email"])
        .or_else(|| extract_jwt_email(&token))
        .unwrap_or_default();
    let user_id = id_string_field(entry, &["user_id", "userId", "account_id", "sub"])
        .or_else(|| extract_jwt_subject(&token))
        .unwrap_or_default();
    let plan_hint = first_str(entry, &["auth_mode"]).unwrap_or_default();
    let expired = entry
        .get("expires_at")
        .and_then(parse_flex_time_ms)
        .is_some_and(|exp| exp < now_ms);

    Some(GrokAuthCreds {
        token,
        email,
        user_id,
        plan_hint,
        expired,
    })
}

async fn query_grok_agent_rpc(bin: &Path) -> Result<Vec<u8>, String> {
    let stdin_payload = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1","clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}"#,
        "\n"
    );
    let out = run_safe_command(
        bin,
        &["agent", "stdio"],
        Some(stdin_payload.as_bytes()),
        Duration::from_secs(12),
        &[],
    )
    .await
    .map_err(|e| e.to_string())?;

    if !out.success && out.stdout.is_empty() {
        return Err(String::from_utf8_lossy(&out.stderr).into_owned());
    }

    for line in out.stdout.split(|&b| b == b'\n') {
        let Ok(Value::Object(msg)) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        if float_val_ok(&msg, "id").is_some_and(|id| (id as i64) == 2) {
            if let Some(res) = msg.get("result") {
                if !res.is_null() {
                    return serde_json::to_vec(res).map_err(|e| e.to_string());
                }
            }
        }
    }
    Err(String::from("no grok billing result"))
}

impl EnvQuotaProbe for GrokQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "grok"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let bin = env.look_path("grok");
            let file_creds = resolve_grok_auth_path(env)
                .as_deref()
                .and_then(|p| read_grok_auth_file(p, now_ms));

            let (mut auth_tok, mut email, mut user_id, plan_hint, mut expired, mut has_auth) =
                match file_creds {
                    Some(c) => (c.token, c.email, c.user_id, c.plan_hint, c.expired, true),
                    None => (
                        String::new(),
                        String::new(),
                        String::new(),
                        String::new(),
                        false,
                        false,
                    ),
                };

            // xai- 开头的纯 API Key 不能查询 SuperGrok 订阅账单，必须拒绝作为 OAuth 覆写令牌。
            if let Some(env_tok) = env.env_var("GROK_OAUTH_TOKEN") {
                if !env_tok.starts_with("xai-") {
                    if email.is_empty() {
                        email = extract_jwt_email(&env_tok).unwrap_or_default();
                    }
                    if user_id.is_empty() {
                        user_id = extract_jwt_subject(&env_tok).unwrap_or_default();
                    }
                    auth_tok = env_tok;
                    expired = false;
                    has_auth = true;
                }
            }

            let installed = bin.is_some() || has_auth;

            // 1) 优先调用 grok agent stdio ACP JSON-RPC _x.ai/billing。
            if let Some(ref bin_path) = bin {
                let rpc_res = if let Some(runner) = &self.run_rpc {
                    runner(bin_path).await
                } else {
                    query_grok_agent_rpc(bin_path).await
                };
                if let Ok(billing_raw) = rpc_res {
                    if !billing_raw.is_empty() {
                        if let Some(mut snap) =
                            parse_grok_billing_json(&billing_raw, &email, &plan_hint, "rpc", now_ms)
                        {
                            if snap.account_key.is_empty() || snap.account_key == "default" {
                                let (k, l) = resolve_quota_account(
                                    "grok",
                                    &email,
                                    "",
                                    &user_id,
                                    &auth_tok,
                                );
                                snap.account_key = k;
                                snap.account_label = non_empty_opt(&l);
                            }
                            return reportable_outcome(
                                snap,
                                make_diag("grok", true, true, Some("rpc"), QuotaStatus::Ok, None),
                                None,
                            );
                        }
                    }
                }
            }

            // 2) 备用：未过期 OAuth 令牌请求 cli-chat-proxy.grok.com/v1/billing?format=credits。
            if !auth_tok.is_empty() && !expired {
                let endpoint = self
                    .api_endpoint
                    .as_deref()
                    .unwrap_or("https://cli-chat-proxy.grok.com/v1/billing?format=credits");
                let auth_hdr = format!("Bearer {auth_tok}");
                if let Ok(resp) = env
                    .http_do_request(
                        Method::GET,
                        endpoint,
                        &[
                            ("Authorization", auth_hdr.as_str()),
                            ("x-xai-token-auth", "xai-grok-cli"),
                            ("Accept", "application/json"),
                        ],
                        None,
                        None,
                    )
                    .await
                {
                    if resp.status == 200 {
                        if let Some(mut snap) = parse_grok_billing_json(
                            &resp.body,
                            &email,
                            &plan_hint,
                            "oauth",
                            now_ms,
                        ) {
                            if snap.account_key.is_empty() || snap.account_key == "default" {
                                let (k, l) = resolve_quota_account(
                                    "grok",
                                    &email,
                                    "",
                                    &user_id,
                                    &auth_tok,
                                );
                                snap.account_key = k;
                                snap.account_label = non_empty_opt(&l);
                            }
                            return reportable_outcome(
                                snap,
                                make_diag(
                                    "grok",
                                    true,
                                    true,
                                    Some("oauth"),
                                    QuotaStatus::Ok,
                                    None,
                                ),
                                None,
                            );
                        }
                    } else if resp.status == 401 || resp.status == 403 {
                        let (acc_key, acc_label) =
                            resolve_quota_account("grok", &email, "", &user_id, &auth_tok);
                        let snap = make_snapshot(
                            "grok",
                            acc_key,
                            acc_label,
                            "",
                            "oauth",
                            QuotaStatus::AuthExpired,
                            Some("Grok 登录已过期，请运行 grok login"),
                            Vec::new(),
                            now_ms,
                            now_ms,
                        );
                        return reportable_outcome(
                            snap,
                            make_diag(
                                "grok",
                                true,
                                false,
                                Some("oauth"),
                                QuotaStatus::AuthExpired,
                                Some("Grok 令牌失效"),
                            ),
                            None,
                        );
                    } else if resp.status == 429 {
                        return diag_only_outcome(
                            make_diag(
                                "grok",
                                true,
                                true,
                                Some("oauth"),
                                QuotaStatus::RateLimited,
                                Some("Grok 接口限流"),
                            ),
                            resp.retry_after(now_ms),
                        );
                    }
                }
            } else if has_auth && expired {
                let (acc_key, acc_label) =
                    resolve_quota_account("grok", &email, "", &user_id, &auth_tok);
                let snap = make_snapshot(
                    "grok",
                    acc_key,
                    acc_label,
                    "",
                    "oauth",
                    QuotaStatus::AuthExpired,
                    Some("Grok 登录令牌已过期，请运行 grok login"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "grok",
                        true,
                        false,
                        Some("oauth"),
                        QuotaStatus::AuthExpired,
                        Some("Grok 本地令牌已过期"),
                    ),
                    None,
                );
            }

            if !installed {
                return diag_only_outcome(
                    make_diag(
                        "grok",
                        false,
                        false,
                        None,
                        QuotaStatus::NotInstalled,
                        Some("未检测到 grok 命令"),
                    ),
                    None,
                );
            }
            diag_only_outcome(
                make_diag(
                    "grok",
                    true,
                    false,
                    None,
                    QuotaStatus::NotLoggedIn,
                    Some("Grok 未登录"),
                ),
                None,
            )
        })
    }
}

pub fn parse_grok_billing_json(
    raw: &[u8],
    email: &str,
    plan_hint: &str,
    source: &str,
    now_ms: TimestampMs,
) -> Option<AgentQuotaSnapshot> {
    let Value::Object(doc) = serde_json::from_slice::<Value>(raw).ok()? else {
        return None;
    };
    let doc_tier = first_str(&doc, &["subscription_tier", "subscriptionTier"]).unwrap_or_default();
    let plan_tier = first_non_empty_str(&[&doc_tier, plan_hint, "SuperGrok"]);

    let mut buckets = Vec::new();
    if let Some(cfg) = object_field(&doc, "config") {
        let used_pct = float_val_ok(cfg, "creditUsagePercent").or_else(|| {
            let used_obj = object_field(cfg, "onDemandUsed")?;
            let cap_obj = object_field(cfg, "onDemandCap")?;
            let u = float_val_ok(used_obj, "val")?;
            let c = float_val_ok(cap_obj, "val")?;
            (c > 0.0).then_some((u / c) * 100.0)
        });
        if let Some(pct) = used_pct {
            let period = object_field(cfg, "currentPeriod");
            let start = period
                .and_then(|p| p.get("start"))
                .and_then(parse_flex_time_ms);
            let end = period
                .and_then(|p| p.get("end"))
                .and_then(parse_flex_time_ms)
                .or_else(|| cfg.get("billingPeriodEnd").and_then(parse_flex_time_ms));
            let (win, mins, label) = match (start, end) {
                (Some(s), Some(e)) if e > s => {
                    let dur_mins = u32::try_from((e - s) / 60_000).unwrap_or(0);
                    let (w, l) = classify_window_by_minutes(dur_mins);
                    (w, dur_mins, l)
                }
                _ => (QuotaWindowKind::Weekly, 10080, String::from("Weekly Credits")),
            };
            buckets.push(make_bucket_from_used(
                "grok-credits",
                None,
                label,
                win,
                mins,
                pct,
                end,
                None,
            ));
        }
    }

    if buckets.is_empty() {
        let lim = object_field(&doc, "monthlyLimit").and_then(|m| float_val_ok(m, "val"));
        let used = object_field(&doc, "usage")
            .and_then(|u| object_field(u, "totalUsed"))
            .and_then(|t| float_val_ok(t, "val"));
        if let (Some(l), Some(u)) = (lim, used) {
            if l > 0.0 {
                let end = object_field(&doc, "billingCycle")
                    .and_then(|bc| bc.get("billingPeriodEnd"))
                    .and_then(parse_flex_time_ms);
                let mut b = make_bucket_from_used(
                    "grok-monthly",
                    None,
                    "Monthly Credits",
                    QuotaWindowKind::Monthly,
                    43200,
                    (u / l) * 100.0,
                    end,
                    None,
                );
                b.used_value = Some(u);
                b.limit_value = Some(l);
                b.unit = Some(String::from("credits"));
                buckets.push(b);
            }
        }
    }

    if buckets.is_empty() {
        return None;
    }

    let user_obj = object_field(&doc, "user");
    let doc_email_a = first_str(&doc, &["email"]).unwrap_or_default();
    let doc_email_b = user_obj
        .and_then(|u| first_str(u, &["email"]))
        .unwrap_or_default();
    let merged_email = first_non_empty_str(&[email, &doc_email_a, &doc_email_b]);
    let doc_uid = id_string_field(&doc, &["user_id", "userId", "account_id"])
        .or_else(|| user_obj.and_then(|u| id_string_field(u, &["id", "user_id", "userId"])))
        .unwrap_or_default();
    let (acc_key, acc_label) = resolve_quota_account("grok", merged_email, "", &doc_uid, "");

    Some(make_snapshot(
        "grok",
        acc_key,
        acc_label,
        plan_tier,
        source,
        QuotaStatus::Ok,
        None,
        buckets,
        now_ms,
        now_ms,
    ))
}

#[cfg(test)]
mod tests {
    use chrono::{TimeZone, Utc};
    use core_types::quota::{QuotaStatus, QuotaWindowKind};
    use rusqlite::Connection;

    use super::{
        parse_amp_display_text, parse_grok_billing_json, parse_kiro_cli_text,
        parse_kiro_usage_limits_json, parse_kiro_whoami_text, read_kiro_local_creds,
        GrokQuotaProbe,
    };
    use crate::quota_common::resolve_quota_account;
    use crate::quotas::test_support::{isolated_test_env, MockHttpResponse, MockHttpServer};
    use crate::quotas::EnvQuotaProbe;

    #[test]
    fn amp_display_text_parses_paid_tier_and_free_daily() -> Result<(), Box<dyn std::error::Error>>
    {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 6, 14, 0, 0)
            .single()
            .ok_or("invalid time")?
            .timestamp_millis();
        let txt = "Signed in as alice@example.com (Acme)\nAmp Pro Tier: agent usage $18.50 of $25.00 remaining (period 2026-12-01 to 2027-01-01) resets upon renewal in 25 days\nAmp Free: 80% remaining today (resets daily)\n";
        let snap = parse_amp_display_text(txt, now_ms).ok_or("amp parse failed")?;
        assert_eq!(snap.buckets.len(), 2);
        assert_eq!(snap.account_label.as_deref(), Some("al***@example.com"));
        assert_eq!(snap.plan_tier.as_deref(), Some("Pro"));
        let b0 = snap.buckets.first().ok_or("missing b0")?;
        assert_eq!(b0.id, "amp-tier-agent");
        assert_eq!(b0.used_value, Some(6.5));
        assert_eq!(b0.limit_value, Some(25.0));
        assert_eq!(b0.unit.as_deref(), Some("USD"));
        Ok(())
    }

    #[test]
    fn kiro_overage_subtraction_odic_sqlite_key_and_cli_fallback(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 6, 14, 0, 0)
            .single()
            .ok_or("invalid time")?
            .timestamp_millis();

        // 1) 超额扣除：(125 - 25) / 500 = 20.0%
        let api_json = br#"{"nextDateReset":1798761600,"userInfo":{"email":"kiro@example.com","userId":"k-1"},"subscriptionInfo":{"subscriptionTitle":"KIRO PRO+"},"usageBreakdownList":[{"usageLimitWithPrecision":500,"currentUsageWithPrecision":125,"currentOveragesWithPrecision":25}]}"#;
        let snap = parse_kiro_usage_limits_json(api_json, now_ms).ok_or("kiro api parse failed")?;
        assert_eq!(snap.buckets.len(), 1);
        let b0 = snap.buckets.first().ok_or("missing b0")?;
        assert_eq!(b0.used_pct, Some(20.0));
        assert_eq!(b0.used_value, Some(100.0));
        let (want_key, want_label) = resolve_quota_account("kiro", "kiro@example.com", "", "k-1", "");
        assert_eq!(snap.account_key, want_key);
        assert_eq!(snap.account_label.as_deref(), Some(want_label.as_str()));

        // 2) 只读 SQLite 精确匹配上游拼写 "kirocli:odic:token"
        let tmp = tempfile::tempdir()?;
        let db_path = tmp.path().join("data.sqlite3");
        {
            let conn = Connection::open(&db_path)?;
            conn.execute_batch(
                "CREATE TABLE auth_kv (key TEXT PRIMARY KEY, value TEXT);
                 CREATE TABLE state (key TEXT PRIMARY KEY, value TEXT);
                 INSERT INTO auth_kv (key, value) VALUES ('kirocli:odic:token', '{\"access_token\":\"kiro-odic-tok\"}');
                 INSERT INTO state (key, value) VALUES ('api.codewhisperer.profile', '{\"arn\":\"arn:aws:codewhisperer:us-east-1:123:profile/abc\"}');",
            )?;
        }
        let (tok, arn, found) = read_kiro_local_creds(std::slice::from_ref(&db_path));
        assert!(found);
        assert_eq!(tok, "kiro-odic-tok");
        assert_eq!(arn, "arn:aws:codewhisperer:us-east-1:123:profile/abc");

        // 3) CLI 文本解析与 whoami
        let cli_out = "| KIRO FREE |\nMonthly credits:\n████████ 64% (resets on 01/01)\n(32.00 of 50 covered in plan)\nBonus credits:\n10.00/100 credits used, expires in 88 days\n";
        let snap2 = parse_kiro_cli_text(cli_out, now_ms).ok_or("kiro cli parse failed")?;
        assert_eq!(snap2.buckets.len(), 2);
        assert_eq!(snap2.buckets.first().ok_or("missing b0")?.used_pct, Some(64.0));
        let (email, _) = parse_kiro_whoami_text("Logged in as kiro@example.com (AWS Builder ID)\n");
        assert_eq!(email, "kiro@example.com");
        Ok(())
    }

    #[tokio::test]
    async fn grok_billing_and_xai_api_key_rejection() -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 6, 14, 0, 0)
            .single()
            .ok_or("invalid time")?
            .timestamp_millis();

        let raw = br#"{"subscription_tier":"SuperGrok Heavy","config":{"creditUsagePercent":33.5,"currentPeriod":{"start":"2026-12-01T00:00:00Z","end":"2026-12-08T00:00:00Z"}}}"#;
        let snap = parse_grok_billing_json(raw, "bob@x.ai", "", "rpc", now_ms)
            .ok_or("grok parse failed")?;
        assert_eq!(snap.buckets.len(), 1);
        let b0 = snap.buckets.first().ok_or("missing b0")?;
        assert_eq!(b0.window, QuotaWindowKind::Weekly);
        assert_eq!(b0.used_pct, Some(33.5));

        // GROK_OAUTH_TOKEN 以 "xai-" 开头时必须拒绝使用，避免拿普通 API Key 查订阅账单
        let srv = MockHttpServer::start(|_req| {
            MockHttpResponse::json(
                200,
                r#"{"subscription_tier":"SuperGrok","config":{"creditUsagePercent":10}}"#,
            )
        })
        .await?;
        let tmp = tempfile::tempdir()?;
        let mut env = isolated_test_env(tmp.path(), now_ms);
        env.env_overrides
            .insert(String::from("GROK_OAUTH_TOKEN"), String::from("xai-raw-api-key"));
        let probe = GrokQuotaProbe {
            run_rpc: None,
            api_endpoint: Some(format!("{}/v1/billing", srv.base_url)),
        };
        let res = probe.fetch(&env).await;
        assert!(!res.reportable);
        assert_eq!(res.diagnostic.status, QuotaStatus::NotInstalled);

        // 合法 OAuth 令牌应通过 HTTP 请求携带 x-xai-token-auth 并成功解析
        let srv_hdr = MockHttpServer::start(|req| {
            let hdr_ok = req
                .headers
                .get("x-xai-token-auth")
                .is_some_and(|v| v == "xai-grok-cli");
            if hdr_ok {
                MockHttpResponse::json(
                    200,
                    r#"{"monthlyLimit":{"val":200},"usage":{"totalUsed":{"val":50}},"billingCycle":{"billingPeriodEnd":"2027-01-01T00:00:00Z"}}"#,
                )
            } else {
                MockHttpResponse::json(401, "{}")
            }
        })
        .await?;
        env.env_overrides
            .insert(String::from("GROK_OAUTH_TOKEN"), String::from("oauth-valid-tok"));
        let probe2 = GrokQuotaProbe {
            run_rpc: None,
            api_endpoint: Some(format!("{}/v1/billing", srv_hdr.base_url)),
        };
        let res2 = probe2.fetch(&env).await;
        assert!(res2.reportable);
        let snap2 = res2.snapshot.ok_or("missing grok oauth snap")?;
        assert_eq!(snap2.source, "oauth");
        let b0 = snap2.buckets.first().ok_or("missing grok legacy bucket")?;
        assert_eq!(b0.id, "grok-monthly");
        assert_eq!(b0.used_pct, Some(25.0));
        Ok(())
    }

    #[test]
    fn amp_legacy_sub_and_individual_credits_and_kiro_social_fallback(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 6, 14, 0, 0)
            .single()
            .ok_or("invalid time")?
            .timestamp_millis();

        let legacy = "Amp Team Subscription: 60% other usage and 80% orb usage remaining - resets upon renewal in 10 days\n";
        let snap_leg = parse_amp_display_text(legacy, now_ms).ok_or("amp legacy parse failed")?;
        assert_eq!(snap_leg.buckets.len(), 2);
        assert_eq!(snap_leg.buckets.first().ok_or("b0")?.id, "amp-sub-other");
        assert_eq!(snap_leg.buckets.get(1).ok_or("b1")?.id, "amp-sub-orb");

        let credits = "Individual credits: $12.50 remaining\n";
        let snap_cred =
            parse_amp_display_text(credits, now_ms).ok_or("amp credits parse failed")?;
        assert_eq!(snap_cred.buckets.len(), 1);
        let cb = snap_cred.buckets.first().ok_or("cb")?;
        assert_eq!(cb.id, "amp-credits");
        assert!(cb.remaining_pct.is_none());
        assert_eq!(cb.limit_value, Some(12.5));

        // Kiro social token 回退 + 过期 bonus 跳过 + 有效 bonus 取首个
        let tmp = tempfile::tempdir()?;
        let db_path = tmp.path().join("data.sqlite3");
        {
            let conn = Connection::open(&db_path)?;
            conn.execute_batch(
                "CREATE TABLE auth_kv (key TEXT PRIMARY KEY, value TEXT);
                 CREATE TABLE state (key TEXT PRIMARY KEY, value TEXT);
                 INSERT INTO auth_kv (key, value) VALUES ('kirocli:social:token', '{\"access_token\":\"social-tok\"}');",
            )?;
        }
        let (tok, _, found) = read_kiro_local_creds(std::slice::from_ref(&db_path));
        assert!(found);
        assert_eq!(tok, "social-tok");

        let api_bonus = br#"{"nextDateReset":1798761600,"usageBreakdownList":[{"usageLimitWithPrecision":500,"currentUsageWithPrecision":150,"currentOveragesWithPrecision":50,"overageCapWithPrecision":200,"bonuses":[{"displayName":"Expired","usageLimit":100,"currentUsage":10,"expiresAt":"2020-01-01T00:00:00Z"},{"displayName":"Active Bonus","usageLimit":100,"currentUsage":25,"expiresAt":"2028-01-01T00:00:00Z"},{"displayName":"Second Bonus","usageLimit":100,"currentUsage":5,"expiresAt":"2028-01-01T00:00:00Z"}]}]}"#;
        let snap_bonus =
            parse_kiro_usage_limits_json(api_bonus, now_ms).ok_or("kiro bonus parse failed")?;
        // monthly + overage + 仅首个未过期 bonus = 3 个桶
        assert_eq!(snap_bonus.buckets.len(), 3);
        assert_eq!(snap_bonus.buckets.get(1).ok_or("ob")?.id, "kiro-overage");
        assert_eq!(snap_bonus.buckets.get(2).ok_or("bb")?.id, "kiro-bonus-1");
        assert_eq!(snap_bonus.buckets.get(2).ok_or("bb")?.label, "Active Bonus");
        Ok(())
    }
}
