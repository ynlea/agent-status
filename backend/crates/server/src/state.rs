use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::http::HeaderMap;
use core_types::command::MachineCommand;
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::skill::{
    SkillAuditSummary, SkillBundleMeta, SkillCheckUpdatesRequest, SkillCheckUpdatesResponse,
    SkillFetchPreviewResponse, SkillFetchRequest, SkillOrigin, SkillSearchResponse, SkillSettings,
    SkillSourceAuthType, SkillSourceKind,
};
use core_types::ws::WsEvent;
use foldhash::HashMap;
use skills::{
    pack_tar_gz_bytes, preview_directory, resolve_unpacked_skill_root, unpack_archive_bytes,
    BundleOptions, DefaultSecurityAuditor, DefaultSkillSourceResolver, MarketResolverConfig,
    SkillSourceResolver, StaticSecurityAuditor,
};
use store::QingyaStore;

use crate::hub::WsHub;
use crate::releases::ReleaseProxy;
use crate::{RealtimeHub, ServerConfig};

const PAIRING_RATE_WINDOW: Duration = Duration::from_secs(60);
const PAIRING_RATE_MAX_ATTEMPTS: usize = 10;

/// 技能包上传时的静态审计与 `SKILL.md` 预览解析结果（同时支持 `.tar.gz` 与 `.zip` 重打包为内容寻址 `.tar.gz`）。
#[derive(Debug, Clone)]
pub struct SkillBundleInspection {
    pub bundle: SkillBundleMeta,
    pub audit: SkillAuditSummary,
    pub canonical_tar_gz: Option<Vec<u8>>,
    pub suggested_slug: Option<String>,
    pub name: Option<String>,
    pub description: Option<String>,
    pub license: Option<String>,
    pub compatibility: Option<String>,
    pub allowed_tools: Vec<String>,
    pub metadata: BTreeMap<String, String>,
    pub extensions: BTreeMap<String, serde_json::Value>,
    pub markdown_body: Option<String>,
    pub truncated: bool,
    pub warnings: Vec<String>,
}

pub trait SkillBundleAuditorHook: Send + Sync {
    fn inspect_bundle(
        &self,
        archive_bytes: &[u8],
        repack_canonical: bool,
        max_uncompressed_bytes: i64,
        max_file_count: usize,
    ) -> Result<SkillBundleInspection, String>;
}

