use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use chrono::DateTime;
use core_types::command::{
    ReleaseAsset, ReleaseHistoryItem, ReleaseHistoryResponse, ReleaseInfoResponse,
};
use foldhash::HashMap;
use serde::Deserialize;
use sha2::{Digest, Sha256};

const GITHUB_CACHE_TTL: Duration = Duration::from_secs(15 * 60);
const HTTP_MIRROR_CACHE_TTL: Duration = Duration::from_secs(5 * 60);
const RELEASE_HTTP_TIMEOUT: Duration = Duration::from_secs(15);
const RELEASE_PER_SOURCE_TIMEOUT: Duration = Duration::from_secs(45);
const DEFAULT_GH_PROXIES: [&str; 2] = ["https://ghfast.top/", "https://gh-proxy.com/"];
pub const MAX_RELEASE_ASSET_BYTES: u64 = 256 * 1024 * 1024;

/// 为 GitHub 发布资产构建直连与加速源候选列表（支持 `QINGYA_GH_PROXY` 自定义或关闭）。
pub fn build_github_download_candidates(target_url: &str) -> Vec<(String, String)> {
    let is_github = target_url.starts_with("https://github.com/");
    let first_label = if is_github {
        String::from("GitHub 直连")
    } else {
        String::from("上游直连")
    };
    let mut out = vec![(first_label, target_url.to_owned())];
    if !is_github {
        return out;
    }
    let raw_list: Vec<String> = if let Ok(env_val) = std::env::var("QINGYA_GH_PROXY")
        .or_else(|_| std::env::var("AGENT_STATUS_GH_PROXY"))
    {
        let trimmed = env_val.trim();
        if matches!(
            trimmed.to_ascii_lowercase().as_str(),
            "" | "off" | "none" | "direct" | "0" | "false"
        ) {
            return out;
        }
        trimmed.split(',').map(|s| s.trim().to_owned()).collect()
    } else {
        DEFAULT_GH_PROXIES
            .iter()
            .map(|s| (*s).to_owned())
            .collect()
    };
    let mut seen = std::collections::HashSet::new();
    for item in raw_list {
        let mut px = item.trim().to_owned();
        if px.is_empty() {
            continue;
        }
        let Ok(u) = url::Url::parse(&px) else {
            continue;
        };
        if !u.scheme().eq_ignore_ascii_case("https")
            || !u.username().is_empty()
            || u.password().is_some()
        {
            continue;
        }
        if !px.ends_with('/') {
            px.push('/');
        }
        if !seen.insert(px.clone()) {
            continue;
        }
        let label = u
            .host_str()
            .map(str::to_owned)
            .unwrap_or_else(|| String::from("加速源"));
        out.push((label, format!("{px}{target_url}")));
    }
    out
}

#[derive(Debug, Clone)]
struct CachedRelease {
    info: ReleaseInfoResponse,
    fetched_at: Instant,
}

#[derive(Debug, Clone)]
struct CachedReleaseList {
    items: Vec<ReleaseHistoryItem>,
    fetched_at: Instant,
}

#[derive(Debug, Clone)]
pub enum ReleaseDownloadResolution {
    LocalFile {
        path: PathBuf,
        filename: String,
        version: String,
        sha256: Option<String>,
    },
    Redirect {
        url: String,
        version: String,
        sha256: Option<String>,
    },
}

/// 三后端发布源镜像代理：本地目录源（零 TTL）、自定义 HTTP 镜像与 GitHub Releases 缓存。
pub struct ReleaseProxy {
    repo: String,
    cache_dir: PathBuf,
    base_url: Option<String>,
    client: reqwest::Client,
    latest_cache: Mutex<Option<CachedRelease>>,
    history_cache: Mutex<Option<CachedReleaseList>>,
}

impl ReleaseProxy {
    pub fn new(
        repo: String,
        cache_dir: PathBuf,
        base_url: Option<String>,
        client: reqwest::Client,
    ) -> Self {
        let cleaned_base = base_url
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        Self {
            repo: repo.trim().to_owned(),
            cache_dir,
            base_url: cleaned_base,
            client,
            latest_cache: Mutex::new(None),
            history_cache: Mutex::new(None),
        }
    }

