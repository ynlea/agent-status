//! Phase 1 核心订阅额度探针：`antigravity`（`agy` CLI + statusline）、`codex`（四级级联）与 `claude`（statusline + OAuth）。

use std::fs::{self, File};
use std::io::{BufRead, BufReader, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{AgentQuotaSnapshot, QuotaBucket, QuotaStatus, QuotaWindowKind};
use regex::Regex;
use reqwest::Method;
use serde::Deserialize;
use serde_json::{Map, Value};

use crate::quota_common::{
    classify_antigravity_bucket_id, classify_window_by_minutes, extract_jwt_email,
    extract_jwt_subject, float_val_ok, id_string_field, make_bucket_from_remaining,
    make_bucket_from_used, parse_flex_time_ms, read_statusline_push, resolve_quota_account,
    run_safe_command, QuotaFetchEnv, SafeCommandOutput,
};
use crate::quotas::{
    diag_only_outcome, first_non_empty_str, make_diag, make_snapshot, non_empty_opt, object_field,
    parse_flex_str_ms, reportable_outcome, window_kind_str, CommandRunner, EnvQuotaProbe,
};
use crate::usage_common::{
    file_mtime_ms, file_mtime_ns, first_i64, first_str, parse_time_field_ms,
};
use crate::{BoxFuture, ProviderError, QuotaProbeOutcome};

const THIRTY_MIN_MS: i64 = 30 * 60 * 1000;
const TEN_MIN_MS: i64 = 10 * 60 * 1000;
const FIVE_MIN_MS: i64 = 5 * 60 * 1000;
const FIVE_MIN_DURATION: Duration = Duration::from_secs(5 * 60);
const CODEX_ROLLOUT_TAIL_BYTES: u64 = 512 * 1024;

// ==================== 1. Antigravity (agy) ====================

#[derive(Default)]
pub struct AntigravityQuotaProbe {
    pub(crate) run_cmd: Option<CommandRunner>,
}

struct TempLogFile(PathBuf);

impl Drop for TempLogFile {
    fn drop(&mut self) {
        if let Err(_err) = fs::remove_file(&self.0) {
            // 临时 agy 日志文件若已提前清理或不存在可安全忽略
        }
    }
}

fn create_temp_agy_log_path() -> Option<TempLogFile> {
    let nonce: u32 = rand::random();
    let path = std::env::temp_dir().join(format!(
        "agent-status-agy-{}-{nonce:08x}.log",
        std::process::id()
    ));
    File::create(&path).ok()?;
    Some(TempLogFile(path))
}

impl AntigravityQuotaProbe {
    pub fn find_binary(&self, env: &QuotaFetchEnv) -> Option<PathBuf> {
        // 显式指定 ANTIGRAVITY_CLI_PATH 时严格以该路径为准，无效时绝不回退 PATH，防止误调其他版本。
        if let Some(explicit) = env.env_var("ANTIGRAVITY_CLI_PATH") {
            let p = PathBuf::from(explicit);
            return fs::metadata(&p).is_ok_and(|m| m.is_file()).then_some(p);
        }
        if let Some(bin) = env.look_path("agy") {
            return Some(bin);
        }
        let mut cands = Vec::with_capacity(3);
        if let Some(home) = env.home() {
            cands.push(home.join(".local").join("bin").join("agy"));
        }
        cands.push(PathBuf::from("/opt/homebrew/bin/agy"));
        cands.push(PathBuf::from("/usr/local/bin/agy"));
        cands
            .into_iter()
            .find(|p| fs::metadata(p).is_ok_and(|m| m.is_file()))
    }
}

impl EnvQuotaProbe for AntigravityQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "antigravity"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let push_snap = env
                .effective_push_dir()
                .and_then(|dir| read_statusline_push(&dir, "antigravity"));

            let Some(bin) = self.find_binary(env) else {
                if let Some(push) = push_snap {
                    if now_ms.saturating_sub(push.captured_at) <= THIRTY_MIN_MS
                        && !push.buckets.is_empty()
                    {
                        let snap = make_snapshot(
                            "antigravity",
                            push.account_key.unwrap_or_else(|| String::from("default")),
                            push.account_label.unwrap_or_default(),
                            push.plan_tier.as_deref().unwrap_or(""),
                            "statusline",
                            QuotaStatus::Ok,
                            None,
                            push.buckets,
                            push.captured_at,
                            now_ms,
                        );
                        return reportable_outcome(
                            snap,
                            make_diag(
                                "antigravity",
                                true,
                                true,
                                Some("statusline"),
                                QuotaStatus::Ok,
                                None,
                            ),
                            None,
                        );
                    }
                }
                return diag_only_outcome(
                    make_diag(
                        "antigravity",
                        false,
                        false,
                        None,
                        QuotaStatus::NotInstalled,
                        Some("未检测到 agy 命令"),
                    ),
                    None,
                );
            };

            let (cmd_res, log_email) = if let Some(runner) = &self.run_cmd {
                (runner(&bin, &["usage", "--json"]).await, String::new())
            } else {
                let mut extracted_email = String::new();
                let res = if let Some(log_guard) = create_temp_agy_log_path() {
                    let log_str = log_guard.0.to_string_lossy().into_owned();
                    let first = run_safe_command(
                        &bin,
                        &["--log-file", &log_str, "usage", "--json"],
                        None,
                        Duration::from_secs(20),
                        &[],
                    )
                    .await;
                    let first_failed = !first.as_ref().is_ok_and(|out| out.success);
                    let stderr_has_log_flag = first.as_ref().is_ok_and(|out| {
                        String::from_utf8_lossy(&out.stderr)
                            .to_ascii_lowercase()
                            .contains("log-file")
                    });
                    if first_failed && stderr_has_log_flag {
                        run_safe_command(
                            &bin,
                            &["usage", "--json"],
                            None,
                            Duration::from_secs(20),
                            &[],
                        )
                        .await
                    } else {
                        if let Ok(log_bytes) = fs::read(&log_guard.0) {
                            extracted_email = parse_agy_log_email(&log_bytes);
                        }
                        first
                    }
                } else {
                    run_safe_command(
                        &bin,
                        &["usage", "--json"],
                        None,
                        Duration::from_secs(20),
                        &[],
                    )
                    .await
                };
                if extracted_email.is_empty() {
                    extracted_email = read_recent_agy_cli_log_email(env, now_ms);
                }
                (res, extracted_email)
            };

            let (stdout, stderr, err_text, failed) = match cmd_res {
                Ok(out) => {
                    let ok = out.success;
                    (out.stdout, out.stderr, String::new(), !ok)
                }
                Err(err) => (Vec::new(), Vec::new(), err.to_string(), true),
            };

            if failed {
                let combined = format!(
                    "{}\n{}\n{}",
                    String::from_utf8_lossy(&stdout),
                    String::from_utf8_lossy(&stderr),
                    err_text
                )
                .to_ascii_lowercase();
                if combined.contains("not logged in")
                    || combined.contains("sign in")
                    || combined.contains("authenticate")
                    || combined.contains("unauthenticated")
                    || combined.contains("login")
                {
                    return diag_only_outcome(
                        make_diag(
                            "antigravity",
                            true,
                            false,
                            Some("cli"),
                            QuotaStatus::NotLoggedIn,
                            Some("agy 尚未登录"),
                        ),
                        None,
                    );
                }
                if let Some(push) = push_snap {
                    if !push.buckets.is_empty() {
                        let snap = make_snapshot(
                            "antigravity",
                            push.account_key.unwrap_or_else(|| String::from("default")),
                            push.account_label.unwrap_or_default(),
                            push.plan_tier.as_deref().unwrap_or(""),
                            "statusline",
                            QuotaStatus::Stale,
                            Some("命令行查询失败，显示最近状态栏缓存"),
                            push.buckets,
                            push.captured_at,
                            now_ms,
                        );
                        return reportable_outcome(
                            snap,
                            make_diag(
                                "antigravity",
                                true,
                                true,
                                Some("statusline"),
                                QuotaStatus::Stale,
                                Some("agy usage 查询超时或失败"),
                            ),
                            None,
                        );
                    }
                }
                return diag_only_outcome(
                    make_diag(
                        "antigravity",
                        true,
                        false,
                        Some("cli"),
                        QuotaStatus::Error,
                        Some("执行 agy usage 失败"),
                    ),
                    None,
                );
            }

            let Ok(buckets) = parse_agy_usage_json(&stdout) else {
                return diag_only_outcome(
                    make_diag(
                        "antigravity",
                        true,
                        false,
                        Some("cli"),
                        QuotaStatus::Error,
                        Some("解析 agy 额度输出失败"),
                    ),
                    None,
                );
            };
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "antigravity",
                        true,
                        false,
                        Some("cli"),
                        QuotaStatus::Error,
                        Some("解析 agy 额度输出失败"),
                    ),
                    None,
                );
            }

            let mut acc_key = String::from("default");
            let mut acc_label = String::new();
            let mut plan_tier = String::new();
            if !log_email.is_empty() {
                (acc_key, acc_label) =
                    resolve_quota_account("antigravity", &log_email, "", "", "");
            }
            if let Some(push) = push_snap {
                if acc_key == "default" {
                    if let Some(pk) = push.account_key.filter(|s| !s.trim().is_empty()) {
                        acc_key = pk;
                    }
                }
                if acc_label.is_empty() {
                    if let Some(pl) = push.account_label {
                        acc_label = pl;
                    }
                }
                if let Some(pt) = push.plan_tier {
                    plan_tier = pt;
                }
            }

            let snap = make_snapshot(
                "antigravity",
                acc_key,
                acc_label,
                &plan_tier,
                "cli",
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag(
                    "antigravity",
                    true,
                    true,
                    Some("cli"),
                    QuotaStatus::Ok,
                    None,
                ),
                None,
            )
        })
    }
}

