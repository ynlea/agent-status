//! 在线技能市场检索（`skills.sh` / `ClawHub`）、SSRF 防护下载与远端/本地技能包预检。

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock, RwLock};
use std::time::{Duration, Instant};

use base64::Engine as _;
use core_types::skill::{
    SkillFetchPreviewResponse, SkillFetchRequest, SkillOrigin, SkillRecord, SkillSearchResponse,
    SkillSearchResult, SkillSettings, SkillSourceAuthType, SkillSourceKind, SkillUpdateCheckItem,
    SKILL_READ_FILE_MAX_BYTES,
};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use regex::Regex;
use reqwest::redirect::Policy as RedirectPolicy;
use serde_json::{Map as JsonMap, Value as JsonValue};
use tokio::sync::Semaphore;
use url::Url;

use crate::audit::audit_dir;
use crate::bundle::{pack_tar_gz_bytes, unpack_archive_bytes, BundleOptions};
use crate::frontmatter::{
    derive_skill_slug, find_skill_md_in_dir, parse_skill_file, resolve_unpacked_skill_root,
    validate_frontmatter,
};
use crate::hash::{is_path_within_root, slugify_skill_name, truncate_utf8_bytes};
use crate::source_parser::{
    is_archive_filename, parse_source_input, validate_remote_fetch_url,
    validate_remote_fetch_url_with_dns, validate_remote_source, validate_safe_git_ref,
    validate_safe_subpath, MARKET_CLAWHUB, MARKET_SKILLS_SH,
};
use crate::{BoxFuture, SkillError, SkillSourceResolver};

pub const DEFAULT_SKILLS_SH_SEARCH_URL: &str = "https://skills.sh/api/search";
pub const DEFAULT_CLAWHUB_SEARCH_URL: &str = "https://clawhub.ai/api/v1/search";

const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(8);
const DISCOVERY_MAX_RESPONSE_BYTES: usize = 4 << 20; // 4 MiB
const DISCOVERY_DEFAULT_LIMIT: usize = 20;
const DISCOVERY_MAX_LIMIT: usize = 50;
const SEARCH_CACHE_TTL: Duration = Duration::from_secs(5 * 60);
const SEARCH_CACHE_MAX_ENTRIES: usize = 256;

const META_ENRICH_TIMEOUT: Duration = Duration::from_secs(3);
const META_MAX_READ_BYTES: usize = 256 << 10; // 256 KiB head cap
const META_MAX_CONCURRENCY: usize = 6;
const DESC_CACHE_TTL: Duration = Duration::from_secs(6 * 3600);
const DESC_EMPTY_CACHE_TTL: Duration = Duration::from_secs(20 * 60);
const DESC_CACHE_MAX_ENTRIES: usize = 2048;

const REMOTE_ARCHIVE_TIMEOUT: Duration = Duration::from_secs(30);
const GIT_CLONE_TIMEOUT: Duration = Duration::from_secs(45);

struct HtmlMetaRegexes {
    meta_tag: Option<Regex>,
    meta_attr: Option<Regex>,
}

static HTML_META_REGEXES: OnceLock<HtmlMetaRegexes> = OnceLock::new();

fn html_meta_regexes() -> &'static HtmlMetaRegexes {
    HTML_META_REGEXES.get_or_init(|| HtmlMetaRegexes {
        meta_tag: Regex::new(r"(?is)<meta\b[^>]*>").ok(),
        meta_attr: Regex::new(r#"(?is)([a-zA-Z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#).ok(),
    })
}

/// 市场检索与预检配置。
#[derive(Debug, Clone)]
pub struct MarketResolverConfig {
    pub settings: SkillSettings,
    pub skills_sh_search_url: String,
    pub clawhub_search_url: String,
    pub clawhub_download_url_override: Option<String>,
    pub default_limit: usize,
    /// 是否允许直接读取本地目录或本地压缩包（Monitor 模式开启，公网服务端关闭）。
    pub allow_local_fetch: bool,
    /// 允许测试或内网代理场景覆写市场端点指向非公网地址（云元数据 IP 仍无条件阻断）。
    pub allow_private_net_for_markets: bool,
    pub allow_private_net_for_fetch: bool,
    pub auth_type: SkillSourceAuthType,
    pub auth_token: Option<String>,
}

impl Default for MarketResolverConfig {
    fn default() -> Self {
        let skills_sh = std::env::var("QINGYA_SKILLS_SH_SEARCH_URL")
            .ok()
            .or_else(|| std::env::var("AGENT_STATUS_SKILLS_SH_SEARCH_URL").ok())
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_SKILLS_SH_SEARCH_URL.to_owned());
        let clawhub = std::env::var("QINGYA_CLAWHUB_SEARCH_URL")
            .ok()
            .or_else(|| std::env::var("AGENT_STATUS_CLAWHUB_SEARCH_URL").ok())
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_CLAWHUB_SEARCH_URL.to_owned());
        let clawhub_dl = std::env::var("QINGYA_CLAWHUB_DOWNLOAD_URL")
            .ok()
            .or_else(|| std::env::var("AGENT_STATUS_CLAWHUB_DOWNLOAD_URL").ok())
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());

        Self {
            settings: SkillSettings::default(),
            skills_sh_search_url: skills_sh,
            clawhub_search_url: clawhub,
            clawhub_download_url_override: clawhub_dl,
            default_limit: DISCOVERY_DEFAULT_LIMIT,
            allow_local_fetch: false,
            allow_private_net_for_markets: false,
            allow_private_net_for_fetch: false,
            auth_type: SkillSourceAuthType::None,
            auth_token: None,
        }
    }
}

struct SearchCacheEntry {
    response: SkillSearchResponse,
    expires_at: Instant,
}

struct DescCacheEntry {
    description: String,
    expires_at: Instant,
}

/// 默认多来源解析器与在线市场检索实现（带 SSRF 阻断、有界缓存与并发限流）。
pub struct DefaultSkillSourceResolver {
    config: MarketResolverConfig,
    search_cache: RwLock<HashMap<String, SearchCacheEntry>>,
    desc_cache: Arc<RwLock<HashMap<String, DescCacheEntry>>>,
}

impl Default for DefaultSkillSourceResolver {
    fn default() -> Self {
        Self::new(MarketResolverConfig::default())
    }
}

impl DefaultSkillSourceResolver {
    pub fn new(config: MarketResolverConfig) -> Self {
        Self {
            config,
            search_cache: RwLock::new(HashMap::with_capacity(32)),
            desc_cache: Arc::new(RwLock::new(HashMap::with_capacity(64))),
        }
    }

    pub fn config(&self) -> &MarketResolverConfig {
        &self.config
    }

    /// 按自定义数量上限检索公共技能市场。
    pub async fn search_markets_with_limit(
        &self,
        query: &str,
        market: Option<&str>,
        limit: usize,
    ) -> Result<SkillSearchResponse, SkillError> {
        let q = query.trim().to_owned();
        let source_norm = market.unwrap_or("all").trim().to_ascii_lowercase();
        let eff_limit = if limit == 0 {
            self.config.default_limit.clamp(1, DISCOVERY_MAX_LIMIT)
        } else {
            limit.min(DISCOVERY_MAX_LIMIT)
        };

        if !self.config.settings.enable_public_markets {
            return Ok(SkillSearchResponse {
                query: q,
                enabled: false,
                items: Vec::new(),
                warnings: vec!["online skill discovery is disabled in settings".to_owned()],
            });
        }

        let (mut want_skills_sh, mut want_clawhub) = match source_norm.as_str() {
            "" | "all" => (true, true),
            "skills.sh" | "skills_sh" | "skillssh" => (true, false),
            "clawhub" => (false, true),
            other => {
                return Err(SkillError::InvalidSpec(format!(
                    "不支持的市场筛选值 {other:?}（仅支持 all / skills.sh / clawhub）"
                )));
            }
        };

        let mut warnings: Vec<String> = Vec::new();
        if want_skills_sh && !self.config.settings.enable_skills_sh {
            want_skills_sh = false;
            warnings.push("skills.sh discovery is disabled in settings".to_owned());
        }
        if want_clawhub && !self.config.settings.enable_clawhub {
            want_clawhub = false;
            warnings.push("clawhub discovery is disabled in settings".to_owned());
        }

        if !want_skills_sh && !want_clawhub {
            return Ok(SkillSearchResponse {
                query: q,
                enabled: true,
                items: Vec::new(),
                warnings,
            });
        }

        let cache_key = format!(
            "{}|{want_skills_sh}|{want_clawhub}|{eff_limit}",
            q.to_ascii_lowercase()
        );
        if let Ok(guard) = self.search_cache.read() {
            if let Some(hit) = guard.get(&cache_key) {
                if Instant::now() < hit.expires_at {
                    return Ok(hit.response.clone());
                }
            }
        }

        let allow_priv = self.config.allow_private_net_for_markets;
        let skills_sh_fut = async {
            if !want_skills_sh {
                return Ok(Vec::new());
            }
            query_skills_sh_market(&self.config.skills_sh_search_url, &q, eff_limit, allow_priv)
                .await
        };
        let clawhub_fut = async {
            if !want_clawhub {
                return Ok(Vec::new());
            }
            query_clawhub_market(&self.config.clawhub_search_url, &q, eff_limit, allow_priv).await
        };

        let (skills_sh_res, clawhub_res) = tokio::join!(skills_sh_fut, clawhub_fut);
        let mut all_hits: Vec<SkillSearchResult> = Vec::new();
        match skills_sh_res {
            Ok(items) => all_hits.extend(items),
            Err(err) => warnings.push(format!("skills.sh search failed: {err}")),
        }
        match clawhub_res {
            Ok(items) => all_hits.extend(items),
            Err(err) => warnings.push(format!("clawhub search failed: {err}")),
        }

        let mut deduped = merge_and_rank_search_results(all_hits, eff_limit);
        enrich_skills_sh_descriptions(
            &self.config.skills_sh_search_url,
            allow_priv,
            Arc::clone(&self.desc_cache),
            &mut deduped,
        )
        .await;

        warnings.sort();
        let resp = SkillSearchResponse {
            query: q,
            enabled: true,
            items: deduped,
            warnings,
        };

        if resp.warnings.is_empty() {
            if let Ok(mut guard) = self.search_cache.write() {
                prune_if_full(&mut guard, SEARCH_CACHE_MAX_ENTRIES, |e| e.expires_at);
                guard.insert(
                    cache_key,
                    SearchCacheEntry {
                        response: resp.clone(),
                        expires_at: Instant::now() + SEARCH_CACHE_TTL,
                    },
                );
            }
        }

        Ok(resp)
    }