    pub async fn latest(&self, force_refresh: bool) -> Result<ReleaseInfoResponse, String> {
        if let Some(dir) = self.local_mirror_dir() {
            return scan_local_release_dir(&dir);
        }

        let ttl = if self.http_mirror_base().is_some() {
            HTTP_MIRROR_CACHE_TTL
        } else {
            GITHUB_CACHE_TTL
        };

        if !force_refresh {
            if let Ok(guard) = self.latest_cache.lock() {
                if let Some(cached) = guard.as_ref() {
                    if cached.fetched_at.elapsed() < ttl {
                        return Ok(cached.info.clone());
                    }
                }
            }
        }

        let fresh = if let Some(base) = self.http_mirror_base() {
            self.fetch_http_mirror_latest(&base).await?
        } else {
            self.fetch_github_latest().await?
        };

        if let Ok(mut guard) = self.latest_cache.lock() {
            *guard = Some(CachedRelease {
                info: fresh.clone(),
                fetched_at: Instant::now(),
            });
        }
        Ok(fresh)
    }

    /// 获取最近发布版本及其更新日志（GitHub 源拉取历史列表，本地/镜像源回退为最新版本单条）。
    pub async fn history(
        &self,
        force_refresh: bool,
        limit: usize,
    ) -> Result<ReleaseHistoryResponse, String> {
        let capped = limit.clamp(1, 30);
        if self.local_mirror_dir().is_some() || self.http_mirror_base().is_some() {
            let latest = self.latest(force_refresh).await?;
            return Ok(ReleaseHistoryResponse {
                items: vec![ReleaseHistoryItem {
                    version: latest.version,
                    tag: latest.tag,
                    published_at_ms: latest.published_at_ms,
                    notes: latest.notes,
                }],
            });
        }

        if !force_refresh {
            if let Ok(guard) = self.history_cache.lock() {
                if let Some(cached) = guard.as_ref() {
                    if cached.fetched_at.elapsed() < GITHUB_CACHE_TTL {
                        return Ok(ReleaseHistoryResponse {
                            items: cached.items.iter().take(capped).cloned().collect(),
                        });
                    }
                }
            }
        }

        let items = self.fetch_github_history(capped.max(20)).await?;
        if let Ok(mut guard) = self.history_cache.lock() {
            *guard = Some(CachedReleaseList {
                items: items.clone(),
                fetched_at: Instant::now(),
            });
        }
        Ok(ReleaseHistoryResponse {
            items: items.into_iter().take(capped).collect(),
        })
    }

