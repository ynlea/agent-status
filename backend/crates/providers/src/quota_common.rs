//! 15 渠道订阅额度探测公共原语：12 秒安全 HTTP 客户端（跨主机重定向剥离鉴权）、Unix 防弹浏览器子进程沙箱、时间/窗口/账号哈希与状态栏推送读写。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::OnceLock;
use std::time::Duration;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use chrono::{DateTime, NaiveDate, NaiveDateTime, Utc};
use core_types::common::{
    hash_quota_identity, now_timestamp_ms, redact_email, sanitize_agent_slug, TimestampMs,
};
use core_types::quota::{QuotaBucket, QuotaWindowKind, StatuslinePushPayload};
use regex::Regex;
use reqwest::header::{HeaderMap, HeaderName, HeaderValue, LOCATION};
use reqwest::Method;
use serde_json::{Map, Value};
use sys::fs_atomic::write_atomic_mode;
use tokio::io::AsyncReadExt;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use url::Url;

use crate::config::MonitorConfig;
use crate::orca_wsl::user_home_dir;
use crate::ProviderError;

pub const DEFAULT_QUOTA_HTTP_TIMEOUT: Duration = Duration::from_secs(12);
pub const MAX_QUOTA_HTTP_BODY_BYTES: usize = 1 << 20;
pub const MAX_QUOTA_CMD_STDOUT_BYTES: usize = 1 << 20;
pub const MAX_QUOTA_CMD_STDERR_BYTES: usize = 64 << 10;
pub const MAX_QUOTA_REDIRECTS: usize = 5;
pub const MAX_RETRY_AFTER: Duration = Duration::from_secs(30 * 60);

/// 额度探针执行环境（支持测试隔离覆写家目录、环境变量与配置，避免并发单测污染全局 `std::env`）。
#[derive(Debug, Clone)]
pub struct QuotaFetchEnv {
    pub home_dir: Option<PathBuf>,
    pub cfg: Option<MonitorConfig>,
    pub push_dir: Option<PathBuf>,
    pub force: bool,
    pub now_ms: TimestampMs,
    pub env_overrides: BTreeMap<String, String>,
    pub http_client: reqwest::Client,
}

impl Default for QuotaFetchEnv {
    fn default() -> Self {
        let http_client = build_quota_http_client(DEFAULT_QUOTA_HTTP_TIMEOUT)
            .unwrap_or_else(|_| reqwest::Client::new());
        Self {
            home_dir: user_home_dir(),
            cfg: None,
            push_dir: None,
            force: false,
            now_ms: now_timestamp_ms(),
            env_overrides: BTreeMap::new(),
            http_client,
        }
    }
}

impl QuotaFetchEnv {
    pub fn from_config(cfg: &MonitorConfig, force: bool) -> Self {
        let http_client = build_quota_http_client(DEFAULT_QUOTA_HTTP_TIMEOUT)
            .unwrap_or_else(|_| reqwest::Client::new());
        Self {
            home_dir: cfg.home_dir(),
            push_dir: Some(cfg.effective_quota_push_dir()),
            cfg: Some(cfg.clone()),
            force,
            now_ms: now_timestamp_ms(),
            env_overrides: BTreeMap::new(),
            http_client,
        }
    }

    pub fn home(&self) -> Option<PathBuf> {
        self.home_dir.clone().or_else(user_home_dir)
    }

    pub fn effective_push_dir(&self) -> Option<PathBuf> {
        if let Some(dir) = &self.push_dir {
            return Some(dir.clone());
        }
        if let Some(cfg) = &self.cfg {
            return Some(cfg.effective_quota_push_dir());
        }
        self.home()
            .map(|h| h.join(".agent-status").join("quota-push"))
    }

    /// 优先读取测试注入的环境变量覆写（覆写为空串时视为未设置），否则回退宿主环境变量。
    pub fn env_var(&self, key: &str) -> Option<String> {
        if let Some(val) = self.env_overrides.get(key) {
            let trimmed = val.trim();
            return (!trimmed.is_empty()).then(|| trimmed.to_owned());
        }
        std::env::var(key)
            .ok()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
    }

