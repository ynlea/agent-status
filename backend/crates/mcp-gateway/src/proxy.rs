use std::collections::HashSet;
use std::time::{Duration, Instant};

use core_types::mcp::{McpDetectedProxyInfo, McpProxyConfig, McpProxyMode, McpProxyTestResult};
use url::Url;

/// 代理连通性测试的默认外部探针目标地址。
pub const DEFAULT_MCP_PROXY_TEST_URL: &str = "https://mcp.context7.com";
const DEFAULT_LOOPBACK_NO_PROXY: &str = "localhost,127.0.0.1,::1";
const PROXY_TEST_TIMEOUT: Duration = Duration::from_secs(10);

/// 遮蔽代理地址中的用户名与密码凭据，防止回显至日志或远程命令结果。
pub fn redact_proxy_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Ok(mut parsed) = Url::parse(trimmed) else {
        return trimmed.to_owned();
    };
    if parsed.username().is_empty() && parsed.password().is_none() {
        return trimmed.to_owned();
    }
    if parsed.password().is_some() {
        if let Err(_unsupported) = parsed.set_password(Some("***")) {
            return trimmed.to_owned();
        }
    }
    if !parsed.username().is_empty() {
        if let Err(_unsupported) = parsed.set_username("***") {
            return trimmed.to_owned();
        }
    }
    let out = parsed.to_string();
    if parsed.path() == "/" && parsed.query().is_none() && parsed.fragment().is_none() {
        out.trim_end_matches('/').to_owned()
    } else {
        out
    }
}

/// 为缺省协议头的 `host:port` 补齐协议前缀并过滤非法协议。
pub fn normalize_proxy_address(raw: &str, default_scheme: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let candidate = if trimmed.contains("://") {
        trimmed.to_owned()
    } else {
        let scheme = if default_scheme.is_empty() {
            "http"
        } else {
            default_scheme
        };
        format!("{scheme}://{trimmed}")
    };
    let mut parsed = Url::parse(&candidate).ok()?;
    parsed.host_str()?;
    let scheme_lower = parsed.scheme().to_ascii_lowercase();
    let trim_root = |u: &Url| {
        let s = u.to_string();
        if u.path() == "/" && u.query().is_none() && u.fragment().is_none() {
            s.trim_end_matches('/').to_owned()
        } else {
            s
        }
    };
    match scheme_lower.as_str() {
        "http" | "https" | "socks5" | "socks5h" => Some(trim_root(&parsed)),
        "socks" | "socks4" | "socks4a" => {
            if parsed.set_scheme("socks5").is_ok() {
                Some(trim_root(&parsed))
            } else {
                None
            }
        }
        _ => None,
    }
}

/// 合并多份逗号/分号分隔的直连白名单，自动补齐本机回环地址。
pub fn merge_no_proxy_lists(lists: &[&str]) -> String {
    let mut seen: HashSet<String> = HashSet::new();
    let mut out: Vec<String> = Vec::new();
    let mut push_item = |raw: &str| {
        let v = raw.trim();
        if v.is_empty() || v.eq_ignore_ascii_case("<local>") {
            return;
        }
        let key = v.to_ascii_lowercase();
        if seen.insert(key) {
            out.push(v.to_owned());
        }
    };
    for part in DEFAULT_LOOPBACK_NO_PROXY.split(',') {
        push_item(part);
    }
    for list in lists {
        for part in list.split([',', ';']) {
            push_item(part);
        }
    }
    out.join(",")
}