#[derive(Deserialize)]
struct AgyUsageDoc {
    #[serde(default)]
    status: String,
    #[serde(default)]
    command: AgyCommandDoc,
}

#[derive(Default, Deserialize)]
struct AgyCommandDoc {
    #[serde(default)]
    data: AgyDataDoc,
}

#[derive(Default, Deserialize)]
struct AgyDataDoc {
    #[serde(default)]
    groups: Vec<AgyGroupDoc>,
}

#[derive(Default, Deserialize)]
struct AgyGroupDoc {
    #[serde(default)]
    name: String,
    #[serde(default)]
    buckets: Vec<AgyBucketDoc>,
}

#[derive(Default, Deserialize)]
struct AgyBucketDoc {
    #[serde(default)]
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    window: String,
    remaining_fraction: Option<f64>,
    #[serde(default)]
    reset_time: String,
}

pub fn parse_agy_usage_json(raw: &[u8]) -> Result<Vec<QuotaBucket>, ProviderError> {
    let trimmed = trim_ascii_slice(raw);
    let json_slice = match trimmed.iter().position(|&b| b == b'{') {
        Some(idx) => trimmed.get(idx..).unwrap_or(trimmed),
        None => trimmed,
    };
    let doc: AgyUsageDoc = serde_json::from_slice(json_slice)?;
    if !doc.status.is_empty() && !doc.status.eq_ignore_ascii_case("SUCCESS") {
        return Err(ProviderError::Config(format!("agy status {}", doc.status)));
    }

    let mut out = Vec::new();
    for grp in doc.command.data.groups {
        let mut group_buckets = Vec::with_capacity(grp.buckets.len());
        let mut all_idle = !grp.buckets.is_empty();
        for b in grp.buckets {
            let Some(rem_frac) = b.remaining_fraction else {
                continue;
            };
            let (win, mins, def_label) = classify_antigravity_bucket_id(&b.id, &b.window);
            let label = if def_label.is_empty() {
                b.name.trim().to_owned()
            } else {
                def_label
            };
            let resets = parse_flex_str_ms(&b.reset_time);
            let qb = make_bucket_from_remaining(
                b.id,
                non_empty_opt(&grp.name),
                label,
                win,
                mins,
                rem_frac * 100.0,
                resets,
                non_empty_opt(&b.description),
            );
            // 仅当分组内所有桶均未消耗且无有效重置时间时，才将整组标记为闲置。
            if rem_frac < 0.9999 || resets.is_some() {
                all_idle = false;
            }
            group_buckets.push(qb);
        }
        if all_idle {
            for b in &mut group_buckets {
                b.idle = true;
            }
        }
        out.extend(group_buckets);
    }
    Ok(out)
}

fn trim_ascii_slice(raw: &[u8]) -> &[u8] {
    let start = raw
        .iter()
        .position(|b| !b.is_ascii_whitespace())
        .unwrap_or(raw.len());
    let end = raw
        .iter()
        .rposition(|b| !b.is_ascii_whitespace())
        .map_or(start, |p| p + 1);
    raw.get(start..end).unwrap_or(&[])
}

pub fn parse_agy_log_email(raw: &[u8]) -> String {
    static APPLY_AUTH_RE: OnceLock<Option<Regex>> = OnceLock::new();
    static AUTH_OK_RE: OnceLock<Option<Regex>> = OnceLock::new();

    let text = String::from_utf8_lossy(raw);
    let r1 = APPLY_AUTH_RE
        .get_or_init(|| Regex::new(r"applyAuthResult:\s*email=([^\s,]+)").ok())
        .as_ref();
    let r2 = AUTH_OK_RE
        .get_or_init(|| Regex::new(r"authenticated successfully as\s+([^\s,]+)").ok())
        .as_ref();

    let mut email = String::new();
    for re in [r1, r2].into_iter().flatten() {
        for caps in re.captures_iter(&text) {
            if let Some(m) = caps.get(1) {
                let candidate = m.as_str().trim();
                if candidate.contains('@') {
                    email = candidate.to_owned();
                }
            }
        }
    }
    email
}

pub fn read_recent_agy_cli_log_email(env: &QuotaFetchEnv, now_ms: TimestampMs) -> String {
    let base = env
        .env_var("GEMINI_CLI_HOME")
        .map(PathBuf::from)
        .or_else(|| env.home().map(|h| h.join(".gemini")));
    let Some(base_dir) = base else {
        return String::new();
    };
    let log_dir = base_dir.join("antigravity-cli").join("log");
    let Ok(entries) = fs::read_dir(&log_dir) else {
        return String::new();
    };

    let mut newest_path: Option<PathBuf> = None;
    let mut newest_mod_ms: i64 = 0;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if !name_str.starts_with("cli-") || !name_str.ends_with(".log") {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let mod_ms = file_mtime_ms(&meta);
        if mod_ms > newest_mod_ms {
            newest_mod_ms = mod_ms;
            newest_path = Some(entry.path());
        }
    }

    let Some(path) = newest_path else {
        return String::new();
    };
    if now_ms.saturating_sub(newest_mod_ms) > FIVE_MIN_MS {
        return String::new();
    }
    fs::read(&path)
        .map(|raw| parse_agy_log_email(&raw))
        .unwrap_or_default()
}

// ==================== 2. OpenAI Codex CLI ====================

#[derive(Debug, Clone, Default)]
pub struct CodexRpcResult {
    pub account_type: String,
    pub account_email: String,
    pub plan_type: String,
    pub buckets: Vec<QuotaBucket>,
}

pub(crate) type CodexRpcRunner =
    Arc<dyn Fn(&Path) -> BoxFuture<'static, Result<CodexRpcResult, String>> + Send + Sync>;

#[derive(Default)]
pub struct CodexQuotaProbe {
    pub(crate) run_rpc: Option<CodexRpcRunner>,
    pub(crate) wham_endpoint: Option<String>,
}

pub(crate) fn resolve_codex_auth_path(env: &QuotaFetchEnv) -> Option<PathBuf> {
    if let Some(h) = env.env_var("CODEX_HOME") {
        return Some(PathBuf::from(h).join("auth.json"));
    }
    env.home().map(|h| h.join(".codex").join("auth.json"))
}

pub fn read_codex_auth_token(path: &Path) -> Option<(String, String, String)> {
    let raw = fs::read(path).ok()?;
    let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
        return None;
    };
    let tokens = object_field(&doc, "tokens")?;
    let access_token = first_str(tokens, &["access_token"])?;
    let mut account_id = first_str(tokens, &["account_id"]).unwrap_or_default();
    let mut email = String::new();
    if let Some(id_tok) = first_str(tokens, &["id_token"]) {
        if let Some(e) = extract_jwt_email(&id_tok) {
            email = e;
        }
        if account_id.is_empty() {
            if let Some(sub) = extract_jwt_subject(&id_tok) {
                account_id = sub;
            }
        }
    }
    if email.is_empty() {
        if let Some(e) = extract_jwt_email(&access_token) {
            email = e;
        }
    }
    Some((access_token, account_id, email))
}