    /// 在当前环境 `PATH` 中查找可执行文件绝对路径。
    pub fn look_path(&self, bin_name: &str) -> Option<PathBuf> {
        let candidate = Path::new(bin_name);
        if candidate.is_absolute() || bin_name.contains(['/', '\\']) {
            return (fs::metadata(candidate).is_ok_and(|m| m.is_file()))
                .then(|| candidate.to_path_buf());
        }
        let path_val = self.env_var("PATH")?;
        for dir in std::env::split_paths(&path_val) {
            let full = dir.join(bin_name);
            if fs::metadata(&full).is_ok_and(|m| m.is_file()) {
                return Some(full);
            }
            #[cfg(windows)]
            {
                let exe = dir.join(format!("{bin_name}.exe"));
                if fs::metadata(&exe).is_ok_and(|m| m.is_file()) {
                    return Some(exe);
                }
            }
        }
        None
    }

    /// 执行带超时、1 MiB 响应体上限与跨主机重定向剥离 `Authorization` 的 HTTP JSON 请求。
    pub async fn http_do_request(
        &self,
        method: Method,
        url: &str,
        headers: &[(&str, &str)],
        body: Option<&[u8]>,
        timeout: Option<Duration>,
    ) -> Result<QuotaHttpResponse, ProviderError> {
        http_do_request_with_client(
            &self.http_client,
            method,
            url,
            headers,
            body,
            timeout.unwrap_or(DEFAULT_QUOTA_HTTP_TIMEOUT),
        )
        .await
    }
}

/// 额度 HTTP 请求响应体封装（状态码、精简响应头与有界字节体）。
#[derive(Debug, Clone)]
pub struct QuotaHttpResponse {
    pub status: u16,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

impl QuotaHttpResponse {
    pub fn retry_after(&self, now_ms: TimestampMs) -> Option<Duration> {
        let val = self
            .headers
            .get("retry-after")
            .and_then(|v| v.to_str().ok())?;
        parse_retry_after(val, now_ms)
    }
}

/// 构造无自动重定向的纯 Rust TLS 额度 HTTP 客户端（支持 `socks5://` / `socks5h://` 代理环境变量）。
pub fn build_quota_http_client(timeout: Duration) -> Result<reqwest::Client, ProviderError> {
    let mut builder = reqwest::Client::builder()
        .timeout(timeout)
        .redirect(reqwest::redirect::Policy::none());

    // 显式兼容 socks5h:// 代理环境变量，避免某些环境下默认代理识别失效。
    for key in [
        "HTTPS_PROXY",
        "https_proxy",
        "ALL_PROXY",
        "all_proxy",
        "HTTP_PROXY",
        "http_proxy",
    ] {
        if let Ok(raw) = std::env::var(key) {
            let trimmed = raw.trim();
            if trimmed.starts_with("socks5h://") || trimmed.starts_with("socks5://") {
                if let Ok(proxy) = reqwest::Proxy::all(trimmed) {
                    builder = builder.proxy(proxy);
                    break;
                }
            }
        }
    }

    builder.build().map_err(ProviderError::Http)
}

/// 手动执行最多 5 跳重定向并在跨主机跳转时强制剥离 `Authorization` 请求头，响应体硬限制 1 MiB。
pub async fn http_do_request_with_client(
    client: &reqwest::Client,
    method: Method,
    initial_url: &str,
    headers: &[(&str, &str)],
    body: Option<&[u8]>,
    timeout: Duration,
) -> Result<QuotaHttpResponse, ProviderError> {
    let initial_parsed = Url::parse(initial_url)
        .map_err(|err| ProviderError::Config(format!("无效的额度请求地址: {err}")))?;
    let initial_host = initial_parsed
        .host_str()
        .unwrap_or("")
        .to_ascii_lowercase();

    let mut current_url = initial_parsed;
    let mut current_method = method;
    let mut current_body = body.map(<[u8]>::to_vec);
    let mut strip_auth = false;

    for redirect_hop in 0..=MAX_QUOTA_REDIRECTS {
        let mut req_headers = HeaderMap::new();
        for (k, v) in headers {
            if strip_auth && k.eq_ignore_ascii_case("authorization") {
                continue;
            }
            if let (Ok(name), Ok(val)) = (
                HeaderName::from_bytes(k.as_bytes()),
                HeaderValue::from_str(v),
            ) {
                req_headers.insert(name, val);
            }
        }

        let mut req = client
            .request(current_method.clone(), current_url.clone())
            .headers(req_headers)
            .timeout(timeout);
        if let Some(ref b) = current_body {
            req = req.body(b.clone());
        }

        let mut resp = req.send().await?;
        let status = resp.status().as_u16();
        let resp_headers = resp.headers().clone();

        if matches!(status, 301 | 302 | 303 | 307 | 308) {
            if redirect_hop >= MAX_QUOTA_REDIRECTS {
                return Err(ProviderError::Config(String::from("too many redirects")));
            }
            let Some(loc) = resp_headers
                .get(LOCATION)
                .and_then(|v| v.to_str().ok())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                break;
            };
            let next_url = current_url
                .join(loc)
                .map_err(|err| ProviderError::Config(format!("非法重定向地址: {err}")))?;
            let next_host = next_url.host_str().unwrap_or("").to_ascii_lowercase();
            // 跨主机重定向时严禁携带原主机的 Authorization 凭证头，防止令牌外泄。
            if next_host != initial_host {
                strip_auth = true;
            }
            if status == 303 || ((status == 301 || status == 302) && current_method == Method::POST)
            {
                current_method = Method::GET;
                current_body = None;
            }
            current_url = next_url;
            continue;
        }

        let mut buf = Vec::with_capacity(4096);
        while let Some(chunk) = resp.chunk().await? {
            let remaining = MAX_QUOTA_HTTP_BODY_BYTES.saturating_sub(buf.len());
            if remaining == 0 {
                break;
            }
            let take = chunk.len().min(remaining);
            if let Some(slice) = chunk.get(..take) {
                buf.extend_from_slice(slice);
            }
            if take < chunk.len() {
                break;
            }
        }
        return Ok(QuotaHttpResponse {
            status,
            headers: resp_headers,
            body: buf,
        });
    }