/// 检测当前设备的系统/环境变量代理配置（优先环境变量，再按平台探测 GNOME/KDE、macOS `scutil` 或 Windows 注册表）。
pub fn detect_system_proxy() -> McpDetectedProxyInfo {
    let env_https = env_first(&["HTTPS_PROXY", "https_proxy"])
        .and_then(|v| normalize_proxy_address(&v, "http"));
    let env_http = env_first(&["HTTP_PROXY", "http_proxy"])
        .and_then(|v| normalize_proxy_address(&v, "http"));
    let env_all = env_first(&["ALL_PROXY", "all_proxy"])
        .and_then(|v| normalize_proxy_address(&v, "socks5"));
    let env_no_proxy = env_first(&["NO_PROXY", "no_proxy"]);

    if env_https.is_some() || env_http.is_some() || env_all.is_some() {
        let primary = env_https
            .clone()
            .or_else(|| env_http.clone())
            .or_else(|| env_all.clone());
        let no_proxy = env_no_proxy
            .as_deref()
            .map(|np| merge_no_proxy_lists(&[np]))
            .or_else(|| Some(DEFAULT_LOOPBACK_NO_PROXY.to_owned()));
        return McpDetectedProxyInfo {
            detected: primary.is_some(),
            source: Some(String::from("env")),
            url: primary.as_deref().map(redact_proxy_url),
            http_url: env_http.as_deref().map(redact_proxy_url),
            https_url: env_https.as_deref().map(redact_proxy_url),
            socks_url: env_all.as_deref().map(redact_proxy_url),
            no_proxy,
        };
    }

    let mut raw = detect_os_system_proxy();
    if raw.detected {
        raw.url = raw.url.as_deref().map(redact_proxy_url);
        raw.http_url = raw.http_url.as_deref().map(redact_proxy_url);
        raw.https_url = raw.https_url.as_deref().map(redact_proxy_url);
        raw.socks_url = raw.socks_url.as_deref().map(redact_proxy_url);
        return raw;
    }

    McpDetectedProxyInfo {
        detected: false,
        source: Some(String::from("none")),
        url: None,
        http_url: None,
        https_url: None,
        socks_url: None,
        no_proxy: env_no_proxy.map(|np| merge_no_proxy_lists(&[&np])),
    }
}

/// 解析未脱敏的系统代理首选项（供 `McpProxyMode::System` 构造 `reqwest::Proxy` 与 `no_proxy` 时使用）。
pub(crate) fn detect_raw_system_proxy() -> (Option<String>, Option<String>, Option<String>) {
    let env_https = env_first(&["HTTPS_PROXY", "https_proxy"])
        .and_then(|v| normalize_proxy_address(&v, "http"));
    let env_http = env_first(&["HTTP_PROXY", "http_proxy"])
        .and_then(|v| normalize_proxy_address(&v, "http"));
    let env_all = env_first(&["ALL_PROXY", "all_proxy"])
        .and_then(|v| normalize_proxy_address(&v, "socks5"));
    let env_no_proxy = env_first(&["NO_PROXY", "no_proxy"]);

    if let Some(primary) = env_https.or(env_http).or(env_all) {
        return (Some(primary), env_no_proxy, Some(String::from("env")));
    }

    let os = detect_os_system_proxy();
    if os.detected {
        return (os.url, os.no_proxy, os.source);
    }
    (None, env_no_proxy, None)
}

