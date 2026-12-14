//! 15 渠道订阅额度探针注册表、环境绑定适配器与零网络本地多账号身份解析。

pub mod p1;
pub mod p2_api;
pub mod p2_cli;

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use chrono::{DateTime, Months, Utc};
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::quota::{
    AgentQuotaSnapshot, QuotaBucket, QuotaDiagnostic, QuotaStatus, QuotaWindowKind,
};
use serde_json::{Map, Value};

use crate::config::MonitorConfig;
use crate::quota_common::{
    extract_jwt_email, extract_jwt_subject, parse_flex_time_ms, read_statusline_push,
    resolve_quota_account, QuotaFetchEnv, SafeCommandOutput,
};
use crate::{BoxFuture, ProviderError, QuotaProbe, QuotaProbeOutcome};

/// 测试注入用受控子进程执行器回调签名。
pub(crate) type CommandRunner = Arc<
    dyn Fn(&Path, &[&str]) -> BoxFuture<'static, Result<SafeCommandOutput, ProviderError>>
        + Send
        + Sync,
>;

/// 面向显式执行环境的 15 渠道订阅额度探针接口。
pub trait EnvQuotaProbe: Send + Sync {
    fn agent_slug(&self) -> &'static str;
    fn fetch<'a>(&'a self, env: &'a QuotaFetchEnv) -> BoxFuture<'a, QuotaProbeOutcome>;
}

/// 将 `EnvQuotaProbe` 与固定配置环境绑定为顶层 `QuotaProbe` 契约的适配器。
pub struct BoundQuotaProbe {
    probe: Box<dyn EnvQuotaProbe>,
    base_env: QuotaFetchEnv,
    fixed_now_ms: Option<TimestampMs>,
}

impl BoundQuotaProbe {
    pub fn new(probe: Box<dyn EnvQuotaProbe>, env: QuotaFetchEnv) -> Self {
        Self {
            probe,
            base_env: env,
            fixed_now_ms: None,
        }
    }

    pub fn from_config(probe: Box<dyn EnvQuotaProbe>, cfg: &MonitorConfig) -> Self {
        Self {
            probe,
            base_env: QuotaFetchEnv::from_config(cfg, false),
            fixed_now_ms: None,
        }
    }

    pub fn with_fixed_now(mut self, now_ms: TimestampMs) -> Self {
        self.fixed_now_ms = Some(now_ms);
        self
    }
}

impl QuotaProbe for BoundQuotaProbe {
    fn agent_slug(&self) -> &'static str {
        self.probe.agent_slug()
    }

    fn probe<'a>(&'a self, force_refresh: bool) -> BoxFuture<'a, QuotaProbeOutcome> {
        Box::pin(async move {
            let mut env = self.base_env.clone();
            env.force = force_refresh;
            env.now_ms = self.fixed_now_ms.unwrap_or_else(now_timestamp_ms);
            self.probe.fetch(&env).await
        })
    }
}

/// 按固定规范顺序返回全部 15 个订阅额度探针（诊断顺序与上报顺序严格依赖此序）。
pub fn default_quota_probes() -> Vec<Box<dyn EnvQuotaProbe>> {
    vec![
        Box::new(p1::AntigravityQuotaProbe::default()),
        Box::new(p1::CodexQuotaProbe::default()),
        Box::new(p1::ClaudeQuotaProbe::default()),
        Box::new(p2_cli::AmpQuotaProbe::default()),
        Box::new(p2_cli::KiroQuotaProbe::default()),
        Box::new(p2_cli::GrokQuotaProbe::default()),
        Box::new(p2_api::CopilotQuotaProbe::default()),
        Box::new(p2_api::ClineQuotaProbe::default()),
        Box::new(p2_api::KiloQuotaProbe::default()),
        Box::new(p2_api::OpenCodeQuotaProbe::default()),
        Box::new(p2_api::KimiQuotaProbe::default()),
        Box::new(p2_api::DroidQuotaProbe::default()),
        Box::new(p2_api::HermesQuotaProbe::default()),
        Box::new(p2_api::ZCodeQuotaProbe::default()),
        Box::new(p2_api::GeminiQuotaProbe::default()),
    ]
}