    Err(ProviderError::Config(String::from("too many redirects")))
}

/// 校验外部覆写接口地址必须使用 `https://`（仅测试允许回环 `http://`）。
pub fn ensure_https_only(raw: &str, allow_loopback_http: bool) -> Result<String, ProviderError> {
    let trimmed = raw.trim();
    let parsed = Url::parse(trimmed)
        .map_err(|err| ProviderError::Config(format!("无效 URL: {err}")))?;
    let host = parsed
        .host_str()
        .map(str::trim)
        .filter(|h| !h.is_empty())
        .ok_or_else(|| ProviderError::Config(String::from("URL 缺少主机名")))?;

    if parsed.scheme().eq_ignore_ascii_case("https") {
        return Ok(trimmed.to_owned());
    }
    if allow_loopback_http && parsed.scheme().eq_ignore_ascii_case("http") {
        let lower_host = host.trim_matches(['[', ']']).to_ascii_lowercase();
        if matches!(lower_host.as_str(), "127.0.0.1" | "localhost" | "::1") {
            return Ok(trimmed.to_owned());
        }
    }
    Err(ProviderError::Config(String::from("https required")))
}

/// 受限子进程输出封装。
#[derive(Debug, Clone)]
pub struct SafeCommandOutput {
    pub status_code: Option<i32>,
    pub success: bool,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

/// 在沙箱中执行外部 CLI 探测命令：限制超时、截断 stdout(1 MiB)/stderr(64 KiB) 且阻止未登录 CLI 弹出浏览器 OAuth 标签页。
pub async fn run_safe_command(
    bin: &Path,
    args: &[&str],
    stdin_data: Option<&[u8]>,
    timeout: Duration,
    extra_env: &[(&str, &str)],
) -> Result<SafeCommandOutput, ProviderError> {
    let eff_timeout = if timeout.is_zero() {
        Duration::from_secs(15)
    } else {
        timeout
    };

    let mut cmd = Command::new(bin);
    cmd.args(args)
        .stdin(if stdin_data.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    cmd.env("AGY_CLI_DISABLE_AUTO_UPDATE", "true");
    cmd.env("NO_COLOR", "1");
    cmd.env("TERM", "dumb");

    #[cfg(unix)]
    let _guard_dir = setup_unix_browser_guard(&mut cmd);

    #[cfg(windows)]
    {
        cmd.env("BROWSER", "false");
    }

    for (k, v) in extra_env {
        cmd.env(k, v);
    }

    let mut child = cmd.spawn().map_err(|source| ProviderError::Io {
        path: bin.to_path_buf(),
        source,
    })?;

    if let Some(payload) = stdin_data {
        if let Some(mut stdin_pipe) = child.stdin.take() {
            let owned = payload.to_vec();
            tokio::spawn(async move {
                if let Err(_err) = stdin_pipe.write_all(&owned).await {
                    // 子进程提前退出关闭标准输入时忽略写入管道错误
                }
                if let Err(_err) = stdin_pipe.shutdown().await {
                    // 忽略关闭管道错误
                }
            });
        }
    }

    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();

    let stdout_task = tokio::spawn(async move {
        read_bounded_drain(stdout_pipe, MAX_QUOTA_CMD_STDOUT_BYTES).await
    });
    let stderr_task = tokio::spawn(async move {
        read_bounded_drain(stderr_pipe, MAX_QUOTA_CMD_STDERR_BYTES).await
    });

    let status = match tokio::time::timeout(eff_timeout, child.wait()).await {
        Ok(Ok(st)) => st,
        Ok(Err(source)) => {
            return Err(ProviderError::Io {
                path: bin.to_path_buf(),
                source,
            });
        }
        Err(_) => {
            if let Err(_err) = child.kill().await {
                // 进程可能已在超时边界退出
            }
            return Err(ProviderError::Timeout(format!(
                "执行命令 {} 超时 ({:?})",
                bin.display(),
                eff_timeout
            )));
        }
    };

    let stdout = stdout_task.await.unwrap_or_default();
    let stderr = stderr_task.await.unwrap_or_default();
    Ok(SafeCommandOutput {
        status_code: status.code(),
        success: status.success(),
        stdout,
        stderr,
    })
}

async fn read_bounded_drain<R: tokio::io::AsyncRead + Unpin>(
    pipe: Option<R>,
    cap: usize,
) -> Vec<u8> {
    let Some(mut reader) = pipe else {
        return Vec::new();
    };
    let mut collected = Vec::new();
    let mut chunk = [0_u8; 4096];
    loop {
        match reader.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let remaining = cap.saturating_sub(collected.len());
                if remaining > 0 {
                    let take = n.min(remaining);
                    if let Some(slice) = chunk.get(..take) {
                        collected.extend_from_slice(slice);
                    }
                }
                // 超出上限的后续字节继续读空丢弃，避免子进程收到 SIGPIPE 异常退出。
            }
        }
    }
    collected
}