/// 按给定（或设备默认）代理配置向目标 URL 发起一次 HTTP 连通性探测。
pub async fn test_proxy(
    proxy: Option<&McpProxyConfig>,
    test_url: Option<&str>,
) -> McpProxyTestResult {
    let system_proxy = detect_system_proxy();
    let mode = proxy.map(|p| p.mode).unwrap_or(McpProxyMode::System);
    let target = test_url
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_MCP_PROXY_TEST_URL)
        .to_owned();

    let parsed_target = match Url::parse(&target) {
        Ok(u) if matches!(u.scheme(), "http" | "https") && u.host_str().is_some() => u,
        _ => {
            return McpProxyTestResult {
                ok: false,
                mode,
                target_url: target,
                effective_proxy: None,
                proxy_source: None,
                status_code: 0,
                latency_ms: 0,
                error: Some(String::from("test_url must be a valid http(s) URL")),
                system_proxy,
            };
        }
    };

    let custom_no_proxy = proxy
        .and_then(|p| p.no_proxy.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let mut builder = reqwest::Client::builder()
        .connect_timeout(PROXY_TEST_TIMEOUT)
        .timeout(PROXY_TEST_TIMEOUT)
        .redirect(reqwest::redirect::Policy::limited(5));

    let (effective_proxy, proxy_source) = match mode {
        McpProxyMode::Direct => {
            builder = builder.no_proxy();
            (None, Some(String::from("direct")))
        }
        McpProxyMode::Custom => {
            let raw_url = proxy
                .and_then(|p| p.url.as_deref())
                .and_then(|u| normalize_proxy_address(u, "http"));
            let Some(proxy_url) = raw_url else {
                return McpProxyTestResult {
                    ok: false,
                    mode,
                    target_url: parsed_target.to_string(),
                    effective_proxy: None,
                    proxy_source: Some(String::from("custom")),
                    status_code: 0,
                    latency_ms: 0,
                    error: Some(String::from(
                        "custom proxy mode requires a valid http(s)/socks5 proxy URL",
                    )),
                    system_proxy,
                };
            };
            let Ok(mut req_proxy) = reqwest::Proxy::all(&proxy_url) else {
                return McpProxyTestResult {
                    ok: false,
                    mode,
                    target_url: parsed_target.to_string(),
                    effective_proxy: Some(redact_proxy_url(&proxy_url)),
                    proxy_source: Some(String::from("custom")),
                    status_code: 0,
                    latency_ms: 0,
                    error: Some(String::from("invalid proxy URL")),
                    system_proxy,
                };
            };
            let merged_np = merge_no_proxy_lists(&[custom_no_proxy.unwrap_or("")]);
            req_proxy = req_proxy.no_proxy(reqwest::NoProxy::from_string(&merged_np));
            builder = builder.proxy(req_proxy);
            (
                Some(redact_proxy_url(&proxy_url)),
                Some(String::from("custom")),
            )
        }
        McpProxyMode::System => {
            let (raw_sys_url, sys_np, sys_src) = detect_raw_system_proxy();
            if let Some(proxy_url) = raw_sys_url {
                if let Ok(mut req_proxy) = reqwest::Proxy::all(&proxy_url) {
                    let merged_np = merge_no_proxy_lists(&[
                        sys_np.as_deref().unwrap_or(""),
                        custom_no_proxy.unwrap_or(""),
                    ]);
                    req_proxy = req_proxy.no_proxy(reqwest::NoProxy::from_string(&merged_np));
                    builder = builder.no_proxy().proxy(req_proxy);
                }
                (Some(redact_proxy_url(&proxy_url)), sys_src)
            } else {
                builder = builder.no_proxy();
                (None, Some(String::from("direct")))
            }
        }
    };

    let client = match builder.build() {
        Ok(c) => c,
        Err(err) => {
            return McpProxyTestResult {
                ok: false,
                mode,
                target_url: parsed_target.to_string(),
                effective_proxy,
                proxy_source,
                status_code: 0,
                latency_ms: 0,
                error: Some(format!("build http client: {err}")),
                system_proxy,
            };
        }
    };

    let started = Instant::now();
    let resp = client.head(parsed_target.clone()).send().await;
    let resp = match resp {
        Ok(r) if r.status() == reqwest::StatusCode::METHOD_NOT_ALLOWED => {
            client.get(parsed_target.clone()).send().await
        }
        other => other,
    };
    let latency_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);

    match resp {
        Ok(r) => {
            let status_code = r.status().as_u16();
            let ok = status_code > 0 && status_code < 500;
            McpProxyTestResult {
                ok,
                mode,
                target_url: parsed_target.to_string(),
                effective_proxy,
                proxy_source,
                status_code,
                latency_ms,
                error: (!ok).then(|| format!("upstream returned HTTP {status_code}")),
                system_proxy,
            }
        }
        Err(err) => McpProxyTestResult {
            ok: false,
            mode,
            target_url: parsed_target.to_string(),
            effective_proxy,
            proxy_source,
            status_code: 0,
            latency_ms,
            error: Some(err.to_string()),
            system_proxy,
        },
    }
}

