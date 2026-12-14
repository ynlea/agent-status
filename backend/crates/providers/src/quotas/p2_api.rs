//! Phase 2 纯 HTTP API 订阅额度探针（9 渠道）：`copilot`、`cline`、`kilo`、`opencode`、`kimi`、`droid`、`hermes`、`zcode` 与 `gemini`。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{AgentQuotaSnapshot, QuotaBucket, QuotaStatus, QuotaWindowKind};
use reqwest::Method;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use url::Url;

use crate::quota_common::{
    classify_window_by_minutes, ensure_https_only, extract_generic_json_identity,
    extract_jwt_email, extract_jwt_subject, float_val_ok, id_string_field,
    make_bucket_from_remaining, make_bucket_from_used, parse_flex_time_ms, resolve_quota_account,
    resolve_quota_account_with_label, run_safe_command, QuotaFetchEnv,
};
use crate::quotas::{
    diag_only_outcome, first_non_empty_str, make_diag, make_snapshot, non_empty_opt, object_field,
    parse_flex_str_ms, reportable_outcome, EnvQuotaProbe,
};
use crate::usage_common::{first_i64, first_str};
use crate::{BoxFuture, QuotaProbeOutcome};

const KIMI_EXPIRY_BUFFER_MS: i64 = 60 * 1000;
const ZCODE_5H_MAX_RESET_MS: i64 = (5 * 60 + 1) * 60 * 1000;

// ==================== 7. GitHub Copilot ====================

pub(crate) type GhTokenRunner =
    Arc<dyn Fn(&Path) -> BoxFuture<'static, Result<String, String>> + Send + Sync>;

#[derive(Default)]
pub struct CopilotQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
    pub(crate) run_gh: Option<GhTokenRunner>,
}

fn copilot_config_dirs(env: &QuotaFetchEnv) -> Vec<PathBuf> {
    let mut dirs = Vec::with_capacity(3);
    if let Some(xdg) = env.env_var("XDG_CONFIG_HOME") {
        dirs.push(PathBuf::from(xdg).join("github-copilot"));
    }
    if let Some(home) = env.home() {
        dirs.push(home.join(".config").join("github-copilot"));
    }
    if cfg!(target_os = "windows") {
        if let Some(la) = env.env_var("LOCALAPPDATA") {
            dirs.push(PathBuf::from(la).join("github-copilot"));
        }
    }
    dirs
}

/// 零子进程读取本地 Copilot 配置文件或 `gh hosts.yml` 中的 GitHub 用户名。
pub(crate) fn read_copilot_local_username(env: &QuotaFetchEnv) -> String {
    for dir in copilot_config_dirs(env) {
        for fname in ["apps.json", "hosts.json"] {
            let Ok(raw) = fs::read(dir.join(fname)) else {
                continue;
            };
            let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&raw) else {
                continue;
            };
            for v in doc.values() {
                if let Some(m) = v.as_object() {
                    if let Some(user) = first_str(m, &["user"]) {
                        return user;
                    }
                }
            }
        }
    }
    read_gh_active_user(env)
}

pub(crate) fn read_gh_active_user(env: &QuotaFetchEnv) -> String {
    let mut paths = Vec::with_capacity(4);
    if let Some(dir) = env.env_var("GH_CONFIG_DIR") {
        paths.push(PathBuf::from(dir).join("hosts.yml"));
    }
    if cfg!(target_os = "windows") {
        if let Some(app) = env.env_var("APPDATA") {
            paths.push(PathBuf::from(app).join("GitHub CLI").join("hosts.yml"));
        }
    }
    if let Some(xdg) = env.env_var("XDG_CONFIG_HOME") {
        paths.push(PathBuf::from(xdg).join("gh").join("hosts.yml"));
    }
    if let Some(home) = env.home() {
        paths.push(home.join(".config").join("gh").join("hosts.yml"));
    }
    for p in paths {
        if let Ok(raw) = fs::read_to_string(&p) {
            let user = parse_gh_hosts_user(&raw);
            if !user.is_empty() {
                return user;
            }
        }
    }
    String::new()
}

pub fn parse_gh_hosts_user(yaml_text: &str) -> String {
    let mut in_github = false;
    for line in yaml_text.lines() {
        let trim = line.trim();
        if trim.is_empty() || trim.starts_with('#') {
            continue;
        }
        if !line.starts_with(' ') && !line.starts_with('\t') {
            in_github = trim
                .trim_end_matches(':')
                .eq_ignore_ascii_case("github.com");
            continue;
        }
        if in_github {
            if let Some(rest) = trim.strip_prefix("user:") {
                let val = rest.trim().trim_matches(['"', '\'']);
                if !val.is_empty() {
                    return val.to_owned();
                }
            }
        }
    }
    String::new()
}

impl CopilotQuotaProbe {
    async fn resolve_token(&self, env: &QuotaFetchEnv) -> (String, String) {
        for key in ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"] {
            if let Some(v) = env.env_var(key) {
                return (v, String::new());
            }
        }
        for dir in copilot_config_dirs(env) {
            for fname in ["apps.json", "hosts.json"] {
                let Ok(raw) = fs::read(dir.join(fname)) else {
                    continue;
                };
                let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&raw) else {
                    continue;
                };
                for v in doc.values() {
                    let Some(m) = v.as_object() else {
                        continue;
                    };
                    if let Some(tok) = first_str(m, &["oauth_token"]) {
                        let user = first_str(m, &["user"]).unwrap_or_default();
                        return (tok, user);
                    }
                }
            }
        }
        if let Some(bin) = env.look_path("gh") {
            let gh_user = read_gh_active_user(env);
            if let Some(runner) = &self.run_gh {
                if let Ok(tok) = runner(&bin).await {
                    let t = tok.trim();
                    if !t.is_empty() {
                        return (t.to_owned(), gh_user);
                    }
                }
            } else if let Ok(out) =
                run_safe_command(&bin, &["auth", "token"], None, Duration::from_secs(5), &[]).await
            {
                if out.success {
                    let t = String::from_utf8_lossy(&out.stdout).trim().to_owned();
                    if !t.is_empty() {
                        return (t, gh_user);
                    }
                }
            }
        }
        (String::new(), String::new())
    }
}

impl EnvQuotaProbe for CopilotQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "copilot"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let (token, user) = self.resolve_token(env).await;
            if token.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "copilot",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 GitHub Copilot 登录令牌"),
                    ),
                    None,
                );
            }
            let endpoint = self
                .api_endpoint
                .as_deref()
                .unwrap_or("https://api.github.com/copilot_internal/user");
            // GitHub Copilot 内部接口严格要求 Authorization: token <tok>（而非 Bearer）。
            let auth_hdr = format!("token {token}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                        ("Editor-Version", "vscode/1.96.2"),
                        ("Editor-Plugin-Version", "copilot-chat/0.26.7"),
                        ("User-Agent", "GitHubCopilotChat/0.26.7"),
                        ("X-Github-Api-Version", "2025-04-01"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "copilot",
                            true,
                            true,
                            Some("api"),
                            QuotaStatus::Error,
                            Some("请求 Copilot 额度接口失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) = resolve_quota_account("copilot", "", &user, "", &token);
                let snap = make_snapshot(
                    "copilot",
                    acc_key,
                    acc_label,
                    "",
                    "api",
                    QuotaStatus::AuthExpired,
                    Some("GitHub Copilot 登录令牌已失效"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "copilot",
                        true,
                        false,
                        Some("api"),
                        QuotaStatus::AuthExpired,
                        Some("Copilot 令牌鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "copilot",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::RateLimited,
                        Some("Copilot 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Copilot 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "copilot",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            match parse_copilot_usage_json(&resp.body, &user, now_ms) {
                Ok(mut snap) => {
                    if snap.account_key.is_empty() || snap.account_key == "default" {
                        let (k, l) = resolve_quota_account("copilot", "", &user, "", &token);
                        snap.account_key = k;
                        snap.account_label = non_empty_opt(&l);
                    }
                    reportable_outcome(
                        snap,
                        make_diag("copilot", true, true, Some("api"), QuotaStatus::Ok, None),
                        None,
                    )
                }
                Err(err_msg) => {
                    let msg = first_non_empty_str(&[&err_msg, "未返回 Copilot 订阅额度"]);
                    diag_only_outcome(
                        make_diag(
                            "copilot",
                            true,
                            true,
                            Some("api"),
                            QuotaStatus::Unavailable,
                            Some(msg),
                        ),
                        None,
                    )
                }
            }
        })
    }
}

pub fn parse_copilot_usage_json(
    raw: &[u8],
    user: &str,
    now_ms: TimestampMs,
) -> Result<AgentQuotaSnapshot, String> {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return Err(String::from("JSON 解析失败"));
    };
    if first_str(&doc, &["access_type_sku"])
        .is_some_and(|s| s.eq_ignore_ascii_case("subscription_ended"))
    {
        return Err(String::from("Copilot 订阅已结束"));
    }
    let resets_at = doc
        .get("quota_reset_date")
        .and_then(parse_flex_time_ms)
        .or_else(|| {
            doc.get("quota_reset_date_utc")
                .and_then(parse_flex_time_ms)
        });
    let plan = first_str(&doc, &["copilot_plan"]).unwrap_or_default();
    let snaps = object_field(&doc, "quota_snapshots");
    let mut buckets = Vec::with_capacity(2);

    if let Some(snaps_map) = snaps {
        for (key, id, label) in [
            ("premium_interactions", "copilot-premium", "Premium Requests"),
            ("chat", "copilot-chat", "Chat"),
        ] {
            let Some(m) = object_field(snaps_map, key) else {
                continue;
            };
            if m.get("unlimited").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let Some(rem) = float_val_ok(m, "percent_remaining") else {
                continue;
            };
            let mut b = make_bucket_from_remaining(
                id,
                None,
                label,
                QuotaWindowKind::Monthly,
                43200,
                rem,
                resets_at,
                None,
            );
            if let Some(ent) = float_val_ok(m, "entitlement") {
                if ent > 0.0 {
                    b.limit_value = Some(ent);
                    if let Some(q_rem) = float_val_ok(m, "remaining") {
                        b.used_value = Some((ent - q_rem).max(0.0));
                    }
                    b.unit = Some(String::from("requests"));
                }
            }
            buckets.push(b);
        }
    }

    if buckets.is_empty() {
        return Err(String::new());
    }
    let doc_login = first_str(&doc, &["login"]).unwrap_or_default();
    let login = first_non_empty_str(&[&doc_login, user]);
    let uid = id_string_field(&doc, &["id"]).unwrap_or_default();
    let (acc_key, acc_label) = resolve_quota_account("copilot", "", login, &uid, "");

    Ok(make_snapshot(
        "copilot",
        acc_key,
        acc_label,
        &plan,
        "api",
        QuotaStatus::Ok,
        None,
        buckets,
        now_ms,
        now_ms,
    ))
}

// ==================== 8. Cline / ClinePass ====================

#[derive(Default)]
pub struct ClineQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
    pub(crate) profile_endpoint: Option<String>,
}

impl ClineQuotaProbe {
    pub(crate) fn resolve_token(
        &self,
        env: &QuotaFetchEnv,
    ) -> Option<(String, &'static str, String, String)> {
        for key in ["CLINE_API_KEY", "CLINEPASS_API_KEY"] {
            if let Some(v) = env.env_var(key) {
                let sub = extract_jwt_subject(&v).unwrap_or_default();
                let em = extract_jwt_email(&v).unwrap_or_default();
                return Some((v, "api", sub, em));
            }
        }
        let path = if let Some(p) = env.env_var("CLINE_PROVIDER_SETTINGS_PATH") {
            PathBuf::from(p)
        } else if let Some(d) = env.env_var("CLINE_DATA_DIR") {
            PathBuf::from(d).join("settings").join("providers.json")
        } else if let Some(d) = env.env_var("CLINE_DIR") {
            PathBuf::from(d)
                .join("data")
                .join("settings")
                .join("providers.json")
        } else {
            env.home()?
                .join(".cline")
                .join("data")
                .join("settings")
                .join("providers.json")
        };

        let raw = fs::read(&path).ok()?;
        let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
            return None;
        };
        let settings = object_field(&doc, "providers")
            .and_then(|p| object_field(p, "cline"))
            .and_then(|c| object_field(c, "settings"))?;
        let auth = object_field(settings, "auth");