impl EnvQuotaProbe for CodexQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "codex"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let codex_bin = env.look_path("codex");
            let auth_path = resolve_codex_auth_path(env);
            let auth_exists = auth_path
                .as_ref()
                .is_some_and(|p| fs::metadata(p).is_ok());
            let auth_creds = auth_path.as_deref().and_then(read_codex_auth_token);
            let (auth_token, auth_account_id, auth_email, has_auth_token) = match auth_creds {
                Some((t, a, e)) => (t, a, e, true),
                None => (String::new(), String::new(), String::new(), false),
            };
            let mut installed = codex_bin.is_some() || auth_exists || has_auth_token;
            let (local_acc_key, local_acc_label) =
                resolve_quota_account("codex", &auth_email, "", &auth_account_id, &auth_token);

            // 1) 优先从最近会话 rollout 日志读取被动限额快照（在阻塞池执行磁盘扫描避免阻塞异步线程）。
            let roots = resolve_codex_rollout_roots(env);
            let mut log_result = tokio::task::spawn_blocking(move || {
                read_latest_rollout_rate_limits(&roots, now_ms)
            })
            .await
            .ok()
            .flatten();

            if let Some((ref mut log_snap, _)) = log_result {
                if log_snap.account_key.is_empty() || log_snap.account_key == "default" {
                    log_snap.account_key = local_acc_key.clone();
                    log_snap.account_label = non_empty_opt(&local_acc_label);
                }
            }

            if let Some((ref log_snap, log_time_ms)) = log_result {
                if !env.force && now_ms.saturating_sub(log_time_ms) <= TEN_MIN_MS {
                    return reportable_outcome(
                        log_snap.clone(),
                        make_diag("codex", true, true, Some("log"), QuotaStatus::Ok, None),
                        None,
                    );
                }
            }

            // 2) 当无近期活跃日志或用户主动刷新时，调用官方只读 codex app-server JSON-RPC。
            if let Some(bin) = codex_bin {
                let rpc_res = if let Some(runner) = &self.run_rpc {
                    runner(&bin).await
                } else {
                    query_codex_app_server(&bin).await
                };
                match rpc_res {
                    Ok(res) if !res.buckets.is_empty() => {
                        let merged_email =
                            first_non_empty_str(&[&res.account_email, &auth_email]);
                        let (acc_key, acc_label) = resolve_quota_account(
                            "codex",
                            merged_email,
                            "",
                            &auth_account_id,
                            &auth_token,
                        );
                        let snap = make_snapshot(
                            "codex",
                            acc_key,
                            acc_label,
                            &res.plan_type,
                            "rpc",
                            QuotaStatus::Ok,
                            None,
                            res.buckets,
                            now_ms,
                            now_ms,
                        );
                        return reportable_outcome(
                            snap,
                            make_diag("codex", true, true, Some("rpc"), QuotaStatus::Ok, None),
                            None,
                        );
                    }
                    Err(err_msg)
                        if err_msg
                            .to_ascii_lowercase()
                            .contains("authentication required") =>
                    {
                        if let Some((mut log_snap, _)) = log_result {
                            log_snap.status = QuotaStatus::AuthExpired;
                            log_snap.error_reason = Some(String::from("Codex 登录状态已失效"));
                            log_snap.updated_at_ms = now_ms;
                            return reportable_outcome(
                                log_snap,
                                make_diag(
                                    "codex",
                                    true,
                                    false,
                                    Some("rpc"),
                                    QuotaStatus::AuthExpired,
                                    Some("Codex 未登录或会话已失效"),
                                ),
                                None,
                            );
                        }
                        return diag_only_outcome(
                            make_diag(
                                "codex",
                                true,
                                false,
                                Some("rpc"),
                                QuotaStatus::NotLoggedIn,
                                Some("Codex 未登录 ChatGPT 账号"),
                            ),
                            None,
                        );
                    }
                    _ => {}
                }
            }

            // 3) 备用路径：使用本地 auth.json OAuth 令牌请求 /wham/usage。
            if has_auth_token {
                installed = true;
                let wham = self
                    .fetch_wham_usage(env, &auth_token, &auth_account_id, &auth_email, now_ms)
                    .await;
                if wham.status == QuotaStatus::Ok {
                    if let Some(snap) = wham.snapshot {
                        return reportable_outcome(
                            snap,
                            make_diag("codex", true, true, Some("oauth"), QuotaStatus::Ok, None),
                            None,
                        );
                    }
                }
                if let Some((mut log_snap, _)) = log_result {
                    log_snap.status = QuotaStatus::Stale;
                    log_snap.error_reason = non_empty_opt(&wham.err_msg);
                    log_snap.updated_at_ms = now_ms;
                    return reportable_outcome(
                        log_snap,
                        make_diag(
                            "codex",
                            true,
                            true,
                            Some("log"),
                            wham.status,
                            non_empty_opt(&wham.err_msg).as_deref(),
                        ),
                        wham.retry_after,
                    );
                }
                if matches!(
                    wham.status,
                    QuotaStatus::AuthExpired | QuotaStatus::RateLimited
                ) {
                    let snap = make_snapshot(
                        "codex",
                        local_acc_key,
                        local_acc_label,
                        "",
                        "oauth",
                        wham.status,
                        Some(&wham.err_msg),
                        Vec::new(),
                        now_ms,
                        now_ms,
                    );
                    return reportable_outcome(
                        snap,
                        make_diag(
                            "codex",
                            true,
                            wham.status != QuotaStatus::AuthExpired,
                            Some("oauth"),
                            wham.status,
                            Some(&wham.err_msg),
                        ),
                        wham.retry_after,
                    );
                }
            }

            // 4) 若存在较早的 rollout 日志快照，兜底返回。
            if let Some((log_snap, _)) = log_result {
                return reportable_outcome(
                    log_snap,
                    make_diag("codex", true, true, Some("log"), QuotaStatus::Ok, None),
                    None,
                );
            }

            if !installed {
                return diag_only_outcome(
                    make_diag(
                        "codex",
                        false,
                        false,
                        None,
                        QuotaStatus::NotInstalled,
                        Some("未检测到 Codex CLI"),
                    ),
                    None,
                );
            }
            diag_only_outcome(
                make_diag(
                    "codex",
                    true,
                    false,
                    None,
                    QuotaStatus::NotLoggedIn,
                    Some("未检测到 Codex 订阅账号"),
                ),
                None,
            )
        })
    }
}

struct WhamOutcome {
    snapshot: Option<AgentQuotaSnapshot>,
    status: QuotaStatus,
    retry_after: Option<Duration>,
    err_msg: String,
}

impl CodexQuotaProbe {
    async fn fetch_wham_usage(
        &self,
        env: &QuotaFetchEnv,
        token: &str,
        account_id: &str,
        email: &str,
        now_ms: TimestampMs,
    ) -> WhamOutcome {
        let endpoint = self
            .wham_endpoint
            .as_deref()
            .unwrap_or("https://chatgpt.com/backend-api/wham/usage");
        let auth_header = format!("Bearer {token}");
        let mut headers = vec![
            ("Authorization", auth_header.as_str()),
            ("Accept", "application/json"),
        ];
        if !account_id.is_empty() {
            headers.push(("ChatGPT-Account-Id", account_id));
        }

        let resp = match env
            .http_do_request(Method::GET, endpoint, &headers, None, None)
            .await
        {
            Ok(r) => r,
            Err(_) => {
                return WhamOutcome {
                    snapshot: None,
                    status: QuotaStatus::Error,
                    retry_after: None,
                    err_msg: String::from("请求 Codex 额度接口失败"),
                };
            }
        };

        if resp.status == 401 || resp.status == 403 {
            return WhamOutcome {
                snapshot: None,
                status: QuotaStatus::AuthExpired,
                retry_after: None,
                err_msg: String::from("Codex 登录令牌已过期"),
            };
        }
        if resp.status == 429 {
            let ra = resp.retry_after(now_ms).unwrap_or(FIVE_MIN_DURATION);
            return WhamOutcome {
                snapshot: None,
                status: QuotaStatus::RateLimited,
                retry_after: Some(ra),
                err_msg: String::from("Codex 额度接口限流"),
            };
        }
        if resp.status != 200 {
            return WhamOutcome {
                snapshot: None,
                status: QuotaStatus::Error,
                retry_after: None,
                err_msg: format!("Codex 接口返回状态 {}", resp.status),
            };
        }

        let (buckets, plan_tier) = parse_codex_wham_json(&resp.body);
        if buckets.is_empty() {
            return WhamOutcome {
                snapshot: None,
                status: QuotaStatus::Unavailable,
                retry_after: None,
                err_msg: String::from("未返回订阅限额窗口"),
            };
        }
        let (acc_key, acc_label) = resolve_quota_account("codex", email, "", account_id, token);
        let snap = make_snapshot(
            "codex",
            acc_key,
            acc_label,
            &plan_tier,
            "oauth",
            QuotaStatus::Ok,
            None,
            buckets,
            now_ms,
            now_ms,
        );
        WhamOutcome {
            snapshot: Some(snap),
            status: QuotaStatus::Ok,
            retry_after: None,
            err_msg: String::new(),
        }
    }
}