/// 从 Orca 多账号隔离槽位路径直接读取对应槽位凭据，返回跨机一致的 `account_key`。
pub fn resolve_isolated_account_key_from_path(agent: &str, file_path: &Path) -> Option<String> {
    let raw_str = file_path.to_string_lossy();
    let trimmed = raw_str.trim();
    if trimmed.is_empty() {
        return None;
    }
    let norm = trimmed.replace('\\', "/");
    // 仅执行 ASCII 小写映射，确保字节偏移与原字符串一一对齐。
    let low = norm.to_ascii_lowercase();
    let ag = agent.trim().to_ascii_lowercase();

    match ag.as_str() {
        "codex" => {
            let slot_root = extract_slot_root(&norm, &low, "/codex-accounts/")?;
            for cand in [
                slot_root.join("home").join("auth.json"),
                slot_root.join("auth.json"),
            ] {
                if let Some((tok, acc_id, email)) = p1::read_codex_auth_token(&cand) {
                    let (key, _) = resolve_quota_account("codex", &email, "", &acc_id, &tok);
                    if !key.is_empty() && key != "default" {
                        return Some(key);
                    }
                }
            }
            None
        }
        "claude" => {
            let slot_root = extract_slot_root(&norm, &low, "/claude-accounts/")?;
            let mut email = String::new();
            let mut uuid = String::new();
            let mut tok = String::new();
            for dir in [slot_root.clone(), slot_root.join("auth")] {
                let (e, u) = p1::read_claude_local_account_from_file(&dir.join(".claude.json"));
                if email.is_empty() && !e.is_empty() {
                    email = e;
                }
                if uuid.is_empty() && !u.is_empty() {
                    uuid = u;
                }
                if let Some((t, _, ce, cu)) =
                    p1::read_claude_oauth_creds(&dir.join(".credentials.json"))
                {
                    if tok.is_empty() && !t.is_empty() {
                        tok = t;
                    }
                    if email.is_empty() && !ce.is_empty() {
                        email = ce;
                    }
                    if uuid.is_empty() && !cu.is_empty() {
                        uuid = cu;
                    }
                }
            }
            let (key, _) = resolve_quota_account("claude", &email, "", &uuid, &tok);
            (!key.is_empty() && key != "default").then_some(key)
        }
        "opencode" => {
            let slot_root = extract_slot_root(&norm, &low, "/managed-data-accounts/opencode/")?;
            for auth_path in [
                slot_root.join("data").join("opencode").join("auth.json"),
                slot_root
                    .join(".local")
                    .join("share")
                    .join("opencode")
                    .join("auth.json"),
            ] {
                if let Some((tok, _, email, acc_id)) = p2_api::read_opencode_auth_file(&auth_path) {
                    let (key, _) = resolve_quota_account("opencode", &email, "", &acc_id, &tok);
                    if !key.is_empty() && key != "default" {
                        return Some(key);
                    }
                }
            }
            None
        }
        _ => None,
    }
}

fn extract_slot_root(norm: &str, low: &str, marker: &str) -> Option<PathBuf> {
    let idx = low.find(marker)?;
    let prefix_len = idx.checked_add(marker.len())?;
    let rest = norm.get(prefix_len..)?;
    let slash = rest.find('/')?;
    if slash == 0 {
        return None;
    }
    let root_slice = norm.get(..prefix_len.checked_add(slash)?)?;
    #[cfg(windows)]
    {
        Some(PathBuf::from(root_slice.replace('/', "\\")))
    }
    #[cfg(not(windows))]
    {
        Some(PathBuf::from(root_slice))
    }
}