#[cfg(unix)]
struct TempGuardDir(PathBuf);

#[cfg(unix)]
impl Drop for TempGuardDir {
    fn drop(&mut self) {
        if let Err(_err) = fs::remove_dir_all(&self.0) {
            // 临时防弹浏览器桩目录清理失败不影响主流程
        }
    }
}

#[cfg(unix)]
fn setup_unix_browser_guard(cmd: &mut Command) -> Option<TempGuardDir> {
    use std::os::unix::fs::PermissionsExt;

    let nonce: u32 = rand::random();
    let dir = std::env::temp_dir().join(format!(
        "agent-status-quota-guard-{}-{nonce:08x}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).ok()?;
    let stub = b"#!/bin/sh\nexit 1\n";
    for name in ["open", "xdg-open", "sensible-browser"] {
        let p = dir.join(name);
        if fs::write(&p, stub).is_ok() {
            if let Err(_err) = fs::set_permissions(&p, fs::Permissions::from_mode(0o700)) {
                // 忽略个别文件系统不支持 chmod 的错误
            }
        }
    }
    let orig_path = std::env::var_os("PATH").unwrap_or_default();
    let mut joined = std::ffi::OsString::from(dir.as_os_str());
    if !orig_path.is_empty() {
        joined.push(":");
        joined.push(orig_path);
    }
    cmd.env("PATH", joined);
    cmd.env("BROWSER", dir.join("xdg-open"));
    Some(TempGuardDir(dir))
}

/// 百分比钳位到 `[0.0, 100.0]` 并保留 1 位小数精度（对齐 `clampPct`）。
pub fn clamp_pct(v: f64) -> f64 {
    if !v.is_finite() || v < 0.0 {
        return 0.0;
    }
    if v > 100.0 {
        return 100.0;
    }
    (v * 10.0).round() / 10.0
}

#[expect(clippy::too_many_arguments, reason = "与 Go makeBucketFromRemaining 字段签名一一对应")]
pub fn make_bucket_from_remaining(
    id: impl Into<String>,
    group: Option<String>,
    label: impl Into<String>,
    window: QuotaWindowKind,
    window_minutes: u32,
    rem_pct: f64,
    resets_at_ms: Option<TimestampMs>,
    reset_text: Option<String>,
) -> QuotaBucket {
    let rem = clamp_pct(rem_pct);
    let used = clamp_pct(100.0 - rem);
    QuotaBucket {
        id: id.into(),
        group: group.filter(|s| !s.trim().is_empty()),
        label: label.into(),
        window,
        window_minutes: (window_minutes > 0).then_some(window_minutes),
        remaining_pct: Some(rem),
        used_pct: Some(used),
        used_value: None,
        limit_value: None,
        unit: None,
        resets_at_ms,
        reset_text: reset_text.filter(|s| !s.trim().is_empty()),
        idle: false,
    }
}

#[expect(clippy::too_many_arguments, reason = "与 Go makeBucketFromUsed 字段签名一一对应")]
pub fn make_bucket_from_used(
    id: impl Into<String>,
    group: Option<String>,
    label: impl Into<String>,
    window: QuotaWindowKind,
    window_minutes: u32,
    used_pct: f64,
    resets_at_ms: Option<TimestampMs>,
    reset_text: Option<String>,
) -> QuotaBucket {
    let used = clamp_pct(used_pct);
    let rem = clamp_pct(100.0 - used);
    QuotaBucket {
        id: id.into(),
        group: group.filter(|s| !s.trim().is_empty()),
        label: label.into(),
        window,
        window_minutes: (window_minutes > 0).then_some(window_minutes),
        remaining_pct: Some(rem),
        used_pct: Some(used),
        used_value: None,
        limit_value: None,
        unit: None,
        resets_at_ms,
        reset_text: reset_text.filter(|s| !s.trim().is_empty()),
        idle: false,
    }
}

/// 兼容解析 JSON 数字与字符串编码数字（如 Kimi 返回 `"2048"`）。
pub fn float_val_ok(map: &Map<String, Value>, key: &str) -> Option<f64> {
    let val = map.get(key)?;
    match val {
        Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        Value::String(s) => parse_num(s),
        _ => None,
    }
}

pub fn parse_num(raw: &str) -> Option<f64> {
    let cleaned = raw.trim().replace(',', "");
    if cleaned.is_empty() {
        return None;
    }
    cleaned.parse::<f64>().ok().filter(|f| f.is_finite())
}

/// 兼容解析 RFC3339、日期 `YYYY-MM-DD`、Unix 秒/毫秒；强制过滤 `<= 1971` 年哨兵零值返回 `None`。
pub fn parse_flex_time_ms(val: &Value) -> Option<TimestampMs> {
    match val {
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                return None;
            }
            if let Ok(dt) = DateTime::parse_from_rfc3339(trimmed) {
                let utc = dt.with_timezone(&Utc);
                return (utc.format("%Y").to_string().parse::<i32>().unwrap_or(0) > 1971)
                    .then(|| utc.timestamp_millis());
            }
            if let Ok(ndt) = NaiveDateTime::parse_from_str(trimmed, "%Y-%m-%dT%H:%M:%SZ") {
                let utc = ndt.and_utc();
                return (utc.timestamp() > 63_072_000).then(|| utc.timestamp_millis());
            }
            if let Ok(date) = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d") {
                if let Some(ndt) = date.and_hms_opt(0, 0, 0) {
                    let utc = ndt.and_utc();
                    return (utc.timestamp() > 63_072_000).then(|| utc.timestamp_millis());
                }
            }
            let num = trimmed.parse::<f64>().ok()?;
            epoch_to_ms(num)
        }
        Value::Number(n) => epoch_to_ms(n.as_f64()?),
        _ => None,
    }
}