    async fn fetch_preview_inner(
        &self,
        req: &SkillFetchRequest,
    ) -> Result<(SkillFetchPreviewResponse, Option<Vec<u8>>), SkillError> {
        let source_input = req.source_input.trim();
        if source_input.is_empty() {
            return Err(SkillError::InvalidSpec("source_input 不能为空".to_owned()));
        }

        let mut parsed = parse_source_input(source_input)?;
        if let Some(ref_override) = req.git_ref.as_deref().map(str::trim).filter(|s| !s.is_empty())
        {
            validate_safe_git_ref(ref_override)?;
            parsed.git_ref = Some(ref_override.to_owned());
        }
        if let Some(sub_override) = req.subpath.as_deref().map(str::trim).filter(|s| !s.is_empty())
        {
            let clean_sub = validate_safe_subpath(sub_override)?;
            parsed.subpath = Some(clean_sub);
        }

        let bundle_opts = bundle_options_from_settings(&self.config.settings);
        let mut origin = parsed.to_skill_origin();
        if let Some(sid) = req.source_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            origin.source_id = Some(sid.to_owned());
            if origin.kind == SkillSourceKind::Git {
                origin.kind = SkillSourceKind::PrivateGit;
            }
        }
        if let Some(mid) = req
            .fetcher_machine_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            origin.fetcher_machine_id = Some(mid.to_owned());
        }

        // 场景 A：本地路径或本地归档包（仅在允许本地拉取时放行）
        if parsed.is_local {
            if !self.config.allow_local_fetch {
                return Err(SkillError::InvalidSpec(
                    "当前上下文不允许直接拉取本地路径，请改用归档上传或本机导入".to_owned(),
                ));
            }
            let local_raw = parsed.local_path.as_deref().unwrap_or("");
            let expanded = expand_tilde_local(local_raw);
            let meta = fs::metadata(&expanded)?;
            if meta.is_dir() {
                let hint = expanded
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default();
                let hints: Vec<&str> = if hint.is_empty() {
                    Vec::new()
                } else {
                    vec![hint.as_str()]
                };
                let (preview, bytes) =
                    preview_directory_with_bytes(&expanded, origin, &bundle_opts, &hints)?;
                return Ok((preview, Some(bytes)));
            }
            let bytes = read_bounded_local_file(&expanded, bundle_opts.max_compressed_bytes)?;
            let hint = strip_archive_ext(
                expanded
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .as_deref()
                    .unwrap_or(""),
            );
            let hints: Vec<&str> = if hint.is_empty() {
                Vec::new()
            } else {
                vec![hint.as_str()]
            };
            let (preview, packed) =
                preview_archive_bytes_with_bytes(&bytes, origin, &bundle_opts, &hints)?;
            return Ok((preview, Some(packed)));
        }

        let allow_priv = self.config.allow_private_net_for_fetch;
        validate_remote_source(&parsed, allow_priv)?;

        let repo_url = parsed
            .repo_url
            .clone()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| SkillError::InvalidSpec("解析后的远端地址为空".to_owned()))?;

        // 场景 B：直链 HTTP(S) 压缩归档或 ClawHub 市场包
        if parsed.is_archive || is_archive_filename(&repo_url) {
            let mut target_url = repo_url;
            let mut archive_allow_priv = allow_priv;
            if parsed.market_name.as_deref() == Some(MARKET_CLAWHUB) {
                if let Some(ref ov) = self.config.clawhub_download_url_override {
                    if let Some(rewritten) = rewrite_clawhub_download_url(&target_url, ov) {
                        target_url = rewritten;
                        archive_allow_priv =
                            archive_allow_priv || self.config.allow_private_net_for_markets;
                    }
                }
            } else {
                origin.kind = SkillSourceKind::Archive;
            }

            let raw_bytes = download_remote_archive_with_ssrf_guard(
                &target_url,
                archive_allow_priv,
                self.config.auth_type,
                self.config.auth_token.as_deref(),
                bundle_opts.max_compressed_bytes,
            )
            .await?;

            let mut hint = parsed.skill_selector.clone().unwrap_or_default();
            if hint.is_empty() {
                if let Ok(u) = Url::parse(&target_url) {
                    if let Some(last) = u.path_segments().and_then(Iterator::last) {
                        let base = strip_archive_ext(last);
                        if !base.eq_ignore_ascii_case("download") {
                            hint = base;
                        }
                    }
                }
            }
            let hints: Vec<&str> = if hint.is_empty() {
                Vec::new()
            } else {
                vec![hint.as_str()]
            };
            let (preview, packed) =
                preview_archive_bytes_with_bytes(&raw_bytes, origin, &bundle_opts, &hints)?;
            return Ok((preview, Some(packed)));
        }

        // 场景 C：安全浅克隆 Git 仓库（先做 DNS 级 SSRF 校验，禁用 hooks/symlinks/file/ext）
        if !parsed.is_ssh {
            let _ = validate_remote_fetch_url_with_dns(&repo_url, allow_priv).await?;
        }
        let tmp_repo = tempfile::tempdir()?;
        let (commit_sha, resolved_ref) = safe_git_shallow_clone(
            &repo_url,
            parsed.git_ref.as_deref(),
            tmp_repo.path(),
            self.config.auth_type,
            self.config.auth_token.as_deref(),
        )
        .await?;

        if !commit_sha.is_empty() {
            origin.commit_sha = Some(commit_sha);
        }
        if origin.git_ref.is_none() && !resolved_ref.is_empty() && resolved_ref != "HEAD" {
            origin.git_ref = Some(resolved_ref);
        }

        let want_subpath = parsed
            .subpath
            .as_deref()
            .or(parsed.skill_selector.as_deref())
            .map(|s| s.trim_matches('/'))
            .unwrap_or("");

        match locate_skill_dir_in_repo(tmp_repo.path(), want_subpath)? {
            RepoSkillLocate::Found {
                skill_dir,
                resolved_subpath,
            } => {
                origin.subpath = (!resolved_subpath.is_empty()).then_some(resolved_subpath.clone());
                let sub_hint = Path::new(&resolved_subpath)
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default();
                let repo_hint = parsed.repo.clone().unwrap_or_default();
                let mut hints: Vec<&str> = Vec::new();
                if !sub_hint.is_empty() {
                    hints.push(&sub_hint);
                }
                if !repo_hint.is_empty() {
                    hints.push(&repo_hint);
                }
                let (preview, packed) =
                    preview_directory_with_bytes(&skill_dir, origin, &bundle_opts, &hints)?;
                Ok((preview, Some(packed)))
            }
            RepoSkillLocate::MultipleCandidates(paths) => Ok((
                SkillFetchPreviewResponse {
                    ok: true,
                    suggested_slug: String::new(),
                    name: String::new(),
                    description: None,
                    license: None,
                    compatibility: None,
                    allowed_tools: Vec::new(),
                    metadata: std::collections::BTreeMap::new(),
                    extensions: std::collections::BTreeMap::new(),
                    markdown_body: None,
                    truncated: false,
                    origin,
                    bundle: core_types::skill::SkillBundleMeta::default(),
                    audit: core_types::skill::SkillAuditSummary::default(),
                    warnings: vec![
                        "multiple skills found in repository; specify subpath to select one"
                            .to_owned(),
                    ],
                    available_paths: paths,
                    error: None,
                },
                None,
            )),
        }
    }

    /// 拉取远端/本地来源预检并同时保留确定性打包后的 `.tar.gz` 字节，供服务端直接落盘或采集端上传。
    pub async fn fetch_preview_with_bundle(
        &self,
        req: &SkillFetchRequest,
    ) -> Result<(SkillFetchPreviewResponse, Option<Vec<u8>>), SkillError> {
        self.fetch_preview_inner(req).await
    }

    /// 更新搜索相关开关同时复用内存搜索与描述缓存，避免每次请求重建解析器丢失缓存。
    pub async fn search_markets_with_settings(
        &self,
        query: &str,
        market: Option<&str>,
        limit: usize,
        enable_skills_sh: bool,
        enable_clawhub: bool,
    ) -> Result<SkillSearchResponse, SkillError> {
        let q = query.trim().to_owned();
        let source_norm = market.unwrap_or("all").trim().to_ascii_lowercase();
        let eff_limit = if limit == 0 {
            self.config.default_limit.clamp(1, DISCOVERY_MAX_LIMIT)
        } else {
            limit.min(DISCOVERY_MAX_LIMIT)
        };

        let (mut want_skills_sh, mut want_clawhub) = match source_norm.as_str() {
            "" | "all" => (true, true),
            "skills.sh" | "skills_sh" | "skillssh" => (true, false),
            "clawhub" => (false, true),
            other => {
                return Err(SkillError::InvalidSpec(format!(
                    "不支持的市场筛选值 {other:?}（仅支持 all / skills.sh / clawhub）"
                )));
            }
        };

        let mut warnings: Vec<String> = Vec::new();
        if want_skills_sh && !enable_skills_sh {
            want_skills_sh = false;
            warnings.push("skills.sh discovery is disabled in settings".to_owned());
        }
        if want_clawhub && !enable_clawhub {
            want_clawhub = false;
            warnings.push("clawhub discovery is disabled in settings".to_owned());
        }
        if !want_skills_sh && !want_clawhub {
            return Ok(SkillSearchResponse {
                query: q,
                enabled: true,
                items: Vec::new(),
                warnings,
            });
        }

        let cache_key = format!(
            "{}|{want_skills_sh}|{want_clawhub}|{eff_limit}",
            q.to_ascii_lowercase()
        );
        if let Ok(guard) = self.search_cache.read() {
            if let Some(hit) = guard.get(&cache_key) {
                if Instant::now() < hit.expires_at {
                    return Ok(hit.response.clone());
                }
            }
        }

        let allow_priv = self.config.allow_private_net_for_markets;
        let skills_sh_fut = async {
            if !want_skills_sh {
                return Ok(Vec::new());
            }
            query_skills_sh_market(&self.config.skills_sh_search_url, &q, eff_limit, allow_priv)
                .await
        };
        let clawhub_fut = async {
            if !want_clawhub {
                return Ok(Vec::new());
            }
            query_clawhub_market(&self.config.clawhub_search_url, &q, eff_limit, allow_priv).await
        };

        let (skills_sh_res, clawhub_res) = tokio::join!(skills_sh_fut, clawhub_fut);
        let mut all_hits: Vec<SkillSearchResult> = Vec::new();
        match skills_sh_res {
            Ok(items) => all_hits.extend(items),
            Err(err) => warnings.push(format!("skills.sh search failed: {err}")),
        }
        match clawhub_res {
            Ok(items) => all_hits.extend(items),
            Err(err) => warnings.push(format!("clawhub search failed: {err}")),
        }

        let mut deduped = merge_and_rank_search_results(all_hits, eff_limit);
        enrich_skills_sh_descriptions(
            &self.config.skills_sh_search_url,
            allow_priv,
            Arc::clone(&self.desc_cache),
            &mut deduped,
        )
        .await;

        warnings.sort();
        let resp = SkillSearchResponse {
            query: q,
            enabled: true,
            items: deduped,
            warnings,
        };
        if resp.warnings.is_empty() {
            if let Ok(mut guard) = self.search_cache.write() {
                prune_if_full(&mut guard, SEARCH_CACHE_MAX_ENTRIES, |e| e.expires_at);
                guard.insert(
                    cache_key,
                    SearchCacheEntry {
                        response: resp.clone(),
                        expires_at: Instant::now() + SEARCH_CACHE_TTL,
                    },
                );
            }
        }
        Ok(resp)
    }
}