/// 严格零网络、零子进程解析本地 15 个代理当前活跃账号主键；未识别或为 `"default"` 时返回空串。
pub fn resolve_local_agent_account_key(
    env: &QuotaFetchEnv,
    agent: &str,
    file_path: Option<&Path>,
) -> String {
    let ag = agent.trim().to_ascii_lowercase();
    if ag.is_empty() {
        return String::new();
    }
    if let Some(fp) = file_path {
        if let Some(iso) = resolve_isolated_account_key_from_path(&ag, fp) {
            return iso;
        }
    }
    let now_ms = if env.now_ms > 0 {
        env.now_ms
    } else {
        now_timestamp_ms()
    };

    let resolved = match ag.as_str() {
        "antigravity" => {
            if let Some(push_dir) = env.effective_push_dir() {
                if let Some(push) = read_statusline_push(&push_dir, "antigravity") {
                    if let Some(k) = push.account_key.filter(|k| !k.is_empty() && k != "default") {
                        return k;
                    }
                }
            }
            let email = p1::read_recent_agy_cli_log_email(env, now_ms);
            if !email.is_empty() {
                resolve_quota_account("antigravity", &email, "", "", "").0
            } else {
                String::new()
            }
        }
        "codex" => p1::resolve_codex_auth_path(env)
            .and_then(|p| p1::read_codex_auth_token(&p))
            .map(|(tok, acc_id, email)| resolve_quota_account("codex", &email, "", &acc_id, &tok).0)
            .unwrap_or_default(),
        "claude" => {
            let (email, uuid) = p1::read_claude_local_account(env);
            let (tok, c_email, c_uuid) = p1::resolve_claude_creds_path(env)
                .and_then(|p| p1::read_claude_oauth_creds(&p))
                .map_or_else(
                    || (String::new(), String::new(), String::new()),
                    |(t, _, ce, cu)| (t, ce, cu),
                );
            let merged_email = first_non_empty_str(&[&email, &c_email]);
            let merged_uuid = first_non_empty_str(&[&uuid, &c_uuid]);
            let (key, _) = resolve_quota_account("claude", merged_email, "", merged_uuid, &tok);
            if !key.is_empty() && key != "default" {
                return key;
            }
            env.effective_push_dir()
                .and_then(|dir| read_statusline_push(&dir, "claude"))
                .and_then(|push| push.account_key)
                .unwrap_or_default()
        }
        "copilot" => {
            let local_user = p2_api::read_copilot_local_username(env);
            if !local_user.is_empty() {
                resolve_quota_account("copilot", "", &local_user, "", "").0
            } else {
                ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]
                    .iter()
                    .find_map(|k| env.env_var(k))
                    .map(|tok| resolve_quota_account("copilot", "", "", "", &tok).0)
                    .unwrap_or_default()
            }
        }
        "gemini" => env
            .home()
            .map(|h| h.join(".gemini").join("oauth_creds.json"))
            .and_then(|p| p2_api::read_gemini_oauth_creds(&p, now_ms))
            .map(|(tok, email, _expired)| resolve_quota_account("gemini", &email, "", "", &tok).0)
            .unwrap_or_default(),
        "grok" => {
            let mut found = false;
            let mut tok = String::new();
            let mut email = String::new();
            let mut uid = String::new();
            if let Some(auth_path) = p2_cli::resolve_grok_auth_path(env) {
                if let Some(creds) = p2_cli::read_grok_auth_file(&auth_path, now_ms) {
                    tok = creds.token;
                    email = creds.email;
                    uid = creds.user_id;
                    found = true;
                }
            }
            if let Some(env_tok) = env.env_var("GROK_OAUTH_TOKEN") {
                if !env_tok.starts_with("xai-") {
                    if email.is_empty() {
                        email = extract_jwt_email(&env_tok).unwrap_or_default();
                    }
                    if uid.is_empty() {
                        uid = extract_jwt_subject(&env_tok).unwrap_or_default();
                    }
                    tok = env_tok;
                    found = true;
                }
            }
            if found {
                resolve_quota_account("grok", &email, "", &uid, &tok).0
            } else {
                String::new()
            }
        }
        "cline" => p2_api::ClineQuotaProbe::default()
            .resolve_token(env)
            .map(|(tok, _, acc_id, email)| {
                resolve_quota_account("cline", &email, "", &acc_id, &tok).0
            })
            .unwrap_or_default(),
        "kilo" => p2_api::KiloQuotaProbe::default()
            .resolve_token(env)
            .map(|(tok, _, email, acc_id)| {
                resolve_quota_account("kilo", &email, "", &acc_id, &tok).0
            })
            .unwrap_or_default(),
        "opencode" => p2_api::OpenCodeQuotaProbe::default()
            .resolve_token(env)
            .map(|(tok, _, email, acc_id)| {
                resolve_quota_account("opencode", &email, "", &acc_id, &tok).0
            })
            .unwrap_or_default(),
        "kimi" => p2_api::KimiQuotaProbe::default()
            .resolve_token(env, now_ms)
            .map(|creds| {
                resolve_quota_account("kimi", &creds.email, "", &creds.user_id, &creds.token).0
            })
            .unwrap_or_default(),
        "droid" => p2_api::DroidQuotaProbe::default()
            .resolve_credentials(env)
            .map(|(tok, email, uid)| resolve_quota_account("droid", &email, "", &uid, &tok).0)
            .unwrap_or_default(),
        "hermes" => p2_api::HermesQuotaProbe::default()
            .resolve_token(env, now_ms)
            .map(|creds| {
                resolve_quota_account("hermes", &creds.email, "", &creds.user_id, &creds.token).0
            })
            .unwrap_or_default(),
        "zcode" => p2_api::ZCodeQuotaProbe::default()
            .resolve_api_key(env)
            .map(|(api_key, _)| resolve_quota_account("zcode", "", "", "", &api_key).0)
            .unwrap_or_default(),
        "kiro" => {
            let (tok, prof_arn, found) = p2_cli::read_kiro_local_creds(&p2_cli::kiro_db_paths(env));
            if found && (!prof_arn.is_empty() || !tok.is_empty()) {
                resolve_quota_account("kiro", "", "", &prof_arn, &tok).0
            } else {
                String::new()
            }
        }
        "amp" => env
            .env_var("AMP_API_KEY")
            .map(|api_key| resolve_quota_account("amp", "", "", "", &api_key).0)
            .unwrap_or_default(),
        _ => String::new(),
    };

    if resolved == "default" {
        String::new()
    } else {
        resolved
    }
}