fn resolve_codex_rollout_roots(env: &QuotaFetchEnv) -> Vec<PathBuf> {
    if let Some(cfg) = &env.cfg {
        let roots = cfg.usage_roots("codex");
        if !roots.is_empty() {
            return roots;
        }
    }
    if let Some(h) = env.env_var("CODEX_HOME") {
        return vec![PathBuf::from(h).join("sessions")];
    }
    env.home()
        .map(|h| vec![h.join(".codex").join("sessions")])
        .unwrap_or_default()
}

fn collect_codex_rollout_files(sessions_dir: &Path) -> Vec<PathBuf> {
    let mut roots = vec![sessions_dir.to_path_buf()];
    if let Some(parent) = sessions_dir.parent() {
        roots.push(parent.join("archived_sessions"));
    }

    let mut out = Vec::new();
    let mut stack = roots;
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = fs::metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                stack.push(path);
            } else if meta.is_file() {
                if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                    if name.starts_with("rollout-") && name.ends_with(".jsonl") {
                        out.push(path);
                    }
                }
            }
        }
    }
    out
}

fn read_latest_rollout_rate_limits(
    roots: &[PathBuf],
    now_ms: TimestampMs,
) -> Option<(AgentQuotaSnapshot, TimestampMs)> {
    let mut files: Vec<(PathBuf, i64)> = Vec::new();
    for root in roots {
        for path in collect_codex_rollout_files(root) {
            if let Ok(meta) = fs::metadata(&path) {
                if meta.is_file() {
                    files.push((path, file_mtime_ns(&meta)));
                }
            }
        }
    }
    if files.is_empty() {
        return None;
    }
    files.sort_by_key(|a| std::cmp::Reverse(a.1));
    files.truncate(8);

    let mut best: Option<(AgentQuotaSnapshot, TimestampMs)> = None;
    for (path, _) in files {
        let Some((snap, ts_ms)) = extract_codex_rate_limits_from_rollout(&path, now_ms) else {
            continue;
        };
        let replace = match &best {
            None => true,
            Some((_, best_ts)) => ts_ms > *best_ts,
        };
        if replace {
            best = Some((snap, ts_ms));
        }
    }
    best
}

/// 解析 rollout JSONL 中最新一条包含有效窗口的 `token_count.rate_limits`，跳过全空占位事件。
pub fn extract_codex_rate_limits_from_rollout(
    path: &Path,
    fallback_now_ms: TimestampMs,
) -> Option<(AgentQuotaSnapshot, TimestampMs)> {
    let mut file = File::open(path).ok()?;
    if let Ok(meta) = file.metadata() {
        if meta.len() > CODEX_ROLLOUT_TAIL_BYTES {
            let offset = meta.len().saturating_sub(CODEX_ROLLOUT_TAIL_BYTES);
            if let Err(_err) = file.seek(SeekFrom::Start(offset)) {
                return None;
            }
        }
    }

    let mut reader = BufReader::new(file);
    let mut line_buf = String::with_capacity(4096);
    let mut latest: Option<(AgentQuotaSnapshot, TimestampMs)> = None;

    loop {
        line_buf.clear();
        let bytes = match reader.read_line(&mut line_buf) {
            Ok(n) => n,
            Err(_) => break,
        };
        if bytes == 0 {
            break;
        }
        let trimmed = line_buf.trim();
        if trimmed.is_empty() || !trimmed.contains("rate_limits") {
            continue;
        }
        let Ok(Value::Object(rec)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if rec.get("type").and_then(Value::as_str) != Some("event_msg") {
            continue;
        }
        let Some(payload) = object_field(&rec, "payload") else {
            continue;
        };
        if payload.get("type").and_then(Value::as_str) != Some("token_count") {
            continue;
        }
        let Some(rl) = object_field(payload, "rate_limits") else {
            continue;
        };
        let buckets = parse_codex_window_pair(rl);
        if buckets.is_empty() {
            continue;
        }
        let ts_ms = parse_time_field_ms(&rec, "timestamp").unwrap_or(fallback_now_ms);
        let plan_tier = first_str(rl, &["plan_type"]).unwrap_or_default();
        let snap = make_snapshot(
            "codex",
            String::from("default"),
            String::new(),
            &plan_tier,
            "log",
            QuotaStatus::Ok,
            None,
            buckets,
            ts_ms,
            ts_ms,
        );
        latest = Some((snap, ts_ms));
    }
    latest
}

pub fn parse_codex_window_pair(rl: &Map<String, Value>) -> Vec<QuotaBucket> {
    let limit_name = first_str(rl, &["limit_name"]).unwrap_or_default();
    let mut buckets = Vec::with_capacity(2);
    for slot in ["primary", "secondary"] {
        let Some(w) = object_field(rl, slot) else {
            continue;
        };
        let Some(used) =
            float_val_ok(w, "used_percent").or_else(|| float_val_ok(w, "usedPercent"))
        else {
            continue;
        };
        let mins_i64 = first_i64(w, &["window_minutes"])
            .filter(|&m| m > 0)
            .or_else(|| first_i64(w, &["windowDurationMins"]).filter(|&m| m > 0))
            .or_else(|| {
                first_i64(w, &["limit_window_seconds"])
                    .filter(|&s| s > 0)
                    .map(|s| s / 60)
            })
            .unwrap_or(0);
        let mins = u32::try_from(mins_i64.max(0)).unwrap_or(0);
        let resets = w
            .get("resets_at")
            .and_then(parse_flex_time_ms)
            .or_else(|| w.get("resetsAt").and_then(parse_flex_time_ms))
            .or_else(|| w.get("reset_at").and_then(parse_flex_time_ms));
        let (win, label) = classify_window_by_minutes(mins);
        let win_str = window_kind_str(win);
        let id = if limit_name.is_empty() {
            format!("codex-{win_str}-{slot}")
        } else {
            format!("codex-{}-{win_str}", limit_name.to_ascii_lowercase())
        };
        buckets.push(make_bucket_from_used(
            id,
            non_empty_opt(&limit_name),
            label,
            win,
            mins,
            used,
            resets,
            None,
        ));
    }
    buckets
}

async fn query_codex_app_server(bin: &Path) -> Result<CodexRpcResult, String> {
    let stdin_payload = concat!(
        r#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"agent-status","version":"1.0"}}}"#,
        "\n",
        r#"{"method":"initialized"}"#,
        "\n",
        r#"{"id":2,"method":"account/read","params":{"refreshToken":false}}"#,
        "\n",
        r#"{"id":3,"method":"account/rateLimits/read","params":{"excludeResetCreditDetails":true}}"#,
        "\n"
    );

    let out: SafeCommandOutput = run_safe_command(
        bin,
        &["-s", "read-only", "-a", "never", "app-server"],
        Some(stdin_payload.as_bytes()),
        Duration::from_secs(12),
        &[],
    )
    .await
    .map_err(|e| e.to_string())?;

    if !out.success && out.stdout.is_empty() {
        return Err(String::from_utf8_lossy(&out.stderr).into_owned());
    }

    parse_codex_rpc_stdout(&out.stdout)
}

pub fn parse_codex_rpc_stdout(stdout: &[u8]) -> Result<CodexRpcResult, String> {
    let mut res = CodexRpcResult::default();
    let mut rpc_err: Option<String> = None;

    for raw_line in stdout.split(|&b| b == b'\n') {
        let line = String::from_utf8_lossy(raw_line);
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(msg)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let id_val = float_val_ok(&msg, "id").map(|f| f as i64).unwrap_or(0);
        if id_val == 3 {
            if let Some(err_obj) = object_field(&msg, "error") {
                rpc_err = Some(first_str(err_obj, &["message"]).unwrap_or_default());
                continue;
            }
        }
        let Some(result) = object_field(&msg, "result") else {
            continue;
        };
        match id_val {
            2 => {
                let acc = object_field(result, "account").unwrap_or(result);
                if let Some(t) = first_str(acc, &["type"]) {
                    res.account_type = t;
                }
                if let Some(e) = first_str(acc, &["email"]) {
                    res.account_email = e;
                }
                if let Some(p) = first_str(acc, &["planType"]) {
                    res.plan_type = p;
                }
            }
            3 => {
                if let Some(rl) = object_field(result, "rateLimits") {
                    if let Some(pt) = first_str(rl, &["planType"]) {
                        res.plan_type = pt;
                    }
                    res.buckets.extend(parse_codex_window_pair(rl));
                }
                if let Some(by_id) = object_field(result, "rateLimitsByLimitId") {
                    for (k, v) in by_id {
                        if k.eq_ignore_ascii_case("codex") {
                            continue;
                        }
                        if let Some(extra) = v.as_object() {
                            res.buckets.extend(parse_codex_window_pair(extra));
                        }
                    }
                }
            }
            _ => {}
        }
    }

    if res.buckets.is_empty() {
        if let Some(err) = rpc_err {
            return Err(err);
        }
    }
    Ok(res)
}

pub fn parse_codex_wham_json(raw: &[u8]) -> (Vec<QuotaBucket>, String) {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return (Vec::new(), String::new());
    };
    let plan_tier = first_str(&doc, &["plan_type"]).unwrap_or_default();
    let mut out = Vec::new();

    let mut append_rl = |rl: &Map<String, Value>, group: &str| {
        for key in ["primary_window", "secondary_window"] {
            let Some(w) = object_field(rl, key) else {
                continue;
            };
            let Some(used) = float_val_ok(w, "used_percent") else {
                continue;
            };
            let sec = first_i64(w, &["limit_window_seconds"]).unwrap_or(0);
            let mins = u32::try_from((sec / 60).max(0)).unwrap_or(0);
            let resets = w.get("reset_at").and_then(parse_flex_time_ms);
            let (win, label) = classify_window_by_minutes(mins);
            let win_str = window_kind_str(win);
            let id = if group.is_empty() {
                format!("codex-{win_str}")
            } else {
                format!("codex-{}-{win_str}", group.to_ascii_lowercase())
            };
            out.push(make_bucket_from_used(
                id,
                non_empty_opt(group),
                label,
                win,
                mins,
                used,
                resets,
                None,
            ));
        }
    };

    if let Some(rl) = object_field(&doc, "rate_limit") {
        append_rl(rl, "");
    }
    if let Some(extras) = doc.get("additional_rate_limits").and_then(Value::as_array) {
        for item in extras {
            let Some(em) = item.as_object() else {
                continue;
            };
            let name = first_str(em, &["limit_name", "metered_feature"]).unwrap_or_default();
            if let Some(rl) = object_field(em, "rate_limit") {
                append_rl(rl, &name);
            }
        }
    }
    (out, plan_tier)
}

