use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::http::HeaderMap;
use core_types::command::MachineCommand;
use core_types::common::{now_timestamp_ms, TimestampMs};
use core_types::skill::{
    SkillAuditSummary, SkillBundleMeta, SkillCheckUpdatesRequest, SkillCheckUpdatesResponse,
    SkillFetchPreviewResponse, SkillFetchRequest, SkillOrigin, SkillSearchResponse, SkillSettings,
    SkillSource, SkillSourceAuthType, SkillSourceKind, SkillUpdateCheckItem,
};
use core_types::ws::WsEvent;
use foldhash::HashMap;
use serde::{Deserialize, Serialize};
use skills::{
    check_remote_skill_update, pack_tar_gz_bytes, preview_directory, resolve_unpacked_skill_root,
    unpack_archive_bytes, BundleOptions, DefaultSecurityAuditor, DefaultSkillSourceResolver,
    MarketResolverConfig, StaticSecurityAuditor,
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

pub type SkillFetchPreviewResult = (SkillFetchPreviewResponse, Option<Vec<u8>>);
pub type SkillDiscoveryFuture<'a, T> =
    std::pin::Pin<Box<dyn std::future::Future<Output = Result<T, String>> + Send + 'a>>;

/// 技能发现、拉取预览与更新检查的可选异步扩展回调（由上层 `bins/qingya` 注入 `skills` crate 实现）。
pub trait SkillDiscoveryHook: Send + Sync {
    fn search_markets(
        &self,
        query: &str,
        source: Option<&str>,
        limit: usize,
        enable_skills_sh: bool,
        enable_clawhub: bool,
    ) -> SkillDiscoveryFuture<'_, SkillSearchResponse>;

    fn fetch_preview(
        &self,
        req: SkillFetchRequest,
        settings: SkillSettings,
        source: Option<SkillSource>,
        source_token: Option<String>,
    ) -> SkillDiscoveryFuture<'_, SkillFetchPreviewResult>;

    fn check_updates(
        &self,
        req: SkillCheckUpdatesRequest,
    ) -> SkillDiscoveryFuture<'_, SkillCheckUpdatesResponse>;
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

/// 服务端自更新任务内存状态（供 `/api/v2/server/info` 与前端远程升级进度轮询使用）。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ServerUpgradeStatus {
    pub state: String, // "idle" | "downloading" | "verifying" | "restarting" | "failed"
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default)]
    pub progress: u8,
    #[serde(default)]
    pub updated_at_ms: TimestampMs,
}

impl ServerUpgradeStatus {
    pub fn idle() -> Self {
        Self {
            state: String::from("idle"),
            target_version: None,
            message: None,
            progress: 0,
            updated_at_ms: 0,
        }
    }

    pub fn is_active(&self) -> bool {
        matches!(
            self.state.as_str(),
            "downloading" | "verifying" | "restarting"
        )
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
    pub server_upgrade: Mutex<ServerUpgradeStatus>,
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

struct DefaultDiscoveryAdapter {
    store: Arc<dyn QingyaStore>,
    market_resolver: DefaultSkillSourceResolver,
}

impl DefaultDiscoveryAdapter {
    fn new(store: Arc<dyn QingyaStore>) -> Self {
        Self {
            store,
            market_resolver: DefaultSkillSourceResolver::new(MarketResolverConfig::default()),
        }
    }
}

impl SkillDiscoveryHook for DefaultDiscoveryAdapter {
    fn search_markets(
        &self,
        query: &str,
        source: Option<&str>,
        limit: usize,
        enable_skills_sh: bool,
        enable_clawhub: bool,
    ) -> SkillDiscoveryFuture<'_, SkillSearchResponse> {
        let q = query.to_owned();
        let src = source.map(str::to_owned);
        Box::pin(async move {
            self.market_resolver
                .search_markets_with_settings(
                    &q,
                    src.as_deref(),
                    limit,
                    enable_skills_sh,
                    enable_clawhub,
                )
                .await
                .map_err(|err| err.to_string())
        })
    }

    fn fetch_preview(
        &self,
        mut req: SkillFetchRequest,
        settings: SkillSettings,
        source: Option<SkillSource>,
        source_token: Option<String>,
    ) -> SkillDiscoveryFuture<'_, SkillFetchPreviewResult> {
        Box::pin(async move {
            let mut cfg = MarketResolverConfig {
                settings,
                ..MarketResolverConfig::default()
            };
            if let Some(ref src) = source {
                cfg.allow_private_net_for_fetch = src.allow_private_net;
                if req.source_input.trim().is_empty() && !src.repo_url.trim().is_empty() {
                    req.source_input = src.repo_url.clone();
                }
                if req
                    .git_ref
                    .as_deref()
                    .map_or(true, |s| s.trim().is_empty())
                {
                    req.git_ref = src.default_branch.clone();
                }
                if req
                    .subpath
                    .as_deref()
                    .map_or(true, |s| s.trim().is_empty())
                {
                    req.subpath = src.subpath.clone();
                }
            }
            if let Some(tok) = source_token.filter(|s| !s.trim().is_empty()) {
                let auth_type = source
                    .as_ref()
                    .map(|s| s.auth_type)
                    .filter(|t| *t != SkillSourceAuthType::None)
                    .unwrap_or(SkillSourceAuthType::Token);
                cfg.auth_type = auth_type;
                cfg.auth_token = Some(tok);
            }
            let resolver = DefaultSkillSourceResolver::new(cfg);
            let (mut preview, bundle_bytes) = resolver
                .fetch_preview_with_bundle(&req)
                .await
                .map_err(|err| err.to_string())?;
            if let Some(ref src) = source {
                if preview.origin.source_id.is_none() {
                    preview.origin.source_id = Some(src.id.clone());
                }
            }
            Ok((preview, bundle_bytes))
        })
    }