pub(crate) const fn window_kind_str(w: QuotaWindowKind) -> &'static str {
    match w {
        QuotaWindowKind::FiveHours => "5h",
        QuotaWindowKind::Daily => "daily",
        QuotaWindowKind::Weekly => "weekly",
        QuotaWindowKind::Monthly => "monthly",
        QuotaWindowKind::Credits => "credits",
        QuotaWindowKind::Other => "other",
    }
}

pub(crate) fn non_empty_opt(s: &str) -> Option<String> {
    let trimmed = s.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

pub(crate) fn first_non_empty_str<'a>(vals: &[&'a str]) -> &'a str {
    vals.iter().map(|s| s.trim()).find(|s| !s.is_empty()).unwrap_or("")
}

pub(crate) fn object_field<'a>(
    map: &'a Map<String, Value>,
    key: &str,
) -> Option<&'a Map<String, Value>> {
    map.get(key).and_then(Value::as_object)
}

pub(crate) fn parse_flex_str_ms(raw: &str) -> Option<TimestampMs> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    parse_flex_time_ms(&Value::String(trimmed.to_owned()))
}

pub(crate) fn add_calendar_months_ms(now_ms: TimestampMs, months: u32) -> TimestampMs {
    DateTime::<Utc>::from_timestamp_millis(now_ms)
        .and_then(|dt| dt.checked_add_months(Months::new(months)))
        .map_or_else(
            || now_ms.saturating_add(i64::from(months).saturating_mul(30 * 86_400_000)),
            |dt| dt.timestamp_millis(),
        )
}

pub(crate) fn make_diag(
    agent: &str,
    installed: bool,
    logged_in: bool,
    source: Option<&str>,
    status: QuotaStatus,
    message: Option<&str>,
) -> QuotaDiagnostic {
    QuotaDiagnostic {
        agent: agent.to_owned(),
        installed,
        logged_in,
        disabled: false,
        source: source.and_then(non_empty_opt),
        status,
        message: message.and_then(non_empty_opt),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "统一构造 AgentQuotaSnapshot 字段，避免各探针重复样板代码"
)]
pub(crate) fn make_snapshot(
    agent: &str,
    account_key: String,
    account_label: String,
    plan_tier: &str,
    source: &str,
    status: QuotaStatus,
    error_reason: Option<&str>,
    buckets: Vec<QuotaBucket>,
    captured_at_ms: TimestampMs,
    updated_at_ms: TimestampMs,
) -> AgentQuotaSnapshot {
    let normalized_key = if account_key.trim().is_empty() {
        String::from("default")
    } else {
        account_key
    };
    AgentQuotaSnapshot {
        machine_id: String::new(),
        machine_name: None,
        machine_online: false,
        agent: agent.to_owned(),
        account_key: normalized_key,
        account_label: non_empty_opt(&account_label),
        plan_tier: non_empty_opt(plan_tier),
        source: source.to_owned(),
        status,
        error_reason: error_reason.and_then(non_empty_opt),
        buckets,
        captured_at_ms,
        updated_at_ms,
    }
}