        let account_id = auth
            .and_then(|a| first_str(a, &["accountId", "account_id"]))
            .or_else(|| first_str(settings, &["accountId"]))
            .unwrap_or_default();
        let email = auth
            .and_then(|a| first_str(a, &["email"]))
            .or_else(|| first_str(settings, &["email"]))
            .unwrap_or_default();

        if let Some(tok) = auth.and_then(|a| first_str(a, &["accessToken"])) {
            // workos: 前缀仅在本地解码 JWT 声明时剥离，实际请求头必须发送完整原始令牌。
            let clean_tok = tok.strip_prefix("workos:").unwrap_or(&tok);
            let sub = if account_id.is_empty() {
                extract_jwt_subject(clean_tok).unwrap_or_default()
            } else {
                account_id
            };
            let em = if email.is_empty() {
                extract_jwt_email(clean_tok).unwrap_or_default()
            } else {
                email
            };
            return Some((tok, "oauth", sub, em));
        }
        if let Some(tok) = first_str(settings, &["apiKey"])
            .or_else(|| auth.and_then(|a| first_str(a, &["apiKey"])))
        {
            let sub = if account_id.is_empty() {
                extract_jwt_subject(&tok).unwrap_or_default()
            } else {
                account_id
            };
            let em = if email.is_empty() {
                extract_jwt_email(&tok).unwrap_or_default()
            } else {
                email
            };
            return Some((tok, "api", sub, em));
        }
        None
    }

    async fn fetch_profile(&self, env: &QuotaFetchEnv, token: &str) -> (String, String) {
        let endpoint = match &self.profile_endpoint {
            Some(ep) => ep.as_str(),
            None => {
                if self.api_endpoint.is_some() {
                    return (String::new(), String::new());
                }
                "https://api.cline.bot/api/v1/users/me"
            }
        };
        let auth_hdr = format!("Bearer {token}");
        let Ok(resp) = env
            .http_do_request(
                Method::GET,
                endpoint,
                &[
                    ("Authorization", auth_hdr.as_str()),
                    ("Accept", "application/json"),
                ],
                None,
                Some(Duration::from_secs(5)),
            )
            .await
        else {
            return (String::new(), String::new());
        };
        if resp.status != 200 {
            return (String::new(), String::new());
        }
        let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&resp.body) else {
            return (String::new(), String::new());
        };
        let node = object_field(&doc, "data").unwrap_or(&doc);
        let usr = object_field(node, "user");
        let email = usr
            .and_then(|u| first_str(u, &["email"]))
            .or_else(|| first_str(node, &["email"]))
            .or_else(|| first_str(&doc, &["email"]))
            .unwrap_or_default();
        let user_id = usr
            .and_then(|u| id_string_field(u, &["id", "userId", "user_id"]))
            .or_else(|| {
                id_string_field(node, &["id", "userId", "user_id", "active_account_id"])
            })
            .or_else(|| id_string_field(&doc, &["id", "userId"]))
            .unwrap_or_default();
        (email, user_id)
    }
}