fn epoch_to_ms(v: f64) -> Option<TimestampMs> {
    if !v.is_finite() || v <= 0.0 {
        return None;
    }
    let ms = if v > 1_000_000_000_000.0 {
        v as i64
    } else {
        (v * 1000.0) as i64
    };
    let dt = DateTime::from_timestamp_millis(ms)?;
    // 1971-12-31T23:59:59Z 对应 Unix 秒 63071999，过滤 1970/1971 哨兵值。
    if dt.timestamp() <= 63_072_000 {
        None
    } else {
        Some(ms)
    }
}

/// 解析 HTTP `Retry-After`（秒数或 RFC1123/RFC850/ANSIC 日期），封顶 30 分钟。
pub fn parse_retry_after(raw: &str, now_ms: TimestampMs) -> Option<Duration> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(sec) = trimmed.parse::<u64>() {
        if sec > 0 {
            return Some(Duration::from_secs(sec).min(MAX_RETRY_AFTER));
        }
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc2822(trimmed) {
        let diff_ms = dt.timestamp_millis().saturating_sub(now_ms);
        if diff_ms > 0 {
            let secs = u64::try_from(diff_ms).unwrap_or(0);
            return Some(Duration::from_millis(secs).min(MAX_RETRY_AFTER));
        }
    }
    for fmt in [
        "%a, %d %b %Y %H:%M:%S GMT",
        "%A, %d-%b-%y %H:%M:%S GMT",
        "%a %b %e %H:%M:%S %Y",
    ] {
        if let Ok(ndt) = NaiveDateTime::parse_from_str(trimmed, fmt) {
            let diff_ms = ndt.and_utc().timestamp_millis().saturating_sub(now_ms);
            if diff_ms > 0 {
                let ms = u64::try_from(diff_ms).unwrap_or(0);
                return Some(Duration::from_millis(ms).min(MAX_RETRY_AFTER));
            }
        }
    }
    None
}