    async fn fetch_github_history(&self, per_page: usize) -> Result<Vec<ReleaseHistoryItem>, String> {
        if self.repo.is_empty() {
            return Err(String::from("release repository not configured"));
        }
        let url = format!(
            "https://api.github.com/repos/{}/releases?per_page={}",
            self.repo,
            per_page.clamp(1, 30)
        );
        let mut req = self
            .client
            .get(&url)
            .timeout(RELEASE_HTTP_TIMEOUT)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "qingya-server/2.0");
        if let Ok(token) = std::env::var("GITHUB_TOKEN") {
            let trimmed = token.trim();
            if !trimmed.is_empty() {
                req = req.header("Authorization", format!("Bearer {trimmed}"));
            }
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("github releases list fetch: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!("github releases list HTTP {}", resp.status()));
        }
        let list: Vec<GithubRelease> = resp
            .json()
            .await
            .map_err(|e| format!("decode github releases list: {e}"))?;

        let mut out = Vec::with_capacity(list.len());
        for gh in list {
            if gh.draft {
                continue;
            }
            let version = gh.tag_name.trim().trim_start_matches('v').to_owned();
            if version.is_empty() {
                continue;
            }
            let published_at_ms = gh
                .published_at
                .as_deref()
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.timestamp_millis());
            out.push(ReleaseHistoryItem {
                version,
                tag: gh.tag_name,
                published_at_ms,
                notes: gh.body.filter(|s| !s.trim().is_empty()),
            });
        }
        Ok(out)
    }

    /// 解析指定目标平台或文件名的下载目标（本地零拷贝路径、代理校验缓存或上游 302 重定向）。
    pub async fn resolve_download(
        &self,
        version: Option<&str>,
        os: Option<&str>,
        arch: Option<&str>,
        name: Option<&str>,
        proxy: bool,
    ) -> Result<ReleaseDownloadResolution, String> {
        let mut info = self.latest(false).await?;
        if let Some(req_ver) = version.map(str::trim).filter(|s| !s.is_empty() && *s != "latest") {
            let norm_req = req_ver.trim_start_matches('v');
            let norm_cur = info.version.trim_start_matches('v');
            if norm_req != norm_cur {
                if self.local_mirror_dir().is_none() && self.http_mirror_base().is_none() {
                    info = self.fetch_github_by_tag(req_ver).await?;
                } else {
                    return Err(format!("requested release version {req_ver} not found"));
                }
            }
        }

        let asset = find_matching_asset(&info, os, arch, name)
            .ok_or_else(|| String::from("matching release asset not found"))?;
        if !is_safe_asset_name(&asset.name) {
            return Err(String::from("unsafe release asset filename"));
        }

        if let Some(dir) = self.local_mirror_dir() {
            let path = dir.join(&asset.name);
            if !path.is_file() {
                return Err(format!("local release file missing: {}", asset.name));
            }
            return Ok(ReleaseDownloadResolution::LocalFile {
                path,
                filename: asset.name.clone(),
                version: info.version.clone(),
                sha256: asset.sha256.clone(),
            });
        }

        let cached_path = self.cached_asset_path(&info.version, &asset.name)?;
        if cached_path.is_file() && verify_cached_sha256(&cached_path, asset.sha256.as_deref()) {
            return Ok(ReleaseDownloadResolution::LocalFile {
                path: cached_path,
                filename: asset.name.clone(),
                version: info.version.clone(),
                sha256: asset.sha256.clone(),
            });
        }

        let upstream_url = asset
            .download_url
            .as_deref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| String::from("release asset has no upstream download url"))?;

        if !proxy && self.http_mirror_base().is_none() {
            return Ok(ReleaseDownloadResolution::Redirect {
                url: upstream_url.to_owned(),
                version: info.version.clone(),
                sha256: asset.sha256.clone(),
            });
        }

        let downloaded_sha = self
            .download_and_cache_asset(upstream_url, &cached_path, asset.sha256.as_deref())
            .await?;
        Ok(ReleaseDownloadResolution::LocalFile {
            path: cached_path,
            filename: asset.name.clone(),
            version: info.version,
            sha256: Some(downloaded_sha),
        })
    }

    fn local_mirror_dir(&self) -> Option<PathBuf> {
        let raw = self.base_url.as_deref()?;
        if raw.starts_with("http://") || raw.starts_with("https://") {
            return None;
        }
        let path_str = raw.strip_prefix("file://").unwrap_or(raw);
        Some(PathBuf::from(path_str))
    }

    fn http_mirror_base(&self) -> Option<String> {
        let raw = self.base_url.as_deref()?;
        if raw.starts_with("http://") || raw.starts_with("https://") {
            Some(raw.trim_end_matches('/').to_owned())
        } else {
            None
        }
    }

    fn cached_asset_path(&self, version: &str, asset_name: &str) -> Result<PathBuf, String> {
        let safe_ver = sanitize_path_segment(version)?;
        if !is_safe_asset_name(asset_name) {
            return Err(String::from("invalid asset name"));
        }
        Ok(self.cache_dir.join(safe_ver).join(asset_name))
    }

    async fn fetch_http_mirror_latest(&self, base: &str) -> Result<ReleaseInfoResponse, String> {
        let manifest_url = format!("{base}/latest.json");
        let resp = self
            .client
            .get(&manifest_url)
            .timeout(RELEASE_HTTP_TIMEOUT)
            .send()
            .await
            .map_err(|e| format!("fetch mirror manifest: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!("mirror manifest HTTP {}", resp.status()));
        }
        let mut info: ReleaseInfoResponse = resp
            .json()
            .await
            .map_err(|e| format!("decode mirror manifest: {e}"))?;
        for asset in info.assets.iter_mut().chain(info.app_assets.iter_mut()) {
            if asset.download_url.as_deref().unwrap_or("").is_empty() {
                asset.download_url = Some(format!("{base}/{}", asset.name));
            }
            if asset.proxy_path.is_empty() {
                asset.proxy_path = build_proxy_path(&info.version, asset);
            }
        }
        Ok(info)
    }

    async fn fetch_github_latest(&self) -> Result<ReleaseInfoResponse, String> {
        if self.repo.is_empty() {
            return Err(String::from("release repository not configured"));
        }
        let url = format!("https://api.github.com/repos/{}/releases/latest", self.repo);
        self.fetch_github_release_url(&url).await
    }

    async fn fetch_github_by_tag(&self, raw_tag: &str) -> Result<ReleaseInfoResponse, String> {
        if self.repo.is_empty() {
            return Err(String::from("release repository not configured"));
        }
        let clean = sanitize_path_segment(raw_tag)?;
        let candidates = if clean.starts_with('v') {
            vec![clean.clone(), clean.trim_start_matches('v').to_owned()]
        } else {
            vec![format!("v{clean}"), clean.clone()]
        };
        let mut last_err = format!("requested release version {raw_tag} not found");
        for tag in candidates {
            let url = format!(
                "https://api.github.com/repos/{}/releases/tags/{tag}",
                self.repo
            );
            match self.fetch_github_release_url(&url).await {
                Ok(info) => return Ok(info),
                Err(err) => {
                    if !err.contains("404") {
                        last_err = err;
                    }
                }
            }
        }
        Err(last_err)
    }

    async fn fetch_github_release_url(&self, url: &str) -> Result<ReleaseInfoResponse, String> {
        let mut req = self
            .client
            .get(url)
            .timeout(RELEASE_HTTP_TIMEOUT)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "qingya-server/2.0");
        if let Ok(token) = std::env::var("GITHUB_TOKEN") {
            let trimmed = token.trim();
            if !trimmed.is_empty() {
                req = req.header("Authorization", format!("Bearer {trimmed}"));
            }
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("github releases fetch: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!("github releases HTTP {}", resp.status()));
        }
        let gh: GithubRelease = resp
            .json()
            .await
            .map_err(|e| format!("decode github release: {e}"))?;

        let mut sums_map: HashMap<String, String> = HashMap::default();
        if let Some(sum_asset) = gh.assets.iter().find(|a| is_checksum_file(&a.name)) {
            if let Ok(sum_resp) = self
                .client
                .get(&sum_asset.browser_download_url)
                .timeout(RELEASE_HTTP_TIMEOUT)
                .header("User-Agent", "qingya-server/2.0")
                .send()
                .await
            {
                if sum_resp.status().is_success() {
                    if let Ok(text) = sum_resp.text().await {
                        sums_map = parse_sha256sums(&text);
                    }
                }
            }
        }

        let version = gh.tag_name.trim().trim_start_matches('v').to_owned();
        let published_at_ms = gh
            .published_at
            .as_deref()
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.timestamp_millis());

        let mut assets = Vec::new();
        let mut app_assets = Vec::new();

        for item in gh.assets {
            if !is_safe_asset_name(&item.name) || is_checksum_file(&item.name) {
                continue;
            }
            let sha256 = item
                .digest
                .as_deref()
                .and_then(|d| d.strip_prefix("sha256:"))
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| s.len() == 64)
                .or_else(|| sums_map.get(&item.name).cloned());

            if let Some((os, arch, is_app)) = classify_asset(&item.name) {
                let mut ra = ReleaseAsset {
                    name: item.name,
                    os,
                    arch,
                    size: item.size,
                    sha256,
                    proxy_path: String::new(),
                    download_url: Some(item.browser_download_url),
                };
                ra.proxy_path = build_proxy_path(&version, &ra);
                if is_app {
                    app_assets.push(ra);
                } else {
                    assets.push(ra);
                }
            }
        }

        Ok(ReleaseInfoResponse {
            version,
            tag: gh.tag_name,
            published_at_ms,
            notes: gh.body.filter(|s| !s.trim().is_empty()),
            assets,
            app_assets,
        })
    }

    async fn download_and_cache_asset(
        &self,
        url: &str,
        target_path: &Path,
        expected_sha256: Option<&str>,
    ) -> Result<String, String> {
        let (bytes, actual_sha) = self.fetch_asset_with_mirrors(url, expected_sha256).await?;
        sys::fs_atomic::write_atomic_mode(target_path, &bytes, 0o644)
            .map_err(|e| format!("cache release asset atomically: {e}"))?;
        Ok(actual_sha)
    }

    /// 依次尝试直连与 GitHub 加速源下载资产并校验 SHA-256（供服务端缓存代理与服务端自更新复用）。
    pub async fn fetch_asset_with_mirrors(
        &self,
        url: &str,
        expected_sha256: Option<&str>,
    ) -> Result<(Vec<u8>, String), String> {
        let expected = expected_sha256
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        let candidates = build_github_download_candidates(url);
        let mut last_err = String::from("no download candidate available");

        for (label, cand_url) in candidates {
            let resp = match self
                .client
                .get(&cand_url)
                .timeout(RELEASE_PER_SOURCE_TIMEOUT)
                .header("User-Agent", "qingya-server/2.0")
                .send()
                .await
            {
                Ok(r) => r,
                Err(e) => {
                    tracing::warn!(source = %label, error = %e, "发布资产下载源请求失败，尝试切换下一源");
                    last_err = format!("{label}: {e}");
                    continue;
                }
            };
            if !resp.status().is_success() {
                tracing::warn!(source = %label, status = %resp.status(), "发布资产下载源返回异常状态");
                last_err = format!("{label}: HTTP {}", resp.status());
                continue;
            }
            if let Some(len) = resp.content_length() {
                if len > MAX_RELEASE_ASSET_BYTES {
                    return Err(format!("release asset too large: {len} bytes"));
                }
            }
            let bytes = match resp.bytes().await {
                Ok(b) => b,
                Err(e) => {
                    tracing::warn!(source = %label, error = %e, "发布资产读取响应体失败，尝试切换下一源");
                    last_err = format!("{label}: {e}");
                    continue;
                }
            };
            if bytes.len() as u64 > MAX_RELEASE_ASSET_BYTES {
                return Err(String::from("release asset exceeds 256 MiB limit"));
            }
            let actual_sha = hex::encode(Sha256::digest(&bytes));
            if let Some(ref exp) = expected {
                if actual_sha != *exp {
                    tracing::warn!(source = %label, expected = %exp, got = %actual_sha, "发布资产 sha256 不匹配");
                    last_err = format!("{label}: sha256 mismatch");
                    continue;
                }
            }
            tracing::info!(source = %label, bytes = bytes.len(), "发布资产下载校验成功");
            return Ok((bytes.to_vec(), actual_sha));
        }

        Err(format!("download release asset failed: {last_err}"))
    }
}