impl EnvQuotaProbe for ClineQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "cline"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some((token, auth_src, local_account_id, local_email)) = self.resolve_token(env)
            else {
                return diag_only_outcome(
                    make_diag(
                        "cline",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 ClinePass 凭证"),
                    ),
                    None,
                );
            };
            let endpoint = self
                .api_endpoint
                .as_deref()
                .unwrap_or("https://api.cline.bot/api/v1/users/me/plan/usage-limits");
            let auth_hdr = format!("Bearer {token}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "cline",
                            true,
                            true,
                            Some(auth_src),
                            QuotaStatus::Error,
                            Some("请求 ClinePass 额度失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) =
                    resolve_quota_account("cline", &local_email, "", &local_account_id, &token);
                let snap = make_snapshot(
                    "cline",
                    acc_key,
                    acc_label,
                    "",
                    auth_src,
                    QuotaStatus::AuthExpired,
                    Some("ClinePass 登录已过期，请运行 cline auth"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "cline",
                        true,
                        false,
                        Some(auth_src),
                        QuotaStatus::AuthExpired,
                        Some("Cline 令牌失效"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "cline",
                        true,
                        true,
                        Some(auth_src),
                        QuotaStatus::RateLimited,
                        Some("Cline 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Cline 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "cline",
                        true,
                        true,
                        Some(auth_src),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let buckets = parse_cline_limits_json(&resp.body);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "cline",
                        true,
                        true,
                        Some(auth_src),
                        QuotaStatus::Unavailable,
                        Some("当前账号无 ClinePass 订阅额度"),
                    ),
                    None,
                );
            }

            let mut email = local_email;
            let mut user_id = local_account_id;
            if email.is_empty() {
                let (prof_email, prof_id) = self.fetch_profile(env, &token).await;
                if !prof_email.is_empty() {
                    email = prof_email;
                }
                if !prof_id.is_empty() {
                    user_id = prof_id;
                }
            }
            let (acc_key, acc_label) =
                resolve_quota_account("cline", &email, "", &user_id, &token);
            let snap = make_snapshot(
                "cline",
                acc_key,
                acc_label,
                "ClinePass",
                auth_src,
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("cline", true, true, Some(auth_src), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

#[derive(Deserialize)]
struct ClineLimitsDoc {
    #[serde(default)]
    success: bool,
    #[serde(default)]
    data: ClineLimitsData,
}

#[derive(Default, Deserialize)]
struct ClineLimitsData {
    #[serde(default)]
    limits: Vec<ClineLimitItem>,
}

#[derive(Deserialize)]
struct ClineLimitItem {
    #[serde(default, rename = "type")]
    kind: String,
    #[serde(rename = "percentUsed")]
    percent_used: Option<f64>,
    #[serde(default, rename = "resetsAt")]
    resets_at: Value,
}

pub fn parse_cline_limits_json(raw: &[u8]) -> Vec<QuotaBucket> {
    let Ok(doc) = serde_json::from_slice::<ClineLimitsDoc>(raw) else {
        return Vec::new();
    };
    if !doc.success {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(doc.data.limits.len());
    for lim in doc.data.limits {
        let Some(used) = lim.percent_used else {
            continue;
        };
        let resets = parse_flex_time_ms(&lim.resets_at);
        match lim.kind.as_str() {
            "five_hour" => out.push(make_bucket_from_used(
                "cline-5h",
                None,
                "5h Limit",
                QuotaWindowKind::FiveHours,
                300,
                used,
                resets,
                None,
            )),
            "weekly" => out.push(make_bucket_from_used(
                "cline-weekly",
                None,
                "Weekly Limit",
                QuotaWindowKind::Weekly,
                10080,
                used,
                resets,
                None,
            )),
            "monthly" => out.push(make_bucket_from_used(
                "cline-monthly",
                None,
                "Monthly Limit",
                QuotaWindowKind::Monthly,
                43200,
                used,
                resets,
                None,
            )),
            _ => {}
        }
    }
    out
}

// ==================== 9. Kilo Code ====================

#[derive(Default)]
pub struct KiloQuotaProbe {
    pub(crate) api_base_url: Option<String>,
    pub(crate) profile_endpoint: Option<String>,
}

impl KiloQuotaProbe {
    pub(crate) fn resolve_token(
        &self,
        env: &QuotaFetchEnv,
    ) -> Option<(String, &'static str, String, String)> {
        if let Some(v) = env.env_var("KILO_API_KEY") {
            let em = extract_jwt_email(&v).unwrap_or_default();
            let sub = extract_jwt_subject(&v).unwrap_or_default();
            return Some((v, "api", em, sub));
        }
        let mut cands = Vec::with_capacity(3);
        if let Some(xdg) = env.env_var("XDG_DATA_HOME") {
            cands.push(PathBuf::from(xdg).join("kilo").join("auth.json"));
        }
        if let Some(home) = env.home() {
            cands.push(
                home.join(".local")
                    .join("share")
                    .join("kilo")
                    .join("auth.json"),
            );
        }
        if cfg!(target_os = "windows") {
            if let Some(app) = env.env_var("APPDATA") {
                cands.push(PathBuf::from(app).join("kilo").join("auth.json"));
            }
        }
        for cp in cands {
            let Ok(raw) = fs::read(&cp) else {
                continue;
            };
            let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&raw) else {
                continue;
            };
            if let Some(kilo) = object_field(&doc, "kilo") {
                if let Some(tok) = first_str(kilo, &["access"]) {
                    let email = first_str(kilo, &["email"])
                        .or_else(|| extract_jwt_email(&tok))
                        .unwrap_or_default();
                    let acc_id = id_string_field(kilo, &["accountId", "account_id", "userId"])
                        .or_else(|| extract_jwt_subject(&tok))
                        .unwrap_or_default();
                    return Some((tok, "cli", email, acc_id));
                }
            }
        }
        None
    }

    async fn fetch_profile(&self, env: &QuotaFetchEnv, token: &str) -> (String, String, String) {
        let endpoint = match &self.profile_endpoint {
            Some(ep) => ep.as_str(),
            None => {
                if self.api_base_url.is_some() {
                    return (String::new(), String::new(), String::new());
                }
                "https://api.kilo.ai/api/profile"
            }
        };
        let auth_hdr = format!("Bearer {token}");
        let Ok(resp) = env
            .http_do_request(
                Method::GET,
                endpoint,
                &[
                    ("Authorization", auth_hdr.as_str()),
                    ("Accept", "application/json"),
                ],
                None,
                Some(Duration::from_secs(5)),
            )
            .await
        else {
            return (String::new(), String::new(), String::new());
        };
        if resp.status != 200 {
            return (String::new(), String::new(), String::new());
        }
        let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&resp.body) else {
            return (String::new(), String::new(), String::new());
        };
        let usr = object_field(&doc, "user");
        let email = usr
            .and_then(|u| first_str(u, &["email"]))
            .or_else(|| first_str(&doc, &["email"]))
            .unwrap_or_default();
        let name = usr
            .and_then(|u| first_str(u, &["name"]))
            .or_else(|| first_str(&doc, &["name"]))
            .unwrap_or_default();
        let user_id = usr
            .and_then(|u| id_string_field(u, &["id", "userId"]))
            .or_else(|| id_string_field(&doc, &["id", "userId"]))
            .unwrap_or_default();
        (email, name, user_id)
    }
}

impl EnvQuotaProbe for KiloQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "kilo"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some((token, src, local_email, local_account_id)) = self.resolve_token(env) else {
                return diag_only_outcome(
                    make_diag(
                        "kilo",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Kilo 登录凭证"),
                    ),
                    None,
                );
            };
            let base = self
                .api_base_url
                .as_deref()
                .unwrap_or("https://app.kilo.ai/api/trpc");
            let endpoint = format!(
                "{}/user.getCreditBlocks,kiloPass.getState?batch=1&input=%7B%220%22%3A%7B%22json%22%3Anull%7D%2C%221%22%3A%7B%22json%22%3Anull%7D%7D",
                base.trim_end_matches('/')
            );
            let auth_hdr = format!("Bearer {token}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    &endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "kilo",
                            true,
                            true,
                            Some(src),
                            QuotaStatus::Error,
                            Some("请求 Kilo 额度接口失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) =
                    resolve_quota_account("kilo", &local_email, "", &local_account_id, &token);
                let snap = make_snapshot(
                    "kilo",
                    acc_key,
                    acc_label,
                    "",
                    src,
                    QuotaStatus::AuthExpired,
                    Some("Kilo 登录已过期，请运行 kilo auth login"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "kilo",
                        true,
                        false,
                        Some(src),
                        QuotaStatus::AuthExpired,
                        Some("Kilo 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "kilo",
                        true,
                        true,
                        Some(src),
                        QuotaStatus::RateLimited,
                        Some("Kilo 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Kilo 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "kilo",
                        true,
                        true,
                        Some(src),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let (buckets, plan) = parse_kilo_trpc_json(&resp.body);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "kilo",
                        true,
                        true,
                        Some(src),
                        QuotaStatus::Unavailable,
                        Some("未返回 Kilo 额度信息"),
                    ),
                    None,
                );
            }

            let mut email = local_email;
            let mut name = String::new();
            let mut user_id = local_account_id;
            if email.is_empty() {
                let (prof_email, prof_name, prof_id) = self.fetch_profile(env, &token).await;
                if !prof_email.is_empty() {
                    email = prof_email;
                }
                name = prof_name;
                if !prof_id.is_empty() {
                    user_id = prof_id;
                }
            }
            let (acc_key, acc_label) =
                resolve_quota_account_with_label("kilo", &email, "", &user_id, &name, &token);
            let eff_plan = first_non_empty_str(&[&plan, "Kilo"]);
            let snap = make_snapshot(
                "kilo",
                acc_key,
                acc_label,
                eff_plan,
                src,
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("kilo", true, true, Some(src), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

fn unwrap_trpc_data(entry: &Map<String, Value>) -> Option<&Map<String, Value>> {
    let res = object_field(entry, "result")?;
    match object_field(res, "data") {
        None => object_field(res, "json"),
        Some(data) => object_field(data, "json").or(Some(data)),
    }
}

pub fn parse_kilo_trpc_json(raw: &[u8]) -> (Vec<QuotaBucket>, String) {
    let Ok(Value::Array(arr)) = serde_json::from_slice::<Value>(raw) else {
        return (Vec::new(), String::new());
    };
    let mut buckets = Vec::with_capacity(2);
    let mut plan = String::new();

    // 0: user.getCreditBlocks（微美元 mUsd = 1e-6 USD）
    if let Some(payload) = arr
        .first()
        .and_then(Value::as_object)
        .and_then(unwrap_trpc_data)
    {
        if let Some(blocks) = payload.get("creditBlocks").and_then(Value::as_array) {
            let mut total = 0.0_f64;
            let mut rem = 0.0_f64;
            let mut seen = false;
            for item in blocks {
                let Some(bm) = item.as_object() else {
                    continue;
                };
                if let Some(a) = float_val_ok(bm, "amount_mUsd") {
                    total += a / 1_000_000.0;
                    seen = true;
                }
                if let Some(b) = float_val_ok(bm, "balance_mUsd") {
                    rem += b / 1_000_000.0;
                    seen = true;
                }
            }
            if seen && total > 0.0 {
                let mut b = make_bucket_from_remaining(
                    "kilo-credits",
                    None,
                    "Credits",
                    QuotaWindowKind::Credits,
                    0,
                    (rem / total) * 100.0,
                    None,
                    None,
                );
                b.used_value = Some((total - rem).max(0.0));
                b.limit_value = Some(total);
                b.unit = Some(String::from("USD"));
                buckets.push(b);
            }
        }
    }

    // 1: kiloPass.getState
    if let Some(payload) = arr
        .get(1)
        .and_then(Value::as_object)
        .and_then(unwrap_trpc_data)
    {
        let sub = object_field(payload, "subscription").unwrap_or(payload);
        plan = first_str(sub, &["tier", "planName"])
            .or_else(|| first_str(payload, &["tier"]))
            .unwrap_or_default();
        if let (Some(used), Some(base)) = (
            float_val_ok(sub, "currentPeriodUsageUsd"),
            float_val_ok(sub, "currentPeriodBaseCreditsUsd"),
        ) {
            let bonus = float_val_ok(sub, "currentPeriodBonusCreditsUsd")
                .unwrap_or(0.0)
                .max(0.0);
            let total = base + bonus;
            if total > 0.0 {
                let resets = sub
                    .get("nextBillingAt")
                    .and_then(parse_flex_time_ms)
                    .or_else(|| sub.get("nextRenewalAt").and_then(parse_flex_time_ms));
                let mut b = make_bucket_from_used(
                    "kilo-pass",
                    None,
                    "Kilo Pass",
                    QuotaWindowKind::Monthly,
                    43200,
                    (used / total) * 100.0,
                    resets,
                    None,
                );
                b.used_value = Some(used);
                b.limit_value = Some(total);
                b.unit = Some(String::from("USD"));
                buckets.push(b);
            }
        }
    }

    (buckets, plan)
}

// ==================== 10. OpenCode Go ====================

#[derive(Default)]
pub struct OpenCodeQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
}

impl OpenCodeQuotaProbe {
    pub(crate) fn resolve_token(
        &self,
        env: &QuotaFetchEnv,
    ) -> Option<(String, &'static str, String, String)> {
        if let Some(v) = env.env_var("OPENCODE_API_KEY") {
            let em = extract_jwt_email(&v).unwrap_or_default();
            let sub = extract_jwt_subject(&v).unwrap_or_default();
            return Some((v, "api", em, sub));
        }
        let mut cands = Vec::with_capacity(2);
        if let Some(xdg) = env.env_var("XDG_DATA_HOME") {
            cands.push(PathBuf::from(xdg).join("opencode").join("auth.json"));
        }
        if let Some(home) = env.home() {
            cands.push(
                home.join(".local")
                    .join("share")
                    .join("opencode")
                    .join("auth.json"),
            );
        }
        for cp in cands {
            if let Some(found) = read_opencode_auth_file(&cp) {
                return Some(found);
            }
        }
        None
    }
}

pub(crate) fn read_opencode_auth_file(
    path: &Path,
) -> Option<(String, &'static str, String, String)> {
    let raw = fs::read(path).ok()?;
    let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
        return None;
    };
    for key in ["opencode-go", "opencode"] {
        if let Some(m) = object_field(&doc, key) {
            if let Some(tok) = first_str(m, &["key", "access", "token"]) {
                let email = first_str(m, &["email"])
                    .or_else(|| extract_jwt_email(&tok))
                    .unwrap_or_default();
                let acc_id = id_string_field(m, &["accountId", "account_id", "userId"])
                    .or_else(|| extract_jwt_subject(&tok))
                    .unwrap_or_default();
                return Some((tok, "cli", email, acc_id));
            }
        }
    }
    None
}

impl EnvQuotaProbe for OpenCodeQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "opencode"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some((token, src, local_email, local_account_id)) = self.resolve_token(env) else {
                return diag_only_outcome(
                    make_diag(
                        "opencode",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 OpenCode Go 凭证"),
                    ),
                    None,
                );
            };
            let endpoint = self
                .api_endpoint
                .as_deref()
                .unwrap_or("https://opencode.ai/zen/go/v1/usage");
            let auth_hdr = format!("Bearer {token}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "opencode",
                            true,
                            true,
                            Some(src),
                            QuotaStatus::Error,
                            Some("请求 OpenCode Go 额度失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) =
                    resolve_quota_account("opencode", &local_email, "", &local_account_id, &token);
                let snap = make_snapshot(
                    "opencode",
                    acc_key,
                    acc_label,
                    "",
                    src,
                    QuotaStatus::AuthExpired,
                    Some("OpenCode Go 凭证无效或已过期"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "opencode",
                        true,
                        false,
                        Some(src),
                        QuotaStatus::AuthExpired,
                        Some("OpenCode Go 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "opencode",
                        true,
                        true,
                        Some(src),
                        QuotaStatus::RateLimited,
                        Some("OpenCode Go 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("OpenCode Go 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "opencode",
                        true,
                        true,
                        Some(src),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let buckets = parse_opencode_go_json(&resp.body, now_ms);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "opencode",
                        true,
                        true,
                        Some(src),
                        QuotaStatus::Unavailable,
                        Some("未返回 OpenCode Go 限额窗口"),
                    ),
                    None,
                );
            }

            let (resp_email, resp_id) = extract_generic_json_identity(&resp.body);
            let merged_email = first_non_empty_str(&[&local_email, &resp_email]);
            let merged_id = first_non_empty_str(&[&local_account_id, &resp_id]);
            let (acc_key, acc_label) =
                resolve_quota_account("opencode", merged_email, "", merged_id, &token);
            let snap = make_snapshot(
                "opencode",
                acc_key,
                acc_label,
                "OpenCode Go",
                src,
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("opencode", true, true, Some(src), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

pub fn parse_opencode_go_json(raw: &[u8], now_ms: TimestampMs) -> Vec<QuotaBucket> {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return Vec::new();
    };
    let Some(usage) = object_field(&doc, "usage") else {
        return Vec::new();
    };

    let mut out = Vec::with_capacity(3);
    for (key, id, label, win, mins) in [
        ("rolling", "opencode-5h", "5h Limit", QuotaWindowKind::FiveHours, 300),
        (
            "weekly",
            "opencode-weekly",
            "Weekly Limit",
            QuotaWindowKind::Weekly,
            10080,
        ),
        (
            "monthly",
            "opencode-monthly",
            "Monthly Limit",
            QuotaWindowKind::Monthly,
            43200,
        ),
    ] {
        let Some(m) = object_field(usage, key) else {
            continue;
        };
        let used_pct = ["usagePercent", "usedPercent", "used_percent", "percent"]
            .iter()
            .find_map(|pk| float_val_ok(m, pk))
            .or_else(|| {
                let u = float_val_ok(m, "used")?;
                let l = float_val_ok(m, "limit")?;
                (l > 0.0).then_some((u / l) * 100.0)
            });
        let Some(pct) = used_pct else {
            continue;
        };
        let resets = float_val_ok(m, "resetInSec")
            .filter(|&sec| sec > 0.0)
            .map(|sec| now_ms.saturating_add((sec * 1000.0) as i64))
            .or_else(|| {
                ["resetsAt", "resetAt", "reset_at", "resets_at"]
                    .iter()
                    .find_map(|rk| m.get(*rk).and_then(parse_flex_time_ms))
            });
        out.push(make_bucket_from_used(
            id, None, label, win, mins, pct, resets, None,
        ));
    }
    out
}

// ==================== 11. Kimi Code ====================

#[derive(Default)]
pub struct KimiQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
    pub(crate) profile_endpoint: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct KimiCreds {
    pub token: String,
    pub source: &'static str,
    pub email: String,
    pub user_id: String,
    pub expired: bool,
}

impl KimiQuotaProbe {
    pub(crate) fn resolve_token(
        &self,
        env: &QuotaFetchEnv,
        now_ms: TimestampMs,
    ) -> Option<KimiCreds> {
        if let Some(v) = env.env_var("KIMI_CODE_API_KEY") {
            return Some(KimiCreds {
                email: extract_jwt_email(&v).unwrap_or_default(),
                user_id: extract_jwt_subject(&v).unwrap_or_default(),
                token: v,
                source: "api",
                expired: false,
            });
        }
        let home_dir = env
            .env_var("KIMI_CODE_HOME")
            .map(PathBuf::from)
            .or_else(|| env.home().map(|h| h.join(".kimi-code")))?;
        let raw = fs::read(home_dir.join("credentials").join("kimi-code.json")).ok()?;
        let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
            return None;
        };
        let tok = first_str(&doc, &["access_token", "accessToken"])?;
        let email = first_str(&doc, &["email"])
            .or_else(|| extract_jwt_email(&tok))
            .unwrap_or_default();
        let user_id = id_string_field(&doc, &["user_id", "userId", "sub"])
            .or_else(|| extract_jwt_subject(&tok))
            .unwrap_or_default();
        // 只读不刷新，预留 60 秒安全边界避免发送临近过期的短令牌。
        let threshold_ms = now_ms.saturating_add(KIMI_EXPIRY_BUFFER_MS);
        let expired = ["expires_at", "expiresAt"]
            .iter()
            .filter_map(|k| doc.get(*k).and_then(parse_flex_time_ms))
            .any(|exp_ms| exp_ms < threshold_ms);
        Some(KimiCreds {
            token: tok,
            source: "cli",
            email,
            user_id,
            expired,
        })
    }

    async fn fetch_profile(
        &self,
        env: &QuotaFetchEnv,
        usage_endpoint: &str,
        token: &str,
    ) -> (String, String, String, String) {
        let derived_ep: String;
        let endpoint = match &self.profile_endpoint {
            Some(ep) => ep.as_str(),
            None => {
                if self.api_endpoint.is_some() {
                    return (String::new(), String::new(), String::new(), String::new());
                }
                if let Some(prefix) = usage_endpoint.strip_suffix("/usages") {
                    derived_ep = format!("{prefix}/me");
                    derived_ep.as_str()
                } else {
                    "https://api.kimi.com/coding/v1/me"
                }
            }
        };
        let auth_hdr = format!("Bearer {token}");
        let Ok(resp) = env
            .http_do_request(
                Method::GET,
                endpoint,
                &[
                    ("Authorization", auth_hdr.as_str()),
                    ("Accept", "application/json"),
                ],
                None,
                Some(Duration::from_secs(5)),
            )
            .await
        else {
            return (String::new(), String::new(), String::new(), String::new());
        };
        if resp.status != 200 {
            return (String::new(), String::new(), String::new(), String::new());
        }
        let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&resp.body) else {
            return (String::new(), String::new(), String::new(), String::new());
        };
        let node = object_field(&doc, "user").unwrap_or(&doc);
        let email = first_str(node, &["email"])
            .or_else(|| first_str(&doc, &["email"]))
            .unwrap_or_default();
        let nickname = first_str(node, &["nickname"])
            .or_else(|| first_str(&doc, &["nickname"]))
            .or_else(|| first_str(node, &["name"]))
            .unwrap_or_default();
        let user_id = id_string_field(node, &["user_id", "userId", "id"])
            .or_else(|| id_string_field(&doc, &["user_id", "userId", "id"]))
            .unwrap_or_default();
        let plan_tier = first_str(node, &["user_level_name"])
            .or_else(|| first_str(&doc, &["user_level_name"]))
            .unwrap_or_default();
        (email, nickname, user_id, plan_tier)
    }
}

impl EnvQuotaProbe for KimiQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "kimi"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some(creds) = self.resolve_token(env, now_ms) else {
                return diag_only_outcome(
                    make_diag(
                        "kimi",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Kimi Code 凭证"),
                    ),
                    None,
                );
            };
            if creds.expired {
                let (acc_key, acc_label) = resolve_quota_account(
                    "kimi",
                    &creds.email,
                    "",
                    &creds.user_id,
                    &creds.token,
                );
                let snap = make_snapshot(
                    "kimi",
                    acc_key,
                    acc_label,
                    "",
                    "cli",
                    QuotaStatus::AuthExpired,
                    Some("Kimi CLI 登录已过期，请运行 kimi 续期"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "kimi",
                        true,
                        false,
                        Some("cli"),
                        QuotaStatus::AuthExpired,
                        Some("Kimi 本地访问令牌已过期"),
                    ),
                    None,
                );
            }

            let endpoint = if let Some(ep) = &self.api_endpoint {
                ep.clone()
            } else {
                let mut custom = None;
                if creds.source == "api" {
                    if let Some(base) = env.env_var("KIMI_CODE_BASE_URL") {
                        if let Ok(safe) = ensure_https_only(&base, false) {
                            custom = Some(format!("{}/usages", safe.trim_end_matches('/')));
                        }
                    }
                }
                custom.unwrap_or_else(|| String::from("https://api.kimi.com/coding/v1/usages"))
            };

            let auth_hdr = format!("Bearer {}", creds.token);
            let resp = match env
                .http_do_request(
                    Method::GET,
                    &endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "kimi",
                            true,
                            true,
                            Some(creds.source),
                            QuotaStatus::Error,
                            Some("请求 Kimi Code 额度失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) = resolve_quota_account(
                    "kimi",
                    &creds.email,
                    "",
                    &creds.user_id,
                    &creds.token,
                );
                let snap = make_snapshot(
                    "kimi",
                    acc_key,
                    acc_label,
                    "",
                    creds.source,
                    QuotaStatus::AuthExpired,
                    Some("Kimi Code 凭证无效或已过期"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "kimi",
                        true,
                        false,
                        Some(creds.source),
                        QuotaStatus::AuthExpired,
                        Some("Kimi 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "kimi",
                        true,
                        true,
                        Some(creds.source),
                        QuotaStatus::RateLimited,
                        Some("Kimi 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Kimi 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "kimi",
                        true,
                        true,
                        Some(creds.source),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let (buckets, mut plan) = parse_kimi_usage_json(&resp.body);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "kimi",
                        true,
                        true,
                        Some(creds.source),
                        QuotaStatus::Unavailable,
                        Some("未返回 Kimi 限额数据"),
                    ),
                    None,
                );
            }

            let (usage_email, usage_user_id) = extract_generic_json_identity(&resp.body);
            let mut email = first_non_empty_str(&[&creds.email, &usage_email]).to_owned();
            let mut user_id = first_non_empty_str(&[&usage_user_id, &creds.user_id]).to_owned();
            let mut nickname = String::new();
            if email.is_empty() {
                let (prof_email, prof_nick, prof_id, prof_plan) =
                    self.fetch_profile(env, &endpoint, &creds.token).await;
                if !prof_email.is_empty() {
                    email = prof_email;
                }
                nickname = prof_nick;
                if !prof_id.is_empty() {
                    user_id = prof_id;
                }
                if plan.is_empty() {
                    plan = prof_plan;
                }
            }

            let (acc_key, acc_label) = resolve_quota_account_with_label(
                "kimi",
                &email,
                "",
                &user_id,
                &nickname,
                &creds.token,
            );
            let eff_plan = first_non_empty_str(&[&plan, "Kimi Code"]);
            let snap = make_snapshot(
                "kimi",
                acc_key,
                acc_label,
                eff_plan,
                creds.source,
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("kimi", true, true, Some(creds.source), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

pub fn parse_kimi_usage_json(raw: &[u8]) -> (Vec<QuotaBucket>, String) {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return (Vec::new(), String::new());
    };
    let user_obj = object_field(&doc, "user");
    let plan = first_str(&doc, &["membership"])
        .or_else(|| object_field(&doc, "membership").and_then(|m| first_str(m, &["level"])))
        .or_else(|| {
            user_obj
                .and_then(|u| object_field(u, "membership"))
                .and_then(|m| first_str(m, &["name", "level"]))
        })
        .or_else(|| first_str(&doc, &["planName"]))
        .unwrap_or_default();

    let mut buckets = Vec::new();

    if let Some(limits) = doc.get("limits").and_then(Value::as_array) {
        for (idx, item) in limits.iter().enumerate() {
            let Some(lm) = item.as_object() else {
                continue;
            };
            let win_obj = object_field(lm, "window");
            let Some(det) = object_field(lm, "detail") else {
                continue;
            };
            let Some(lim) = float_val_ok(det, "limit") else {
                continue;
            };
            if lim <= 0.0 {
                continue;
            }
            let used = match (float_val_ok(det, "used"), float_val_ok(det, "remaining")) {
                (Some(u), _) => u,
                (None, Some(r)) => (lim - r).max(0.0),
                (None, None) => 0.0,
            };
            let dur_i64 = win_obj
                .and_then(|w| first_i64(w, &["duration"]))
                .filter(|&d| d > 0)
                .unwrap_or(300);
            let dur = u32::try_from(dur_i64).unwrap_or(300);
            let (win, label) = classify_window_by_minutes(dur);
            let resets = det.get("resetTime").and_then(parse_flex_time_ms);
            let mut b = make_bucket_from_used(
                format!("kimi-limit-{idx}"),
                None,
                label,
                win,
                dur,
                (used / lim) * 100.0,
                resets,
                None,
            );
            b.used_value = Some(used);
            b.limit_value = Some(lim);
            b.unit = Some(String::from("requests"));
            buckets.push(b);
        }
    }

    if let Some(u) = object_field(&doc, "usage") {
        if let Some(lim) = float_val_ok(u, "limit") {
            if lim > 0.0 {
                let used = match (float_val_ok(u, "used"), float_val_ok(u, "remaining")) {
                    (Some(v), _) => v,
                    (None, Some(r)) => (lim - r).max(0.0),
                    (None, None) => 0.0,
                };
                let resets = u.get("resetTime").and_then(parse_flex_time_ms);
                let mut b = make_bucket_from_used(
                    "kimi-weekly",
                    None,
                    "Weekly Limit",
                    QuotaWindowKind::Weekly,
                    10080,
                    (used / lim) * 100.0,
                    resets,
                    None,
                );
                b.used_value = Some(used);
                b.limit_value = Some(lim);
                b.unit = Some(String::from("requests"));
                buckets.push(b);
            }
        }
    }

    (buckets, plan)
}

// ==================== 12. Factory Droid ====================

#[derive(Default)]
pub struct DroidQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
    pub(crate) profile_endpoint: Option<String>,
}

impl DroidQuotaProbe {
    pub(crate) fn resolve_api_key(&self, env: &QuotaFetchEnv) -> String {
        if let Some(v) = env.env_var("FACTORY_API_KEY") {
            return v;
        }
        let Some(home) = env.home() else {
            return String::new();
        };
        let Ok(content) = fs::read_to_string(home.join(".factory").join(".env")) else {
            return String::new();
        };
        for raw_line in content.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let stripped = line.strip_prefix("export ").unwrap_or(line);
            if let Some(rest) = stripped.strip_prefix("FACTORY_API_KEY=") {
                let val = rest.trim().trim_matches(['"', '\'']);
                if !val.is_empty() {
                    return val.to_owned();
                }
            }
        }
        String::new()
    }

    pub(crate) fn resolve_credentials(
        &self,
        env: &QuotaFetchEnv,
    ) -> Option<(String, String, String)> {
        let mut auth_tok = String::new();
        let mut email = String::new();
        let mut user_id = String::new();

        if let Some(home) = env.home() {
            if let Ok(raw) = fs::read(home.join(".factory").join("auth.json")) {
                if let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&raw) {
                    auth_tok = first_str(&doc, &["access_token", "accessToken"]).unwrap_or_default();
                    let usr = object_field(&doc, "user");
                    email = usr
                        .and_then(|u| first_str(u, &["email"]))
                        .or_else(|| first_str(&doc, &["email"]))
                        .or_else(|| extract_jwt_email(&auth_tok))
                        .unwrap_or_default();
                    user_id = usr
                        .and_then(|u| id_string_field(u, &["id", "userId"]))
                        .or_else(|| {
                            id_string_field(
                                &doc,
                                &["active_organization_id", "organization_id", "org_id"],
                            )
                        })
                        .or_else(|| extract_jwt_subject(&auth_tok))
                        .unwrap_or_default();
                }
            }
        }

        let mut api_key = self.resolve_api_key(env);
        if api_key.is_empty() {
            api_key = auth_tok;
        }
        if api_key.is_empty() {
            return None;
        }
        if email.is_empty() {
            email = extract_jwt_email(&api_key).unwrap_or_default();
        }
        if user_id.is_empty() {
            user_id = extract_jwt_subject(&api_key).unwrap_or_default();
        }
        Some((api_key, email, user_id))
    }

    async fn fetch_profile(&self, env: &QuotaFetchEnv, token: &str) -> (String, String) {
        let endpoint = match &self.profile_endpoint {
            Some(ep) => ep.as_str(),
            None => {
                if self.api_endpoint.is_some() {
                    return (String::new(), String::new());
                }
                "https://api.factory.ai/api/app/auth/me"
            }
        };
        let auth_hdr = format!("Bearer {token}");
        let Ok(resp) = env
            .http_do_request(
                Method::GET,
                endpoint,
                &[
                    ("Authorization", auth_hdr.as_str()),
                    ("Accept", "application/json"),
                    ("Origin", "https://app.factory.ai"),
                    ("Referer", "https://app.factory.ai/"),
                    ("x-factory-client", "web-app"),
                ],
                None,
                Some(Duration::from_secs(4)),
            )
            .await
        else {
            return (String::new(), String::new());
        };
        if resp.status != 200 {
            return (String::new(), String::new());
        }
        extract_generic_json_identity(&resp.body)
    }
}

impl EnvQuotaProbe for DroidQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "droid"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some((api_key, local_email, local_user_id)) = self.resolve_credentials(env) else {
                return diag_only_outcome(
                    make_diag(
                        "droid",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Factory Droid API Key"),
                    ),
                    None,
                );
            };
            let endpoint = self
                .api_endpoint
                .as_deref()
                .unwrap_or("https://api.factory.ai/api/billing/limits");
            let auth_hdr = format!("Bearer {api_key}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                        ("Origin", "https://app.factory.ai"),
                        ("Referer", "https://app.factory.ai/"),
                        ("x-factory-client", "web-app"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "droid",
                            true,
                            true,
                            Some("api"),
                            QuotaStatus::Error,
                            Some("请求 Factory Droid 额度失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) =
                    resolve_quota_account("droid", &local_email, "", &local_user_id, &api_key);
                let snap = make_snapshot(
                    "droid",
                    acc_key,
                    acc_label,
                    "",
                    "api",
                    QuotaStatus::AuthExpired,
                    Some("Factory API Key 无效或已失效"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "droid",
                        true,
                        false,
                        Some("api"),
                        QuotaStatus::AuthExpired,
                        Some("Droid 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "droid",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::RateLimited,
                        Some("Droid 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Droid 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "droid",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let (buckets, plan) = parse_droid_billing_json(&resp.body);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "droid",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::Unavailable,
                        Some("未返回 Droid 限额窗口"),
                    ),
                    None,
                );
            }

            let (resp_email, resp_id) = extract_generic_json_identity(&resp.body);
            let mut email = first_non_empty_str(&[&local_email, &resp_email]).to_owned();
            let mut user_id = first_non_empty_str(&[&local_user_id, &resp_id]).to_owned();
            if email.is_empty() {
                let (prof_email, prof_id) = self.fetch_profile(env, &api_key).await;
                if !prof_email.is_empty() {
                    email = prof_email;
                }
                if !prof_id.is_empty() {
                    user_id = prof_id;
                }
            }
            let (acc_key, acc_label) =
                resolve_quota_account("droid", &email, "", &user_id, &api_key);
            let eff_plan = first_non_empty_str(&[&plan, "Factory"]);
            let snap = make_snapshot(
                "droid",
                acc_key,
                acc_label,
                eff_plan,
                "api",
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("droid", true, true, Some("api"), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

pub fn parse_droid_billing_json(raw: &[u8]) -> (Vec<QuotaBucket>, String) {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return (Vec::new(), String::new());
    };
    let plan = first_str(&doc, &["plan", "planName", "tier"]).unwrap_or_default();
    let mut buckets = Vec::with_capacity(3);

    let specs: [(&[&str], &str, &str, QuotaWindowKind, u32); 3] = [
        (
            &["fiveHour", "five_hour", "session"],
            "droid-5h",
            "5h Limit",
            QuotaWindowKind::FiveHours,
            300,
        ),
        (
            &["weekly", "sevenDay", "seven_day"],
            "droid-weekly",
            "Weekly Limit",
            QuotaWindowKind::Weekly,
            10080,
        ),
        (
            &["monthly", "billingPeriod"],
            "droid-monthly",
            "Monthly Limit",
            QuotaWindowKind::Monthly,
            43200,
        ),
    ];

    for (keys, id, label, win, mins) in specs {
        let Some(wm) = keys.iter().find_map(|k| object_field(&doc, k)) else {
            continue;
        };
        let used_pct = float_val_ok(wm, "usedPercent")
            .or_else(|| float_val_ok(wm, "percentUsed"))
            .or_else(|| {
                let u = float_val_ok(wm, "used")?;
                let l = float_val_ok(wm, "limit")?;
                (l > 0.0).then_some((u / l) * 100.0)
            });
        let Some(pct) = used_pct else {
            continue;
        };
        let resets = wm
            .get("resetsAt")
            .and_then(parse_flex_time_ms)
            .or_else(|| wm.get("resetAt").and_then(parse_flex_time_ms));
        buckets.push(make_bucket_from_used(
            id, None, label, win, mins, pct, resets, None,
        ));
    }

    (buckets, plan)
}

// ==================== 13. Hermes (Nous Portal) ====================

#[derive(Default)]
pub struct HermesQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct HermesCreds {
    pub token: String,
    pub portal_base: String,
    pub email: String,
    pub user_id: String,
    pub expired: bool,
}

impl HermesQuotaProbe {
    pub(crate) fn resolve_token(
        &self,
        env: &QuotaFetchEnv,
        now_ms: TimestampMs,
    ) -> Option<HermesCreds> {
        if let Some(v) = env.env_var("NOUS_PORTAL_ACCESS_TOKEN") {
            return Some(HermesCreds {
                email: extract_jwt_email(&v).unwrap_or_default(),
                user_id: extract_jwt_subject(&v).unwrap_or_default(),
                token: v,
                portal_base: String::new(),
                expired: false,
            });
        }
        let cands = if let Some(hh) = env.env_var("HERMES_HOME") {
            vec![PathBuf::from(hh).join("auth.json")]
        } else {
            let h = env.home()?;
            vec![
                h.join(".hermes").join("auth.json"),
                h.join(".hermes").join("shared").join("nous_auth.json"),
            ]
        };

        for cp in cands {
            let Ok(raw) = fs::read(&cp) else {
                continue;
            };
            let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&raw) else {
                continue;
            };
            let node = object_field(&doc, "nous").unwrap_or(&doc);
            let Some(tok) = first_str(node, &["access_token", "accessToken"]) else {
                continue;
            };
            let portal_base = first_str(node, &["portal_base_url"]).unwrap_or_default();
            let email = first_str(node, &["email"])
                .or_else(|| extract_jwt_email(&tok))
                .unwrap_or_default();
            let user_id = id_string_field(node, &["user_id", "userId", "sub"])
                .or_else(|| extract_jwt_subject(&tok))
                .unwrap_or_default();
            let expired = ["expires_at", "expiresAt"]
                .iter()
                .filter_map(|k| node.get(*k).and_then(parse_flex_time_ms))
                .any(|exp_ms| exp_ms < now_ms);
            return Some(HermesCreds {
                token: tok,
                portal_base,
                email,
                user_id,
                expired,
            });
        }
        None
    }
}

/// 严格校验来自 `auth.json` 的 `portal_base_url`，仅放行 `nousresearch.com` 及其子域名的 HTTPS 地址防 SSRF。
pub fn resolve_hermes_portal_base(env: &QuotaFetchEnv, auth_portal_base: &str) -> String {
    if let Some(ov) = env
        .env_var("NOUS_PORTAL_BASE_URL")
        .or_else(|| env.env_var("HERMES_PORTAL_BASE_URL"))
    {
        if let Ok(safe) = ensure_https_only(&ov, false) {
            return safe.trim_end_matches('/').to_owned();
        }
    }
    let trimmed = auth_portal_base.trim();
    if !trimmed.is_empty() {
        if let Ok(parsed) = Url::parse(trimmed) {
            if parsed.scheme().eq_ignore_ascii_case("https") {
                if let Some(host) = parsed.host_str() {
                    let h = host.to_ascii_lowercase();
                    if h == "nousresearch.com" || h.ends_with(".nousresearch.com") {
                        return trimmed.trim_end_matches('/').to_owned();
                    }
                }
            }
        }
    }
    String::from("https://portal.nousresearch.com")
}

impl EnvQuotaProbe for HermesQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "hermes"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some(creds) = self.resolve_token(env, now_ms) else {
                return diag_only_outcome(
                    make_diag(
                        "hermes",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Hermes / Nous Portal 登录凭证"),
                    ),
                    None,
                );
            };
            if creds.expired {
                let (acc_key, acc_label) = resolve_quota_account(
                    "hermes",
                    &creds.email,
                    "",
                    &creds.user_id,
                    &creds.token,
                );
                let snap = make_snapshot(
                    "hermes",
                    acc_key,
                    acc_label,
                    "",
                    "oauth",
                    QuotaStatus::AuthExpired,
                    Some("Hermes 登录令牌已过期，请运行 hermes 刷新"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "hermes",
                        true,
                        false,
                        Some("oauth"),
                        QuotaStatus::AuthExpired,
                        Some("Nous Portal 令牌已过期"),
                    ),
                    None,
                );
            }

            let endpoint = match &self.api_endpoint {
                Some(ep) => ep.clone(),
                None => {
                    let base = resolve_hermes_portal_base(env, &creds.portal_base);
                    format!("{base}/api/oauth/account")
                }
            };
            let auth_hdr = format!("Bearer {}", creds.token);
            let resp = match env
                .http_do_request(
                    Method::GET,
                    &endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "hermes",
                            true,
                            true,
                            Some("oauth"),
                            QuotaStatus::Error,
                            Some("请求 Nous Portal 额度失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) = resolve_quota_account(
                    "hermes",
                    &creds.email,
                    "",
                    &creds.user_id,
                    &creds.token,
                );
                let snap = make_snapshot(
                    "hermes",
                    acc_key,
                    acc_label,
                    "",
                    "oauth",
                    QuotaStatus::AuthExpired,
                    Some("Nous Portal 令牌已过期，请运行 hermes 刷新"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "hermes",
                        true,
                        false,
                        Some("oauth"),
                        QuotaStatus::AuthExpired,
                        Some("Nous Portal 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "hermes",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::RateLimited,
                        Some("Nous Portal 限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Nous Portal 返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "hermes",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let Some(mut snap) = parse_hermes_account_json(&resp.body, now_ms) else {
                return diag_only_outcome(
                    make_diag(
                        "hermes",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Unavailable,
                        Some("未返回 Nous Portal 额度数据"),
                    ),
                    None,
                );
            };
            if snap.account_key.is_empty() || snap.account_key == "default" {
                let (k, l) = resolve_quota_account(
                    "hermes",
                    &creds.email,
                    "",
                    &creds.user_id,
                    &creds.token,
                );
                snap.account_key = k;
                snap.account_label = non_empty_opt(&l);
            }
            reportable_outcome(
                snap,
                make_diag("hermes", true, true, Some("oauth"), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

pub fn parse_hermes_account_json(raw: &[u8], now_ms: TimestampMs) -> Option<AgentQuotaSnapshot> {
    let Value::Object(doc) = serde_json::from_slice::<Value>(raw).ok()? else {
        return None;
    };
    let sub = object_field(&doc, "subscription");
    let plan = sub
        .and_then(|s| first_str(s, &["plan"]))
        .unwrap_or_default();
    let mut buckets = Vec::new();

    if let Some(sub_map) = sub {
        if let (Some(grant), Some(rem)) = (
            float_val_ok(sub_map, "monthly_credits"),
            float_val_ok(sub_map, "credits_remaining"),
        ) {
            if grant > 0.0 {
                let resets = sub_map
                    .get("current_period_end")
                    .and_then(parse_flex_time_ms);
                let mut b = make_bucket_from_remaining(
                    "hermes-monthly",
                    None,
                    "Monthly Credits",
                    QuotaWindowKind::Monthly,
                    43200,
                    (rem / grant) * 100.0,
                    resets,
                    None,
                );
                b.used_value = Some((grant - rem).max(0.0));
                b.limit_value = Some(grant);
                b.unit = Some(String::from("USD"));
                buckets.push(b);
            }
        }
    }

    if buckets.is_empty() {
        if let Some(topup) = float_val_ok(&doc, "purchased_credits_remaining") {
            if topup > 0.0 {
                buckets.push(QuotaBucket {
                    id: String::from("hermes-topup"),
                    group: None,
                    label: String::from("Top-up Credits"),
                    window: QuotaWindowKind::Credits,
                    window_minutes: None,
                    remaining_pct: None,
                    used_pct: None,
                    used_value: None,
                    limit_value: Some(topup),
                    unit: Some(String::from("USD")),
                    resets_at_ms: None,
                    reset_text: Some(format!("${topup:.2} remaining")),
                    idle: false,
                });
            }
        }
    }

    if buckets.is_empty() {
        return None;
    }

    let usr = object_field(&doc, "user");
    let email = usr
        .and_then(|u| first_str(u, &["email"]))
        .or_else(|| first_str(&doc, &["email"]))
        .unwrap_or_default();
    let username = usr
        .and_then(|u| first_str(u, &["username"]))
        .unwrap_or_default();
    let display_name = usr.and_then(|u| first_str(u, &["name"])).unwrap_or_default();
    let user_id = usr
        .and_then(|u| id_string_field(u, &["id", "user_id", "userId"]))
        .or_else(|| id_string_field(&doc, &["user_id", "userId"]))
        .unwrap_or_default();

    let (acc_key, acc_label) =
        resolve_quota_account_with_label("hermes", &email, &username, &user_id, &display_name, "");
    let eff_plan = first_non_empty_str(&[&plan, "Nous Portal"]);
    Some(make_snapshot(
        "hermes",
        acc_key,
        acc_label,
        eff_plan,
        "oauth",
        QuotaStatus::Ok,
        None,
        buckets,
        now_ms,
        now_ms,
    ))
}

// ==================== 14. ZCode (Z.ai / GLM Coding Plan) ====================

#[derive(Default)]
pub struct ZCodeQuotaProbe {
    pub(crate) api_endpoint: Option<String>,
}

impl ZCodeQuotaProbe {
    pub(crate) fn resolve_api_key(&self, env: &QuotaFetchEnv) -> Option<(String, bool)> {
        if let Some(v) = env.env_var("Z_AI_API_KEY") {
            let host = env
                .env_var("Z_AI_API_HOST")
                .unwrap_or_default()
                .to_ascii_lowercase();
            return Some((v, host.contains("bigmodel.cn")));
        }
        for key in [
            "BIGMODEL_API_KEY",
            "ZHIPU_API_KEY",
            "ZHIPUAI_API_KEY",
            "GLM_API_KEY",
        ] {
            if let Some(v) = env.env_var(key) {
                return Some((v, true));
            }
        }
        let home = env.home()?;
        for rel in [
            Path::new(".coding-relay").join("glm-api-key"),
            Path::new(".config").join("bigmodel").join("api_key"),
            Path::new(".config").join("zhipu").join("api_key"),
        ] {
            if let Ok(raw) = fs::read_to_string(home.join(rel)) {
                let v = raw.trim();
                if !v.is_empty() {
                    return Some((v.to_owned(), true));
                }
            }
        }
        None
    }
}

impl EnvQuotaProbe for ZCodeQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "zcode"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let Some((api_key, is_cn)) = self.resolve_api_key(env) else {
                return diag_only_outcome(
                    make_diag(
                        "zcode",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Z.ai / 智谱 Coding Plan 密钥"),
                    ),
                    None,
                );
            };

            let endpoint = if let Some(ep) = &self.api_endpoint {
                ep.clone()
            } else {
                let custom = env
                    .env_var("Z_AI_QUOTA_URL")
                    .and_then(|ov| ensure_https_only(&ov, false).ok());
                custom.unwrap_or_else(|| {
                    if is_cn {
                        String::from("https://open.bigmodel.cn/api/monitor/usage/quota/limit")
                    } else {
                        String::from("https://api.z.ai/api/monitor/usage/quota/limit")
                    }
                })
            };

            let auth_hdr = format!("Bearer {api_key}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    &endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "zcode",
                            true,
                            true,
                            Some("api"),
                            QuotaStatus::Error,
                            Some("请求 Z.ai 额度接口失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let (acc_key, acc_label) = resolve_quota_account("zcode", "", "", "", &api_key);
                let snap = make_snapshot(
                    "zcode",
                    acc_key,
                    acc_label,
                    "",
                    "api",
                    QuotaStatus::AuthExpired,
                    Some("Z.ai / 智谱密钥无效或已失效"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "zcode",
                        true,
                        false,
                        Some("api"),
                        QuotaStatus::AuthExpired,
                        Some("Z.ai 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "zcode",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::RateLimited,
                        Some("Z.ai 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Z.ai 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "zcode",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let (buckets, plan) = parse_zcode_quota_json(&resp.body, now_ms);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "zcode",
                        true,
                        true,
                        Some("api"),
                        QuotaStatus::Unavailable,
                        Some("未返回 Coding Plan 限额窗口"),
                    ),
                    None,
                );
            }

            let (resp_email, resp_id) = extract_generic_json_identity(&resp.body);
            let (acc_key, acc_label) =
                resolve_quota_account("zcode", &resp_email, "", &resp_id, &api_key);
            let eff_plan = first_non_empty_str(&[&plan, "Coding Plan"]);
            let snap = make_snapshot(
                "zcode",
                acc_key,
                acc_label,
                eff_plan,
                "api",
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("zcode", true, true, Some("api"), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

pub fn parse_zcode_quota_json(raw: &[u8], now_ms: TimestampMs) -> (Vec<QuotaBucket>, String) {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return (Vec::new(), String::new());
    };
    let data = object_field(&doc, "data").unwrap_or(&doc);
    let plan = first_str(data, &["planName", "plan", "packageName", "level"]).unwrap_or_default();
    let Some(limits) = data.get("limits").and_then(Value::as_array) else {
        return (Vec::new(), plan);
    };

    let mut buckets = Vec::with_capacity(limits.len());
    for (idx, item) in limits.iter().enumerate() {
        let Some(m) = item.as_object() else {
            continue;
        };
        let typ = first_str(m, &["type"])
            .unwrap_or_default()
            .to_ascii_uppercase();
        if !matches!(typ.as_str(), "TOKENS_LIMIT" | "CREDIT_LIMIT" | "TIME_LIMIT") {
            continue;
        }
        let mut used_pct = float_val_ok(m, "percentage");
        let limit_val = float_val_ok(m, "usage");
        let curr_val = float_val_ok(m, "currentValue");
        let rem_val = float_val_ok(m, "remaining");

        if let Some(lim) = limit_val {
            if lim > 0.0 {
                if let Some(curr) = curr_val {
                    used_pct = Some((curr / lim) * 100.0);
                } else if let Some(rem) = rem_val {
                    used_pct = Some(((lim - rem) / lim) * 100.0);
                }
            }
        }
        let Some(pct) = used_pct else {
            continue;
        };

        let unit_code = first_i64(m, &["unit"]).unwrap_or(0);
        let num = first_i64(m, &["number"]).unwrap_or(0).max(0);
        let mins_i64 = match unit_code {
            1 => num.saturating_mul(1440),  // days
            3 => num.saturating_mul(60),    // hours
            5 => num,                       // minutes
            6 => num.saturating_mul(10080), // weeks
            _ => 0,
        };
        let mins = u32::try_from(mins_i64).unwrap_or(0);
        let (win, mut label) = classify_window_by_minutes(mins);
        if typ == "TIME_LIMIT" {
            label = String::from("MCP Limit");
        }
        let mut resets = m.get("nextResetTime").and_then(parse_flex_time_ms);
        // 智谱 5h 滚动窗偶发返回下月重置时间戳，超过 5h01m 时丢弃以防前端倒计时错乱。
        if win == QuotaWindowKind::FiveHours
            && resets.is_some_and(|r| r.saturating_sub(now_ms) > ZCODE_5H_MAX_RESET_MS)
        {
            resets = None;
        }
        // 保留小写 type（含 time_limit），供服务端窗口用量关联自动排除 MCP 调用次数桶。
        let id = format!("zcode-{}-{idx}", typ.to_ascii_lowercase());
        let mut b = make_bucket_from_used(id, None, label, win, mins, pct, resets, None);
        if let Some(lim) = limit_val {
            if lim > 0.0 {
                b.limit_value = Some(lim);
                if let Some(curr) = curr_val {
                    b.used_value = Some(curr);
                }
            }
        }
        buckets.push(b);
    }

    (buckets, plan)
}

// ==================== 15. Gemini CLI ====================

#[derive(Default)]
pub struct GeminiQuotaProbe {
    pub(crate) load_code_assist_url: Option<String>,
    pub(crate) retrieve_quota_url: Option<String>,
}

pub(crate) fn read_gemini_oauth_creds(
    path: &Path,
    now_ms: TimestampMs,
) -> Option<(String, String, bool)> {
    let raw = fs::read(path).ok()?;
    let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
        return None;
    };
    let tok = first_str(&doc, &["access_token"])?;
    let email = first_str(&doc, &["id_token"])
        .and_then(|id_tok| extract_jwt_email(&id_tok))
        .unwrap_or_default();
    let expired = doc
        .get("expiry_date")
        .and_then(parse_flex_time_ms)
        .is_some_and(|exp_ms| exp_ms < now_ms);
    Some((tok, email, expired))
}

impl EnvQuotaProbe for GeminiQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "gemini"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let creds = env
                .home()
                .map(|h| h.join(".gemini").join("oauth_creds.json"))
                .and_then(|p| read_gemini_oauth_creds(&p, now_ms));
            let Some((token, email, expired)) = creds else {
                return diag_only_outcome(
                    make_diag(
                        "gemini",
                        false,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Gemini CLI OAuth 凭证"),
                    ),
                    None,
                );
            };
            if expired {
                let (acc_key, acc_label) = resolve_quota_account("gemini", &email, "", "", &token);
                let snap = make_snapshot(
                    "gemini",
                    acc_key,
                    acc_label,
                    "",
                    "oauth",
                    QuotaStatus::AuthExpired,
                    Some("Gemini CLI 登录已过期，请运行 gemini 刷新"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "gemini",
                        true,
                        false,
                        Some("oauth"),
                        QuotaStatus::AuthExpired,
                        Some("Gemini OAuth 令牌已过期"),
                    ),
                    None,
                );
            }

            let auth_hdr = format!("Bearer {token}");
            let headers = [
                ("Authorization", auth_hdr.as_str()),
                ("Content-Type", "application/json"),
                ("Accept", "application/json"),
            ];

            // Step 1: loadCodeAssist（获取项目、套餐与 UNSUPPORTED_CLIENT 迁移标志，失败不致命）。
            let load_url = self
                .load_code_assist_url
                .as_deref()
                .unwrap_or("https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist");
            let mut project = String::new();
            let mut plan_tier = String::new();
            let mut unsupported_client = false;

            if let Ok(resp) = env
                .http_do_request(
                    Method::POST,
                    load_url,
                    &headers,
                    Some(br#"{"metadata":{"ideType":"GEMINI_CLI","pluginType":"GEMINI"}}"#),
                    None,
                )
                .await
            {
                if resp.status == 200 {
                    if let Ok(Value::Object(ldoc)) = serde_json::from_slice::<Value>(&resp.body) {
                        project = first_str(&ldoc, &["cloudaicompanionProject"]).unwrap_or_default();
                        plan_tier = object_field(&ldoc, "paidTier")
                            .and_then(|p| first_str(p, &["name"]))
                            .or_else(|| {
                                object_field(&ldoc, "currentTier")
                                    .and_then(|c| first_str(c, &["name"]))
                            })
                            .unwrap_or_default();
                        if plan_tier.is_empty() {
                            if let Some(inelig) =
                                ldoc.get("ineligibleTiers").and_then(Value::as_array)
                            {
                                for it in inelig {
                                    if let Some(im) = it.as_object() {
                                        if first_str(im, &["reasonCode"]).is_some_and(|rc| {
                                            rc.eq_ignore_ascii_case("UNSUPPORTED_CLIENT")
                                        }) {
                                            unsupported_client = true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Step 2: retrieveUserQuota
            let quota_url = self
                .retrieve_quota_url
                .as_deref()
                .unwrap_or("https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota");
            let q_req = if project.is_empty() {
                b"{}".to_vec()
            } else {
                serde_json::to_vec(&json!({ "project": project })).unwrap_or_else(|_| b"{}".to_vec())
            };

            let resp = match env
                .http_do_request(Method::POST, quota_url, &headers, Some(&q_req), None)
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    return diag_only_outcome(
                        make_diag(
                            "gemini",
                            true,
                            true,
                            Some("oauth"),
                            QuotaStatus::Error,
                            Some("请求 Gemini 额度接口失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 {
                let (acc_key, acc_label) =
                    resolve_quota_account("gemini", &email, "", &project, &token);
                let snap = make_snapshot(
                    "gemini",
                    acc_key,
                    acc_label,
                    "",
                    "oauth",
                    QuotaStatus::AuthExpired,
                    Some("Gemini CLI 登录已失效"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "gemini",
                        true,
                        false,
                        Some("oauth"),
                        QuotaStatus::AuthExpired,
                        Some("Gemini 鉴权失败"),
                    ),
                    None,
                );
            }
            if resp.status == 403 && unsupported_client {
                return diag_only_outcome(
                    make_diag(
                        "gemini",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Unavailable,
                        Some("个人版 Gemini CLI OAuth 额度已迁移至 Antigravity"),
                    ),
                    None,
                );
            }
            if resp.status == 429 {
                return diag_only_outcome(
                    make_diag(
                        "gemini",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::RateLimited,
                        Some("Gemini 接口限流"),
                    ),
                    resp.retry_after(now_ms),
                );
            }
            if resp.status != 200 {
                let msg = format!("Gemini 接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "gemini",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let buckets = parse_gemini_quota_json(&resp.body);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "gemini",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Unavailable,
                        Some("未返回 Gemini 额度桶"),
                    ),
                    None,
                );
            }

            let (acc_key, acc_label) =
                resolve_quota_account("gemini", &email, "", &project, &token);
            let eff_plan = first_non_empty_str(&[&plan_tier, "Gemini CLI"]);
            let snap = make_snapshot(
                "gemini",
                acc_key,
                acc_label,
                eff_plan,
                "oauth",
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("gemini", true, true, Some("oauth"), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

#[derive(Deserialize)]
struct GeminiQuotaDoc {
    #[serde(default)]
    buckets: Vec<GeminiQuotaBucket>,
}

#[derive(Deserialize)]
struct GeminiQuotaBucket {
    #[serde(default, rename = "modelId")]
    model_id: String,
    #[serde(rename = "remainingFraction")]
    remaining_fraction: Option<f64>,
    #[serde(default, rename = "resetTime")]
    reset_time: String,
}

#[derive(Default)]
struct GeminiTierBest {
    rem_pct: f64,
    reset_ms: Option<TimestampMs>,
    found: bool,
}

pub fn parse_gemini_quota_json(raw: &[u8]) -> Vec<QuotaBucket> {
    let Ok(doc) = serde_json::from_slice::<GeminiQuotaDoc>(raw) else {
        return Vec::new();
    };
    let mut pro = GeminiTierBest::default();
    let mut flash = GeminiTierBest::default();
    let mut flash_lite = GeminiTierBest::default();

    for b in doc.buckets {
        let Some(frac) = b.remaining_fraction else {
            continue;
        };
        let mid = b.model_id.to_ascii_lowercase();
        let row = if mid.contains("pro") {
            &mut pro
        } else if mid.contains("lite") {
            &mut flash_lite
        } else {
            &mut flash
        };
        let pct = frac * 100.0;
        if !row.found || pct < row.rem_pct {
            row.rem_pct = pct;
            row.reset_ms = parse_flex_str_ms(&b.reset_time);
            row.found = true;
        }
    }

    let mut out = Vec::with_capacity(3);
    for (id, name, row) in [
        ("gemini-pro", "Pro", pro),
        ("gemini-flash", "Flash", flash),
        ("gemini-flash-lite", "Flash Lite", flash_lite),
    ] {
        if !row.found {
            continue;
        }
        out.push(make_bucket_from_remaining(
            id,
            Some(name.to_owned()),
            format!("{name} Quota"),
            QuotaWindowKind::Daily,
            1440,
            row.rem_pct,
            row.reset_ms,
            None,
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::sync::{Arc, Mutex};

    use chrono::{TimeZone, Utc};
    use core_types::quota::{QuotaStatus, QuotaWindowKind};
    use serde_json::json;

    use super::{
        parse_cline_limits_json, parse_copilot_usage_json, parse_droid_billing_json,
        parse_gemini_quota_json, parse_gh_hosts_user, parse_hermes_account_json,
        parse_kilo_trpc_json, parse_kimi_usage_json, parse_opencode_go_json,
        parse_zcode_quota_json, resolve_hermes_portal_base, ClineQuotaProbe, CopilotQuotaProbe,
        DroidQuotaProbe, GeminiQuotaProbe, KiloQuotaProbe, KimiQuotaProbe, OpenCodeQuotaProbe,
        ZCodeQuotaProbe,
    };
    use crate::quotas::test_support::{
        isolated_test_env, make_test_jwt, MockHttpResponse, MockHttpServer,
    };
    use crate::quotas::EnvQuotaProbe;

    #[test]
    fn copilot_unlimited_filtering_and_gh_hosts_yml() -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 6, 14, 0, 0)
            .single()
            .ok_or("invalid time")?
            .timestamp_millis();
        let raw = br#"{"id":12345,"login":"ynlea","copilot_plan":"individual","quota_reset_date":"2027-01-01","quota_snapshots":{"premium_interactions":{"percent_remaining":72.5,"entitlement":300,"remaining":217},"chat":{"unlimited":true,"percent_remaining":100}}}"#;
        let snap = parse_copilot_usage_json(raw, "", now_ms)?;
        assert_eq!(snap.buckets.len(), 1);
        assert_eq!(snap.account_key, "user:ynlea");
        assert_eq!(snap.account_label.as_deref(), Some("ynlea"));
        let b0 = snap.buckets.first().ok_or("missing b0")?;
        assert_eq!(b0.id, "copilot-premium");
        assert_eq!(b0.remaining_pct, Some(72.5));
        assert_eq!(b0.used_value, Some(83.0));
        assert_eq!(b0.limit_value, Some(300.0));
        assert_eq!(b0.unit.as_deref(), Some("requests"));

        let yml = "github.com:\n    git_protocol: https\n    users:\n        ynlea:\n    user: ynlea\n";
        assert_eq!(parse_gh_hosts_user(yml), "ynlea");
        Ok(())
    }

    #[tokio::test]
    async fn copilot_uses_token_auth_header_and_cline_preserves_workos_prefix(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_797_000_000_000;
        let seen_auth = Arc::new(Mutex::new(Vec::<String>::new()));
        let seen_auth_srv = Arc::clone(&seen_auth);
        let srv = MockHttpServer::start(move |req| {
            if let Some(auth) = req.headers.get("authorization") {
                if let Ok(mut guard) = seen_auth_srv.lock() {
                    guard.push(format!("{}:{}", req.path, auth));
                }
            }
            match req.path.as_str() {
                "/copilot" => MockHttpResponse::json(
                    200,
                    r#"{"login":"octocat","copilot_plan":"individual","quota_snapshots":{"premium_interactions":{"percent_remaining":80}}}"#,
                ),
                "/cline/limits" => MockHttpResponse::json(
                    200,
                    r#"{"success":true,"data":{"limits":[{"type":"five_hour","percentUsed":40}]}}"#,
                ),
                _ => MockHttpResponse::json(404, "{}"),
            }
        })
        .await?;

        let tmp = tempfile::tempdir()?;
        let mut env = isolated_test_env(tmp.path(), now_ms);
        env.env_overrides
            .insert(String::from("COPILOT_GITHUB_TOKEN"), String::from("ghu_test"));
        let copilot = CopilotQuotaProbe {
            api_endpoint: Some(format!("{}/copilot", srv.base_url)),
            run_gh: None,
        };
        let cp_res = copilot.fetch(&env).await;
        assert!(cp_res.reportable);

        // Cline workos: 前缀只在 JWT 解码时剥离，请求头必须保留原始 workos:<jwt>
        let jwt = make_test_jwt(&json!({ "email": "cline-workos@example.com", "sub": "w-1" }))?;
        let raw_tok = format!("workos:{jwt}");
        let settings_path = tmp.path().join("providers.json");
        let settings_json = serde_json::to_vec(&json!({
            "providers": {
                "cline": {
                    "settings": {
                        "auth": { "accessToken": raw_tok }
                    }
                }
            }
        }))?;
        fs::write(&settings_path, settings_json)?;
        env.env_overrides.insert(
            String::from("CLINE_PROVIDER_SETTINGS_PATH"),
            settings_path.display().to_string(),
        );
        let cline = ClineQuotaProbe {
            api_endpoint: Some(format!("{}/cline/limits", srv.base_url)),
            profile_endpoint: None,
        };
        let cl_res = cline.fetch(&env).await;
        assert!(cl_res.reportable);
        let cl_snap = cl_res.snapshot.ok_or("missing cline snap")?;
        assert_eq!(cl_snap.account_label.as_deref(), Some("cl***@example.com"));

        let captured = seen_auth.lock().map_err(|_| "lock poisoned")?.clone();
        assert!(captured.iter().any(|s| s == "/copilot:token ghu_test"));
        assert!(captured
            .iter()
            .any(|s| s == &format!("/cline/limits:Bearer {raw_tok}")));
        Ok(())
    }

    #[test]
    fn kilo_micro_usd_kimi_string_numbers_zcode_5h_filter_and_parsers(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 6, 14, 0, 0)
            .single()
            .ok_or("invalid time")?
            .timestamp_millis();

        // Kilo micro-USD scaling (1e6)
        let kilo_raw = br#"[{"result":{"data":{"json":{"creditBlocks":[{"amount_mUsd":20000000,"balance_mUsd":15000000}]}}}},{"result":{"data":{"json":{"subscription":{"tier":"Pro","currentPeriodUsageUsd":12.5,"currentPeriodBaseCreditsUsd":50,"nextBillingAt":"2027-01-01T00:00:00Z"}}}}}]"#;
        let (kilo_buckets, kilo_plan) = parse_kilo_trpc_json(kilo_raw);
        assert_eq!(kilo_plan, "Pro");
        assert_eq!(kilo_buckets.len(), 2);
        let kb0 = kilo_buckets.first().ok_or("missing kb0")?;
        assert_eq!(kb0.remaining_pct, Some(75.0));
        assert_eq!(kb0.used_value, Some(5.0));
        assert_eq!(kb0.limit_value, Some(20.0));
        assert_eq!(kb0.unit.as_deref(), Some("USD"));
        let kb1 = kilo_buckets.get(1).ok_or("missing kb1")?;
        assert_eq!(kb1.used_pct, Some(25.0));

        // Kimi string-encoded numbers
        let kimi_raw = br#"{"usage":{"limit":"2048","used":"512","remaining":"1536","resetTime":"2026-12-13T00:00:00Z"},"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"200","used":"50","remaining":"150","resetTime":"2026-12-06T18:00:00Z"}}]}"#;
        let (kimi_buckets, _) = parse_kimi_usage_json(kimi_raw);
        assert_eq!(kimi_buckets.len(), 2);
        assert_eq!(kimi_buckets.first().ok_or("missing km0")?.used_pct, Some(25.0));
        assert_eq!(kimi_buckets.get(1).ok_or("missing km1")?.used_pct, Some(25.0));

        // Cline, OpenCode, Droid, Hermes parsers
        let cline_buckets = parse_cline_limits_json(
            br#"{"success":true,"data":{"limits":[{"type":"five_hour","percentUsed":40},{"type":"weekly","percentUsed":15}]}}"#,
        );
        assert_eq!(cline_buckets.len(), 2);

        let oc_buckets = parse_opencode_go_json(
            br#"{"usage":{"rolling":{"usagePercent":30,"resetInSec":7200},"weekly":{"usagePercent":12,"resetInSec":300000}}}"#,
            now_ms,
        );
        assert_eq!(oc_buckets.len(), 2);
        assert!(oc_buckets.first().ok_or("missing oc0")?.resets_at_ms.is_some());

        let (droid_buckets, droid_plan) = parse_droid_billing_json(
            br#"{"planName":"Pro","fiveHour":{"usedPercent":18},"weekly":{"usedPercent":44}}"#,
        );
        assert_eq!(droid_plan, "Pro");
        assert_eq!(droid_buckets.len(), 2);

        let hermes_snap = parse_hermes_account_json(
            br#"{"user":{"email":"dev@nous.ai"},"subscription":{"plan":"Ultra","monthly_credits":100,"credits_remaining":78.5,"current_period_end":"2027-01-01T00:00:00Z"}}"#,
            now_ms,
        )
        .ok_or("hermes parse failed")?;
        assert_eq!(hermes_snap.plan_tier.as_deref(), Some("Ultra"));
        assert_eq!(
            hermes_snap.buckets.first().ok_or("missing hm0")?.remaining_pct,
            Some(78.5)
        );

        // Hermes SSRF 校验：拒绝非 nousresearch.com 域名或 http://
        let tmp = tempfile::tempdir()?;
        let env = isolated_test_env(tmp.path(), now_ms);
        assert_eq!(
            resolve_hermes_portal_base(&env, "https://evil.example.com"),
            "https://portal.nousresearch.com"
        );
        assert_eq!(
            resolve_hermes_portal_base(&env, "http://portal.nousresearch.com"),
            "https://portal.nousresearch.com"
        );
        assert_eq!(
            resolve_hermes_portal_base(&env, "https://staging.nousresearch.com/"),
            "https://staging.nousresearch.com"
        );

        // ZCode: 5h >5h01m 虚假 nextResetTime 必须过滤为 None，且 TIME_LIMIT -> "MCP Limit" 并保留 time_limit ID
        let bogus_future_ms = now_ms + 20 * 86_400_000;
        let valid_5h_ms = now_ms + 3 * 3_600_000;
        let zcode_raw = serde_json::to_vec(&json!({
            "data": {
                "planName": "GLM Pro",
                "limits": [
                    {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 22, "nextResetTime": bogus_future_ms},
                    {"type": "TIME_LIMIT", "unit": 1, "number": 30, "usage": 1000, "currentValue": 250, "nextResetTime": valid_5h_ms}
                ]
            }
        }))?;
        let (zc_buckets, zc_plan) = parse_zcode_quota_json(&zcode_raw, now_ms);
        assert_eq!(zc_plan, "GLM Pro");
        assert_eq!(zc_buckets.len(), 2);
        let z0 = zc_buckets.first().ok_or("missing z0")?;
        assert_eq!(z0.window, QuotaWindowKind::FiveHours);
        assert_eq!(z0.used_pct, Some(22.0));
        assert!(z0.resets_at_ms.is_none());
        let z1 = zc_buckets.get(1).ok_or("missing z1")?;
        assert_eq!(z1.id, "zcode-time_limit-1");
        assert_eq!(z1.label, "MCP Limit");
        assert_eq!(z1.used_pct, Some(25.0));

        // Gemini 最差桶聚合（同系列取最小 remainingFraction）
        let gem_raw = br#"{"buckets":[{"modelId":"gemini-2.5-pro-preview","remainingFraction":0.8},{"modelId":"gemini-2.5-pro","remainingFraction":0.6},{"modelId":"gemini-2.5-flash","remainingFraction":0.95},{"modelId":"gemini-2.0-flash-lite","remainingFraction":0.5}]}"#;
        let gem_buckets = parse_gemini_quota_json(gem_raw);
        assert_eq!(gem_buckets.len(), 3);
        assert_eq!(gem_buckets.first().ok_or("missing g0")?.id, "gemini-pro");
        assert_eq!(gem_buckets.first().ok_or("missing g0")?.remaining_pct, Some(60.0));
        assert_eq!(gem_buckets.get(1).ok_or("missing g1")?.id, "gemini-flash");
        assert_eq!(gem_buckets.get(1).ok_or("missing g1")?.remaining_pct, Some(95.0));
        assert_eq!(gem_buckets.get(2).ok_or("missing g2")?.id, "gemini-flash-lite");
        assert_eq!(gem_buckets.get(2).ok_or("missing g2")?.remaining_pct, Some(50.0));
        Ok(())
    }

    #[tokio::test]
    async fn kimi_60s_pre_expiry_and_gemini_403_unsupported_client(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_797_000_000_000;
        let tmp = tempfile::tempdir()?;
        let home = tmp.path();

        // Kimi 仅剩 30 秒过期（< 60s 安全边界）时必须直接返回 AuthExpired 且不发起网络请求
        let kimi_dir = home.join(".kimi-code").join("credentials");
        fs::create_dir_all(&kimi_dir)?;
        let exp_sec = (now_ms + 30_000) / 1000;
        fs::write(
            kimi_dir.join("kimi-code.json"),
            serde_json::to_vec(&json!({
                "access_token": "kimi-short-lived",
                "email": "km@example.com",
                "expires_at": exp_sec
            }))?,
        )?;
        let env = isolated_test_env(home, now_ms);
        let kimi_res = KimiQuotaProbe::default().fetch(&env).await;
        assert!(kimi_res.reportable);
        assert_eq!(
            kimi_res.snapshot.ok_or("missing kimi expired snap")?.status,
            QuotaStatus::AuthExpired
        );
        assert_eq!(kimi_res.diagnostic.status, QuotaStatus::AuthExpired);

        // Gemini loadCodeAssist 返回 UNSUPPORTED_CLIENT + retrieveUserQuota 返回 403 -> Unavailable
        let srv = MockHttpServer::start(|req| match req.path.as_str() {
            "/load" if req.method == "POST" && !req.body.is_empty() => MockHttpResponse::json(
                200,
                r#"{"ineligibleTiers":[{"reasonCode":"UNSUPPORTED_CLIENT"}]}"#,
            ),
            "/quota" if req.method == "POST" => {
                MockHttpResponse::json(403, r#"{"error":"forbidden"}"#)
            }
            _ => MockHttpResponse::json(404, "{}"),
        })
        .await?;

        let gem_dir = home.join(".gemini");
        fs::create_dir_all(&gem_dir)?;
        let id_tok = make_test_jwt(&json!({ "email": "gem@example.com" }))?;
        fs::write(
            gem_dir.join("oauth_creds.json"),
            serde_json::to_vec(&json!({
                "access_token": "ya29.test",
                "id_token": id_tok,
                "expiry_date": now_ms + 3_600_000
            }))?,
        )?;

        let gemini = GeminiQuotaProbe {
            load_code_assist_url: Some(format!("{}/load", srv.base_url)),
            retrieve_quota_url: Some(format!("{}/quota", srv.base_url)),
        };
        let gem_res = gemini.fetch(&env).await;
        assert!(!gem_res.reportable);
        assert_eq!(gem_res.diagnostic.status, QuotaStatus::Unavailable);
        assert_eq!(
            gem_res.diagnostic.message.as_deref(),
            Some("个人版 Gemini CLI OAuth 额度已迁移至 Antigravity")
        );

        // 普通 403（无 UNSUPPORTED_CLIENT）必须归类为 Error 而非 Unavailable
        let srv_plain_403 = MockHttpServer::start(|req| match req.path.as_str() {
            "/load" => MockHttpResponse::json(200, r#"{"currentTier":{"name":"Standard"}}"#),
            "/quota" => MockHttpResponse::json(403, "{}"),
            _ => MockHttpResponse::json(404, "{}"),
        })
        .await?;
        let gem_plain = GeminiQuotaProbe {
            load_code_assist_url: Some(format!("{}/load", srv_plain_403.base_url)),
            retrieve_quota_url: Some(format!("{}/quota", srv_plain_403.base_url)),
        }
        .fetch(&env)
        .await;
        assert!(!gem_plain.reportable);
        assert_eq!(gem_plain.diagnostic.status, QuotaStatus::Error);
        assert_eq!(
            gem_plain.diagnostic.message.as_deref(),
            Some("Gemini 接口返回 403")
        );
        Ok(())
    }

    #[tokio::test]
    async fn p2_api_profile_and_deterministic_key_resolution(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_797_000_000_000;
        let srv = MockHttpServer::start(|req| match req.path.as_str() {
            "/kilo/trpc/user.getCreditBlocks,kiloPass.getState" => MockHttpResponse::json(
                200,
                r#"[{"result":{"data":{"json":{"creditBlocks":[{"amount_mUsd":10000000,"balance_mUsd":5000000}]}}}}]"#,
            ),
            "/kilo/profile" => MockHttpResponse::json(
                200,
                r#"{"user":{"id":"u-kilo","email":"kilo@example.com","name":"KiloUser"}}"#,
            ),
            "/kimi/usages" => MockHttpResponse::json(
                200,
                r#"{"user":{"userId":"u-kimi","membership":{"level":"LEVEL_ADVANCED"}},"usage":{"limit":"100","used":"20","remaining":"80"}}"#,
            ),
            "/kimi/me" => MockHttpResponse::json(
                200,
                r#"{"user_id":"u-kimi","email":"kimi@example.com","nickname":"KimiNick","user_level_name":"Allegretto"}"#,
            ),
            "/droid/limits" => MockHttpResponse::json(
                200,
                r#"{"planName":"Pro","fiveHour":{"usedPercent":10}}"#,
            ),
            "/droid/me" => MockHttpResponse::json(404, "{}"),
            "/opencode/usage" => MockHttpResponse::json(
                200,
                r#"{"usage":{"rolling":{"usagePercent":15,"resetInSec":3600}}}"#,
            ),
            "/zcode/limit" => MockHttpResponse::json(
                200,
                r#"{"data":{"level":"pro","limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":30}]}}"#,
            ),
            _ => MockHttpResponse::json(404, "{}"),
        })
        .await?;

        let tmp = tempfile::tempdir()?;
        let mut env = isolated_test_env(tmp.path(), now_ms);

        // Kilo profile fallback
        env.env_overrides
            .insert(String::from("KILO_API_KEY"), String::from("kk-1"));
        let kilo_res = KiloQuotaProbe {
            api_base_url: Some(format!("{}/kilo/trpc", srv.base_url)),
            profile_endpoint: Some(format!("{}/kilo/profile", srv.base_url)),
        }
        .fetch(&env)
        .await;
        let kilo_snap = kilo_res.snapshot.ok_or("missing kilo snap")?;
        assert!(kilo_snap.account_key.starts_with("email:"));
        assert_eq!(kilo_snap.account_label.as_deref(), Some("ki***@example.com"));

        // Kimi /me profile fallback
        env.env_overrides
            .insert(String::from("KIMI_CODE_API_KEY"), String::from("mk-1"));
        let kimi_res = KimiQuotaProbe {
            api_endpoint: Some(format!("{}/kimi/usages", srv.base_url)),
            profile_endpoint: Some(format!("{}/kimi/me", srv.base_url)),
        }
        .fetch(&env)
        .await;
        let kimi_snap = kimi_res.snapshot.ok_or("missing kimi snap")?;
        assert!(kimi_snap.account_key.starts_with("email:"));
        assert_eq!(kimi_snap.account_label.as_deref(), Some("ki***@example.com"));

        // Droid, OpenCode, ZCode deterministic key hash without secret leakage in label
        env.env_overrides
            .insert(String::from("FACTORY_API_KEY"), String::from("fk-same"));
        let droid = DroidQuotaProbe {
            api_endpoint: Some(format!("{}/droid/limits", srv.base_url)),
            profile_endpoint: Some(format!("{}/droid/me", srv.base_url)),
        }
        .fetch(&env)
        .await
        .snapshot
        .ok_or("missing droid snap")?;
        assert!(droid.account_key.starts_with("key:"));
        assert!(droid.account_label.is_none());

        env.env_overrides
            .insert(String::from("OPENCODE_API_KEY"), String::from("oc-shared"));
        let oc = OpenCodeQuotaProbe {
            api_endpoint: Some(format!("{}/opencode/usage", srv.base_url)),
        }
        .fetch(&env)
        .await
        .snapshot
        .ok_or("missing opencode snap")?;
        assert!(oc.account_key.starts_with("key:"));
        assert!(oc.account_label.is_none());

        env.env_overrides
            .insert(String::from("Z_AI_API_KEY"), String::from("id123.secret456"));
        let zc = ZCodeQuotaProbe {
            api_endpoint: Some(format!("{}/zcode/limit", srv.base_url)),
        }
        .fetch(&env)
        .await
        .snapshot
        .ok_or("missing zcode snap")?;
        assert!(zc.account_key.starts_with("key:"));
        assert!(zc.account_label.is_none());

        // Droid ~/.factory/.env 解析 + ZCode CN/国际路由 + Hermes top-up 回退
        let tmp_env = tempfile::tempdir()?;
        let fac_dir = tmp_env.path().join(".factory");
        fs::create_dir_all(&fac_dir)?;
        fs::write(
            fac_dir.join(".env"),
            "# comment\nexport FACTORY_API_KEY=\"fk-from-dotenv\"\n",
        )?;
        let mut env_local = isolated_test_env(tmp_env.path(), now_ms);
        assert_eq!(
            DroidQuotaProbe::default().resolve_api_key(&env_local),
            "fk-from-dotenv"
        );

        env_local
            .env_overrides
            .insert(String::from("Z_AI_API_KEY"), String::from("zk-intl"));
        assert_eq!(
            ZCodeQuotaProbe::default().resolve_api_key(&env_local),
            Some((String::from("zk-intl"), false))
        );
        env_local.env_overrides.insert(
            String::from("Z_AI_API_HOST"),
            String::from("https://open.bigmodel.cn"),
        );
        assert_eq!(
            ZCodeQuotaProbe::default().resolve_api_key(&env_local),
            Some((String::from("zk-intl"), true))
        );

        let hermes_topup = parse_hermes_account_json(
            br#"{"purchased_credits_remaining":42.5,"user":{"name":"TopupUser","id":"h-7"}}"#,
            now_ms,
        )
        .ok_or("hermes topup failed")?;
        assert_eq!(hermes_topup.buckets.len(), 1);
        let tb = hermes_topup.buckets.first().ok_or("missing topup bucket")?;
        assert_eq!(tb.id, "hermes-topup");
        assert!(tb.remaining_pct.is_none());
        assert_eq!(tb.limit_value, Some(42.5));
        assert_eq!(hermes_topup.account_label.as_deref(), Some("TopupUser"));
        Ok(())
    }
}