pub fn classify_window_by_minutes(mins: u32) -> (QuotaWindowKind, String) {
    if (240..=360).contains(&mins) {
        (QuotaWindowKind::FiveHours, String::from("5h Limit"))
    } else if (1200..=1600).contains(&mins) {
        (QuotaWindowKind::Daily, String::from("Daily Limit"))
    } else if (9000..=11500).contains(&mins) {
        (QuotaWindowKind::Weekly, String::from("Weekly Limit"))
    } else if mins >= 40000 {
        (QuotaWindowKind::Monthly, String::from("Monthly Limit"))
    } else if mins > 0 {
        (QuotaWindowKind::Other, format!("{mins}m Limit"))
    } else {
        (QuotaWindowKind::Other, String::from("Rate Limit"))
    }
}

pub fn classify_antigravity_bucket_id(
    id: &str,
    raw_window: &str,
) -> (QuotaWindowKind, u32, String) {
    let w = raw_window.trim().to_ascii_lowercase();
    let lid = id.trim().to_ascii_lowercase();
    if w == "5h" || lid.contains("5h") {
        (QuotaWindowKind::FiveHours, 300, String::from("5h Limit"))
    } else if w == "weekly" || lid.contains("weekly") || lid.contains("7d") {
        (QuotaWindowKind::Weekly, 10080, String::from("Weekly Limit"))
    } else if w == "daily" || lid.contains("daily") {
        (QuotaWindowKind::Daily, 1440, String::from("Daily Limit"))
    } else if w == "monthly" || lid.contains("monthly") {
        (QuotaWindowKind::Monthly, 43200, String::from("Monthly Limit"))
    } else {
        (QuotaWindowKind::Other, 0, id.trim().to_owned())
    }
}

pub fn infer_antigravity_group(id: &str) -> Option<String> {
    let lid = id.trim().to_ascii_lowercase();
    if lid.starts_with("gemini") {
        Some(String::from("Gemini Models"))
    } else if lid.starts_with("3p") || lid.contains("claude") || lid.contains("gpt") {
        Some(String::from("Claude and GPT models"))
    } else {
        None
    }
}

pub fn strip_ansi(raw: &str) -> String {
    static ANSI_RE: OnceLock<Option<Regex>> = OnceLock::new();
    let re_opt = ANSI_RE.get_or_init(|| {
        Regex::new(r"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07").ok()
    });
    match re_opt {
        Some(re) => re.replace_all(raw, "").into_owned(),
        None => raw.to_owned(),
    }
}

/// 解析跨设备一致的订阅账号主键与展示标签（绝不暴露原始令牌或哈希值）。
pub fn resolve_quota_account(
    agent: &str,
    email: &str,
    username: &str,
    user_id: &str,
    secret: &str,
) -> (String, String) {
    resolve_quota_account_with_label(agent, email, username, user_id, "", secret)
}