#[derive(Debug, Deserialize)]
struct GithubRelease {
    tag_name: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    published_at: Option<String>,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    assets: Vec<GithubAsset>,
}

#[derive(Debug, Deserialize)]
struct GithubAsset {
    name: String,
    #[serde(default)]
    size: i64,
    browser_download_url: String,
    #[serde(default)]
    digest: Option<String>,
}

/// 校验远程自更新下发的 `download_url`，严格防止 SSRF 与路径穿越。
pub fn validate_release_download_url(raw: &str) -> Result<(), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    if !(trimmed.starts_with("/api/v2/releases/download")
        || trimmed.starts_with("/api/v1/releases/download"))
    {
        return Err(String::from(
            "download_url must be empty or start with /api/v2/releases/download",
        ));
    }
    if trimmed.contains("://")
        || trimmed.contains("//")
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || trimmed.bytes().any(|b| b < 0x20 || b == 0x7f)
    {
        return Err(String::from(
            "download_url contains disallowed scheme, traversal, or control characters",
        ));
    }
    Ok(())
}

fn scan_local_release_dir(dir: &Path) -> Result<ReleaseInfoResponse, String> {
    if !dir.is_dir() {
        return Err(format!("local release mirror dir missing: {}", dir.display()));
    }

    let version = read_local_version(dir).unwrap_or_else(|| String::from("0.0.0-local"));
    let tag = if version.starts_with('v') {
        version.clone()
    } else {
        format!("v{version}")
    };

    let mut sums_map = HashMap::default();
    for sum_name in ["sha256sums.txt", "SHA256SUMS", "checksums.txt"] {
        let sum_path = dir.join(sum_name);
        if let Ok(content) = fs::read_to_string(&sum_path) {
            sums_map.extend(parse_sha256sums(&content));
        }
    }

    let mut assets = Vec::new();
    let mut app_assets = Vec::new();
    let entries = fs::read_dir(dir).map_err(|e| format!("read release dir: {e}"))?;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !is_safe_asset_name(name)
            || is_checksum_file(name)
            || matches!(name, "VERSION" | "version.txt" | "latest.json")
        {
            continue;
        }
        let Some((os, arch, is_app)) = classify_asset(name) else {
            continue;
        };
        let size = fs::metadata(&path).map(|m| m.len() as i64).unwrap_or(0);
        let sha256 = sums_map
            .get(name)
            .cloned()
            .or_else(|| compute_file_sha256(&path).ok());

        let mut ra = ReleaseAsset {
            name: name.to_owned(),
            os,
            arch,
            size,
            sha256,
            proxy_path: String::new(),
            download_url: None,
        };
        ra.proxy_path = build_proxy_path(&version, &ra);
        if is_app {
            app_assets.push(ra);
        } else {
            assets.push(ra);
        }
    }

    assets.sort_by(|a, b| a.name.cmp(&b.name));
    app_assets.sort_by(|a, b| a.name.cmp(&b.name));

    Ok(ReleaseInfoResponse {
        version: version.trim_start_matches('v').to_owned(),
        tag,
        published_at_ms: None,
        notes: None,
        assets,
        app_assets,
    })
}