    fn check_updates(
        &self,
        req: SkillCheckUpdatesRequest,
    ) -> SkillDiscoveryFuture<'_, SkillCheckUpdatesResponse> {
        Box::pin(async move {
            let now_ms = now_timestamp_ms();
            let all_records = self
                .store
                .list_skill_records()
                .map_err(|err| err.to_string())?;
            let filter_ids: std::collections::HashSet<&str> = req
                .skill_ids
                .iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .collect();

            let targets: Vec<_> = all_records
                .into_iter()
                .filter(|r| filter_ids.is_empty() || filter_ids.contains(r.id.as_str()))
                .collect();

            let sources_by_id: HashMap<String, SkillSource> = self
                .store
                .list_skill_sources()
                .unwrap_or_default()
                .into_iter()
                .map(|s| (s.id.clone(), s))
                .collect();

            let sem = Arc::new(tokio::sync::Semaphore::new(4));
            let mut join_set = tokio::task::JoinSet::new();
            for (idx, rec) in targets.into_iter().enumerate() {
                let source = rec
                    .origin
                    .source_id
                    .as_deref()
                    .and_then(|sid| sources_by_id.get(sid))
                    .cloned();
                let (auth_type, allow_private_net) = source
                    .as_ref()
                    .map_or((SkillSourceAuthType::None, false), |s| {
                        (s.auth_type, s.allow_private_net)
                    });
                let token = if let Some(ref sid) = rec.origin.source_id {
                    self.store
                        .resolve_skill_source_token(sid, rec.origin.fetcher_machine_id.as_deref())
                        .ok()
                        .flatten()
                } else {
                    None
                };
                let permit_sem = Arc::clone(&sem);
                join_set.spawn(async move {
                    let _permit = permit_sem.acquire_owned().await.ok();
                    let item = check_remote_skill_update(
                        &rec,
                        auth_type,
                        token.as_deref(),
                        allow_private_net,
                    )
                    .await;
                    (idx, rec, item)
                });
            }

            let mut ordered: Vec<(usize, core_types::skill::SkillRecord, SkillUpdateCheckItem)> =
                Vec::new();
            while let Some(res) = join_set.join_next().await {
                if let Ok(entry) = res {
                    ordered.push(entry);
                }
            }
            ordered.sort_by_key(|(idx, _, _)| *idx);

            let mut items = Vec::with_capacity(ordered.len());
            let mut updates_found = 0usize;
            for (_, mut rec, item) in ordered {
                if item.update_available {
                    updates_found += 1;
                }
                let changed = rec.update_available != item.update_available
                    || rec.latest_remote_commit != item.latest_commit
                    || rec.last_checked_at_ms.is_none();
                rec.update_available = item.update_available;
                rec.latest_remote_commit = item.latest_commit.clone();
                if item.latest_commit.is_some() {
                    rec.latest_remote_ref = rec.origin.git_ref.clone();
                }
                rec.last_checked_at_ms = Some(now_ms);
                if changed || item.error.is_none() {
                    if let Err(err) = self.store.upsert_skill_record(&rec) {
                        tracing::warn!(skill_id = %rec.id, error = %err, "持久化技能更新检查结果失败");
                    }
                }
                items.push(item);
            }

            Ok(SkillCheckUpdatesResponse {
                ok: true,
                checked_count: items.len(),
                updates_found,
                items,
                checked_at_ms: now_ms,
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
        let discovery = Arc::new(DefaultDiscoveryAdapter::new(Arc::clone(&store)));
        Self {
            store,
            hub: Arc::new(WsHub::new()),
            config,
            releases,
            http_client,
            pairing_limiter: PairingRateLimiter::new(),
            skill_auditor: Some(Arc::new(DefaultAuditorAdapter)),
            skill_discovery: Some(discovery),
            started_at_ms: now_timestamp_ms(),
            server_upgrade: Mutex::new(ServerUpgradeStatus::idle()),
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

    pub fn server_upgrade_status(&self) -> ServerUpgradeStatus {
        self.server_upgrade
            .lock()
            .map(|g| g.clone())
            .unwrap_or_else(|_| ServerUpgradeStatus::idle())
    }

    pub fn set_server_upgrade_status(&self, next: ServerUpgradeStatus) {
        if let Ok(mut guard) = self.server_upgrade.lock() {
            *guard = next;
        }
    }
}