// ==================== 3. Claude Code ====================

#[derive(Default)]
pub struct ClaudeQuotaProbe {
    pub(crate) oauth_endpoint: Option<String>,
    pub(crate) profile_endpoint: Option<String>,
}

pub(crate) fn resolve_claude_creds_path(env: &QuotaFetchEnv) -> Option<PathBuf> {
    if let Some(dir) = env.env_var("CLAUDE_CONFIG_DIR") {
        return Some(PathBuf::from(dir).join(".credentials.json"));
    }
    env.home()
        .map(|h| h.join(".claude").join(".credentials.json"))
}

pub fn read_claude_oauth_creds(path: &Path) -> Option<(String, String, String, String)> {
    let raw = fs::read(path).ok()?;
    let Value::Object(doc) = serde_json::from_slice::<Value>(&raw).ok()? else {
        return None;
    };
    let oauth = object_field(&doc, "claudeAiOauth")?;
    let token = first_str(oauth, &["accessToken"])?;
    let plan_tier = first_str(oauth, &["subscriptionType", "rateLimitTier"]).unwrap_or_default();
    let email = first_str(oauth, &["email", "emailAddress"])
        .or_else(|| extract_jwt_email(&token))
        .unwrap_or_default();
    let account_uuid = first_str(oauth, &["accountUuid", "account_uuid"])
        .or_else(|| extract_jwt_subject(&token))
        .unwrap_or_default();
    Some((token, plan_tier, email, account_uuid))
}

/// 从单个目录的 `.claude.json` 中零网络读取 `oauthAccount` 邮箱与账号 UUID。
pub(crate) fn read_claude_local_account_from_file(path: &Path) -> (String, String) {
    let Ok(raw) = fs::read(path) else {
        return (String::new(), String::new());
    };
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(&raw) else {
        return (String::new(), String::new());
    };
    let Some(oa) = object_field(&doc, "oauthAccount") else {
        return (String::new(), String::new());
    };
    let email = first_str(oa, &["emailAddress", "email"]).unwrap_or_default();
    let account_uuid =
        first_str(oa, &["accountUuid", "account_uuid", "organizationUuid"]).unwrap_or_default();
    (email, account_uuid)
}

/// 零网络读取本地 `~/.claude.json`（或 `$CLAUDE_CONFIG_DIR/.claude.json`）中的 OAuth 邮箱与账号 UUID。
pub fn read_claude_local_account(env: &QuotaFetchEnv) -> (String, String) {
    let mut paths = Vec::with_capacity(2);
    if let Some(dir) = env.env_var("CLAUDE_CONFIG_DIR") {
        paths.push(PathBuf::from(dir).join(".claude.json"));
    }
    if let Some(home) = env.home() {
        paths.push(home.join(".claude.json"));
    }

    let mut email = String::new();
    let mut account_uuid = String::new();
    for cp in paths {
        let (e, u) = read_claude_local_account_from_file(&cp);
        if email.is_empty() && !e.is_empty() {
            email = e;
        }
        if account_uuid.is_empty() && !u.is_empty() {
            account_uuid = u;
        }
        if !email.is_empty() {
            return (email, account_uuid);
        }
    }
    (email, account_uuid)
}

impl ClaudeQuotaProbe {
    async fn fetch_oauth_profile(&self, env: &QuotaFetchEnv, token: &str) -> (String, String) {
        let endpoint = match &self.profile_endpoint {
            Some(ep) => ep.as_str(),
            None => {
                if self.oauth_endpoint.is_some() {
                    // 测试覆盖 usage 地址而未注入 profile 地址时跳过外网请求。
                    return (String::new(), String::new());
                }
                "https://api.anthropic.com/api/oauth/profile"
            }
        };
        let auth_hdr = format!("Bearer {token}");
        let Ok(resp) = env
            .http_do_request(
                Method::GET,
                endpoint,
                &[
                    ("Authorization", auth_hdr.as_str()),
                    ("anthropic-beta", "oauth-2025-04-20"),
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
        let acc = object_field(&doc, "account");
        let usr = object_field(&doc, "user");
        let email = acc
            .and_then(|a| first_str(a, &["email", "email_address"]))
            .or_else(|| usr.and_then(|u| first_str(u, &["email"])))
            .or_else(|| first_str(&doc, &["email", "email_address"]))
            .unwrap_or_default();
        let account_uuid = acc
            .and_then(|a| id_string_field(a, &["uuid", "id"]))
            .or_else(|| usr.and_then(|u| id_string_field(u, &["uuid", "id"])))
            .or_else(|| id_string_field(&doc, &["account_uuid", "uuid", "id"]))
            .unwrap_or_default();
        (email, account_uuid)
    }
}

impl EnvQuotaProbe for ClaudeQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        "claude"
    }

    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let now_ms = if env.now_ms > 0 {
                env.now_ms
            } else {
                now_timestamp_ms()
            };
            let creds = resolve_claude_creds_path(env)
                .as_deref()
                .and_then(read_claude_oauth_creds);
            let (token, plan_tier, cred_email, cred_uuid, has_creds) = match creds {
                Some((t, p, e, u)) => (t, p, e, u, true),
                None => (
                    String::new(),
                    String::new(),
                    String::new(),
                    String::new(),
                    false,
                ),
            };
            let (local_email, local_uuid) = read_claude_local_account(env);
            let mut email = first_non_empty_str(&[&local_email, &cred_email]).to_owned();
            let mut account_uuid = first_non_empty_str(&[&local_uuid, &cred_uuid]).to_owned();
            let (base_acc_key, base_acc_label) =
                resolve_quota_account("claude", &email, "", &account_uuid, &token);

            // 1) 优先复用 10 分钟内的 statusLine 被动推送缓存，规避 Cloudflare 429 限流。
            let push_snap = env
                .effective_push_dir()
                .and_then(|dir| read_statusline_push(&dir, "claude"));

            if let Some(ref push) = push_snap {
                if !env.force
                    && now_ms.saturating_sub(push.captured_at) <= TEN_MIN_MS
                    && !push.buckets.is_empty()
                {
                    let (acc_key, acc_label) = merge_claude_push_identity(
                        push.account_key.as_deref(),
                        push.account_label.as_deref(),
                        &base_acc_key,
                        &base_acc_label,
                    );
                    let merged_plan = first_non_empty_str(&[
                        push.plan_tier.as_deref().unwrap_or(""),
                        &plan_tier,
                    ]);
                    let snap = make_snapshot(
                        "claude",
                        acc_key,
                        acc_label,
                        merged_plan,
                        "statusline",
                        QuotaStatus::Ok,
                        None,
                        push.buckets.clone(),
                        push.captured_at,
                        now_ms,
                    );
                    return reportable_outcome(
                        snap,
                        make_diag(
                            "claude",
                            true,
                            true,
                            Some("statusline"),
                            QuotaStatus::Ok,
                            None,
                        ),
                        None,
                    );
                }
            }