pub(crate) fn diag_only_outcome(
    diagnostic: QuotaDiagnostic,
    retry_after: Option<Duration>,
) -> QuotaProbeOutcome {
    QuotaProbeOutcome {
        snapshot: None,
        diagnostic,
        reportable: false,
        retry_after,
    }
}

pub(crate) fn reportable_outcome(
    snapshot: AgentQuotaSnapshot,
    diagnostic: QuotaDiagnostic,
    retry_after: Option<Duration>,
) -> QuotaProbeOutcome {
    QuotaProbeOutcome {
        snapshot: Some(snapshot),
        diagnostic,
        reportable: true,
        retry_after,
    }
}

#[cfg(test)]
pub(crate) mod test_support {
    use std::collections::BTreeMap;
    use std::path::Path;
    use std::sync::Arc;

    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use base64::Engine;
    use core_types::common::TimestampMs;
    use serde_json::Value;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    use tokio::task::JoinHandle;

    use crate::quota_common::QuotaFetchEnv;

    pub fn make_test_jwt(claims: &Value) -> Result<String, Box<dyn std::error::Error>> {
        let hdr = URL_SAFE_NO_PAD.encode(br#"{"alg":"none","typ":"JWT"}"#);
        let raw = serde_json::to_vec(claims)?;
        let payload = URL_SAFE_NO_PAD.encode(raw);
        Ok(format!("{hdr}.{payload}.sig"))
    }

    /// 构造与宿主环境完全隔离的测试 `QuotaFetchEnv`，屏蔽常见环境变量与 `PATH`。
    pub fn isolated_test_env(home: &Path, now_ms: TimestampMs) -> QuotaFetchEnv {
        let mut env_overrides = BTreeMap::new();
        for key in [
            "PATH",
            "ANTIGRAVITY_CLI_PATH",
            "GEMINI_CLI_HOME",
            "CODEX_HOME",
            "CLAUDE_CONFIG_DIR",
            "AMP_API_KEY",
            "XDG_DATA_HOME",
            "XDG_CONFIG_HOME",
            "LOCALAPPDATA",
            "APPDATA",
            "GROK_HOME",
            "GROK_OAUTH_TOKEN",
            "COPILOT_GITHUB_TOKEN",
            "GH_TOKEN",
            "GITHUB_TOKEN",
            "GH_CONFIG_DIR",
            "CLINE_API_KEY",
            "CLINEPASS_API_KEY",
            "CLINE_PROVIDER_SETTINGS_PATH",
            "CLINE_DATA_DIR",
            "CLINE_DIR",
            "KILO_API_KEY",
            "OPENCODE_API_KEY",
            "KIMI_CODE_API_KEY",
            "KIMI_CODE_HOME",
            "KIMI_CODE_BASE_URL",
            "FACTORY_API_KEY",
            "NOUS_PORTAL_ACCESS_TOKEN",
            "HERMES_HOME",
            "NOUS_PORTAL_BASE_URL",
            "HERMES_PORTAL_BASE_URL",
            "Z_AI_API_KEY",
            "Z_AI_API_HOST",
            "Z_AI_QUOTA_URL",
            "BIGMODEL_API_KEY",
            "ZHIPU_API_KEY",
            "ZHIPUAI_API_KEY",
            "GLM_API_KEY",
        ] {
            env_overrides.insert(String::from(key), String::new());
        }
        QuotaFetchEnv {
            home_dir: Some(home.to_path_buf()),
            cfg: None,
            push_dir: Some(home.join("quota-push")),
            force: false,
            now_ms,
            env_overrides,
            http_client: reqwest::Client::new(),
        }
    }

    #[derive(Debug, Clone)]
    pub struct MockHttpRequest {
        pub method: String,
        pub path: String,
        pub headers: BTreeMap<String, String>,
        pub body: Vec<u8>,
    }

    #[derive(Debug, Clone)]
    pub struct MockHttpResponse {
        pub status: u16,
        pub headers: Vec<(String, String)>,
        pub body: String,
    }

    impl MockHttpResponse {
        pub fn json(status: u16, body: impl Into<String>) -> Self {
            Self {
                status,
                headers: vec![(String::from("Content-Type"), String::from("application/json"))],
                body: body.into(),
            }
        }

        pub fn with_header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
            self.headers.push((name.into(), value.into()));
            self
        }
    }