fn env_first(keys: &[&str]) -> Option<String> {
    for key in keys {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn detect_os_system_proxy() -> McpDetectedProxyInfo {
    if let Some(gnome) = detect_gnome_proxy() {
        return gnome;
    }
    if let Ok(home) = std::env::var("HOME") {
        let path = std::path::PathBuf::from(home)
            .join(".config")
            .join("kioslaverc");
        if let Ok(raw) = std::fs::read_to_string(path) {
            if let Some(kde) = parse_kde_kioslaverc(&raw) {
                return kde;
            }
        }
    }
    McpDetectedProxyInfo::default()
}

#[cfg(target_os = "linux")]
fn detect_gnome_proxy() -> Option<McpDetectedProxyInfo> {
    let read_key = |schema: &str, key: &str| -> String {
        std::process::Command::new("gsettings")
            .args(["get", schema, key])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| {
                String::from_utf8_lossy(&o.stdout)
                    .trim()
                    .trim_matches(['\'', '"'])
                    .to_owned()
            })
            .unwrap_or_default()
    };
    if !read_key("org.gnome.system.proxy", "mode").eq_ignore_ascii_case("manual") {
        return None;
    }
    let build_addr = |sub: &str, scheme: &str| -> Option<String> {
        let schema = format!("org.gnome.system.proxy.{sub}");
        let host = read_key(&schema, "host");
        let port = read_key(&schema, "port");
        if host.is_empty() || port.is_empty() || port == "0" {
            return None;
        }
        let hp = if host.contains(':') && !host.starts_with('[') {
            format!("[{host}]:{port}")
        } else {
            format!("{host}:{port}")
        };
        normalize_proxy_address(&hp, scheme)
    };
    let http_url = build_addr("http", "http");
    let https_url = build_addr("https", "http");
    let socks_url = build_addr("socks", "socks5");
    let primary = https_url
        .clone()
        .or_else(|| http_url.clone())
        .or_else(|| socks_url.clone())?;
    let raw_ignore = read_key("org.gnome.system.proxy", "ignore-hosts")
        .trim_matches(['[', ']'])
        .replace('\'', "");
    Some(McpDetectedProxyInfo {
        detected: true,
        source: Some(String::from("gnome_gsettings")),
        url: Some(primary),
        http_url,
        https_url,
        socks_url,
        no_proxy: Some(merge_no_proxy_lists(&[&raw_ignore])),
    })
}

#[cfg(target_os = "linux")]
fn parse_kde_kioslaverc(content: &str) -> Option<McpDetectedProxyInfo> {
    let mut in_section = false;
    let mut proxy_type = String::new();
    let mut http_raw = String::new();
    let mut https_raw = String::new();
    let mut socks_raw = String::new();
    let mut no_proxy_raw = String::new();
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            in_section = trimmed.eq_ignore_ascii_case("[Proxy Settings]");
            continue;
        }
        if !in_section {
            continue;
        }
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match key {
            "ProxyType" => proxy_type = val.to_owned(),
            "httpProxy" => http_raw = val.replace(' ', ":"),
            "httpsProxy" => https_raw = val.replace(' ', ":"),
            "socksProxy" => socks_raw = val.replace(' ', ":"),
            "NoProxyFor" => no_proxy_raw = val.to_owned(),
            _ => {}
        }
    }
    if proxy_type != "1" {
        return None;
    }
    let http_url = normalize_proxy_address(&http_raw, "http");
    let https_url = normalize_proxy_address(&https_raw, "http");
    let socks_url = normalize_proxy_address(&socks_raw, "socks5");
    let primary = https_url
        .clone()
        .or_else(|| http_url.clone())
        .or_else(|| socks_url.clone())?;
    Some(McpDetectedProxyInfo {
        detected: true,
        source: Some(String::from("kde_kioslaverc")),
        url: Some(primary),
        http_url,
        https_url,
        socks_url,
        no_proxy: Some(merge_no_proxy_lists(&[&no_proxy_raw])),
    })
}

#[cfg(target_os = "macos")]
fn detect_os_system_proxy() -> McpDetectedProxyInfo {
    let Ok(out) = std::process::Command::new("scutil")
        .arg("--proxy")
        .output()
    else {
        return McpDetectedProxyInfo::default();
    };
    if !out.status.success() {
        return McpDetectedProxyInfo::default();
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let mut kv: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let mut exceptions: Vec<String> = Vec::new();
    let mut in_exceptions = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("ExceptionsList") && trimmed.contains('<') {
            in_exceptions = true;
            continue;
        }
        if in_exceptions {
            if trimmed == "}" {
                in_exceptions = false;
                continue;
            }
            if let Some((_, val)) = trimmed.split_once(':') {
                let v = val.trim();
                if !v.is_empty() {
                    exceptions.push(v.to_owned());
                }
            }
            continue;
        }
        if let Some((k, v)) = trimmed.split_once(':') {
            kv.insert(k.trim().to_owned(), v.trim().to_owned());
        }
    }
    let build = |en_key: &str, host_key: &str, port_key: &str, scheme: &str| -> Option<String> {
        if kv.get(en_key).map(String::as_str) != Some("1") {
            return None;
        }
        let host = kv.get(host_key)?;
        let port = kv.get(port_key)?;
        if host.is_empty() || port.is_empty() || port == "0" {
            return None;
        }
        normalize_proxy_address(&format!("{host}:{port}"), scheme)
    };
    let http_url = build("HTTPEnable", "HTTPProxy", "HTTPPort", "http");
    let https_url = build("HTTPSEnable", "HTTPSProxy", "HTTPSPort", "http");
    let socks_url = build("SOCKSEnable", "SOCKSProxy", "SOCKSPort", "socks5");
    let primary = https_url
        .clone()
        .or_else(|| http_url.clone())
        .or_else(|| socks_url.clone());
    if primary.is_none() {
        return McpDetectedProxyInfo::default();
    }
    let exc_joined = exceptions.join(",");
    McpDetectedProxyInfo {
        detected: true,
        source: Some(String::from("macos_scutil")),
        url: primary,
        http_url,
        https_url,
        socks_url,
        no_proxy: Some(merge_no_proxy_lists(&[&exc_joined])),
    }
}