impl SkillSourceResolver for DefaultSkillSourceResolver {
    fn search_markets<'a>(
        &'a self,
        query: &'a str,
        market: Option<&'a str>,
    ) -> BoxFuture<'a, Result<SkillSearchResponse, SkillError>> {
        Box::pin(async move {
            self.search_markets_with_limit(query, market, self.config.default_limit)
                .await
        })
    }

    fn fetch_preview<'a>(
        &'a self,
        req: &'a SkillFetchRequest,
    ) -> BoxFuture<'a, Result<SkillFetchPreviewResponse, SkillError>> {
        Box::pin(async move { self.fetch_preview_inner(req).await.map(|(p, _)| p) })
    }
}

/// 对已落盘的技能目录执行 `SKILL.md` 解析、静态安全审计与确定性打包预检（同时返回 `.tar.gz` 字节）。
pub fn preview_directory_with_bytes(
    skill_dir: &Path,
    origin: SkillOrigin,
    opts: &BundleOptions,
    slug_hints: &[&str],
) -> Result<(SkillFetchPreviewResponse, Vec<u8>), SkillError> {
    let Some(md_path) = find_skill_md_in_dir(skill_dir) else {
        return Err(SkillError::NotFound(format!(
            "技能目录缺少 SKILL.md: {}",
            skill_dir.display()
        )));
    };
    let parsed = parse_skill_file(&md_path)?;
    let suggested_slug = derive_skill_slug(&parsed.frontmatter, slug_hints);
    let mut warnings = parsed.warnings.clone();
    warnings.extend(validate_frontmatter(&parsed.frontmatter, &suggested_slug));

    let audit = audit_dir(skill_dir)?;
    let (bytes, bundle) = pack_tar_gz_bytes(skill_dir, opts)?;
    let (md_body, truncated) = truncate_utf8_bytes(&parsed.body, SKILL_READ_FILE_MAX_BYTES);

    let name = if parsed.frontmatter.name.trim().is_empty() {
        suggested_slug.clone()
    } else {
        parsed.frontmatter.name.trim().to_owned()
    };

    Ok((
        SkillFetchPreviewResponse {
            ok: true,
            suggested_slug,
            name,
            description: (!parsed.frontmatter.description.is_empty())
                .then_some(parsed.frontmatter.description),
            license: (!parsed.frontmatter.license.is_empty())
                .then_some(parsed.frontmatter.license),
            compatibility: (!parsed.frontmatter.compatibility.is_empty())
                .then_some(parsed.frontmatter.compatibility),
            allowed_tools: parsed.frontmatter.allowed_tools,
            metadata: parsed.frontmatter.metadata,
            extensions: parsed.frontmatter.extensions,
            markdown_body: (!md_body.is_empty()).then_some(md_body),
            truncated,
            origin,
            bundle,
            audit,
            warnings,
            available_paths: Vec::new(),
            error: None,
        },
        bytes,
    ))
}

/// 对已落盘的技能目录执行 `SKILL.md` 解析、静态安全审计与确定性打包预检。
pub fn preview_directory(
    skill_dir: &Path,
    origin: SkillOrigin,
    opts: &BundleOptions,
    slug_hints: &[&str],
) -> Result<SkillFetchPreviewResponse, SkillError> {
    preview_directory_with_bytes(skill_dir, origin, opts, slug_hints).map(|(p, _)| p)
}

/// 对内存中的 `.tar.gz` 或 `.zip` 归档执行安全解包、`SKILL.md` 解析、静态安全审计与重打包预检（返回规范 `.tar.gz` 字节）。
pub fn preview_archive_bytes_with_bytes(
    raw: &[u8],
    origin: SkillOrigin,
    opts: &BundleOptions,
    slug_hints: &[&str],
) -> Result<(SkillFetchPreviewResponse, Vec<u8>), SkillError> {
    let tmp = tempfile::tempdir()?;
    let mut unpack_opts = opts.clone();
    unpack_opts.strip_single_root_dir = false;
    let _ = unpack_archive_bytes(raw, tmp.path(), &unpack_opts)?;

    let Some((skill_dir, wrapper_hint)) = resolve_unpacked_skill_root(tmp.path()) else {
        return Err(SkillError::NotFound(
            "归档内未找到 SKILL.md（仅支持根目录或单层包裹目录）".to_owned(),
        ));
    };
    let mut all_hints: Vec<&str> = Vec::with_capacity(slug_hints.len() + 1);
    if let Some(ref w) = wrapper_hint {
        all_hints.push(w.as_str());
    }
    all_hints.extend_from_slice(slug_hints);
    preview_directory_with_bytes(&skill_dir, origin, opts, &all_hints)
}

/// 对内存中的 `.tar.gz` 或 `.zip` 归档执行安全解包、`SKILL.md` 解析、静态安全审计与重打包预检。
pub fn preview_archive_bytes(
    raw: &[u8],
    origin: SkillOrigin,
    opts: &BundleOptions,
    slug_hints: &[&str],
) -> Result<SkillFetchPreviewResponse, SkillError> {
    preview_archive_bytes_with_bytes(raw, origin, opts, slug_hints).map(|(p, _)| p)
}