pub fn resolve_quota_account_with_label(
    agent: &str,
    email: &str,
    username: &str,
    user_id: &str,
    display_label: &str,
    secret: &str,
) -> (String, String) {
    let em = email.trim();
    if !em.is_empty() {
        let key = format!(
            "email:{}",
            hash_quota_identity("email", &em.to_ascii_lowercase())
        );
        return (key, redact_email(em));
    }

    let u = username.trim();
    if !u.is_empty() {
        if u.contains('@') {
            let key = format!(
                "email:{}",
                hash_quota_identity("email", &u.to_ascii_lowercase())
            );
            return (key, redact_email(u));
        }
        return (format!("user:{}", u.to_ascii_lowercase()), u.to_owned());
    }

    let mut label = display_label.trim().to_owned();
    if label.contains('@') {
        label = redact_email(&label);
    }

    let agent_lower = agent.trim().to_ascii_lowercase();
    let uid = user_id.trim();
    if !uid.is_empty() {
        let scope = format!("id:{agent_lower}");
        let key = format!(
            "id:{}",
            hash_quota_identity(&scope, &uid.to_ascii_lowercase())
        );
        return (key, label);
    }

    let sec = secret.trim();
    if !sec.is_empty() {
        // 令牌区分大小写，不能转小写。
        let scope = format!("key:{agent_lower}");
        let key = format!("key:{}", hash_quota_identity(&scope, sec));
        return (key, label);
    }

    (String::from("default"), String::new())
}

/// 解码 JWT 第二段载荷（仅本地提取邮箱与主题标识，绝不记录原文）。
pub fn extract_jwt_claims(token: &str) -> Option<Map<String, Value>> {
    let mut parts = token.trim().split('.');
    let _header = parts.next()?;
    let payload_b64 = parts.next()?;
    if payload_b64.is_empty() {
        return None;
    }
    let decoded = URL_SAFE_NO_PAD
        .decode(payload_b64.trim_end_matches('='))
        .ok()?;
    match serde_json::from_slice::<Value>(&decoded).ok()? {
        Value::Object(map) => Some(map),
        _ => None,
    }
}

pub fn extract_jwt_email(token: &str) -> Option<String> {
    let claims = extract_jwt_claims(token)?;
    for key in ["email", "preferred_username", "upn"] {
        if let Some(s) = claims.get(key).and_then(Value::as_str) {
            let t = s.trim();
            if !t.is_empty() {
                return Some(t.to_owned());
            }
        }
    }
    None
}

pub fn extract_jwt_subject(token: &str) -> Option<String> {
    let claims = extract_jwt_claims(token)?;
    for key in ["sub", "user_id", "userId", "uid", "org_id"] {
        if let Some(s) = claims.get(key).and_then(Value::as_str) {
            let t = s.trim();
            if !t.is_empty() {
                return Some(t.to_owned());
            }
        }
    }
    None
}

pub fn id_string_field(map: &Map<String, Value>, keys: &[&str]) -> Option<String> {
    for key in keys {
        let Some(val) = map.get(*key) else {
            continue;
        };
        match val {
            Value::String(s) => {
                let t = s.trim();
                if !t.is_empty() && t != "0" {
                    return Some(t.to_owned());
                }
            }
            Value::Number(n) => {
                if let Some(i) = n.as_i64() {
                    if i != 0 {
                        return Some(i.to_string());
                    }
                } else if let Some(u) = n.as_u64() {
                    if u != 0 {
                        return Some(u.to_string());
                    }
                } else if let Some(f) = n.as_f64() {
                    if f.is_finite() && f != 0.0 {
                        return Some((f as i64).to_string());
                    }
                }
            }
            _ => {}
        }
    }
    None
}

pub fn extract_generic_json_identity(raw: &[u8]) -> (String, String) {
    let Ok(Value::Object(doc)) = serde_json::from_slice::<Value>(raw) else {
        return (String::new(), String::new());
    };
    let mut nodes: Vec<&Map<String, Value>> = Vec::with_capacity(6);
    nodes.push(&doc);
    if let Some(Value::Object(data)) = doc.get("data") {
        nodes.push(data);
        if let Some(Value::Object(u)) = data.get("user") {
            nodes.push(u);
        }
        if let Some(Value::Object(a)) = data.get("account") {
            nodes.push(a);
        }
    }
    if let Some(Value::Object(u)) = doc.get("user") {
        nodes.push(u);
    }
    if let Some(Value::Object(a)) = doc.get("account") {
        nodes.push(a);
    }

    let mut email = String::new();
    let mut user_id = String::new();
    for node in nodes {
        if email.is_empty() {
            for k in ["email", "emailAddress", "email_address"] {
                if let Some(s) = node.get(k).and_then(Value::as_str) {
                    let t = s.trim();
                    if !t.is_empty() {
                        email = t.to_owned();
                        break;
                    }
                }
            }
        }
        if user_id.is_empty() {
            if let Some(id) = id_string_field(
                node,
                &[
                    "userId",
                    "user_id",
                    "accountId",
                    "account_id",
                    "organizationId",
                    "orgId",
                    "org_id",
                    "id",
                ],
            ) {
                user_id = id;
            }
        }
    }
    (email, user_id)
}