fn read_local_version(dir: &Path) -> Option<String> {
    for candidate in ["VERSION", "version.txt"] {
        if let Ok(content) = fs::read_to_string(dir.join(candidate)) {
            let trimmed = content.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

fn find_matching_asset<'a>(
    info: &'a ReleaseInfoResponse,
    os: Option<&str>,
    arch: Option<&str>,
    name: Option<&str>,
) -> Option<&'a ReleaseAsset> {
    if let Some(req_name) = name.map(str::trim).filter(|s| !s.is_empty()) {
        return info
            .assets
            .iter()
            .chain(info.app_assets.iter())
            .find(|a| a.name == req_name);
    }

    let req_os = normalize_os(os.unwrap_or(""));
    let req_arch = normalize_arch(arch.unwrap_or(""));
    if req_os.is_empty() || req_arch.is_empty() {
        return None;
    }

    // 优先匹配 v2 统一单二进制 `qingya-*`，再回落兼容旧命名 `agent-status-monitor-*`。
    info.assets
        .iter()
        .find(|a| a.os == req_os && a.arch == req_arch && a.name.starts_with("qingya-"))
        .or_else(|| {
            info.assets
                .iter()
                .find(|a| a.os == req_os && a.arch == req_arch)
        })
}

fn classify_asset(name: &str) -> Option<(String, String, bool)> {
    let lower = name.to_ascii_lowercase();

    // 移动端与桌面端安装包归入 app_assets。
    if lower.ends_with(".apk") {
        let arch = if lower.contains("arm64") {
            "arm64"
        } else if lower.contains("armeabi") {
            "armv7"
        } else {
            "universal"
        };
        return Some((String::from("android"), String::from(arch), true));
    }
    if lower.ends_with(".dmg") {
        let arch = if lower.contains("arm64") {
            "arm64"
        } else if lower.contains("amd64") || lower.contains("x86_64") {
            "amd64"
        } else {
            "universal"
        };
        return Some((String::from("darwin"), String::from(arch), true));
    }
    if lower.ends_with(".appimage") || lower.ends_with(".deb") {
        let arch = detect_arch_in_name(&lower).unwrap_or("amd64");
        return Some((String::from("linux"), String::from(arch), true));
    }
    if lower.ends_with(".msix") || lower.ends_with("-setup.exe") || lower.ends_with(".msi") {
        let arch = detect_arch_in_name(&lower).unwrap_or("amd64");
        return Some((String::from("windows"), String::from(arch), true));
    }

    // CLI / 采集端单二进制：`qingya-<os>-<arch>[.exe]` 或旧版 `agent-status-monitor-<os>-<arch>[.exe]`。
    let stem = lower
        .strip_prefix("qingya-")
        .or_else(|| lower.strip_prefix("agent-status-monitor-"))?;
    let clean = stem
        .strip_suffix(".exe")
        .or_else(|| stem.strip_suffix(".tar.gz"))
        .or_else(|| stem.strip_suffix(".zip"))
        .unwrap_or(stem);
    let (raw_os, raw_arch) = clean.split_once('-')?;
    let os = normalize_os(raw_os);
    let arch = normalize_arch(raw_arch);
    if os.is_empty() || arch.is_empty() {
        return None;
    }
    Some((os, arch, false))
}

fn detect_arch_in_name(lower: &str) -> Option<&'static str> {
    if lower.contains("arm64") || lower.contains("aarch64") {
        Some("arm64")
    } else if lower.contains("amd64") || lower.contains("x86_64") || lower.contains("x64") {
        Some("amd64")
    } else {
        None
    }
}