/// 对单条受管技能执行安全的上游提交探测（`git ls-remote`，带 SSRF 校验与 15s 超时）。
pub async fn check_remote_skill_update(
    rec: &SkillRecord,
    auth_type: SkillSourceAuthType,
    auth_token: Option<&str>,
    allow_private_net: bool,
) -> SkillUpdateCheckItem {
    let current_commit = rec
        .origin
        .commit_sha
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let current_tree = rec
        .tree_sha256
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let repo_url = rec
        .origin
        .repo_url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            match (
                rec.origin.owner.as_deref().map(str::trim).filter(|s| !s.is_empty()),
                rec.origin.repo.as_deref().map(str::trim).filter(|s| !s.is_empty()),
            ) {
                (Some(o), Some(r)) => Some(format!("https://github.com/{o}/{r}.git")),
                _ => None,
            }
        });

    let Some(url) = repo_url else {
        return SkillUpdateCheckItem {
            skill_id: rec.id.clone(),
            skill_slug: rec.slug.clone(),
            current_commit,
            latest_commit: None,
            current_tree_hash: current_tree,
            latest_tree_hash: None,
            update_available: false,
            error: None,
        };
    };

    if is_archive_filename(&url)
        || rec.origin.market_name.as_deref() == Some(MARKET_CLAWHUB)
        || matches!(
            rec.origin.kind,
            SkillSourceKind::Local | SkillSourceKind::ScanImport | SkillSourceKind::Archive
        )
    {
        return SkillUpdateCheckItem {
            skill_id: rec.id.clone(),
            skill_slug: rec.slug.clone(),
            current_commit,
            latest_commit: None,
            current_tree_hash: current_tree,
            latest_tree_hash: None,
            update_available: false,
            error: None,
        };
    }

    let is_ssh = !url.starts_with("http://") && !url.starts_with("https://");
    if !is_ssh {
        if let Err(err) = validate_remote_fetch_url_with_dns(&url, allow_private_net).await {
            return SkillUpdateCheckItem {
                skill_id: rec.id.clone(),
                skill_slug: rec.slug.clone(),
                current_commit,
                latest_commit: None,
                current_tree_hash: current_tree,
                latest_tree_hash: None,
                update_available: false,
                error: Some(err.to_string()),
            };
        }
    }

    let git_ref = rec
        .origin
        .git_ref
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(rf) = git_ref {
        if let Err(err) = validate_safe_git_ref(rf) {
            return SkillUpdateCheckItem {
                skill_id: rec.id.clone(),
                skill_slug: rec.slug.clone(),
                current_commit,
                latest_commit: None,
                current_tree_hash: current_tree,
                latest_tree_hash: None,
                update_available: false,
                error: Some(err.to_string()),
            };
        }
    }

    match safe_git_ls_remote_head(&url, git_ref, auth_type, auth_token).await {
        Ok(latest_sha) => {
            let update_available = match (&current_commit, latest_sha.as_deref()) {
                (Some(cur), Some(lat)) => !cur.eq_ignore_ascii_case(lat),
                (None, Some(_)) => true,
                _ => false,
            };
            SkillUpdateCheckItem {
                skill_id: rec.id.clone(),
                skill_slug: rec.slug.clone(),
                current_commit,
                latest_commit: latest_sha,
                current_tree_hash: current_tree,
                latest_tree_hash: None,
                update_available,
                error: None,
            }
        }
        Err(err) => SkillUpdateCheckItem {
            skill_id: rec.id.clone(),
            skill_slug: rec.slug.clone(),
            current_commit,
            latest_commit: None,
            current_tree_hash: current_tree,
            latest_tree_hash: None,
            update_available: false,
            error: Some(err.to_string()),
        },
    }
}

async fn safe_git_ls_remote_head(
    repo_url: &str,
    git_ref: Option<&str>,
    auth_type: SkillSourceAuthType,
    auth_token: Option<&str>,
) -> Result<Option<String>, SkillError> {
    let dev_null = if cfg!(windows) { "NUL" } else { "/dev/null" };
    let extra_auth_hdr = auth_token
        .and_then(|t| format_http_auth_value(auth_type, t))
        .map(|v| format!("Authorization: {v}"));

    let mut cmd = tokio::process::Command::new("git");
    cmd.arg("-c")
        .arg(format!("core.hooksPath={dev_null}"))
        .arg("-c")
        .arg("protocol.file.allow=never")
        .arg("-c")
        .arg("protocol.ext.allow=never")
        .arg("ls-remote")
        .arg("--")
        .arg(repo_url);
    if let Some(rf) = git_ref.filter(|s| !s.is_empty()) {
        cmd.arg(rf);
    } else {
        cmd.arg("HEAD");
    }

    cmd.env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", dev_null)
        .env("GIT_ALLOW_PROTOCOL", "http:https:ssh");
    if let Some(ref hdr) = extra_auth_hdr {
        cmd.env("GIT_CONFIG_COUNT", "1")
            .env("GIT_CONFIG_KEY_0", "http.extraHeader")
            .env("GIT_CONFIG_VALUE_0", hdr);
    }

    let output = tokio::time::timeout(Duration::from_secs(15), cmd.output())
        .await
        .map_err(|_| SkillError::InvalidSpec("git ls-remote 超时".to_owned()))??;
    if !output.status.success() {
        let msg = String::from_utf8_lossy(&output.stderr);
        let (short_msg, _) = truncate_utf8_bytes(msg.trim(), 300);
        return Err(SkillError::InvalidSpec(format!(
            "git ls-remote 失败: {short_msg}"
        )));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut first_sha: Option<String> = None;
    for line in stdout.lines() {
        let mut parts = line.split_whitespace();
        let Some(sha) = parts.next() else {
            continue;
        };
        if sha.len() < 7 || !sha.bytes().all(|b| b.is_ascii_hexdigit()) {
            continue;
        }
        let ref_name = parts.next().unwrap_or("");
        if let Some(want) = git_ref {
            if ref_name == want
                || ref_name == format!("refs/heads/{want}")
                || ref_name == format!("refs/tags/{want}")
            {
                return Ok(Some(sha.to_owned()));
            }
        } else if ref_name == "HEAD" {
            return Ok(Some(sha.to_owned()));
        }
        if first_sha.is_none() {
            first_sha = Some(sha.to_owned());
        }
    }
    Ok(first_sha)
}

pub fn bundle_options_from_settings(settings: &SkillSettings) -> BundleOptions {
    let mut opts = BundleOptions::default();
    if settings.max_bundle_compressed_bytes > 0 {
        opts.max_compressed_bytes = settings
            .max_bundle_compressed_bytes
            .min(opts.max_compressed_bytes);
    }
    if settings.max_bundle_uncompressed_bytes > 0 {
        opts.max_uncompressed_bytes = settings
            .max_bundle_uncompressed_bytes
            .min(opts.max_uncompressed_bytes);
    }
    if settings.max_bundle_file_count > 0 {
        opts.max_file_count = settings.max_bundle_file_count.min(opts.max_file_count);
    }
    opts
}

// ---- SSRF 防护 HTTP 客户端与远端归档下载 ----

async fn build_ssrf_guarded_client(
    raw_url: &str,
    allow_private_net: bool,
    timeout: Duration,
) -> Result<reqwest::Client, SkillError> {
    let (host, addrs) = validate_remote_fetch_url_with_dns(raw_url, allow_private_net).await?;
    let redirect_policy = RedirectPolicy::custom(move |attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects");
        }
        if let Err(err) = validate_remote_fetch_url(attempt.url().as_str(), allow_private_net) {
            return attempt.error(err.to_string());
        }
        attempt.follow()
    });

    let mut builder = reqwest::Client::builder()
        .timeout(timeout)
        .redirect(redirect_policy)
        .user_agent("qingya-skills/2.0");

    // 固定将解析并校验通过的 IP 绑定到该主机名，防止连接前 DNS 重绑定。
    builder = builder.resolve_to_addrs(&host, &addrs);
    builder.build().map_err(SkillError::Http)
}