/// 技能发现、拉取预览与更新检查的可选异步扩展回调（由上层 `bins/qingya` 注入 `skills` crate 实现）。
pub trait SkillDiscoveryHook: Send + Sync {
    fn search_markets(
        &self,
        query: &str,
        source: Option<&str>,
        limit: usize,
        enable_skills_sh: bool,
        enable_clawhub: bool,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<SkillSearchResponse, String>> + Send + '_>,
    >;

    fn fetch_preview(
        &self,
        req: SkillFetchRequest,
        source_token: Option<String>,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<SkillFetchPreviewResponse, String>> + Send + '_,
        >,
    >;

    fn check_updates(
        &self,
        req: SkillCheckUpdatesRequest,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<SkillCheckUpdatesResponse, String>> + Send + '_,
        >,
    >;
}

/// 针对匿名 `/api/v2/pairing/exchange` 接口的按来源地址滑动窗口限流器，防暴力枚举一次性令牌。
#[derive(Debug, Default)]
pub struct PairingRateLimiter {
    buckets: Mutex<HashMap<String, VecDeque<Instant>>>,
}

impl PairingRateLimiter {
    pub fn new() -> Self {
        Self::default()
    }

    /// 检查并记录一次配对兑换尝试；超过 60 秒 10 次阈值时返回 `false`。
    pub fn allow(&self, client_key: &str) -> bool {
        let now = Instant::now();
        let Ok(mut guard) = self.buckets.lock() else {
            return true;
        };
        let queue = guard.entry(client_key.to_owned()).or_default();
        while let Some(&front) = queue.front() {
            if now.duration_since(front) >= PAIRING_RATE_WINDOW {
                queue.pop_front();
            } else {
                break;
            }
        }
        if queue.len() >= PAIRING_RATE_MAX_ATTEMPTS {
            return false;
        }
        queue.push_back(now);
        // 避免长时运行后冷门键堆积内存
        if guard.len() > 2048 {
            guard.retain(|_, q| {
                q.back()
                    .is_some_and(|t| now.duration_since(*t) < PAIRING_RATE_WINDOW)
            });
        }
        true
    }
}

/// 服务端共享运行时状态，通过 `axum::extract::State<Arc<AppState>>` 注入所有处理器。
pub struct AppState {
    pub store: Arc<dyn QingyaStore>,
    pub hub: Arc<WsHub>,
    pub config: ServerConfig,
    pub releases: Arc<ReleaseProxy>,
    pub http_client: reqwest::Client,
    pub pairing_limiter: PairingRateLimiter,
    pub skill_auditor: Option<Arc<dyn SkillBundleAuditorHook>>,
    pub skill_discovery: Option<Arc<dyn SkillDiscoveryHook>>,
    pub started_at_ms: TimestampMs,
}

struct DefaultAuditorAdapter;

impl SkillBundleAuditorHook for DefaultAuditorAdapter {
    fn inspect_bundle(
        &self,
        archive_bytes: &[u8],
        repack_canonical: bool,
        max_uncompressed_bytes: i64,
        max_file_count: usize,
    ) -> Result<SkillBundleInspection, String> {
        let mut opts = BundleOptions::default();
        if max_uncompressed_bytes > 0 {
            opts.max_uncompressed_bytes = max_uncompressed_bytes;
        }
        if max_file_count > 0 {
            opts.max_file_count = max_file_count;
        }

        let tmp = tempfile::tempdir().map_err(|e| format!("create temp unpack dir: {e}"))?;
        let mut unpack_opts = opts.clone();
        unpack_opts.strip_single_root_dir = false;
        let raw_meta = unpack_archive_bytes(archive_bytes, tmp.path(), &unpack_opts)
            .map_err(|err| err.to_string())?;

        if let Some((skill_dir, wrapper_hint)) = resolve_unpacked_skill_root(tmp.path()) {
            let origin = SkillOrigin {
                kind: SkillSourceKind::Archive,
                ..SkillOrigin::default()
            };
            let hints: Vec<&str> = wrapper_hint.as_deref().into_iter().collect();
            let preview = preview_directory(&skill_dir, origin, &opts, &hints)
                .map_err(|err| err.to_string())?;

            if repack_canonical {
                let (packed_bytes, packed_meta) =
                    pack_tar_gz_bytes(&skill_dir, &opts).map_err(|err| err.to_string())?;
                return Ok(SkillBundleInspection {
                    bundle: packed_meta,
                    audit: preview.audit,
                    canonical_tar_gz: Some(packed_bytes),
                    suggested_slug: Some(preview.suggested_slug),
                    name: Some(preview.name),
                    description: preview.description,
                    license: preview.license,
                    compatibility: preview.compatibility,
                    allowed_tools: preview.allowed_tools,
                    metadata: preview.metadata,
                    extensions: preview.extensions,
                    markdown_body: preview.markdown_body,
                    truncated: preview.truncated,
                    warnings: preview.warnings,
                });
            }

            return Ok(SkillBundleInspection {
                bundle: raw_meta,
                audit: preview.audit,
                canonical_tar_gz: None,
                suggested_slug: Some(preview.suggested_slug),
                name: Some(preview.name),
                description: preview.description,
                license: preview.license,
                compatibility: preview.compatibility,
                allowed_tools: preview.allowed_tools,
                metadata: preview.metadata,
                extensions: preview.extensions,
                markdown_body: preview.markdown_body,
                truncated: preview.truncated,
                warnings: preview.warnings,
            });
        }

        if repack_canonical {
            return Err(String::from(
                "archive missing SKILL.md (expected at root or single top-level directory)",
            ));
        }

        let auditor = DefaultSecurityAuditor::new(opts);
        let audited = auditor
            .audit_tar_gz(archive_bytes)
            .map_err(|err| err.to_string())?;
        Ok(SkillBundleInspection {
            bundle: audited.bundle,
            audit: audited.audit,
            canonical_tar_gz: None,
            suggested_slug: None,
            name: None,
            description: None,
            license: None,
            compatibility: None,
            allowed_tools: Vec::new(),
            metadata: BTreeMap::new(),
            extensions: BTreeMap::new(),
            markdown_body: None,
            truncated: false,
            warnings: Vec::new(),
        })
    }
}

struct DefaultDiscoveryAdapter;

impl SkillDiscoveryHook for DefaultDiscoveryAdapter {
    fn search_markets(
        &self,
        query: &str,
        source: Option<&str>,
        limit: usize,
        enable_skills_sh: bool,
        enable_clawhub: bool,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<SkillSearchResponse, String>> + Send + '_>,
    > {
        let q = query.to_owned();
        let src = source.map(str::to_owned);
        Box::pin(async move {
            let cfg = MarketResolverConfig {
                settings: SkillSettings {
                    enable_public_markets: true,
                    enable_skills_sh,
                    enable_clawhub,
                    ..SkillSettings::default()
                },
                ..MarketResolverConfig::default()
            };
            let resolver = DefaultSkillSourceResolver::new(cfg);
            resolver
                .search_markets_with_limit(&q, src.as_deref(), limit)
                .await
                .map_err(|err| err.to_string())
        })
    }

    fn fetch_preview(
        &self,
        req: SkillFetchRequest,
        source_token: Option<String>,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<SkillFetchPreviewResponse, String>> + Send + '_,
        >,
    > {
        Box::pin(async move {
            let mut cfg = MarketResolverConfig::default();
            if let Some(tok) = source_token.filter(|s| !s.trim().is_empty()) {
                cfg.auth_type = SkillSourceAuthType::Token;
                cfg.auth_token = Some(tok);
            }
            let resolver = DefaultSkillSourceResolver::new(cfg);
            resolver
                .fetch_preview(&req)
                .await
                .map_err(|err| err.to_string())
        })
    }

    fn check_updates(
        &self,
        _req: SkillCheckUpdatesRequest,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<SkillCheckUpdatesResponse, String>> + Send + '_,
        >,
    > {
        Box::pin(async move {
            Ok(SkillCheckUpdatesResponse {
                ok: true,
                checked_count: 0,
                updates_found: 0,
                items: Vec::new(),
                checked_at_ms: now_timestamp_ms(),
            })
        })
    }
}

impl AppState {
    pub fn new(store: Arc<dyn QingyaStore>, config: ServerConfig) -> Self {
        let http_client = reqwest::Client::builder()
            .user_agent("qingya-server/2.0")
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        let releases = Arc::new(ReleaseProxy::new(
            config.release_repo.clone(),
            config.release_cache_dir.clone(),
            config.release_base_url.clone(),
            http_client.clone(),
        ));
        Self {
            store,
            hub: Arc::new(WsHub::new()),
            config,
            releases,
            http_client,
            pairing_limiter: PairingRateLimiter::new(),
            skill_auditor: Some(Arc::new(DefaultAuditorAdapter)),
            skill_discovery: Some(Arc::new(DefaultDiscoveryAdapter)),
            started_at_ms: now_timestamp_ms(),
        }
    }

    pub fn with_hub(mut self, hub: Arc<WsHub>) -> Self {
        self.hub = hub;
        self
    }

    pub fn with_skill_auditor(mut self, hook: Arc<dyn SkillBundleAuditorHook>) -> Self {
        self.skill_auditor = Some(hook);
        self
    }

    pub fn with_skill_discovery(mut self, hook: Arc<dyn SkillDiscoveryHook>) -> Self {
        self.skill_discovery = Some(hook);
        self
    }

    /// 推导配对指令与下载链接使用的对外基准地址。
    pub fn resolve_public_base_url(&self, headers: &HeaderMap) -> String {
        if let Some(ref pub_url) = self.config.public_url {
            let trimmed = pub_url.trim().trim_end_matches('/');
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
        let proto = headers
            .get("x-forwarded-proto")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(',').next())
            .map(str::trim)
            .filter(|s| matches!(*s, "http" | "https"))
            .unwrap_or("http");
        let host = headers
            .get("x-forwarded-host")
            .or_else(|| headers.get(axum::http::header::HOST))
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(',').next())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        if let Some(h) = host {
            format!("{proto}://{h}")
        } else {
            let listen = self.config.listen_addr.trim();
            if listen.starts_with("0.0.0.0:") || listen.starts_with(':') {
                let port = listen.rsplit(':').next().unwrap_or("8080");
                format!("http://127.0.0.1:{port}")
            } else {
                format!("http://{listen}")
            }
        }
    }

    pub fn broadcast_event(&self, event: WsEvent) {
        let env = self.hub.wrap_event(event);
        self.hub.broadcast(env);
    }

    pub fn broadcast_command(&self, cmd: &MachineCommand) {
        self.broadcast_event(WsEvent::CommandUpdated(Box::new(cmd.clone())));
    }

    pub fn push_command_to_monitor(&self, cmd: &MachineCommand) {
        let env = self
            .hub
            .wrap_event(WsEvent::MonitorCommand(Box::new(cmd.clone())));
        self.hub.push_to_monitor(&cmd.machine_id, env);
    }
}