    pub struct MockHttpServer {
        pub base_url: String,
        task: JoinHandle<()>,
    }

    impl Drop for MockHttpServer {
        fn drop(&mut self) {
            self.task.abort();
        }
    }

    impl MockHttpServer {
        pub async fn start<F>(handler: F) -> Result<Self, Box<dyn std::error::Error>>
        where
            F: Fn(MockHttpRequest) -> MockHttpResponse + Send + Sync + 'static,
        {
            let listener = TcpListener::bind("127.0.0.1:0").await?;
            let addr = listener.local_addr()?;
            let handler = Arc::new(handler);
            let task = tokio::spawn(async move {
                loop {
                    let Ok((mut stream, _)) = listener.accept().await else {
                        break;
                    };
                    let handler = Arc::clone(&handler);
                    tokio::spawn(async move {
                        let Some(req) = read_http_request(&mut stream).await else {
                            return;
                        };
                        let resp = handler(req);
                        let reason = match resp.status {
                            200 => "OK",
                            401 => "Unauthorized",
                            403 => "Forbidden",
                            404 => "Not Found",
                            429 => "Too Many Requests",
                            _ => "Status",
                        };
                        let mut head = format!(
                            "HTTP/1.1 {} {}\r\nContent-Length: {}\r\nConnection: close\r\n",
                            resp.status,
                            reason,
                            resp.body.len()
                        );
                        for (k, v) in resp.headers {
                            head.push_str(&format!("{k}: {v}\r\n"));
                        }
                        head.push_str("\r\n");
                        if stream.write_all(head.as_bytes()).await.is_ok()
                            && stream.write_all(resp.body.as_bytes()).await.is_ok()
                        {
                            if let Err(_err) = stream.flush().await {
                                // 客户端提前断开
                            }
                        }
                        if let Err(_err) = stream.shutdown().await {
                            // 客户端提前断开
                        }
                    });
                }
            });
            Ok(Self {
                base_url: format!("http://{addr}"),
                task,
            })
        }
    }

    async fn read_http_request(stream: &mut tokio::net::TcpStream) -> Option<MockHttpRequest> {
        let mut buf = Vec::with_capacity(2048);
        let mut chunk = [0_u8; 2048];
        let header_end;
        loop {
            let n = stream.read(&mut chunk).await.ok()?;
            if n == 0 {
                return None;
            }
            if let Some(slice) = chunk.get(..n) {
                buf.extend_from_slice(slice);
            }
            if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
                header_end = pos + 4;
                break;
            }
            if buf.len() > 64 * 1024 {
                return None;
            }
        }

        let head_bytes = buf.get(..header_end)?;
        let head_text = String::from_utf8_lossy(head_bytes);
        let mut lines = head_text.split("\r\n");
        let req_line = lines.next()?;
        let mut req_parts = req_line.split_whitespace();
        let method = req_parts.next()?.to_owned();
        let raw_target = req_parts.next()?.to_owned();
        let path = raw_target
            .split_once('?')
            .map_or(raw_target.as_str(), |(p, _)| p)
            .to_owned();