async fn download_remote_archive_with_ssrf_guard(
    raw_url: &str,
    allow_private_net: bool,
    auth_type: SkillSourceAuthType,
    auth_token: Option<&str>,
    max_bytes: i64,
) -> Result<Vec<u8>, SkillError> {
    let client = build_ssrf_guarded_client(raw_url, allow_private_net, REMOTE_ARCHIVE_TIMEOUT).await?;
    let mut req = client.get(raw_url);
    if let Some(tok) = auth_token.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(val) = format_http_auth_value(auth_type, tok) {
            req = req.header(reqwest::header::AUTHORIZATION, val);
        }
    }
    let mut resp = req.send().await?;
    if !resp.status().is_success() {
        return Err(SkillError::InvalidSpec(format!(
            "远端归档拉取失败: HTTP {}",
            resp.status().as_u16()
        )));
    }

    let limit = usize::try_from(max_bytes.max(0)).unwrap_or(usize::MAX);
    let mut out = Vec::new();
    while let Some(chunk) = resp.chunk().await? {
        if out.len().saturating_add(chunk.len()) > limit {
            return Err(SkillError::ArchiveUnsafe(format!(
                "远端压缩归档体积超过上限 {max_bytes} 字节"
            )));
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

fn format_http_auth_value(auth_type: SkillSourceAuthType, token: &str) -> Option<String> {
    let tok = token.trim();
    if tok.is_empty() {
        return None;
    }
    let cred = match auth_type {
        SkillSourceAuthType::Basic | SkillSourceAuthType::Token => {
            if tok.contains(':') {
                tok.to_owned()
            } else {
                format!("x-access-token:{tok}")
            }
        }
        SkillSourceAuthType::None | SkillSourceAuthType::Ssh => return None,
    };
    let encoded = base64::engine::general_purpose::STANDARD.encode(cred.as_bytes());
    Some(format!("Basic {encoded}"))
}

// ---- 市场检索实现（skills.sh + ClawHub） ----

fn build_discovery_url(base: &str, query: &str, limit: usize) -> Result<String, SkillError> {
    let mut u = Url::parse(base)
        .map_err(|err| SkillError::InvalidSpec(format!("非法市场地址 {base:?}: {err}")))?;
    {
        let mut pairs = u.query_pairs_mut();
        if !query.is_empty() {
            pairs.append_pair("q", query);
        }
        if limit > 0 {
            pairs.append_pair("limit", &limit.to_string());
        }
    }
    Ok(u.to_string())
}

async fn fetch_discovery_json(raw_url: &str, allow_private_net: bool) -> Result<Vec<u8>, SkillError> {
    let client = build_ssrf_guarded_client(raw_url, allow_private_net, DISCOVERY_TIMEOUT).await?;
    let mut resp = client
        .get(raw_url)
        .header(reqwest::header::ACCEPT, "application/json")
        .send()
        .await?;
    if !resp.status().is_success() {
        return Err(SkillError::InvalidSpec(format!(
            "市场接口返回 HTTP {}",
            resp.status().as_u16()
        )));
    }
    let mut body = Vec::new();
    while let Some(chunk) = resp.chunk().await? {
        if body.len().saturating_add(chunk.len()) > DISCOVERY_MAX_RESPONSE_BYTES {
            let remain = DISCOVERY_MAX_RESPONSE_BYTES.saturating_sub(body.len());
            if let Some(slice) = chunk.get(..remain) {
                body.extend_from_slice(slice);
            }
            break;
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

/// 从市场 JSON 响应中提取条目对象列表（兼容数组或 `{skills|results|items|data}` 信封）。
pub fn extract_discovery_objects(raw: &[u8]) -> Result<Vec<JsonMap<String, JsonValue>>, SkillError> {
    let text = std::str::from_utf8(raw)
        .map_err(|_| SkillError::InvalidSpec("市场响应不是合法 UTF-8".to_owned()))?
        .trim();
    if text.is_empty() {
        return Ok(Vec::new());
    }
    let val: JsonValue = serde_json::from_str(text)
        .map_err(|err| SkillError::InvalidSpec(format!("解析市场 JSON 失败: {err}")))?;
    match val {
        JsonValue::Array(arr) => Ok(arr
            .into_iter()
            .filter_map(|v| match v {
                JsonValue::Object(m) => Some(m),
                _ => None,
            })
            .collect()),
        JsonValue::Object(mut env) => {
            for key in ["skills", "results", "items", "data"] {
                if let Some(JsonValue::Array(arr)) = env.remove(key) {
                    return Ok(arr
                        .into_iter()
                        .filter_map(|v| match v {
                            JsonValue::Object(m) => Some(m),
                            _ => None,
                        })
                        .collect());
                }
            }
            Ok(Vec::new())
        }
        _ => Ok(Vec::new()),
    }
}

async fn query_skills_sh_market(
    base_url: &str,
    query: &str,
    limit: usize,
    allow_private_net: bool,
) -> Result<Vec<SkillSearchResult>, SkillError> {
    let url = build_discovery_url(base_url, query, limit)?;
    let raw = fetch_discovery_json(&url, allow_private_net).await?;
    parse_skills_sh_results(&raw)
}

/// 解析 `skills.sh` 搜索接口 JSON 负载。
pub fn parse_skills_sh_results(raw: &[u8]) -> Result<Vec<SkillSearchResult>, SkillError> {
    let objs = extract_discovery_objects(raw)?;
    let mut out = Vec::with_capacity(objs.len());
    for obj in objs {
        let mut name = first_map_str(&obj, &["name", "title", "skillId", "slug"]);
        let skill_id = first_map_str(&obj, &["skillId", "slug", "name"]);
        let mut source = first_map_str(&obj, &["source", "repo", "repository", "topSource"]);
        if source.is_empty() {
            let owner = first_map_str(&obj, &["owner", "author"]);
            let repo_name = first_map_str(&obj, &["repoName"]);
            if !owner.is_empty() && !repo_name.is_empty() {
                source = format!("{owner}/{repo_name}");
            }
        }
        let mut id = first_map_str(&obj, &["id"]);
        if id.is_empty() {
            if !source.is_empty() && !skill_id.is_empty() {
                id = format!("{source}/{skill_id}");
            } else {
                id = first_non_empty(&[&skill_id, &name]);
            }
        }
        let slug = slugify_skill_name(&first_non_empty(&[&skill_id, &name]));
        let mut author = first_map_str(&obj, &["author", "owner"]);
        if author.is_empty() {
            if let Some((owner_part, _)) = source.split_once('/') {
                author = owner_part.to_owned();
            }
        }
        let subpath = first_map_str(&obj, &["subpath", "path"]);
        let mut install_spec = first_map_str(&obj, &["install_spec", "installSpec"]);
        if install_spec.is_empty() {
            if !source.is_empty() && !slug.is_empty() {
                install_spec = format!("{source}@{slug}");
            } else if !source.is_empty() {
                install_spec = source.clone();
            } else {
                install_spec = id.clone();
            }
        }
        if name.is_empty() && install_spec.is_empty() {
            continue;
        }
        if name.is_empty() {
            name = slug.clone();
        }
        let mut homepage = first_map_str(&obj, &["homepage_url", "homepageUrl", "url"]);
        if homepage.is_empty() && !source.is_empty() && !skill_id.is_empty() {
            homepage = format!(
                "https://skills.sh/{}/{}",
                source.trim_matches('/'),
                skill_id.trim_matches('/')
            );
        }
        let desc = first_map_str(&obj, &["description", "summary"]);
        out.push(SkillSearchResult {
            id,
            name,
            slug: (!slug.is_empty()).then_some(slug),
            description: (!desc.is_empty()).then_some(desc),
            market: MARKET_SKILLS_SH.to_owned(),
            author: (!author.is_empty()).then_some(author),
            repo: (!source.is_empty()).then_some(source),
            subpath: (!subpath.is_empty()).then_some(subpath),
            install_spec,
            homepage_url: (!homepage.is_empty()).then_some(homepage),
            stars: first_map_usize(&obj, &["stars", "stargazers_count"]),
            installs: first_map_usize(&obj, &["installs", "downloads", "installCount"]),
            tags: first_map_str_vec(&obj, &["tags", "keywords"]),
            updated_at_ms: first_map_timestamp_ms(&obj, &["updated_at", "updatedAt"]),
        });
    }
    Ok(out)
}

async fn query_clawhub_market(
    base_url: &str,
    query: &str,
    limit: usize,
    allow_private_net: bool,
) -> Result<Vec<SkillSearchResult>, SkillError> {
    let url = build_discovery_url(base_url, query, limit)?;
    let raw = fetch_discovery_json(&url, allow_private_net).await?;
    parse_clawhub_results(&raw)
}

/// 解析 `ClawHub` 搜索接口 JSON 负载。
pub fn parse_clawhub_results(raw: &[u8]) -> Result<Vec<SkillSearchResult>, SkillError> {
    let objs = extract_discovery_objects(raw)?;
    let mut out = Vec::with_capacity(objs.len());
    for obj in objs {
        let raw_slug = first_map_str(&obj, &["slug", "id", "name"]);
        let mut name = first_map_str(&obj, &["displayName", "display_name", "name", "title", "slug"]);
        let install_obj = obj.get("install").and_then(JsonValue::as_object);
        let links_obj = obj.get("links").and_then(JsonValue::as_object);
        let sid_obj = obj.get("sourceIdentity").and_then(JsonValue::as_object);
        let metrics_obj = obj.get("metrics").and_then(JsonValue::as_object);
        let native_obj = obj.get("native").and_then(JsonValue::as_object);

        let install_kind = install_obj
            .map(|m| first_map_str(m, &["kind"]).to_ascii_lowercase())
            .unwrap_or_default();
        let install_source_url = install_obj
            .map(|m| first_map_str(m, &["sourceUrl", "source_url"]))
            .unwrap_or_default();
        let canonical_path = first_non_empty(&[
            &links_obj
                .map(|m| first_map_str(m, &["canonical"]))
                .unwrap_or_default(),
            &first_map_str(&obj, &["canonicalUrl", "canonical_url"]),
        ]);
        let source_link = links_obj
            .map(|m| first_map_str(m, &["source"]))
            .unwrap_or_default();
        let sid_owner = sid_obj
            .map(|m| first_map_str(m, &["owner"]))
            .unwrap_or_default();
        let sid_repo = sid_obj
            .map(|m| first_map_str(m, &["repo"]))
            .unwrap_or_default();
        let source_tag = first_map_str(&obj, &["source"]).to_ascii_lowercase();

        let mut author = first_map_str(&obj, &["owner", "author", "handle", "ownerHandle"]);
        if author.is_empty() {
            if let Some(owner_obj) = obj.get("owner").and_then(JsonValue::as_object) {
                author = first_map_str(owner_obj, &["handle", "username", "name"]);
            }
        }
        if author.is_empty() {
            if let Some(nat) = native_obj {
                author = first_map_str(nat, &["ownerHandle"]);
                if author.is_empty() {
                    if let Some(no) = nat.get("owner").and_then(JsonValue::as_object) {
                        author = first_map_str(no, &["handle", "username", "name"]);
                    }
                }
            }
        }
        if author.is_empty() {
            author = sid_owner.clone();
        }

        let mut repo = first_map_str(&obj, &["repo", "repository", "repo_url", "repoUrl", "github"]);
        if repo.is_empty() && !sid_owner.is_empty() && !sid_repo.is_empty() {
            repo = format!("{sid_owner}/{sid_repo}");
        }
        let subpath = first_map_str(&obj, &["subpath", "path"]);
        let mut homepage = first_map_str(&obj, &["homepage_url", "homepageUrl", "url"]);
        if homepage.is_empty() {
            homepage = first_non_empty(&[&source_link, &install_source_url]);
        }
        if homepage.is_empty() && !canonical_path.is_empty() {
            homepage = if canonical_path.starts_with('/') {
                format!("https://clawhub.ai{canonical_path}")
            } else {
                canonical_path
            };
        }
        if homepage.is_empty() && !raw_slug.is_empty() {
            homepage = if !author.is_empty() {
                format!("https://clawhub.ai/{author}/skills/{raw_slug}")
            } else {
                format!("https://clawhub.ai/skills/{raw_slug}")
            };
        }

        let slug = slugify_skill_name(&first_non_empty(&[&raw_slug, &name]));
        let mut install_spec = first_map_str(&obj, &["install_spec", "installSpec"]);
        if install_spec.is_empty() {
            let is_federated = install_kind == "skills-sh" || source_tag == "skills-sh";
            if is_federated && !repo.is_empty() && !raw_slug.is_empty() {
                install_spec = format!("{repo}@{raw_slug}");
            } else if is_federated && !install_source_url.is_empty() {
                install_spec = install_source_url;
            } else if !repo.is_empty() {
                install_spec = if !subpath.is_empty()
                    && !repo.contains('@')
                    && !repo.starts_with("http")
                {
                    format!("{repo}/{}", subpath.trim_start_matches('/'))
                } else {
                    repo.clone()
                };
            } else if !install_source_url.is_empty() {
                install_spec = install_source_url;
            } else if !homepage.is_empty() {
                install_spec = homepage.clone();
            } else {
                install_spec = raw_slug.clone();
            }
        }
        if name.is_empty() && install_spec.is_empty() {
            continue;
        }
        if name.is_empty() {
            name = slug.clone();
        }

        let mut stars = first_map_usize(&obj, &["stars", "starCount"]);
        let mut installs = first_map_usize(&obj, &["installs", "downloads", "downloadCount"]);
        if let Some(stats) = obj.get("stats").and_then(JsonValue::as_object) {
            if stars == 0 {
                stars = first_map_usize(stats, &["stars"]);
            }
            if installs == 0 {
                installs = first_map_usize(stats, &["installsAllTime", "installs", "downloads"]);
            }
        }
        if let Some(nat_stats) = native_obj
            .and_then(|n| n.get("skill"))
            .and_then(JsonValue::as_object)
            .and_then(|s| s.get("stats"))
            .and_then(JsonValue::as_object)
        {
            if stars == 0 {
                stars = first_map_usize(nat_stats, &["stars"]);
            }
            if installs == 0 {
                installs = first_map_usize(nat_stats, &["installsAllTime", "installs", "downloads"]);
            }
        }
        if installs == 0 {
            if let Some(sid) = sid_obj {
                installs = first_map_usize(sid, &["lifetimeInstalls"]);
            }
        }

        let mut updated_at_ms = first_map_timestamp_ms(&obj, &["updatedAt", "updated_at"]);
        if updated_at_ms.is_none() {
            if let Some(metrics) = metrics_obj {
                updated_at_ms = first_map_timestamp_ms(metrics, &["updatedAt", "updated_at"]);
            }
        }
        let mut tags = first_map_str_vec(&obj, &["tags", "keywords", "categories"]);
        if tags.is_empty() {
            if let Some(nat_skill) = native_obj
                .and_then(|n| n.get("skill"))
                .and_then(JsonValue::as_object)
            {
                tags = first_map_str_vec(nat_skill, &["topics", "categories"]);
            }
        }
        tags = normalize_discovery_tags(tags, 4);

        let desc = first_map_str(&obj, &["summary", "description"]);
        let id = first_non_empty(&[&first_map_str(&obj, &["id"]), &raw_slug, &name]);
        out.push(SkillSearchResult {
            id,
            name,
            slug: (!slug.is_empty()).then_some(slug),
            description: (!desc.is_empty()).then_some(desc),
            market: MARKET_CLAWHUB.to_owned(),
            author: (!author.is_empty()).then_some(author),
            repo: (!repo.is_empty()).then_some(repo),
            subpath: (!subpath.is_empty()).then_some(subpath),
            install_spec,
            homepage_url: (!homepage.is_empty()).then_some(homepage),
            stars,
            installs,
            tags,
            updated_at_ms,
        });
    }
    Ok(out)
}

/// 合并多市场结果并按 `"{install_spec}|{slug}"` 去重，随后按热度 `(installs + stars * 5) DESC` 排序截断。
pub fn merge_and_rank_search_results(
    all_hits: Vec<SkillSearchResult>,
    limit: usize,
) -> Vec<SkillSearchResult> {
    let mut seen_idx: HashMap<String, usize> = HashMap::with_capacity(all_hits.len());
    let mut deduped: Vec<SkillSearchResult> = Vec::with_capacity(all_hits.len());

    for item in all_hits {
        let spec_key = item.install_spec.trim().to_ascii_lowercase();
        let slug_key = item
            .slug
            .as_deref()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let key = if !spec_key.is_empty() {
            format!("{spec_key}|{slug_key}")
        } else {
            format!("{}||{slug_key}", item.market)
        };

        if let Some(&idx) = seen_idx.get(&key) {
            if let Some(cur) = deduped.get_mut(idx) {
                if cur.description.is_none() && item.description.is_some() {
                    cur.description = item.description;
                }
                if cur.author.is_none() && item.author.is_some() {
                    cur.author = item.author;
                }
                if cur.repo.is_none() && item.repo.is_some() {
                    cur.repo = item.repo;
                }
                if cur.homepage_url.is_none() && item.homepage_url.is_some() {
                    cur.homepage_url = item.homepage_url;
                }
                if item.installs > cur.installs {
                    cur.installs = item.installs;
                }
                if item.stars > cur.stars {
                    cur.stars = item.stars;
                }
                if cur.updated_at_ms.is_none() && item.updated_at_ms.is_some() {
                    cur.updated_at_ms = item.updated_at_ms;
                }
            }
            continue;
        }
        seen_idx.insert(key, deduped.len());
        deduped.push(item);
    }

    deduped.sort_by(|a, b| {
        let score_a = a.installs.saturating_add(a.stars.saturating_mul(5));
        let score_b = b.installs.saturating_add(b.stars.saturating_mul(5));
        score_b.cmp(&score_a).then_with(|| a.name.cmp(&b.name))
    });
    if limit > 0 {
        deduped.truncate(limit);
    }
    deduped
}

async fn enrich_skills_sh_descriptions(
    search_base_url: &str,
    allow_private_net: bool,
    cache: Arc<RwLock<HashMap<String, DescCacheEntry>>>,
    items: &mut [SkillSearchResult],
) {
    let mut pending: Vec<(usize, String)> = Vec::new();
    for (idx, item) in items.iter_mut().enumerate() {
        if item.market != MARKET_SKILLS_SH
            || item
                .description
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
        {
            continue;
        }
        let Some(detail_url) = resolve_skills_sh_detail_url(search_base_url, item) else {
            continue;
        };
        if let Ok(guard) = cache.read() {
            if let Some(entry) = guard.get(&detail_url) {
                if Instant::now() < entry.expires_at {
                    if !entry.description.is_empty() {
                        item.description = Some(entry.description.clone());
                    }
                    continue;
                }
            }
        }
        pending.push((idx, detail_url));
    }
    if pending.is_empty() {
        return;
    }

    let sem = Arc::new(Semaphore::new(META_MAX_CONCURRENCY));
    let mut handles = Vec::with_capacity(pending.len());
    for (idx, detail_url) in pending {
        let sem_cloned = Arc::clone(&sem);
        let cache_cloned = Arc::clone(&cache);
        handles.push(tokio::spawn(async move {
            let Ok(_permit) = sem_cloned.acquire_owned().await else {
                return (idx, None);
            };
            let fetched = fetch_skills_sh_meta_description(&detail_url, allow_private_net).await;
            let Some(desc) = fetched else {
                return (idx, None);
            };
            let ttl = if desc.is_empty() {
                DESC_EMPTY_CACHE_TTL
            } else {
                DESC_CACHE_TTL
            };
            if let Ok(mut guard) = cache_cloned.write() {
                prune_if_full(&mut guard, DESC_CACHE_MAX_ENTRIES, |e| e.expires_at);
                guard.insert(
                    detail_url,
                    DescCacheEntry {
                        description: desc.clone(),
                        expires_at: Instant::now() + ttl,
                    },
                );
            }
            (idx, (!desc.is_empty()).then_some(desc))
        }));
    }

    for handle in handles {
        if let Ok((idx, Some(desc))) = handle.await {
            if let Some(item) = items.get_mut(idx) {
                item.description = Some(desc);
            }
        }
    }
}

fn resolve_skills_sh_detail_url(search_base_url: &str, item: &SkillSearchResult) -> Option<String> {
    let search_u = Url::parse(search_base_url).ok()?;
    let search_host = search_u.host_str()?.to_ascii_lowercase();
    let is_official = search_host == "skills.sh" || search_host == "www.skills.sh";

    if let Some(raw) = item.homepage_url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if let Ok(mut u) = Url::parse(raw) {
            if u.path() != "" && u.path() != "/" {
                let u_host = u.host_str().unwrap_or("").to_ascii_lowercase();
                if is_official {
                    if u_host == "skills.sh" || u_host == "www.skills.sh" {
                        return Some(u.to_string());
                    }
                } else {
                    // 仅向与搜索端点同源的地址拉取元信息，防止 SSRF 与测试外呼。
                    if u.set_scheme(search_u.scheme()).is_ok()
                        && u.set_host(search_u.host_str()).is_ok()
                        && u.set_port(search_u.port()).is_ok()
                    {
                        return Some(u.to_string());
                    }
                }
            }
        }
    }

    let repo = item.repo.as_deref().unwrap_or("").trim().trim_matches('/');
    let slug = item.slug.as_deref().unwrap_or("").trim().trim_matches('/');
    if !repo.is_empty() && !slug.is_empty() {
        let mut base = search_u;
        base.set_query(None);
        base.set_fragment(None);
        base.set_path(&format!("/{repo}/{slug}"));
        return Some(base.to_string());
    }
    None
}

async fn fetch_skills_sh_meta_description(
    detail_url: &str,
    allow_private_net: bool,
) -> Option<String> {
    let client = build_ssrf_guarded_client(detail_url, allow_private_net, META_ENRICH_TIMEOUT)
        .await
        .ok()?;
    let mut resp = client
        .get(detail_url)
        .header(reqwest::header::ACCEPT, "text/html,application/xhtml+xml")
        .send()
        .await
        .ok()?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Some(String::new());
    }
    if !resp.status().is_success() {
        return None;
    }
    let mut body = Vec::new();
    while let Ok(Some(chunk)) = resp.chunk().await {
        if body.len().saturating_add(chunk.len()) > META_MAX_READ_BYTES {
            let remain = META_MAX_READ_BYTES.saturating_sub(body.len());
            if let Some(slice) = chunk.get(..remain) {
                body.extend_from_slice(slice);
            }
            break;
        }
        body.extend_from_slice(&chunk);
    }
    Some(extract_html_meta_description(&body))
}

/// 从 HTML 头部提取 `<meta name="description">` 或 `og:description`。
pub fn extract_html_meta_description(raw: &[u8]) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let text = String::from_utf8_lossy(raw);
    let regexes = html_meta_regexes();
    let (Some(tag_re), Some(attr_re)) = (&regexes.meta_tag, &regexes.meta_attr) else {
        return String::new();
    };

    let mut fallback_og = String::new();
    for tag_match in tag_re.find_iter(&text) {
        let mut name_val = String::new();
        let mut prop_val = String::new();
        let mut content_val = String::new();

        for caps in attr_re.captures_iter(tag_match.as_str()) {
            let key = caps
                .get(1)
                .map_or("", |m| m.as_str())
                .trim()
                .to_ascii_lowercase();
            let val = caps
                .get(2)
                .or_else(|| caps.get(3))
                .map_or("", |m| m.as_str());
            match key.as_str() {
                "name" => name_val = val.trim().to_ascii_lowercase(),
                "property" => prop_val = val.trim().to_ascii_lowercase(),
                "content" => content_val = val.to_owned(),
                _ => {}
            }
        }
        if content_val.is_empty() {
            continue;
        }
        let cleaned = clean_skill_meta_description(&content_val);
        if cleaned.is_empty() {
            continue;
        }
        if name_val == "description" {
            return cleaned;
        }
        if prop_val == "og:description" && fallback_og.is_empty() {
            fallback_og = cleaned;
        }
    }
    fallback_og
}

fn clean_skill_meta_description(raw: &str) -> String {
    let unescaped = raw
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'");
    let collapsed = unescaped
        .split_whitespace()
        .collect::<Vec<&str>>()
        .join(" ");
    if collapsed.is_empty() {
        return String::new();
    }
    let lower = collapsed.to_ascii_lowercase();
    if lower.starts_with("the agent skills directory")
        || lower.starts_with("discover and install skills")
        || lower.starts_with("browse skills")
    {
        return String::new();
    }
    collapsed
}

// ---- 安全 Git 浅克隆与仓库内 SKILL.md 定位 ----

async fn safe_git_shallow_clone(
    repo_url: &str,
    git_ref: Option<&str>,
    dst_dir: &Path,
    auth_type: SkillSourceAuthType,
    auth_token: Option<&str>,
) -> Result<(String, String), SkillError> {
    let dev_null = if cfg!(windows) { "NUL" } else { "/dev/null" };
    let extra_auth_hdr = auth_token
        .and_then(|t| format_http_auth_value(auth_type, t))
        .map(|v| format!("Authorization: {v}"));

    let run_clone = |shallow: bool| {
        let mut cmd = tokio::process::Command::new("git");
        cmd.arg("-c")
            .arg(format!("core.hooksPath={dev_null}"))
            .arg("-c")
            .arg("core.symlinks=false")
            .arg("-c")
            .arg("protocol.file.allow=never")
            .arg("-c")
            .arg("protocol.ext.allow=never")
            .arg("clone");
        if shallow {
            cmd.args(["--depth", "1"]);
        }
        cmd.arg("--single-branch");
        if let Some(r) = git_ref.map(str::trim).filter(|s| !s.is_empty()) {
            cmd.args(["--branch", r]);
        }
        cmd.arg("--").arg(repo_url).arg(dst_dir);

        cmd.env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", dev_null)
            .env("GIT_ALLOW_PROTOCOL", "http:https:ssh")
            .env("GIT_LFS_SKIP_SMUDGE", "1");
        if let Some(ref hdr) = extra_auth_hdr {
            cmd.env("GIT_CONFIG_COUNT", "1")
                .env("GIT_CONFIG_KEY_0", "http.extraHeader")
                .env("GIT_CONFIG_VALUE_0", hdr);
        }
        cmd
    };

    let output = tokio::time::timeout(GIT_CLONE_TIMEOUT, run_clone(true).output())
        .await
        .map_err(|_| SkillError::InvalidSpec("git clone 超时".to_owned()))??;

    let output = if !output.status.success()
        && String::from_utf8_lossy(&output.stderr)
            .to_ascii_lowercase()
            .contains("shallow")
    {
        if dst_dir.exists() {
            if let Err(err) = fs::remove_dir_all(dst_dir) {
                tracing::debug!(error = %err, "清理浅克隆临时目录失败");
            }
            fs::create_dir_all(dst_dir)?;
        }
        tokio::time::timeout(GIT_CLONE_TIMEOUT, run_clone(false).output())
            .await
            .map_err(|_| SkillError::InvalidSpec("git clone 回退超时".to_owned()))??
    } else {
        output
    };

    if !output.status.success() {
        let msg = String::from_utf8_lossy(&output.stderr);
        let (short_msg, _) = truncate_utf8_bytes(msg.trim(), 400);
        return Err(SkillError::InvalidSpec(format!(
            "git clone 失败: {short_msg}"
        )));
    }

    let commit_sha = tokio::process::Command::new("git")
        .arg("-C")
        .arg(dst_dir)
        .args(["rev-parse", "HEAD"])
        .output()
        .await
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_default();

    let resolved_ref = tokio::process::Command::new("git")
        .arg("-C")
        .arg(dst_dir)
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .output()
        .await
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_default();

    Ok((commit_sha, resolved_ref))
}

/// 仓库内技能目录定位结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RepoSkillLocate {
    Found {
        skill_dir: PathBuf,
        resolved_subpath: String,
    },
    MultipleCandidates(Vec<String>),
}

/// 在克隆或解压后的仓库中安全定位指定子路径或自动发现 `SKILL.md` 候选目录。
pub fn locate_skill_dir_in_repo(
    repo_root: &Path,
    subpath: &str,
) -> Result<RepoSkillLocate, SkillError> {
    let real_root = fs::canonicalize(repo_root)?;

    let ensure_inside = |candidate: &Path| -> Option<(PathBuf, String)> {
        let real_cand = fs::canonicalize(candidate).ok()?;
        if !is_path_within_root(&real_root, &real_cand) {
            return None;
        }
        if !fs::metadata(&real_cand).is_ok_and(|m| m.is_dir()) {
            return None;
        }
        find_skill_md_in_dir(&real_cand)?;
        let rel = real_cand
            .strip_prefix(&real_root)
            .ok()?
            .to_string_lossy()
            .replace('\\', "/");
        let clean_rel = if rel == "." { String::new() } else { rel };
        Some((real_cand, clean_rel))
    };

    let trimmed_sub = subpath.trim().replace('\\', "/");
    let trimmed_sub = trimmed_sub.trim_matches('/');

    if !trimmed_sub.is_empty() {
        let direct_candidates = [
            real_root.join(trimmed_sub),
            real_root.join("skills").join(trimmed_sub),
            real_root.join(".agents").join("skills").join(trimmed_sub),
            real_root.join(".claude").join("skills").join(trimmed_sub),
        ];
        for cand in &direct_candidates {
            if let Some((skill_dir, resolved_subpath)) = ensure_inside(cand) {
                return Ok(RepoSkillLocate::Found {
                    skill_dir,
                    resolved_subpath,
                });
            }
        }

        let found_rel = discover_skill_dirs_in_repo(&real_root);
        let want_lower = trimmed_sub.to_ascii_lowercase();
        let suffix_matches: Vec<String> = found_rel
            .iter()
            .filter(|rel| {
                let low = rel.to_ascii_lowercase();
                low == want_lower || low.ends_with(&format!("/{want_lower}"))
            })
            .cloned()
            .collect();
        if suffix_matches.len() == 1 {
            if let Some(only) = suffix_matches.first() {
                if let Some((skill_dir, resolved_subpath)) = ensure_inside(&real_root.join(only)) {
                    return Ok(RepoSkillLocate::Found {
                        skill_dir,
                        resolved_subpath,
                    });
                }
            }
        }
        if suffix_matches.len() > 1 {
            return Ok(RepoSkillLocate::MultipleCandidates(suffix_matches));
        }

        if !want_lower.contains('/') {
            let want_slug = slugify_skill_name(trimmed_sub);
            let mut fm_matches = Vec::new();
            for rel in &found_rel {
                let dir = real_root.join(rel);
                let Some(md_path) = find_skill_md_in_dir(&dir) else {
                    continue;
                };
                let Ok(parsed_md) = parse_skill_file(&md_path) else {
                    continue;
                };
                let fm_name = parsed_md.frontmatter.name.trim();
                if !fm_name.is_empty()
                    && (fm_name.eq_ignore_ascii_case(trimmed_sub)
                        || (!want_slug.is_empty() && slugify_skill_name(fm_name) == want_slug))
                {
                    fm_matches.push(rel.clone());
                }
            }
            if fm_matches.len() == 1 {
                if let Some(only) = fm_matches.first() {
                    if let Some((skill_dir, resolved_subpath)) =
                        ensure_inside(&real_root.join(only))
                    {
                        return Ok(RepoSkillLocate::Found {
                            skill_dir,
                            resolved_subpath,
                        });
                    }
                }
            }
            if fm_matches.len() > 1 {
                return Ok(RepoSkillLocate::MultipleCandidates(fm_matches));
            }

            if let Some(md_path) = find_skill_md_in_dir(&real_root) {
                let mut root_matched = found_rel.is_empty();
                if !root_matched {
                    if let Ok(parsed_md) = parse_skill_file(&md_path) {
                        let fm_name = parsed_md.frontmatter.name.trim();
                        if !fm_name.is_empty()
                            && (fm_name.eq_ignore_ascii_case(trimmed_sub)
                                || (!want_slug.is_empty()
                                    && slugify_skill_name(fm_name) == want_slug))
                        {
                            root_matched = true;
                        }
                    }
                }
                if root_matched {
                    return Ok(RepoSkillLocate::Found {
                        skill_dir: real_root,
                        resolved_subpath: String::new(),
                    });
                }
            }
        }

        return Err(SkillError::NotFound(format!(
            "子路径 {subpath:?} 下未找到 SKILL.md"
        )));
    }

    if find_skill_md_in_dir(&real_root).is_some() {
        return Ok(RepoSkillLocate::Found {
            skill_dir: real_root,
            resolved_subpath: String::new(),
        });
    }

    let found_rel = discover_skill_dirs_in_repo(&real_root);
    match found_rel.len() {
        0 => Err(SkillError::NotFound("仓库内未找到任何 SKILL.md".to_owned())),
        1 => {
            if let Some(only) = found_rel.into_iter().next() {
                Ok(RepoSkillLocate::Found {
                    skill_dir: real_root.join(&only),
                    resolved_subpath: only,
                })
            } else {
                Err(SkillError::NotFound("仓库内未找到任何 SKILL.md".to_owned()))
            }
        }
        _ => Ok(RepoSkillLocate::MultipleCandidates(found_rel)),
    }
}

fn discover_skill_dirs_in_repo(real_root: &Path) -> Vec<String> {
    let mut found = Vec::new();
    walk_repo_skills(real_root, "", 1, &mut found);
    found.sort();
    found
}

fn walk_repo_skills(cur_dir: &Path, rel_slash: &str, depth: usize, found: &mut Vec<String>) {
    if depth > 5 {
        return;
    }
    let Ok(entries) = fs::read_dir(cur_dir) else {
        return;
    };
    for entry_res in entries {
        let Ok(ent) = entry_res else {
            continue;
        };
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if matches!(name.as_ref(), ".git" | "node_modules" | "__pycache__") {
            continue;
        }
        let full = cur_dir.join(&name_os);
        let Ok(lmeta) = fs::symlink_metadata(&full) else {
            continue;
        };
        if lmeta.file_type().is_symlink() || !lmeta.is_dir() {
            continue;
        }
        let next_rel = if rel_slash.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_slash}/{name}")
        };
        if find_skill_md_in_dir(&full).is_some() {
            found.push(next_rel);
            continue;
        }
        walk_repo_skills(&full, &next_rel, depth + 1, found);
    }
}