fn normalize_os(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "linux" => String::from("linux"),
        "windows" | "win" | "win32" => String::from("windows"),
        "darwin" | "macos" | "osx" => String::from("darwin"),
        "android" => String::from("android"),
        _ => String::new(),
    }
}

fn normalize_arch(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "amd64" | "x86_64" | "x64" => String::from("amd64"),
        "arm64" | "aarch64" => String::from("arm64"),
        _ => String::new(),
    }
}

fn build_proxy_path(version: &str, asset: &ReleaseAsset) -> String {
    format!(
        "/api/v2/releases/download?version={}&name={}&proxy=1",
        version.trim(),
        asset.name
    )
}

fn is_checksum_file(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("sha256") || lower.contains("checksum")
}

fn is_safe_asset_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 160
        && !name.contains('/')
        && !name.contains('\\')
        && !name.contains("..")
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
}

fn sanitize_path_segment(raw: &str) -> Result<String, String> {
    let clean = raw.trim();
    if !is_safe_asset_name(clean) {
        return Err(format!("unsafe version segment: {raw}"));
    }
    Ok(clean.to_owned())
}

fn parse_sha256sums(text: &str) -> HashMap<String, String> {
    let mut map = HashMap::default();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(hash) = parts.next() else {
            continue;
        };
        let Some(file) = parts.next() else {
            continue;
        };
        let clean_hash = hash.trim().to_ascii_lowercase();
        if clean_hash.len() == 64 && clean_hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            let clean_file = file.trim_start_matches('*').trim_start_matches("./");
            if let Some(base) = Path::new(clean_file).file_name().and_then(|n| n.to_str()) {
                map.insert(base.to_owned(), clean_hash);
            }
        }
    }
    map
}