        let mut headers = BTreeMap::new();
        let mut content_len: usize = 0;
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                let key = k.trim().to_ascii_lowercase();
                let val = v.trim().to_owned();
                if key == "content-length" {
                    content_len = val.parse::<usize>().unwrap_or(0);
                }
                headers.insert(key, val);
            }
        }

        let mut body = buf.get(header_end..).unwrap_or(&[]).to_vec();
        while body.len() < content_len {
            let n = stream.read(&mut chunk).await.ok()?;
            if n == 0 {
                break;
            }
            let need = content_len.saturating_sub(body.len());
            let take = n.min(need);
            if let Some(slice) = chunk.get(..take) {
                body.extend_from_slice(slice);
            }
        }

        Some(MockHttpRequest {
            method,
            path,
            headers,
            body,
        })
    }

    fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
        haystack
            .windows(needle.len())
            .position(|window| window == needle)
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use core_types::common::ALL_QUOTA_AGENTS;
    use serde_json::json;

    use super::test_support::{isolated_test_env, make_test_jwt};
    use super::{
        default_quota_probes, resolve_isolated_account_key_from_path,
        resolve_local_agent_account_key,
    };
    use crate::quota_common::resolve_quota_account;

    #[test]
    fn default_probes_match_canonical_15_agent_order() {
        let probes = default_quota_probes();
        let slugs: Vec<&str> = probes.iter().map(|p| p.agent_slug()).collect();
        assert_eq!(slugs, ALL_QUOTA_AGENTS);
    }

    #[test]
    fn isolated_orca_slots_resolve_codex_claude_and_opencode(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();

        // 1) Codex 隔离槽位
        let codex_slot_home = root.join("orca").join("codex-accounts").join("work-slot").join("home");
        let codex_sess = codex_slot_home
            .join("sessions")
            .join("2026")
            .join("12")
            .join("11")
            .join("rollout-1.jsonl");
        if let Some(parent) = codex_sess.parent() {
            fs::create_dir_all(parent)?;
        }
        let id_tok = make_test_jwt(&json!({ "email": "slot@example.com" }))?;
        let auth_json = serde_json::to_vec(&json!({
            "tokens": { "access_token": "t", "id_token": id_tok }
        }))?;
        fs::write(codex_slot_home.join("auth.json"), auth_json)?;

        let got_codex = resolve_isolated_account_key_from_path("codex", &codex_sess)
            .ok_or("missing isolated codex key")?;
        let (want_codex, _) = resolve_quota_account("codex", "slot@example.com", "", "", "t");
        assert_eq!(got_codex, want_codex);

        // 2) Claude 隔离槽位
        let claude_slot = root.join("orca").join("claude-accounts").join("team-a");
        let claude_file = claude_slot.join("auth").join("projects").join("s1.jsonl");
        if let Some(parent) = claude_file.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(
            claude_slot.join("auth").join(".claude.json"),
            r#"{"oauthAccount":{"emailAddress":"claude-slot@example.com","accountUuid":"u-9"}}"#,
        )?;
        let got_claude = resolve_isolated_account_key_from_path("claude", &claude_file)
            .ok_or("missing isolated claude key")?;
        let (want_claude, _) =
            resolve_quota_account("claude", "claude-slot@example.com", "", "u-9", "");
        assert_eq!(got_claude, want_claude);

        // 3) OpenCode 隔离槽位（且验证不会被环境变量劫持）
        let oc_slot = root
            .join("orca")
            .join("managed-data-accounts")
            .join("opencode")
            .join("slot-2");
        let oc_data = oc_slot.join("data").join("opencode");
        fs::create_dir_all(&oc_data)?;
        fs::write(
            oc_data.join("auth.json"),
            r#"{"opencode-go":{"key":"oc-slot-secret","email":"oc-slot@example.com"}}"#,
        )?;
        let oc_db = oc_data.join("opencode.db");
        let got_oc = resolve_isolated_account_key_from_path("opencode", &oc_db)
            .ok_or("missing isolated opencode key")?;
        let (want_oc, _) =
            resolve_quota_account("opencode", "oc-slot@example.com", "", "", "oc-slot-secret");
        assert_eq!(got_oc, want_oc);

        // 4) resolve_local_agent_account_key 优先走隔离路径，其次本地默认文件
        let mut env = isolated_test_env(root, 1_797_000_000_000);
        assert_eq!(
            resolve_local_agent_account_key(&env, "codex", Some(&codex_sess)),
            want_codex
        );
        env.env_overrides
            .insert(String::from("AMP_API_KEY"), String::from("amp-key-1"));
        let (want_amp, _) = resolve_quota_account("amp", "", "", "", "amp-key-1");
        assert_eq!(resolve_local_agent_account_key(&env, "amp", None), want_amp);
        assert!(resolve_local_agent_account_key(&env, "unknown-agent", None).is_empty());

        Ok(())
    }

    #[tokio::test]
    async fn bound_quota_probe_adapts_env_probe_to_top_level_trait(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let env = isolated_test_env(tmp.path(), 1_797_000_000_000);
        let bound = super::BoundQuotaProbe::new(
            Box::new(super::p2_api::CopilotQuotaProbe::default()),
            env,
        )
        .with_fixed_now(1_797_000_000_000);
        assert_eq!(crate::QuotaProbe::agent_slug(&bound), "copilot");
        let outcome = crate::QuotaProbe::probe(&bound, false).await;
        assert!(!outcome.reportable);
        assert_eq!(
            outcome.diagnostic.status,
            core_types::quota::QuotaStatus::NotLoggedIn
        );
        Ok(())
    }
}