// ---- 辅助工具 ----

fn rewrite_clawhub_download_url(raw_url: &str, base_override: &str) -> Option<String> {
    let parsed_raw = Url::parse(raw_url).ok()?;
    let mut parsed_base = Url::parse(base_override).ok()?;
    parsed_base.set_query(parsed_raw.query());
    Some(parsed_base.to_string())
}

fn expand_tilde_local(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("~/").or_else(|| trimmed.strip_prefix("~\\")) {
        if let Ok(home) = std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")) {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(trimmed)
}

fn read_bounded_local_file(path: &Path, max_bytes: i64) -> Result<Vec<u8>, SkillError> {
    use std::io::Read as _;
    let limit = u64::try_from(max_bytes.max(0)).unwrap_or(u64::MAX);
    let file = fs::File::open(path)?;
    let mut buf = Vec::new();
    file.take(limit.saturating_add(1)).read_to_end(&mut buf)?;
    if u64::try_from(buf.len()).unwrap_or(u64::MAX) > limit {
        return Err(SkillError::ArchiveUnsafe(format!(
            "本地归档文件超过大小上限 {max_bytes} 字节"
        )));
    }
    Ok(buf)
}

fn strip_archive_ext(filename: &str) -> String {
    let lower = filename.to_ascii_lowercase();
    if lower.ends_with(".tar.gz") && filename.len() >= 7 {
        return filename.get(..filename.len() - 7).unwrap_or("").to_owned();
    }
    if (lower.ends_with(".tgz") || lower.ends_with(".zip")) && filename.len() >= 4 {
        return filename.get(..filename.len() - 4).unwrap_or("").to_owned();
    }
    filename.to_owned()
}

fn first_non_empty(vals: &[&str]) -> String {
    for v in vals {
        let t = v.trim();
        if !t.is_empty() {
            return t.to_owned();
        }
    }
    String::new()
}

fn first_map_str(m: &JsonMap<String, JsonValue>, keys: &[&str]) -> String {
    for k in keys {
        if let Some(JsonValue::String(s)) = m.get(*k) {
            let t = s.trim();
            if !t.is_empty() {
                return t.to_owned();
            }
        }
    }
    String::new()
}

fn first_map_usize(m: &JsonMap<String, JsonValue>, keys: &[&str]) -> usize {
    for k in keys {
        let Some(v) = m.get(*k) else {
            continue;
        };
        match v {
            JsonValue::Number(n) => {
                if let Some(u) = n.as_u64() {
                    return usize::try_from(u).unwrap_or(usize::MAX);
                }
                if let Some(f) = n.as_f64() {
                    if f >= 0.0 {
                        return f as usize;
                    }
                }
            }
            JsonValue::String(s) => {
                if let Ok(parsed) = s.trim().parse::<usize>() {
                    return parsed;
                }
            }
            _ => {}
        }
    }
    0
}

fn first_map_str_vec(m: &JsonMap<String, JsonValue>, keys: &[&str]) -> Vec<String> {
    for k in keys {
        if let Some(JsonValue::Array(arr)) = m.get(*k) {
            let out: Vec<String> = arr
                .iter()
                .filter_map(JsonValue::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect();
            if !out.is_empty() {
                return out;
            }
        }
    }
    Vec::new()
}

fn first_map_timestamp_ms(m: &JsonMap<String, JsonValue>, keys: &[&str]) -> Option<i64> {
    for k in keys {
        let Some(v) = m.get(*k) else {
            continue;
        };
        match v {
            JsonValue::String(s) => {
                let t = s.trim();
                if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(t) {
                    return Some(dt.timestamp_millis());
                }
            }
            JsonValue::Number(n) => {
                if let Some(iv) = n.as_i64() {
                    if iv > 1_000_000_000_000 {
                        return Some(iv);
                    }
                    if iv > 1_000_000_000 {
                        return Some(iv.saturating_mul(1000));
                    }
                }
            }
            _ => {}
        }
    }
    None
}

fn normalize_discovery_tags(raw: Vec<String>, max_count: usize) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::with_capacity(raw.len());
    let mut out = Vec::new();
    for t in raw {
        let clean = t.trim();
        if clean.is_empty() {
            continue;
        }
        if seen.insert(clean.to_ascii_lowercase()) {
            out.push(clean.to_owned());
            if max_count > 0 && out.len() >= max_count {
                break;
            }
        }
    }
    out
}

fn prune_if_full<V, F>(map: &mut HashMap<String, V>, max_entries: usize, get_exp: F)
where
    F: Fn(&V) -> Instant,
{
    if map.len() < max_entries {
        return;
    }
    let now = Instant::now();
    map.retain(|_, v| now < get_exp(v));
    if map.len() >= max_entries {
        let remove_count = (max_entries / 4).max(1);
        let keys_to_remove: Vec<String> = map.keys().take(remove_count).cloned().collect();
        for k in keys_to_remove {
            let _ = map.remove(&k);
        }
    }
}