            let installed = env.look_path("claude").is_some() || has_creds || push_snap.is_some();

            // 2) 缺少 .credentials.json 时降级展示历史 statusLine 缓存或返回未登录/未安装诊断。
            if !has_creds {
                if let Some(push) = push_snap {
                    if !push.buckets.is_empty() {
                        let (acc_key, acc_label) = merge_claude_push_identity(
                            push.account_key.as_deref(),
                            push.account_label.as_deref(),
                            &base_acc_key,
                            &base_acc_label,
                        );
                        let snap = make_snapshot(
                            "claude",
                            acc_key,
                            acc_label,
                            "",
                            "statusline",
                            QuotaStatus::Stale,
                            None,
                            push.buckets,
                            push.captured_at,
                            now_ms,
                        );
                        return reportable_outcome(
                            snap,
                            make_diag(
                                "claude",
                                true,
                                true,
                                Some("statusline"),
                                QuotaStatus::Ok,
                                None,
                            ),
                            None,
                        );
                    }
                }
                if !installed {
                    return diag_only_outcome(
                        make_diag(
                            "claude",
                            false,
                            false,
                            None,
                            QuotaStatus::NotInstalled,
                            Some("未检测到 Claude Code"),
                        ),
                        None,
                    );
                }
                return diag_only_outcome(
                    make_diag(
                        "claude",
                        true,
                        false,
                        None,
                        QuotaStatus::NotLoggedIn,
                        Some("未检测到 Claude OAuth 登录凭证"),
                    ),
                    None,
                );
            }

            // 3) 请求 Anthropic OAuth 用量接口。
            let endpoint = self
                .oauth_endpoint
                .as_deref()
                .unwrap_or("https://api.anthropic.com/api/oauth/usage");
            let auth_hdr = format!("Bearer {token}");
            let resp = match env
                .http_do_request(
                    Method::GET,
                    endpoint,
                    &[
                        ("Authorization", auth_hdr.as_str()),
                        ("anthropic-beta", "oauth-2025-04-20"),
                        ("Accept", "application/json"),
                    ],
                    None,
                    None,
                )
                .await
            {
                Ok(r) => r,
                Err(_) => {
                    if let Some(push) = push_snap {
                        if !push.buckets.is_empty() {
                            let (acc_key, acc_label) = merge_claude_push_identity(
                                push.account_key.as_deref(),
                                push.account_label.as_deref(),
                                &base_acc_key,
                                &base_acc_label,
                            );
                            let snap = make_snapshot(
                                "claude",
                                acc_key,
                                acc_label,
                                &plan_tier,
                                "statusline",
                                QuotaStatus::Stale,
                                Some("额度接口网络异常，显示最近缓存"),
                                push.buckets,
                                push.captured_at,
                                now_ms,
                            );
                            return reportable_outcome(
                                snap,
                                make_diag(
                                    "claude",
                                    true,
                                    true,
                                    Some("statusline"),
                                    QuotaStatus::Stale,
                                    Some("请求超时"),
                                ),
                                None,
                            );
                        }
                    }
                    return diag_only_outcome(
                        make_diag(
                            "claude",
                            true,
                            true,
                            Some("oauth"),
                            QuotaStatus::Error,
                            Some("请求 Claude 额度接口失败"),
                        ),
                        None,
                    );
                }
            };

            if resp.status == 401 || resp.status == 403 {
                let snap = make_snapshot(
                    "claude",
                    base_acc_key,
                    base_acc_label,
                    &plan_tier,
                    "oauth",
                    QuotaStatus::AuthExpired,
                    Some("Claude 登录令牌已过期，请重新登录"),
                    Vec::new(),
                    now_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "claude",
                        true,
                        false,
                        Some("oauth"),
                        QuotaStatus::AuthExpired,
                        Some("Claude OAuth 凭证已失效"),
                    ),
                    None,
                );
            }

            if resp.status == 429 {
                // Anthropic 额度接口对频繁探测极其敏感，429 强制至少退避 5 分钟。
                let ra = resp
                    .retry_after(now_ms)
                    .unwrap_or(Duration::ZERO)
                    .max(FIVE_MIN_DURATION);
                let (buckets, captured_ms) = match push_snap {
                    Some(push) if !push.buckets.is_empty() => (push.buckets, push.captured_at),
                    _ => (Vec::new(), now_ms),
                };
                let snap = make_snapshot(
                    "claude",
                    base_acc_key,
                    base_acc_label,
                    &plan_tier,
                    "oauth",
                    QuotaStatus::RateLimited,
                    Some("触发 Anthropic 额度接口限流，已自动退避"),
                    buckets,
                    captured_ms,
                    now_ms,
                );
                return reportable_outcome(
                    snap,
                    make_diag(
                        "claude",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::RateLimited,
                        Some("接口限流，建议启用 statusLine 推送"),
                    ),
                    Some(ra),
                );
            }

            if resp.status != 200 {
                let msg = format!("Claude 额度接口返回 {}", resp.status);
                return diag_only_outcome(
                    make_diag(
                        "claude",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Error,
                        Some(&msg),
                    ),
                    None,
                );
            }

            let buckets = parse_claude_oauth_usage_json(&resp.body);
            if buckets.is_empty() {
                return diag_only_outcome(
                    make_diag(
                        "claude",
                        true,
                        true,
                        Some("oauth"),
                        QuotaStatus::Unavailable,
                        Some("当前账号未返回订阅限额"),
                    ),
                    None,
                );
            }

            // 仅在本地未读到邮箱时补查一次 /api/oauth/profile，避免额外消耗限流配额。
            if email.is_empty() {
                let (prof_email, prof_uuid) = self.fetch_oauth_profile(env, &token).await;
                if email.is_empty() && !prof_email.is_empty() {
                    email = prof_email;
                }
                if account_uuid.is_empty() && !prof_uuid.is_empty() {
                    account_uuid = prof_uuid;
                }
            }
            let (acc_key, acc_label) =
                resolve_quota_account("claude", &email, "", &account_uuid, &token);
            let snap = make_snapshot(
                "claude",
                acc_key,
                acc_label,
                &plan_tier,
                "oauth",
                QuotaStatus::Ok,
                None,
                buckets,
                now_ms,
                now_ms,
            );
            reportable_outcome(
                snap,
                make_diag("claude", true, true, Some("oauth"), QuotaStatus::Ok, None),
                None,
            )
        })
    }
}

fn merge_claude_push_identity(
    push_key: Option<&str>,
    push_label: Option<&str>,
    base_key: &str,
    base_label: &str,
) -> (String, String) {
    let pk = push_key.map(str::trim).unwrap_or("");
    if pk.is_empty() || pk == "default" {
        let key = if base_key.trim().is_empty() {
            String::from("default")
        } else {
            base_key.to_owned()
        };
        (key, base_label.to_owned())
    } else {
        (pk.to_owned(), push_label.unwrap_or("").to_owned())
    }
}