fn compute_file_sha256(path: &Path) -> Result<String, std::io::Error> {
    let bytes = fs::read(path)?;
    Ok(hex::encode(Sha256::digest(&bytes)))
}

fn verify_cached_sha256(path: &Path, expected: Option<&str>) -> bool {
    let Some(exp) = expected.map(|s| s.trim().to_ascii_lowercase()) else {
        return true;
    };
    if exp.is_empty() {
        return true;
    }
    compute_file_sha256(path).is_ok_and(|actual| actual == exp)
}

#[cfg(test)]
mod tests {
    use super::{classify_asset, scan_local_release_dir, validate_release_download_url};

    #[test]
    fn ssrf_guard_allows_relative_release_download_only() {
        assert!(validate_release_download_url("").is_ok());
        assert!(validate_release_download_url(
            "/api/v2/releases/download?version=2.0.0&os=linux&arch=amd64"
        )
        .is_ok());
        assert!(validate_release_download_url("https://evil.example/bin").is_err());
        assert!(validate_release_download_url("/api/v2/releases/download/../../etc/passwd").is_err());
        assert!(validate_release_download_url("/api/v2/releases/download//evil").is_err());
        assert!(validate_release_download_url("/api/v2/releases/download\r\nX: 1").is_err());
    }

    #[test]
    fn classifies_v2_and_legacy_assets_properly() {
        assert_eq!(
            classify_asset("qingya-linux-amd64"),
            Some((String::from("linux"), String::from("amd64"), false))
        );
        assert_eq!(
            classify_asset("qingya-windows-amd64.exe"),
            Some((String::from("windows"), String::from("amd64"), false))
        );
        assert_eq!(
            classify_asset("agent-status-monitor-linux-arm64"),
            Some((String::from("linux"), String::from("arm64"), false))
        );
        assert_eq!(
            classify_asset("qingya-android-arm64.apk"),
            Some((String::from("android"), String::from("arm64"), true))
        );
    }

    #[test]
    fn scans_local_mirror_directory_with_sha256() -> Result<(), Box<dyn std::error::Error>> {
        let dir = std::env::temp_dir().join(format!(
            "qingya-release-mirror-test-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir)?;
        std::fs::write(dir.join("VERSION"), "2.1.0\n")?;
        std::fs::write(dir.join("qingya-linux-amd64"), b"fake-binary-bytes")?;

        let info = scan_local_release_dir(&dir).map_err(std::io::Error::other)?;
        assert_eq!(info.version, "2.1.0");
        assert_eq!(info.assets.len(), 1);
        assert!(info
            .assets
            .first()
            .and_then(|a| a.sha256.as_ref())
            .is_some_and(|s| s.len() == 64));

        std::fs::remove_dir_all(&dir)?;
        Ok(())
    }
}