/// 读取 `~/.agent-status/quota-push/<agent>.json` 被动状态栏额度推送文件。
pub fn read_statusline_push(push_dir: &Path, agent: &str) -> Option<StatuslinePushPayload> {
    let slug = sanitize_agent_slug(agent);
    let path = push_dir.join(format!("{slug}.json"));
    let raw = fs::read(&path).ok()?;
    let payload: StatuslinePushPayload = serde_json::from_slice(&raw).ok()?;
    if payload.captured_at <= 0 {
        return None;
    }
    Some(payload)
}

/// 原子写入 `~/.agent-status/quota-push/<agent>.json`（目录 `0700`，文件 `0600`）。
pub fn write_statusline_push(
    push_dir: &Path,
    payload: &StatuslinePushPayload,
) -> Result<PathBuf, ProviderError> {
    fs::create_dir_all(push_dir).map_err(|source| ProviderError::Io {
        path: push_dir.to_path_buf(),
        source,
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(_err) = fs::set_permissions(push_dir, fs::Permissions::from_mode(0o700)) {
            // 个别挂载文件系统不支持目录 chmod 时放行
        }
    }
    let slug = sanitize_agent_slug(&payload.agent);
    let target = push_dir.join(format!("{slug}.json"));
    let mut encoded = serde_json::to_vec(payload)?;
    encoded.push(b'\n');
    write_atomic_mode(&target, &encoded, 0o600)?;
    Ok(target)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use serde_json::json;

    use super::{
        clamp_pct, ensure_https_only, parse_flex_time_ms, parse_retry_after, resolve_quota_account,
        resolve_quota_account_with_label, strip_ansi,
    };

    #[test]
    fn quota_identity_hashing_and_sentinel_time_filtering() {
        let (k1, l1) = resolve_quota_account("claude", "ha1@gmail.com", "", "", "");
        let (k2, l2) = resolve_quota_account("claude", "ha2@gmail.com", "", "", "");
        let (k1_upper, l1_upper) = resolve_quota_account("claude", "HA1@Gmail.COM", "", "", "");
        assert_eq!(l1, "ha***@gmail.com");
        assert_eq!(l2, "ha***@gmail.com");
        assert_eq!(l1_upper, "HA***@Gmail.COM");
        assert_ne!(k1, k2);
        assert_eq!(k1, k1_upper);

        // 非唯一昵称作为展示标签，主键仍基于 userID / secret 哈希；纯 secret 回退不泄露任何片段。
        let (k_nick, l_nick) =
            resolve_quota_account_with_label("kimi", "", "", "uid-42", "Alice", "tok-secret");
        assert!(k_nick.starts_with("id:"));
        assert_eq!(l_nick, "Alice");

        let (k_sec, l_sec) = resolve_quota_account("zcode", "", "", "", "sk-live-secret");
        assert!(k_sec.starts_with("key:"));
        assert!(l_sec.is_empty());

        // 1970/1971 哨兵时间必须返回 None。
        assert!(parse_flex_time_ms(&json!("1970-01-01T00:00:00Z")).is_none());
        assert!(parse_flex_time_ms(&json!(0)).is_none());
        assert!(parse_flex_time_ms(&json!("2027-01-01")).is_some());

        assert_eq!(clamp_pct(66.66), 66.7);
        assert_eq!(clamp_pct(-5.0), 0.0);
        assert_eq!(clamp_pct(150.0), 100.0);

        assert_eq!(
            parse_retry_after("360", 1_765_000_000_000),
            Some(Duration::from_secs(360))
        );
        assert_eq!(
            parse_retry_after("99999", 1_765_000_000_000),
            Some(Duration::from_secs(1800))
        );

        assert!(ensure_https_only("https://api.kimi.com/coding/v1", false).is_ok());
        assert!(ensure_https_only("http://api.kimi.com/coding/v1", false).is_err());
        assert!(ensure_https_only("http://127.0.0.1:8080/test", true).is_ok());
        assert_eq!(strip_ansi("\x1b[32mOK\x1b[0m"), "OK");
    }
}