#[cfg(target_os = "windows")]
fn detect_os_system_proxy() -> McpDetectedProxyInfo {
    let Ok(out) = std::process::Command::new("reg")
        .args([
            "query",
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        ])
        .output()
    else {
        return McpDetectedProxyInfo::default();
    };
    if !out.status.success() {
        return McpDetectedProxyInfo::default();
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let mut enabled = false;
    let mut server = String::new();
    let mut override_list = String::new();
    for line in text.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 3 {
            continue;
        }
        let key = parts[0];
        let val = parts[2..].join(" ");
        if key.eq_ignore_ascii_case("ProxyEnable") {
            enabled = val == "0x1" || val == "1";
        } else if key.eq_ignore_ascii_case("ProxyServer") {
            server = val;
        } else if key.eq_ignore_ascii_case("ProxyOverride") {
            override_list = val;
        }
    }
    if !enabled || server.trim().is_empty() {
        return McpDetectedProxyInfo::default();
    }
    let mut http_url = None;
    let mut https_url = None;
    let mut socks_url = None;
    if server.contains('=') {
        for part in server.split(';') {
            if let Some((proto, addr)) = part.split_once('=') {
                match proto.trim().to_ascii_lowercase().as_str() {
                    "http" => http_url = normalize_proxy_address(addr, "http"),
                    "https" => https_url = normalize_proxy_address(addr, "http"),
                    "socks" => socks_url = normalize_proxy_address(addr, "socks5"),
                    _ => {}
                }
            }
        }
    } else {
        http_url = normalize_proxy_address(&server, "http");
        https_url = http_url.clone();
    }
    let primary = https_url
        .clone()
        .or_else(|| http_url.clone())
        .or_else(|| socks_url.clone());
    if primary.is_none() {
        return McpDetectedProxyInfo::default();
    }
    McpDetectedProxyInfo {
        detected: true,
        source: Some(String::from("windows_registry")),
        url: primary,
        http_url,
        https_url,
        socks_url,
        no_proxy: Some(merge_no_proxy_lists(&[&override_list])),
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
fn detect_os_system_proxy() -> McpDetectedProxyInfo {
    McpDetectedProxyInfo::default()
}

#[cfg(test)]
mod tests {
    use super::{merge_no_proxy_lists, normalize_proxy_address, redact_proxy_url};

    #[test]
    fn proxy_url_redaction_normalization_and_no_proxy_merging() {
        let redacted = redact_proxy_url("http://alice:supersecret@127.0.0.1:7890");
        assert!(!redacted.contains("supersecret"));
        assert!(!redacted.contains("alice"));
        assert!(redacted.contains("127.0.0.1:7890"));

        assert_eq!(
            normalize_proxy_address("127.0.0.1:7890", "http").as_deref(),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(
            normalize_proxy_address("socks5://127.0.0.1:1080", "http").as_deref(),
            Some("socks5://127.0.0.1:1080")
        );

        let merged = merge_no_proxy_lists(&["LOCALHOST,corp.local", "corp.local, 10.0.0.0/8"]);
        let entries: Vec<&str> = merged.split(',').collect();
        assert!(entries.contains(&"localhost"));
        assert!(entries.contains(&"127.0.0.1"));
        assert!(entries.contains(&"::1"));
        assert!(entries.contains(&"10.0.0.0/8"));
        assert_eq!(
            entries
                .iter()
                .filter(|e| e.eq_ignore_ascii_case("corp.local"))
                .count(),
            1
        );
    }
}