pub fn parse_claude_oauth_usage_json(raw: &[u8]) -> Vec<QuotaBucket> {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return Vec::new();
    };
    let mut buckets = Vec::with_capacity(4);
    let named_specs: [(&str, Option<&str>, &str, QuotaWindowKind, u32); 4] = [
        ("five_hour", None, "5h Limit", QuotaWindowKind::FiveHours, 300),
        (
            "seven_day",
            None,
            "Weekly Limit",
            QuotaWindowKind::Weekly,
            10080,
        ),
        (
            "seven_day_opus",
            Some("Opus"),
            "Weekly Opus",
            QuotaWindowKind::Weekly,
            10080,
        ),
        (
            "seven_day_sonnet",
            Some("Sonnet"),
            "Weekly Sonnet",
            QuotaWindowKind::Weekly,
            10080,
        ),
    ];

    for (key, group, label, win, mins) in named_specs {
        let Some(m) = object_field(&doc, key) else {
            continue;
        };
        let Some(used) =
            float_val_ok(m, "utilization").or_else(|| float_val_ok(m, "used_percentage"))
        else {
            continue;
        };
        let resets = m.get("resets_at").and_then(parse_flex_time_ms);
        buckets.push(make_bucket_from_used(
            key,
            group.map(str::to_owned),
            label,
            win,
            mins,
            used,
            resets,
            None,
        ));
    }

    if buckets.is_empty() {
        if let Some(list) = doc.get("limits").and_then(Value::as_array) {
            for (idx, item) in list.iter().enumerate() {
                let Some(m) = item.as_object() else {
                    continue;
                };
                let Some(used) = float_val_ok(m, "utilization")
                    .or_else(|| float_val_ok(m, "used_percentage"))
                else {
                    continue;
                };
                let name = first_str(m, &["name", "id"])
                    .unwrap_or_else(|| format!("limit-{idx}"));
                let resets = m.get("resets_at").and_then(parse_flex_time_ms);
                let lower = name.to_ascii_lowercase();
                let (win, mins) = if lower.contains("5h") || lower.contains("five") {
                    (QuotaWindowKind::FiveHours, 300)
                } else {
                    (QuotaWindowKind::Weekly, 10080)
                };
                buckets.push(make_bucket_from_used(
                    name.clone(),
                    None,
                    name,
                    win,
                    mins,
                    used,
                    resets,
                    None,
                ));
            }
        }
    }
    buckets
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::time::Duration;

    use chrono::{TimeZone, Utc};
    use core_types::quota::{QuotaStatus, QuotaWindowKind};
    use serde_json::json;

    use super::{
        extract_codex_rate_limits_from_rollout, parse_agy_log_email, parse_agy_usage_json,
        parse_codex_wham_json, AntigravityQuotaProbe, ClaudeQuotaProbe, CodexQuotaProbe,
    };
    use crate::quota_common::{read_statusline_push, resolve_quota_account};
    use crate::quotas::test_support::{
        isolated_test_env, make_test_jwt, MockHttpResponse, MockHttpServer,
    };
    use crate::quotas::EnvQuotaProbe;
    use crate::statusline::process_statusline_bytes;

    #[test]
    fn antigravity_usage_json_marks_untouched_group_idle() -> Result<(), Box<dyn std::error::Error>>
    {
        let sample = br#"noise prefix line
{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
  {"name":"Gemini Models","buckets":[
    {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.988,"reset_time":"2026-12-13T01:14:50Z"},
    {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.85,"reset_time":"2026-12-06T18:14:50Z"}
  ]},
  {"name":"Claude and GPT models","buckets":[
    {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
    {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
  ]}
]}}}"#;
        let buckets = parse_agy_usage_json(sample)?;
        assert_eq!(buckets.len(), 4);
        assert!(!buckets.first().ok_or("missing b0")?.idle);
        let b1 = buckets.get(1).ok_or("missing b1")?;
        assert!(!b1.idle);
        assert_eq!(b1.remaining_pct, Some(85.0));
        assert_eq!(b1.window_minutes, Some(300));
        let b2 = buckets.get(2).ok_or("missing b2")?;
        let b3 = buckets.get(3).ok_or("missing b3")?;
        assert!(b2.idle);
        assert!(b3.idle);
        assert!(b2.resets_at_ms.is_none());
        Ok(())
    }

    #[test]
    fn antigravity_log_email_matches_statusline_account_key(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_797_000_000_000;
        let log_text = b"I1211 13:00:37.106857 1 server_oauth.go:251] applyAuthResult: email=Alice@Example.com, authMethod=consumer, quotaProject=\n";
        let email = parse_agy_log_email(log_text);
        assert_eq!(email, "Alice@Example.com");
        let (log_key, log_label) = resolve_quota_account("antigravity", &email, "", "", "");
        assert_eq!(log_label, "Al***@Example.com");

        let push_dir = tempfile::tempdir()?;
        let payload = br#"{"product":"antigravity","email":"alice@example.com","quota":{"gemini-5h":{"remaining_fraction":0.8}}}"#;
        assert!(process_statusline_bytes("antigravity", push_dir.path(), payload, now_ms).is_some());
        let snap = read_statusline_push(push_dir.path(), "antigravity")
            .ok_or("missing antigravity push")?;
        assert_eq!(snap.account_key.as_deref(), Some(log_key.as_str()));
        assert_eq!(snap.account_label.as_deref(), Some("al***@example.com"));

        // ANTIGRAVITY_CLI_PATH 指向不存在文件时禁止回退 PATH。
        let mut env = isolated_test_env(push_dir.path(), now_ms);
        env.env_overrides.insert(
            String::from("ANTIGRAVITY_CLI_PATH"),
            push_dir.path().join("nonexistent-agy").display().to_string(),
        );
        assert!(AntigravityQuotaProbe::default().find_binary(&env).is_none());
        Ok(())
    }

    #[test]
    fn codex_rollout_skips_null_premium_placeholder_and_wham_7d_pro(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let file_path = dir.path().join("rollout-2026-12-06-abc.jsonl");
        let lines = concat!(
            r#"{"timestamp":"2026-12-06T13:50:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","plan_type":"plus","primary":{"used_percent":42.5,"window_minutes":300,"resets_at":1796570000},"secondary":{"used_percent":70,"window_minutes":10080,"resets_at":1797000000}}}}"#,
            "\n",
            r#"{"timestamp":"2026-12-06T13:55:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}"#,
            "\n"
        );
        fs::write(&file_path, lines)?;
        let expected_ts = Utc
            .with_ymd_and_hms(2026, 12, 6, 13, 50, 0)
            .single()
            .ok_or("invalid timestamp")?
            .timestamp_millis();

        let (snap, ts_ms) =
            extract_codex_rate_limits_from_rollout(&file_path, expected_ts + 60_000)
                .ok_or("missing codex rollout snapshot")?;
        assert_eq!(ts_ms, expected_ts);
        assert_eq!(snap.buckets.len(), 2);
        let b0 = snap.buckets.first().ok_or("missing b0")?;
        assert_eq!(b0.used_pct, Some(42.5));
        assert_eq!(b0.window, QuotaWindowKind::FiveHours);

        // ChatGPT Pro 7 天主窗口（604800s -> Weekly）
        let wham_raw = br#"{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":604800,"reset_at":1797000000}}}"#;
        let (buckets, plan) = parse_codex_wham_json(wham_raw);
        assert_eq!(plan, "pro");
        assert_eq!(buckets.len(), 1);
        assert_eq!(
            buckets.first().ok_or("missing wham b0")?.window,
            QuotaWindowKind::Weekly
        );
        Ok(())
    }

    #[tokio::test]
    async fn codex_rollout_uses_auth_json_email() -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let home = tmp.path();
        let codex_dir = home.join(".codex");
        let sess_dir = codex_dir.join("sessions").join("2026").join("12").join("11");
        fs::create_dir_all(&sess_dir)?;

        let id_tok = make_test_jwt(&json!({ "email": "coder@example.com", "sub": "user-1" }))?;
        let auth_json = serde_json::to_vec(&json!({
            "tokens": {
                "access_token": "acc-tok",
                "account_id": "acct-1",
                "id_token": id_tok
            }
        }))?;
        fs::write(codex_dir.join("auth.json"), auth_json)?;

        let rollout = r#"{"timestamp":"2026-12-11T12:58:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","plan_type":"plus","primary":{"used_percent":20,"window_minutes":300,"resets_at":1797000000}}}}"#.to_owned() + "\n";
        fs::write(sess_dir.join("rollout-2026-12-11-1.jsonl"), rollout)?;

        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 11, 13, 0, 0)
            .single()
            .ok_or("invalid now")?
            .timestamp_millis();
        let env = isolated_test_env(home, now_ms);
        let outcome = CodexQuotaProbe::default().fetch(&env).await;
        let (want_key, want_label) =
            resolve_quota_account("codex", "coder@example.com", "", "acct-1", "acc-tok");
        assert!(outcome.reportable);
        let snap = outcome.snapshot.ok_or("missing codex snapshot")?;
        assert_eq!(snap.source, "log");
        assert_eq!(snap.account_key, want_key);
        assert_eq!(snap.account_label.as_deref(), Some(want_label.as_str()));
        Ok(())
    }

    #[tokio::test]
    async fn claude_statusline_enrichment_profile_conditional_and_429_min_backoff(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = Utc
            .with_ymd_and_hms(2026, 12, 11, 13, 0, 0)
            .single()
            .ok_or("invalid now")?
            .timestamp_millis();

        // 1) 本地 ~/.claude.json 零网络补齐 statusline 快照身份
        let tmp = tempfile::tempdir()?;
        let home = tmp.path();
        let push_dir = home.join("quota-push");
        fs::write(
            home.join(".claude.json"),
            r#"{"oauthAccount":{"emailAddress":"claude@example.com","accountUuid":"uuid-1"}}"#,
        )?;
        assert!(process_statusline_bytes(
            "claude",
            &push_dir,
            br#"{"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1797000000}}}"#,
            now_ms,
        )
        .is_some());

        let env = isolated_test_env(home, now_ms + 60_000);
        let res = ClaudeQuotaProbe::default().fetch(&env).await;
        let (want_key, want_label) =
            resolve_quota_account("claude", "claude@example.com", "", "uuid-1", "");
        assert!(res.reportable);
        let snap = res.snapshot.ok_or("missing claude statusline snapshot")?;
        assert_eq!(snap.source, "statusline");
        assert_eq!(snap.account_key, want_key);
        assert_eq!(snap.account_label.as_deref(), Some(want_label.as_str()));

        // 2) 无本地 .claude.json 时才调用 /profile；且 429 最小退避 5 分钟
        let profile_hits = Arc::new(AtomicUsize::new(0));
        let profile_hits_srv = Arc::clone(&profile_hits);
        let srv = MockHttpServer::start(move |req| match req.path.as_str() {
            "/usage-ok" => MockHttpResponse::json(
                200,
                r#"{"five_hour":{"utilization":25,"resets_at":"2026-12-11T16:00:00Z"}}"#,
            ),
            "/profile" => {
                profile_hits_srv.fetch_add(1, Ordering::SeqCst);
                MockHttpResponse::json(
                    200,
                    r#"{"account":{"email":"claude@example.com","uuid":"uuid-1"}}"#,
                )
            }
            "/usage-429-short" => {
                MockHttpResponse::json(429, "{}").with_header("Retry-After", "60")
            }
            "/usage-429-long" => {
                MockHttpResponse::json(429, "{}").with_header("Retry-After", "360")
            }
            _ => MockHttpResponse::json(404, "{}"),
        })
        .await?;

        let tmp2 = tempfile::tempdir()?;
        let home2 = tmp2.path();
        fs::create_dir_all(home2.join(".claude"))?;
        fs::write(
            home2.join(".claude").join(".credentials.json"),
            r#"{"claudeAiOauth":{"accessToken":"tok-c","subscriptionType":"pro"}}"#,
        )?;
        let mut env2 = isolated_test_env(home2, now_ms);
        env2.force = true;

        let p_ok = ClaudeQuotaProbe {
            oauth_endpoint: Some(format!("{}/usage-ok", srv.base_url)),
            profile_endpoint: Some(format!("{}/profile", srv.base_url)),
        };
        let res_ok = p_ok.fetch(&env2).await;
        assert!(res_ok.reportable);
        let snap_ok = res_ok.snapshot.ok_or("missing oauth snapshot")?;
        assert_eq!(snap_ok.account_key, want_key);
        assert_eq!(profile_hits.load(Ordering::SeqCst), 1);

        // 本地已有 .claude.json 邮箱时绝不请求 /profile
        fs::write(
            home2.join(".claude.json"),
            r#"{"oauthAccount":{"emailAddress":"claude@example.com","accountUuid":"uuid-1"}}"#,
        )?;
        let res_local = p_ok.fetch(&env2).await;
        assert!(res_local.reportable);
        assert_eq!(profile_hits.load(Ordering::SeqCst), 1);

        // Retry-After: 60s 必须向上钳位到 5 分钟（300s）
        let p_short = ClaudeQuotaProbe {
            oauth_endpoint: Some(format!("{}/usage-429-short", srv.base_url)),
            profile_endpoint: None,
        };
        let res_short = p_short.fetch(&env2).await;
        assert!(res_short.reportable);
        assert_eq!(
            res_short.snapshot.ok_or("missing 429 snap")?.status,
            QuotaStatus::RateLimited
        );
        assert_eq!(res_short.retry_after, Some(Duration::from_secs(300)));

        // Retry-After: 360s 保留 6 分钟
        let p_long = ClaudeQuotaProbe {
            oauth_endpoint: Some(format!("{}/usage-429-long", srv.base_url)),
            profile_endpoint: None,
        };
        let res_long = p_long.fetch(&env2).await;
        assert_eq!(res_long.retry_after, Some(Duration::from_secs(360)));
        Ok(())
    }

    #[tokio::test]
    async fn codex_rpc_skips_duplicate_codex_key_and_wham_429_defaults_5m(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_797_000_000_000;
        let rpc_stdout = concat!(
            r#"{"id":2,"result":{"account":{"type":"chatgpt","email":"rpc@example.com","planType":"pro"}}}"#,
            "\n",
            r#"{"id":3,"result":{"rateLimits":{"planType":"pro","primary":{"usedPercent":15,"windowDurationMins":300}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":99,"windowDurationMins":300}},"spark":{"limit_name":"Spark","primary":{"usedPercent":40,"windowDurationMins":10080}}}}}"#,
            "\n"
        );
        let parsed = super::parse_codex_rpc_stdout(rpc_stdout.as_bytes())
            .map_err(|e| format!("rpc parse failed: {e}"))?;
        assert_eq!(parsed.account_email, "rpc@example.com");
        assert_eq!(parsed.plan_type, "pro");
        // 必须跳过 rateLimitsByLimitId.codex 避免重复，仅保留主桶与 Spark 桶
        assert_eq!(parsed.buckets.len(), 2);
        assert_eq!(parsed.buckets.first().ok_or("missing b0")?.used_pct, Some(15.0));
        let b1 = parsed.buckets.get(1).ok_or("missing b1")?;
        assert_eq!(b1.group.as_deref(), Some("Spark"));
        assert_eq!(b1.window, QuotaWindowKind::Weekly);

        // /wham/usage 429 无 Retry-After 时默认退避 5 分钟
        let srv = MockHttpServer::start(|_req| MockHttpResponse::json(429, "{}")).await?;
        let tmp = tempfile::tempdir()?;
        let codex_dir = tmp.path().join(".codex");
        fs::create_dir_all(&codex_dir)?;
        fs::write(
            codex_dir.join("auth.json"),
            r#"{"tokens":{"access_token":"tok-w","account_id":"acct-w"}}"#,
        )?;
        let env = isolated_test_env(tmp.path(), now_ms);
        let probe = CodexQuotaProbe {
            run_rpc: None,
            wham_endpoint: Some(format!("{}/wham/usage", srv.base_url)),
        };
        let out = probe.fetch(&env).await;
        assert!(out.reportable);
        assert_eq!(out.retry_after, Some(Duration::from_secs(300)));
        assert_eq!(
            out.snapshot.ok_or("missing 429 snap")?.status,
            QuotaStatus::RateLimited
        );
        Ok(())
    }

    #[tokio::test]
    async fn antigravity_statusline_fallback_and_plan_tier_merge(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let now_ms = 1_797_000_000_000;
        let tmp = tempfile::tempdir()?;
        let push_dir = tmp.path().join("quota-push");
        let payload = br#"{"product":"antigravity","email":"merge@example.com","plan_tier":"ultra","quota":{"gemini-5h":{"remaining_fraction":0.7,"reset_time":"2026-12-15T12:00:00Z"}}}"#;
        assert!(process_statusline_bytes("antigravity", &push_dir, payload, now_ms).is_some());

        // 1) 未安装 agy 时 30m 内 statusline 生效
        let mut env = isolated_test_env(tmp.path(), now_ms + 10 * 60_000);
        env.env_overrides.insert(
            String::from("ANTIGRAVITY_CLI_PATH"),
            tmp.path().join("missing-agy").display().to_string(),
        );
        let res_no_bin = AntigravityQuotaProbe::default().fetch(&env).await;
        assert!(res_no_bin.reportable);
        let snap = res_no_bin.snapshot.ok_or("missing statusline snap")?;
        assert_eq!(snap.source, "statusline");
        assert_eq!(snap.plan_tier.as_deref(), Some("ultra"));

        // 2) CLI 成功时从 statusline 合并 plan_tier
        let fake_bin = tmp.path().join("agy");
        fs::write(&fake_bin, b"stub")?;
        env.env_overrides.insert(
            String::from("ANTIGRAVITY_CLI_PATH"),
            fake_bin.display().to_string(),
        );
        let probe = AntigravityQuotaProbe {
            run_cmd: Some(Arc::new(|_bin, _args| {
                Box::pin(async {
                    Ok(crate::quota_common::SafeCommandOutput {
                        status_code: Some(0),
                        success: true,
                        stdout: br#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.9,"reset_time":"2026-12-15T12:00:00Z"}]}]}}}"#.to_vec(),
                        stderr: Vec::new(),
                    })
                })
            })),
        };
        let res_cli = probe.fetch(&env).await;
        assert!(res_cli.reportable);
        let cli_snap = res_cli.snapshot.ok_or("missing cli snap")?;
        assert_eq!(cli_snap.source, "cli");
        assert_eq!(cli_snap.plan_tier.as_deref(), Some("ultra"));
        assert_eq!(cli_snap.account_label.as_deref(), Some("me***@example.com"));
        Ok(())
    }
}
