//! 采集端 32 条原生 MCP 网关（23 条）与技能管理（9 条）远端控制命令处理器，以及同步/上报公共辅助逻辑。

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use core_types::command::{CommandResultRequest, CommandType, MachineCommand};
use core_types::common::{now_timestamp_ms, API_V2_PREFIX, HEADER_AUTH_KEY};
use core_types::mcp::{
    format_mcp_service_id, McpClientImportResult, McpClientSnapshotsResult, McpCommandPayload,
    McpConfigSyncEnvelope, McpMachineSummary, McpProxyConfig, MCP_DEFAULT_SERVER_KEY,
    MCP_SCOPE_GLOBAL,
};
use core_types::skill::{
    is_valid_skill_slug, SkillAssignment, SkillAuditSeverity, SkillCheckUpdatesResponse,
    SkillCommandPayload, SkillConfigSyncEnvelope, SkillConflictAction, SkillFetchRequest,
    SkillImportCommitItem, SkillImportCommitRequest, SkillImportCommitResponse,
    SkillImportItemResult, SkillImportItemStatus, SkillMachineStatus, SkillMutationResponse,
    SkillOrigin, SkillRecord, SkillReportRequest, SkillScanResult, SkillScope,
    SkillSourceAuthType, SkillSourceKind, SkillSyncState, SkillUpdateCheckItem,
};
use mcp_gateway::clients::presets::ClientEnv;
use mcp_gateway::clients::scanner::{build_import_commit, ScanOptions};
use mcp_gateway::clients::{LocalClientDialectManager, SetupRequest};
use mcp_gateway::naming::truncate_utf8_bytes;
use mcp_gateway::proxy::{detect_system_proxy, test_proxy};
use mcp_gateway::server::{McpGatewayRuntime, ToolTestRequest};
use mcp_gateway::{McpClientDialectManager, McpGatewayController};
use providers::config::{MonitorConfig, SharedMonitorConfig};
use providers::runner::{err_cmd_result, ok_cmd_result, ExternalCommandHandler};
use providers::BoxFuture;
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION, CONTENT_TYPE};
use sha2::{Digest, Sha256};
use skills::{
    check_remote_skill_update, preview_directory_with_bytes, BundleOptions, ConflictResolveHint,
    DefaultSkillSourceResolver, LocalSkillProjectionEngine, MarketResolverConfig, SkillScanOptions,
    SkillEnv, SkillProjectionEngine,
};
use sys::fs_atomic::write_atomic_mode;
use tokio::sync::mpsc;
use url::Url;

use crate::scan_cache::{
    mcp_scan_cache_key, skill_scan_cache_key, CacheLookup, ScanSnapshotCache,
};

const MAX_COMMAND_TEXT_BYTES: usize = 48 * 1024;
const MAX_STRUCTURED_CONTENT_BYTES: usize = 32 * 1024;
const MAX_SKILL_RESULT_BYTES: usize = 240 * 1024;
const DEFAULT_CMD_TIMEOUT_SEC: u32 = 30;
const MAX_CMD_TIMEOUT_SEC: u32 = 120;

pub type SharedSkillEngine = Arc<OnceLock<Arc<LocalSkillProjectionEngine>>>;

pub fn ensure_skill_engine(
    shared: &SharedSkillEngine,
    cfg: &MonitorConfig,
) -> Arc<LocalSkillProjectionEngine> {
    shared
        .get_or_init(|| {
            Arc::new(LocalSkillProjectionEngine::new(
                cfg.machine_id.clone(),
                SkillEnv::detect(),
            ))
        })
        .clone()
}

/// 解析本机 MCP 网关数据目录（缺省回退至 `~/.agent-status/mcp`，避免随工作目录漂移）。
pub fn resolve_mcp_data_dir(cfg: &MonitorConfig) -> PathBuf {
    let raw = cfg.mcp_data_dir.trim();
    if !raw.is_empty() {
        return expand_home_prefix(raw);
    }
    user_home_dir()
        .map(|h| h.join(".agent-status").join("mcp"))
        .unwrap_or_else(|| PathBuf::from(".agent-status/mcp"))
}

fn user_home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

fn expand_home_prefix(raw: &str) -> PathBuf {
    if raw == "~" {
        if let Some(h) = user_home_dir() {
            return h;
        }
    } else if let Some(rest) = raw
        .strip_prefix("~/")
        .or_else(|| raw.strip_prefix("~\\"))
    {
        if let Some(h) = user_home_dir() {
            return h.join(rest);
        }
    }
    PathBuf::from(raw)
}

pub fn build_api_auth_headers(key: &str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    let trimmed = key.trim();
    if !trimmed.is_empty() {
        if let Ok(hv) = HeaderValue::from_str(trimmed) {
            headers.insert(HEADER_AUTH_KEY, hv);
        }
        if let Ok(bv) = HeaderValue::from_str(&format!("Bearer {trimmed}")) {
            headers.insert(AUTHORIZATION, bv);
        }
    }
    headers
}

pub fn mcp_sync_cache_path(data_dir: &Path) -> PathBuf {
    data_dir.join("sync_cache.json")
}

pub fn save_mcp_sync_cache(data_dir: &Path, envelope: &McpConfigSyncEnvelope) {
    if let Ok(mut bytes) = serde_json::to_vec_pretty(envelope) {
        bytes.push(b'\n');
        if let Err(err) = write_atomic_mode(&mcp_sync_cache_path(data_dir), &bytes, 0o600) {
            tracing::debug!(error = %err, "写入本地 MCP 同步缓存失败");
        }
    }
}

pub fn load_mcp_sync_cache(data_dir: &Path) -> Option<McpConfigSyncEnvelope> {
    let raw = std::fs::read(mcp_sync_cache_path(data_dir)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// 同步一次 MCP 配置信封，落盘缓存以便 CLI 复用，并应用到本地运行时。
pub async fn sync_mcp_once(
    client: &reqwest::Client,
    cfg: &MonitorConfig,
    mcp_runtime: &Arc<McpGatewayRuntime>,
    data_dir: &Path,
    last_mcp_version: &mut i64,
    force_full: bool,
) -> Result<Option<McpMachineSummary>, String> {
    let base = cfg.server_url.trim().trim_end_matches('/');
    let key = cfg.key.trim();
    if base.is_empty() || key.is_empty() || cfg.machine_id.trim().is_empty() {
        return Ok(None);
    }
    let req_ver = if force_full { 0 } else { *last_mcp_version };
    let sync_url = format!(
        "{base}{API_V2_PREFIX}/mcp/sync?machine_id={}&version={req_ver}",
        cfg.machine_id
    );
    let resp = client
        .get(&sync_url)
        .headers(build_api_auth_headers(key))
        .send()
        .await
        .map_err(|e| format!("fetch mcp sync: {e}"))?;

    if resp.status() == reqwest::StatusCode::NOT_MODIFIED {
        return Ok(Some(mcp_runtime.machine_summary()));
    }
    if !resp.status().is_success() {
        return Err(format!("mcp sync HTTP {}", resp.status()));
    }
    let env: McpConfigSyncEnvelope = resp
        .json()
        .await
        .map_err(|e| format!("decode mcp sync envelope: {e}"))?;
    let ver = env.version;
    save_mcp_sync_cache(data_dir, &env);
    mcp_runtime
        .apply_sync_envelope(env)
        .await
        .map_err(|e| e.to_string())?;
    *last_mcp_version = ver;
    Ok(Some(mcp_runtime.machine_summary()))
}

/// 上报 MCP 网关状态与待发送调用摘要（先预览再发送，仅 2xx 成功后出队，避免网络抖动丢调用日志）。
pub async fn report_mcp_once(
    client: &reqwest::Client,
    cfg: &MonitorConfig,
    mcp_runtime: &Arc<McpGatewayRuntime>,
) -> Result<(), String> {
    let base = cfg.server_url.trim().trim_end_matches('/');
    let key = cfg.key.trim();
    if base.is_empty() || key.is_empty() || cfg.machine_id.trim().is_empty() {
        return Ok(());
    }
    let (report_req, pending_count) = mcp_runtime.build_report_request_peek();
    let report_url = format!("{base}{API_V2_PREFIX}/mcp/report");
    let resp = client
        .post(&report_url)
        .headers(build_api_auth_headers(key))
        .json(&report_req)
        .send()
        .await
        .map_err(|e| format!("post mcp report: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("mcp report HTTP {}", resp.status()));
    }
    mcp_runtime.ack_reported_calls(pending_count);
    Ok(())
}

/// 拉取并校验技能归档包到本地中央技能库，返回尚未就绪的 `(pending_bundles, last_error)`。
pub async fn download_missing_skill_bundles(
    client: &reqwest::Client,
    cfg: &MonitorConfig,
    skill_engine: &LocalSkillProjectionEngine,
) -> (Vec<String>, Option<String>) {
    let missing = skill_engine.missing_or_stale_skills();
    if missing.is_empty() {
        return (Vec::new(), None);
    }
    let env_snap = skill_engine.envelope_snapshot();
    let settings = &env_snap.settings;
    let bundle_opts = BundleOptions {
        max_uncompressed_bytes: if settings.max_bundle_uncompressed_bytes > 0 {
            settings.max_bundle_uncompressed_bytes
        } else {
            BundleOptions::default().max_uncompressed_bytes
        },
        max_file_count: if settings.max_bundle_file_count > 0 {
            settings.max_bundle_file_count
        } else {
            BundleOptions::default().max_file_count
        },
        ..BundleOptions::default()
    };
    let base = cfg.server_url.trim().trim_end_matches('/');
    let key = cfg.key.trim();
    if base.is_empty() || key.is_empty() {
        let pending = missing
            .into_iter()
            .filter_map(|rec| rec.bundle_sha256)
            .collect();
        return (
            pending,
            Some(String::from("server_url 或 key 未配置，无法拉取技能归档包")),
        );
    }

    let headers = build_api_auth_headers(key);
    let mut pending: Vec<String> = Vec::new();
    let mut last_err: Option<String> = None;

    for rec in missing {
        let slug = rec.slug;
        let Some(bundle_sha) = rec
            .bundle_sha256
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_lowercase)
        else {
            continue;
        };
        let url = format!("{base}{API_V2_PREFIX}/skills/bundles/{bundle_sha}");
        let resp = match client.get(&url).headers(headers.clone()).send().await {
            Ok(r) => r,
            Err(err) => {
                pending.push(bundle_sha);
                last_err = Some(format!("下载技能 {slug} 归档失败: {err}"));
                continue;
            }
        };
        if !resp.status().is_success() {
            let st = resp.status();
            pending.push(bundle_sha);
            last_err = Some(format!("下载技能 {slug} 归档返回 HTTP {st}"));
            continue;
        }
        let bytes = match resp.bytes().await {
            Ok(b) => b,
            Err(err) => {
                pending.push(bundle_sha);
                last_err = Some(format!("读取技能 {slug} 归档流失败: {err}"));
                continue;
            }
        };
        let actual_sha = hex::encode(Sha256::digest(&bytes));
        if actual_sha != bundle_sha {
            pending.push(bundle_sha);
            last_err = Some(format!("技能 {slug} 归档 SHA-256 校验不匹配"));
            continue;
        }
        let ack_high_risk = rec.audit.acknowledged || !settings.block_high_risk_by_default;
        match skill_engine.install_archive_to_central(&slug, &bytes, &bundle_opts, ack_high_risk) {
            Ok(_) => {
                skill_engine.record_central_bundle_sha(&slug, &bundle_sha);
            }
            Err(err) => {
                pending.push(bundle_sha);
                last_err = Some(format!("解包技能 {slug} 至中央库失败: {err}"));
            }
        }
    }

    (pending, last_err)
}

/// 同步技能信封、先下载缺失/陈旧归档包至中央库，再执行投影应用，返回 `(pending_bundles, last_error)`。
pub async fn sync_skills_once(
    client: &reqwest::Client,
    cfg: &MonitorConfig,
    skill_engine: &LocalSkillProjectionEngine,
    last_skill_version: &mut i64,
    force_full: bool,
    apply_projection: bool,
) -> (Vec<String>, Option<String>) {
    let base = cfg.server_url.trim().trim_end_matches('/');
    let key = cfg.key.trim();
    if base.is_empty() || key.is_empty() || cfg.machine_id.trim().is_empty() {
        return (Vec::new(), None);
    }

    let req_ver = if force_full { 0 } else { *last_skill_version };
    let skill_sync_url = format!(
        "{base}{API_V2_PREFIX}/skills/sync?machine_id={}&version={req_ver}",
        cfg.machine_id
    );
    let mut updated_env = false;
    match client
        .get(&skill_sync_url)
        .headers(build_api_auth_headers(key))
        .send()
        .await
    {
        Ok(resp) if resp.status() == reqwest::StatusCode::OK => {
            match resp.json::<SkillConfigSyncEnvelope>().await {
                Ok(env) => {
                    *last_skill_version = env.version;
                    skill_engine.set_envelope(env);
                    updated_env = true;
                }
                Err(err) => {
                    return (Vec::new(), Some(format!("解析技能同步信封失败: {err}")));
                }
            }
        }
        Ok(resp) if resp.status() == reqwest::StatusCode::NOT_MODIFIED => {}
        Ok(resp) => {
            return (
                Vec::new(),
                Some(format!("拉取技能同步信封返回 HTTP {}", resp.status())),
            );
        }
        Err(err) => {
            return (Vec::new(), Some(format!("拉取技能同步信封失败: {err}")));
        }
    }

    let (pending, mut last_err) = download_missing_skill_bundles(client, cfg, skill_engine).await;
    if apply_projection && (updated_env || !pending.is_empty() || force_full) {
        if let Err(err) = skill_engine.preview_or_apply(true) {
            last_err = Some(format!("技能投影应用失败: {err}"));
        }
    }
    (pending, last_err)
}

/// 扫描本机技能投影状态并上报至服务端 `/api/v2/skills/report`（携带真实 `config_hash`、`pending_bundles` 与 `last_error`）。
pub async fn report_skills_once(
    client: &reqwest::Client,
    cfg: &MonitorConfig,
    skill_engine: &LocalSkillProjectionEngine,
    pending_bundles: Vec<String>,
    last_error: Option<String>,
) {
    let base = cfg.server_url.trim().trim_end_matches('/');
    let key = cfg.key.trim();
    if base.is_empty() || key.is_empty() || cfg.machine_id.trim().is_empty() {
        return;
    }

    let Ok(scan) = skill_engine.scan_targets(true, true, true) else {
        return;
    };
    let env_snap = skill_engine.envelope_snapshot();
    let config_version = env_snap.version;
    let config_hash = Some(env_snap.config_hash).filter(|h| !h.trim().is_empty());

    let managed_count: usize = scan.clients.iter().map(|c| c.managed_count).sum();
    let unmanaged_count: usize = scan.clients.iter().map(|c| c.unmanaged_count).sum();
    let conflict_count = scan.conflicts.len();
    let sync_state = if last_error.is_some() || !pending_bundles.is_empty() {
        SkillSyncState::Error
    } else if conflict_count > 0 {
        SkillSyncState::Conflict
    } else {
        SkillSyncState::Synced
    };
    let now_ms = now_timestamp_ms();
    let report = SkillReportRequest {
        machine_id: cfg.machine_id.clone(),
        machine_name: Some(cfg.machine_name.clone()),
        platform: Some(cfg.platform.clone()),
        reported_at_ms: now_ms,
        status: SkillMachineStatus {
            machine_id: cfg.machine_id.clone(),
            machine_name: Some(cfg.machine_name.clone()),
            platform: Some(cfg.platform.clone()),
            online: true,
            sync_state,
            config_version,
            config_hash,
            central_store_dir: scan.central_store_dir,
            managed_skill_count: managed_count,
            deployed_count: managed_count,
            unmanaged_count,
            conflict_count,
            snapshot_count: skill_engine
                .list_snapshots()
                .map_or(0, |r| r.items.len()),
            pending_bundles,
            clients: scan.clients,
            universal_dir: scan.universal_dir.map(Box::new),
            conflicts: scan.conflicts,
            last_error,
            last_synced_at_ms: Some(now_ms),
            updated_at_ms: now_ms,
        },
    };

    let skill_report_url = format!("{base}{API_V2_PREFIX}/skills/report");
    if let Err(err) = client
        .post(&skill_report_url)
        .headers(build_api_auth_headers(key))
        .json(&report)
        .send()
        .await
    {
        tracing::debug!(error = %err, "上报技能投影状态失败");
    }
}

/// 统一承载全部 23 条 `mcp_*` 与 9 条 `skill_*` 远端命令的采集端执行器。
pub struct RemoteOpsHandler {
    cfg: SharedMonitorConfig,
    mcp_runtime: Option<Arc<McpGatewayRuntime>>,
    skill_engine: SharedSkillEngine,
    skills_enabled: bool,
    http_client: reqwest::Client,
    mcp_wake_tx: mpsc::Sender<()>,
    skill_wake_tx: mpsc::Sender<()>,
    mcp_data_dir: PathBuf,
    scan_cache: Arc<ScanSnapshotCache>,
}

impl RemoteOpsHandler {
    pub fn new(
        cfg: SharedMonitorConfig,
        mcp_runtime: Option<Arc<McpGatewayRuntime>>,
        skill_engine: SharedSkillEngine,
        skills_enabled: bool,
        mcp_wake_tx: mpsc::Sender<()>,
        skill_wake_tx: mpsc::Sender<()>,
        mcp_data_dir: PathBuf,
    ) -> Self {
        let http_client = reqwest::Client::builder()
            .timeout(Duration::from_secs(45))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        let scan_cache = Arc::new(ScanSnapshotCache::load(&mcp_data_dir));
        Self {
            cfg,
            mcp_runtime,
            skill_engine,
            skills_enabled,
            http_client,
            mcp_wake_tx,
            skill_wake_tx,
            mcp_data_dir,
            scan_cache,
        }
    }

    /// 后台预扫一次 MCP 客户端与技能目录并写入持久化缓存，不影响前台命令响应。
    pub async fn prescan_once(&self) {
        if let Some(ref rt) = self.mcp_runtime {
            let mgr = self.build_dialect_manager(rt);
            let cache = Arc::clone(&self.scan_cache);
            let key = mcp_scan_cache_key(true);
            if let Ok(Ok(res)) = tokio::task::spawn_blocking(move || mgr.scan_clients(true)).await {
                if let Ok(json) = serde_json::to_string(&res) {
                    cache.store_mcp(key, json, now_timestamp_ms());
                }
            }
        }
        if self.skills_enabled {
            let eng = self.skill_engine();
            let opts = SkillScanOptions::default();
            let cache = Arc::clone(&self.scan_cache);
            let key = skill_scan_cache_key(&opts);
            if let Ok(Ok(res)) =
                tokio::task::spawn_blocking(move || eng.scan_targets_with_options(&opts)).await
            {
                if let Some(json) = marshal_bounded_skill_scan(res) {
                    cache.store_skill(key, json, now_timestamp_ms());
                }
            }
        }
    }

    fn read_cfg(&self) -> MonitorConfig {
        self.cfg.read().map(|g| g.clone()).unwrap_or_default()
    }

    fn skill_engine(&self) -> Arc<LocalSkillProjectionEngine> {
        let cfg = self.read_cfg();
        ensure_skill_engine(&self.skill_engine, &cfg)
    }

    fn build_dialect_manager(&self, rt: &McpGatewayRuntime) -> LocalClientDialectManager {
        let eff = rt.effective_config();
        let tok = rt
            .default_entry_token()
            .and_then(|t| t.token)
            .unwrap_or_default();
        let enabled_upstreams: Vec<String> = eff
            .upstreams
            .values()
            .filter(|ru| ru.def.enabled)
            .map(|ru| ru.def.id.clone())
            .collect();
        let project_roots: Vec<String> = eff
            .project_roots
            .values()
            .filter(|p| !p.trim().is_empty())
            .cloned()
            .collect();

        let mut mgr = LocalClientDialectManager::new(
            ClientEnv::detect(),
            self.mcp_data_dir.join("snapshots"),
            self.read_cfg().machine_id,
            rt.endpoint_url(),
            tok,
        );
        mgr.enabled_upstreams = enabled_upstreams;
        mgr.project_roots = project_roots;
        mgr
    }

    fn resolve_entry_token(
        &self,
        rt: &McpGatewayRuntime,
        token_id: Option<&str>,
    ) -> Result<String, String> {
        if let Some(want) = token_id.map(str::trim).filter(|s| !s.is_empty()) {
            for t in rt.entry_tokens() {
                if t.id == want || t.name.eq_ignore_ascii_case(want) {
                    if let Some(val) = t.token.filter(|s| !s.trim().is_empty()) {
                        return Ok(val);
                    }
                    return Err(format!("entry token {want:?} has empty secret value"));
                }
            }
            return Err(format!("entry token {want:?} not found on this device"));
        }
        rt.default_entry_token()
            .and_then(|t| t.token)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| String::from("no entry token available on this device"))
    }

    fn build_setup_request(
        &self,
        rt: &McpGatewayRuntime,
        mp: &McpCommandPayload,
        redact_preview: bool,
    ) -> Result<SetupRequest, String> {
        let eff = rt.effective_config();
        let client = mp
            .client
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| String::from("client is required"))?
            .to_owned();
        let token = self.resolve_entry_token(rt, mp.token_id.as_deref())?;
        let server_key = mp
            .server_key
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| {
                if eff.server_key.trim().is_empty() {
                    String::from(MCP_DEFAULT_SERVER_KEY)
                } else {
                    eff.server_key.clone()
                }
            });
        let mut gateway_url = rt.endpoint_url();
        if let Some(pid) = mp
            .project_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Ok(mut u) = Url::parse(&gateway_url) {
                u.query_pairs_mut().append_pair("project", pid);
                gateway_url = u.to_string();
            }
        }
        let enabled_upstreams: Vec<String> = eff
            .upstreams
            .values()
            .filter(|ru| ru.def.enabled)
            .map(|ru| ru.def.id.clone())
            .collect();

        Ok(SetupRequest {
            client,
            target_path: mp.target_path.clone().filter(|s| !s.trim().is_empty()),
            gateway_url,
            token,
            server_key,
            archive_old_mcps: mp.archive_old_mcps,
            archive_keys: mp.archive_keys.clone(),
            enabled_upstreams,
            expected_sha256: mp.expected_sha256.clone().filter(|s| !s.trim().is_empty()),
            redact_preview,
            max_content_bytes: Some(MAX_COMMAND_TEXT_BYTES),
        })
    }

    async fn execute_mcp_command(
        &self,
        cmd: &MachineCommand,
        machine_id: String,
    ) -> CommandResultRequest {
        let mp = cmd.payload.mcp.clone().unwrap_or_default();

        // 代理探测与代理测试不依赖本地 MCP 监听启动状态，可直接执行。
        match cmd.command_type {
            CommandType::McpDetectProxy => {
                let info = tokio::task::spawn_blocking(detect_system_proxy)
                    .await
                    .unwrap_or_default();
                return ok_cmd_result(machine_id, serde_json::to_string(&info).ok());
            }
            CommandType::McpTestProxy => {
                let fallback_proxy = self.mcp_runtime.as_ref().map(|rt| {
                    let p = &rt.effective_config().proxy;
                    McpProxyConfig {
                        mode: p.mode,
                        url: p.url.clone(),
                        no_proxy: p.no_proxy.clone(),
                    }
                });
                let effective_proxy = mp.proxy.as_ref().or(fallback_proxy.as_ref());
                let res = test_proxy(effective_proxy, mp.test_url.as_deref()).await;
                return ok_cmd_result(machine_id, serde_json::to_string(&res).ok());
            }
            _ => {}
        }

        let Some(ref rt) = self.mcp_runtime else {
            return err_cmd_result(
                machine_id,
                String::from("mcp gateway runtime is not enabled on this monitor"),
            );
        };
        let cfg = self.read_cfg();

        match cmd.command_type {
            CommandType::McpSyncConfig => {
                let mut ver = rt.effective_config().version;
                match sync_mcp_once(&self.http_client, &cfg, rt, &self.mcp_data_dir, &mut ver, true)
                    .await
                {
                    Ok(summary_opt) => {
                        if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                        let summary = summary_opt.unwrap_or_else(|| rt.machine_summary());
                        ok_cmd_result(machine_id, serde_json::to_string(&summary).ok())
                    }
                    Err(err) => err_cmd_result(machine_id, rt.redactor().redact_error_text(&err)),
                }
            }
            CommandType::McpGetStatus => {
                let (report, _) = rt.build_report_request_peek();
                ok_cmd_result(machine_id, serde_json::to_string(&report).ok())
            }
            CommandType::McpScanClients => {
                let (include_candidates, force) = cmd
                    .payload
                    .mcp
                    .as_ref()
                    .map_or((true, false), |p| (p.include_candidates, p.force));
                let cache_key = mcp_scan_cache_key(include_candidates);
                let now_ms = now_timestamp_ms();
                if !force {
                    match self.scan_cache.lookup_mcp(&cache_key, now_ms) {
                        CacheLookup::Fresh(json) => {
                            return ok_cmd_result(machine_id, Some(json));
                        }
                        CacheLookup::Stale(json) => {
                            let mgr = self.build_dialect_manager(rt);
                            let cache = Arc::clone(&self.scan_cache);
                            let key_bg = cache_key.clone();
                            tokio::task::spawn_blocking(move || {
                                if let Ok(res) = mgr.scan_clients(include_candidates) {
                                    if let Ok(fresh_json) = serde_json::to_string(&res) {
                                        cache.store_mcp(key_bg, fresh_json, now_timestamp_ms());
                                    }
                                }
                            });
                            return ok_cmd_result(machine_id, Some(json));
                        }
                        CacheLookup::Miss => {}
                    }
                }
                let mgr = self.build_dialect_manager(rt);
                match tokio::task::spawn_blocking(move || mgr.scan_clients(include_candidates))
                    .await
                {
                    Ok(Ok(res)) => {
                        let json = serde_json::to_string(&res).ok();
                        if let Some(ref payload) = json {
                            self.scan_cache
                                .store_mcp(cache_key, payload.clone(), now_timestamp_ms());
                        }
                        if let Err(_full) = self.mcp_wake_tx.try_send(()) {}
                        ok_cmd_result(machine_id, json)
                    }
                    Ok(Err(err)) => {
                        err_cmd_result(machine_id, rt.redactor().redact_error_text(&err.to_string()))
                    }
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpPreviewClient => {
                let req = match self.build_setup_request(rt, &mp, true) {
                    Ok(r) => r,
                    Err(err) => return err_cmd_result(machine_id, err),
                };
                let mgr = self.build_dialect_manager(rt);
                let redactor = rt.redactor();
                match tokio::task::spawn_blocking(move || mgr.preview_with_request(&req)).await {
                    Ok(Ok(mut res)) => {
                        bound_preview_fields(&mut res, &redactor);
                        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
                    }
                    Ok(Err(err)) => {
                        err_cmd_result(machine_id, redactor.redact_error_text(&err.to_string()))
                    }
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpApplyClient => {
                let req = match self.build_setup_request(rt, &mp, false) {
                    Ok(r) => r,
                    Err(err) => return err_cmd_result(machine_id, err),
                };
                let mgr = self.build_dialect_manager(rt);
                match tokio::task::spawn_blocking(move || mgr.apply_with_request(&req)).await {
                    Ok(Ok(res)) => {
                        self.scan_cache.invalidate_mcp();
                        if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
                    }
                    Ok(Err(err)) => {
                        err_cmd_result(machine_id, rt.redactor().redact_error_text(&err.to_string()))
                    }
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpUnapplyClient => {
                let client_id = mp
                    .client
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                let Some(cid) = client_id else {
                    return err_cmd_result(machine_id, String::from("client is required"));
                };
                let eff = rt.effective_config();
                let server_key = mp
                    .server_key
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&eff.server_key)
                    .to_owned();
                let target_path = mp.target_path.clone().filter(|s| !s.trim().is_empty());
                let mgr = self.build_dialect_manager(rt);
                match tokio::task::spawn_blocking(move || {
                    mgr.unapply_client(&cid, target_path.as_deref(), &server_key)
                })
                .await
                {
                    Ok(Ok(res)) => {
                        if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
                    }
                    Ok(Err(err)) => {
                        err_cmd_result(machine_id, rt.redactor().redact_error_text(&err.to_string()))
                    }
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpListSnapshots => {
                let mgr = self.build_dialect_manager(rt);
                let filter = mp.client.clone().filter(|s| !s.trim().is_empty());
                match tokio::task::spawn_blocking(move || mgr.list_snapshots(filter.as_deref()))
                    .await
                {
                    Ok(Ok(items)) => ok_cmd_result(
                        machine_id,
                        serde_json::to_string(&McpClientSnapshotsResult { items }).ok(),
                    ),
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpGetSnapshot => {
                let Some(sid) = mp
                    .snapshot_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                else {
                    return err_cmd_result(machine_id, String::from("snapshot_id is required"));
                };
                let mgr = self.build_dialect_manager(rt);
                let redactor = rt.redactor();
                match tokio::task::spawn_blocking(move || mgr.get_snapshot(&sid)).await {
                    Ok(Ok(mut content)) => {
                        if !content.binary {
                            content.snapshot_content =
                                mcp_gateway::redact::redact_config_text(&content.snapshot_content);
                            content.current_content =
                                mcp_gateway::redact::redact_config_text(&content.current_content);
                            content.restored_preview_content =
                                mcp_gateway::redact::redact_config_text(
                                    &content.restored_preview_content,
                                );
                        }
                        let (s1, t1) = {
                            let (s, t) = truncate_utf8_bytes(
                                &content.snapshot_content,
                                MAX_COMMAND_TEXT_BYTES,
                            );
                            (s.to_owned(), t)
                        };
                        let (s2, t2) = {
                            let (s, t) = truncate_utf8_bytes(
                                &content.current_content,
                                MAX_COMMAND_TEXT_BYTES,
                            );
                            (s.to_owned(), t)
                        };
                        let (s3, t3) = {
                            let (s, t) = truncate_utf8_bytes(
                                &content.restored_preview_content,
                                MAX_COMMAND_TEXT_BYTES,
                            );
                            (s.to_owned(), t)
                        };
                        content.snapshot_content = s1;
                        content.current_content = s2;
                        content.restored_preview_content = s3;
                        if t1 || t2 || t3 {
                            content.truncated = true;
                        }
                        ok_cmd_result(machine_id, serde_json::to_string(&content).ok())
                    }
                    Ok(Err(err)) => {
                        err_cmd_result(machine_id, redactor.redact_error_text(&err.to_string()))
                    }
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpRestoreSnapshot => {
                let Some(sid) = mp
                    .snapshot_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                else {
                    return err_cmd_result(machine_id, String::from("snapshot_id is required"));
                };
                let exp = mp.expected_sha256.clone().filter(|s| !s.trim().is_empty());
                let mgr = self.build_dialect_manager(rt);
                match tokio::task::spawn_blocking(move || {
                    mgr.restore_snapshot_detailed(&sid, exp.as_deref())
                })
                .await
                {
                    Ok(Ok(res)) => {
                        if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
                    }
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpDeleteSnapshots => {
                let mgr = self.build_dialect_manager(rt);
                let sid = mp.snapshot_id.clone().filter(|s| !s.trim().is_empty());
                let client = mp.client.clone().filter(|s| !s.trim().is_empty());
                let keep = mp.keep_latest;
                match tokio::task::spawn_blocking(move || {
                    mgr.delete_snapshots(sid.as_deref(), client.as_deref(), keep)
                })
                .await
                {
                    Ok(Ok(res)) => ok_cmd_result(machine_id, serde_json::to_string(&res).ok()),
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::McpImportClients => {
                if mp.imports.is_empty() {
                    return err_cmd_result(machine_id, String::from("imports selection is required"));
                }
                let eff = rt.effective_config();
                let scan_opts = ScanOptions {
                    machine_id: cfg.machine_id.clone(),
                    gateway_url: rt.endpoint_url(),
                    server_key: eff.server_key.clone(),
                    include_user_files: true,
                    include_candidates: true,
                    project_roots: eff.project_roots.values().cloned().collect(),
                    enabled_upstreams: eff
                        .upstreams
                        .values()
                        .filter(|ru| ru.def.enabled)
                        .map(|ru| ru.def.id.clone())
                        .collect(),
                    existing_global_ids: eff.global_upstreams.keys().cloned().collect(),
                    existing_device_ids: eff
                        .upstreams
                        .values()
                        .filter(|ru| ru.local_only)
                        .map(|ru| ru.def.id.clone())
                        .collect(),
                };
                let selections = mp.imports.clone();
                let built = tokio::task::spawn_blocking(move || {
                    build_import_commit(&ClientEnv::detect(), &scan_opts, &selections)
                })
                .await;
                let (commit_req, build_warnings) = match built {
                    Ok(Ok(pair)) => pair,
                    Ok(Err(err)) => {
                        return err_cmd_result(
                            machine_id,
                            rt.redactor().redact_error_text(&err.to_string()),
                        );
                    }
                    Err(err) => return err_cmd_result(machine_id, err.to_string()),
                };

                let base = cfg.server_url.trim().trim_end_matches('/');
                let url = format!("{base}{API_V2_PREFIX}/mcp/import/commit");
                let resp = match self
                    .http_client
                    .post(&url)
                    .headers(build_api_auth_headers(&cfg.key))
                    .json(&commit_req)
                    .send()
                    .await
                {
                    Ok(r) => r,
                    Err(err) => {
                        return err_cmd_result(
                            machine_id,
                            format!("commit mcp import failed: {err}"),
                        );
                    }
                };
                if !resp.status().is_success() {
                    let st = resp.status();
                    let body = resp.text().await.unwrap_or_default();
                    return err_cmd_result(
                        machine_id,
                        format!("commit mcp import HTTP {st}: {}", body.trim()),
                    );
                }
                let mut import_res: McpClientImportResult = match resp.json().await {
                    Ok(r) => r,
                    Err(err) => {
                        return err_cmd_result(
                            machine_id,
                            format!("decode mcp import response: {err}"),
                        );
                    }
                };
                import_res.warnings.extend(build_warnings);

                let mut ver = eff.version;
                if let Err(err) =
                    sync_mcp_once(&self.http_client, &cfg, rt, &self.mcp_data_dir, &mut ver, true)
                        .await
                {
                    import_res
                        .warnings
                        .push(format!("post-import sync warning: {err}"));
                }
                if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                ok_cmd_result(machine_id, serde_json::to_string(&import_res).ok())
            }
            CommandType::McpTestUpstream => {
                let sid = resolve_mcp_service_id(&mp);
                if sid.is_empty() {
                    return err_cmd_result(
                        machine_id,
                        String::from("service_id or upstream_id is required"),
                    );
                }
                let timeout = clamp_cmd_timeout(mp.timeout_sec);
                let res = rt.test_upstream(&sid, timeout).await;
                if let Err(_full) = self.mcp_wake_tx.try_send(()) {}
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpTestTool => {
                let tool_name = mp
                    .tool_name
                    .as_deref()
                    .map(str::trim)
                    .unwrap_or("")
                    .to_owned();
                if tool_name.is_empty() {
                    return err_cmd_result(machine_id, String::from("tool_name is required"));
                }
                let mut res = rt
                    .test_tool(ToolTestRequest {
                        service_id: mp.service_id,
                        scope: mp.scope,
                        upstream_id: mp.upstream_id,
                        tool_name,
                        arguments: mp.arguments,
                        project_id: mp.project_id,
                        client_kind: mp.client_kind,
                        dry_run: mp.dry_run,
                        timeout: clamp_cmd_timeout(mp.timeout_sec),
                    })
                    .await;
                bound_tool_test_result(&mut res);
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpReplayCall => {
                let Some(call_id) = mp
                    .call_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return err_cmd_result(machine_id, String::from("call_id is required"));
                };
                let mut res = rt
                    .replay_call(call_id, mp.arguments, clamp_cmd_timeout(mp.timeout_sec))
                    .await;
                bound_tool_test_result(&mut res);
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpGetCallDetail => {
                let Some(call_id) = mp
                    .call_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return err_cmd_result(machine_id, String::from("call_id is required"));
                };
                let Some(mut detail) = rt.get_call_detail(call_id) else {
                    return err_cmd_result(
                        machine_id,
                        format!("call detail {call_id:?} not found"),
                    );
                };
                if let Some(req_s) = detail.request_json.take() {
                    let (cut, t) = truncate_utf8_bytes(&req_s, MAX_COMMAND_TEXT_BYTES);
                    detail.request_json = Some(cut.to_owned());
                    if t {
                        detail.request_truncated = true;
                    }
                }
                if let Some(resp_s) = detail.response_json.take() {
                    let (cut, t) = truncate_utf8_bytes(&resp_s, MAX_COMMAND_TEXT_BYTES);
                    detail.response_json = Some(cut.to_owned());
                    if t {
                        detail.response_truncated = true;
                    }
                }
                ok_cmd_result(machine_id, serde_json::to_string(&detail).ok())
            }
            CommandType::McpGetServiceLogs => {
                let sid = resolve_mcp_service_id(&mp);
                if sid.is_empty() {
                    return err_cmd_result(machine_id, String::from("service_id is required"));
                }
                let lines = mp.log_lines.unwrap_or(200).clamp(1, 1000);
                let res = rt.get_service_logs(&sid, lines);
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpClearServiceLogs => {
                let sid = resolve_mcp_service_id(&mp);
                if sid.is_empty() {
                    return err_cmd_result(machine_id, String::from("service_id is required"));
                }
                rt.clear_service_logs(&sid);
                ok_cmd_result(
                    machine_id,
                    serde_json::to_string(&serde_json::json!({
                        "ok": true,
                        "service_id": sid,
                    }))
                    .ok(),
                )
            }
            CommandType::McpWakeService => {
                let sid = resolve_mcp_service_id(&mp);
                if sid.is_empty() {
                    return err_cmd_result(machine_id, String::from("service_id is required"));
                }
                let res = rt.wake_service(&sid).await;
                if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpSleepService => {
                let sid = resolve_mcp_service_id(&mp);
                if sid.is_empty() {
                    return err_cmd_result(machine_id, String::from("service_id is required"));
                }
                let res = rt.sleep_service(&sid).await;
                if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpSleepAllServices => {
                let res = rt.sleep_all_action(mp.include_always_on).await;
                if let Err(err) = report_mcp_once(&self.http_client, &cfg, rt).await {
    tracing::debug!(error = %err, "命令执行后上报 MCP 状态失败");
}
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            CommandType::McpFlushPrefixCache => {
                let filter = (!mp.session_ids.is_empty()).then_some(mp.session_ids.as_slice());
                let res = rt.flush_prefix_cache_result(filter);
                ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
            }
            _ => err_cmd_result(
                machine_id,
                format!("unsupported mcp command: {:?}", cmd.command_type),
            ),
        }
    }

    async fn execute_skill_command(
        &self,
        cmd: &MachineCommand,
        machine_id: String,
    ) -> CommandResultRequest {
        let has_payload = cmd.payload.skill.is_some();
        let sp = cmd.payload.skill.clone().unwrap_or_default();
        let cfg = self.read_cfg();

        match cmd.command_type {
            CommandType::SkillScan => {
                let mut include_orca = true;
                let mut include_wsl = true;
                let mut include_projects = true;
                let mut include_unmanaged = true;
                let mut skip_candidates = false;
                if has_payload {
                    include_orca = sp.include_orca;
                    include_wsl = sp.include_wsl;
                    include_projects = sp.include_project_skills;
                    include_unmanaged = sp.include_unmanaged;
                    skip_candidates = sp.skip_candidates;
                    if !include_orca && !include_wsl && !include_projects {
                        include_orca = true;
                        include_wsl = true;
                        include_projects = true;
                    }
                }
                if sp
                    .project_id
                    .as_deref()
                    .is_some_and(|p| !p.trim().is_empty())
                {
                    include_projects = true;
                }
                let opts = SkillScanOptions {
                    include_orca,
                    include_wsl,
                    include_projects,
                    include_unmanaged,
                    skip_candidates,
                    client_id: sp.client_id.clone().filter(|s| !s.trim().is_empty()),
                    project_id: sp.project_id.clone().filter(|s| !s.trim().is_empty()),
                };
                let force = has_payload && sp.force;
                let cache_key = skill_scan_cache_key(&opts);
                let now_ms = now_timestamp_ms();
                if !force {
                    match self.scan_cache.lookup_skill(&cache_key, now_ms) {
                        CacheLookup::Fresh(json) => {
                            return ok_cmd_result(machine_id, Some(json));
                        }
                        CacheLookup::Stale(json) => {
                            let eng = self.skill_engine();
                            let cache = Arc::clone(&self.scan_cache);
                            let key_bg = cache_key.clone();
                            let opts_bg = opts.clone();
                            tokio::task::spawn_blocking(move || {
                                if let Ok(res) = eng.scan_targets_with_options(&opts_bg) {
                                    if let Some(fresh_json) = marshal_bounded_skill_scan(res) {
                                        cache.store_skill(key_bg, fresh_json, now_timestamp_ms());
                                    }
                                }
                            });
                            return ok_cmd_result(machine_id, Some(json));
                        }
                        CacheLookup::Miss => {}
                    }
                }
                let eng = self.skill_engine();
                match tokio::task::spawn_blocking(move || eng.scan_targets_with_options(&opts))
                    .await
                {
                    Ok(Ok(res)) => {
                        let json = marshal_bounded_skill_scan(res);
                        if let Some(ref payload) = json {
                            self.scan_cache
                                .store_skill(cache_key, payload.clone(), now_timestamp_ms());
                        }
                        ok_cmd_result(machine_id, json)
                    }
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::SkillImportCommit => {
                self.scan_cache.invalidate_skill();
                self.execute_skill_import_commit(*sp, cfg, machine_id).await
            }
            CommandType::SkillPreviewApply => {
                let env_snap = self.skill_engine().envelope_snapshot();
                let mut ver = env_snap.version;
                let need_sync = sp.apply
                    || sp.target_version.is_some_and(|tv| tv > ver)
                    || (ver == 0 && env_snap.skills.is_empty());
                let (pending, sync_err) = if need_sync {
                    sync_skills_once(
                        &self.http_client,
                        &cfg,
                        &self.skill_engine(),
                        &mut ver,
                        true,
                        false,
                    )
                    .await
                } else {
                    (Vec::new(), None)
                };
                let apply_flag = sp.apply;
                let eng = self.skill_engine();
                let out = tokio::task::spawn_blocking(move || eng.preview_or_apply(apply_flag))
                    .await;
                match out {
                    Ok(Ok(res)) => {
                        if apply_flag {
                            self.scan_cache.invalidate_skill();
                            report_skills_once(
                                &self.http_client,
                                &cfg,
                                &self.skill_engine(),
                                pending,
                                sync_err,
                            )
                            .await;
                        }
                        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
                    }
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::SkillFetchSource => {
                self.execute_skill_fetch_source(*sp, cfg, machine_id).await
            }
            CommandType::SkillReadFile => {
                let rel = sp
                    .relative_path
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("SKILL.md")
                    .to_owned();
                let max_bytes = sp.max_bytes.unwrap_or(MAX_COMMAND_TEXT_BYTES).min(MAX_COMMAND_TEXT_BYTES);
                let eng = self.skill_engine();
                let skill_id = sp.skill_id.clone().filter(|s| !s.trim().is_empty());
                let skill_slug = sp.skill_slug.clone().filter(|s| !s.trim().is_empty());
                let client_id = sp.client_id.clone().filter(|s| !s.trim().is_empty());
                let target_path = sp.target_path.clone().filter(|s| !s.trim().is_empty());
                match tokio::task::spawn_blocking(move || {
                    eng.read_skill_file_with_target(
                        skill_id.as_deref(),
                        skill_slug.as_deref(),
                        client_id.as_deref(),
                        target_path.as_deref(),
                        &rel,
                        max_bytes,
                    )
                })
                .await
                {
                    Ok(Ok(res)) => ok_cmd_result(machine_id, serde_json::to_string(&res).ok()),
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::SkillResolveConflict => {
                self.scan_cache.invalidate_skill();
                self.execute_skill_resolve_conflict(*sp, cfg, machine_id).await
            }
            CommandType::SkillCheckUpdates => {
                self.execute_skill_check_updates(*sp, machine_id).await
            }
            CommandType::SkillListSnapshots => {
                let eng = self.skill_engine();
                let slug = sp.skill_slug.clone().filter(|s| !s.trim().is_empty());
                let client = sp.client_id.clone().filter(|s| !s.trim().is_empty());
                match tokio::task::spawn_blocking(move || {
                    eng.list_snapshots_filtered(slug.as_deref(), client.as_deref())
                })
                .await
                {
                    Ok(Ok(res)) => ok_cmd_result(machine_id, serde_json::to_string(&res).ok()),
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::SkillRestoreSnapshot => {
                let Some(snapshot_id) = sp
                    .snapshot_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                else {
                    return err_cmd_result(machine_id, String::from("snapshot_id is required"));
                };
                let exp = sp
                    .expected_tree_sha256
                    .clone()
                    .filter(|s| !s.trim().is_empty());
                let eng = self.skill_engine();
                match tokio::task::spawn_blocking(move || {
                    eng.restore_snapshot(&snapshot_id, exp.as_deref())
                })
                .await
                {
                    Ok(Ok(res)) => {
                        report_skills_once(&self.http_client, &cfg, &self.skill_engine(), Vec::new(), None)
                            .await;
                        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
                    }
                    Ok(Err(err)) => err_cmd_result(machine_id, err.to_string()),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            _ => err_cmd_result(
                machine_id,
                format!("unsupported skill command: {:?}", cmd.command_type),
            ),
        }
    }

    async fn execute_skill_import_commit(
        &self,
        sp: SkillCommandPayload,
        cfg: MonitorConfig,
        machine_id: String,
    ) -> CommandResultRequest {
        if sp.imports.is_empty() {
            return err_cmd_result(machine_id, String::from("imports selection is required"));
        }
        let base = cfg.server_url.trim().trim_end_matches('/');
        let key = cfg.key.trim();
        if base.is_empty() || key.is_empty() {
            return err_cmd_result(machine_id, String::from("server_url or key not configured"));
        }

        let env_snap = self.skill_engine().envelope_snapshot();
        let settings = env_snap.settings.clone();
        let bundle_opts = BundleOptions {
            max_uncompressed_bytes: if settings.max_bundle_uncompressed_bytes > 0 {
                settings.max_bundle_uncompressed_bytes
            } else {
                BundleOptions::default().max_uncompressed_bytes
            },
            max_file_count: if settings.max_bundle_file_count > 0 {
                settings.max_bundle_file_count
            } else {
                BundleOptions::default().max_file_count
            },
            ..BundleOptions::default()
        };

        let mut commit_items: Vec<SkillImportCommitItem> = Vec::new();
        let mut local_packed: BTreeMap<String, (Vec<u8>, String, Vec<String>, bool)> =
            BTreeMap::new();
        let mut early_results: Vec<SkillImportItemResult> = Vec::new();
        let mut warnings: Vec<String> = Vec::new();
        let mut uploaded_bundles = 0usize;
        let now_ms = now_timestamp_ms();
        let auth_headers = build_api_auth_headers(key);

        for sel in &sp.imports {
            let slug = sel.slug.trim().to_ascii_lowercase();
            if !is_valid_skill_slug(&slug) {
                early_results.push(SkillImportItemResult {
                    candidate_id: Some(sel.candidate_id.clone()),
                    slug,
                    skill_id: None,
                    scope: Some(sel.scope),
                    status: SkillImportItemStatus::Failed,
                    relinked: 0,
                    reason: Some(String::from("invalid skill slug")),
                    warnings: Vec::new(),
                });
                continue;
            }
            let src_path = PathBuf::from(sel.source_path.trim());
            if !src_path.is_dir() {
                early_results.push(SkillImportItemResult {
                    candidate_id: Some(sel.candidate_id.clone()),
                    slug,
                    skill_id: None,
                    scope: Some(sel.scope),
                    status: SkillImportItemStatus::Failed,
                    relinked: 0,
                    reason: Some(format!("source directory not found: {}", src_path.display())),
                    warnings: Vec::new(),
                });
                continue;
            }

            let origin = SkillOrigin {
                kind: SkillSourceKind::ScanImport,
                raw_input: Some(sel.source_path.clone()),
                fetcher_machine_id: Some(machine_id.clone()),
                ..SkillOrigin::default()
            };
            let opts_clone = bundle_opts.clone();
            let slug_clone = slug.clone();
            let preview_res = tokio::task::spawn_blocking(move || {
                preview_directory_with_bytes(&src_path, origin, &opts_clone, &[&slug_clone])
            })
            .await;

            let (preview, packed_bytes) = match preview_res {
                Ok(Ok(pair)) => pair,
                Ok(Err(err)) => {
                    early_results.push(SkillImportItemResult {
                        candidate_id: Some(sel.candidate_id.clone()),
                        slug,
                        skill_id: None,
                        scope: Some(sel.scope),
                        status: SkillImportItemStatus::Failed,
                        relinked: 0,
                        reason: Some(err.to_string()),
                        warnings: Vec::new(),
                    });
                    continue;
                }
                Err(err) => {
                    early_results.push(SkillImportItemResult {
                        candidate_id: Some(sel.candidate_id.clone()),
                        slug,
                        skill_id: None,
                        scope: Some(sel.scope),
                        status: SkillImportItemStatus::Failed,
                        relinked: 0,
                        reason: Some(err.to_string()),
                        warnings: Vec::new(),
                    });
                    continue;
                }
            };

            let allow_hr = sel.allow_high_risk || sp.allow_high_risk;
            let is_hr = preview.audit.risk_level == SkillAuditSeverity::High
                || preview.audit.blocked_by_default
                || preview.audit.high_count > 0;
            if is_hr && settings.block_high_risk_by_default && !allow_hr {
                early_results.push(SkillImportItemResult {
                    candidate_id: Some(sel.candidate_id.clone()),
                    slug,
                    skill_id: None,
                    scope: Some(sel.scope),
                    status: SkillImportItemStatus::BlockedHighRisk,
                    relinked: 0,
                    reason: Some(String::from("high-risk skill blocked without allow_high_risk")),
                    warnings: preview.warnings,
                });
                continue;
            }

            let bundle_sha = preview.bundle.sha256.clone();
            let upload_url = format!("{base}{API_V2_PREFIX}/skills/bundles/{bundle_sha}");
            let up_resp = self
                .http_client
                .post(&upload_url)
                .headers(auth_headers.clone())
                .header(CONTENT_TYPE, "application/gzip")
                .body(packed_bytes.clone())
                .send()
                .await;
            match up_resp {
                Ok(r) if r.status().is_success() => {
                    uploaded_bundles += 1;
                }
                Ok(r) => {
                    let st = r.status();
                    let body = r.text().await.unwrap_or_default();
                    early_results.push(SkillImportItemResult {
                        candidate_id: Some(sel.candidate_id.clone()),
                        slug,
                        skill_id: None,
                        scope: Some(sel.scope),
                        status: SkillImportItemStatus::Failed,
                        relinked: 0,
                        reason: Some(format!("upload bundle HTTP {st}: {}", body.trim())),
                        warnings: Vec::new(),
                    });
                    continue;
                }
                Err(err) => {
                    early_results.push(SkillImportItemResult {
                        candidate_id: Some(sel.candidate_id.clone()),
                        slug,
                        skill_id: None,
                        scope: Some(sel.scope),
                        status: SkillImportItemStatus::Failed,
                        relinked: 0,
                        reason: Some(format!("upload bundle failed: {err}")),
                        warnings: Vec::new(),
                    });
                    continue;
                }
            }

            let mut audit = preview.audit;
            if is_hr && allow_hr {
                audit.acknowledged = true;
                audit.acknowledged_at_ms = Some(now_ms);
            }

            let skill_id = format!("sk_{slug}_{now_ms}");
            let record = SkillRecord {
                id: skill_id.clone(),
                slug: slug.clone(),
                name: if preview.name.trim().is_empty() {
                    slug.clone()
                } else {
                    preview.name
                },
                description: preview.description,
                license: preview.license,
                compatibility: preview.compatibility,
                allowed_tools: preview.allowed_tools,
                metadata: preview.metadata,
                extensions: preview.extensions,
                scope: sel.scope,
                machine_id: match sel.scope {
                    SkillScope::DeviceLocal => Some(machine_id.clone()),
                    _ => None,
                },
                project_id: sel.project_id.clone(),
                tags: sel.tags.clone(),
                deploy_mode: None,
                enabled: true,
                bundle_sha256: Some(bundle_sha.clone()),
                tree_sha256: preview.bundle.tree_sha256.clone(),
                version: None,
                file_count: preview.bundle.file_count,
                total_bytes: preview.bundle.uncompressed_bytes,
                files: preview.bundle.files,
                origin: preview.origin,
                audit,
                update_available: false,
                latest_remote_ref: None,
                latest_remote_commit: None,
                last_checked_at_ms: None,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
            };

            let assignments: Vec<SkillAssignment> = sel
                .target_clients
                .iter()
                .filter(|c| !c.trim().is_empty())
                .map(|cid| SkillAssignment {
                    id: None,
                    skill_id: skill_id.clone(),
                    machine_id: match sel.scope {
                        SkillScope::DeviceLocal => Some(machine_id.clone()),
                        _ => None,
                    },
                    client_id: cid.trim().to_owned(),
                    target_key: None,
                    scope: sel.scope,
                    project_id: sel.project_id.clone(),
                    enabled: true,
                    deploy_mode: None,
                    clear_machine_overrides: false,
                    updated_at_ms: Some(now_ms),
                })
                .collect();

            let relink_paths = if sel.relink_paths.is_empty() {
                vec![sel.source_path.clone()]
            } else {
                sel.relink_paths.clone()
            };
            local_packed.insert(
                slug.clone(),
                (packed_bytes, bundle_sha.clone(), relink_paths, sel.relink_sources),
            );
            commit_items.push(SkillImportCommitItem {
                candidate_id: Some(sel.candidate_id.clone()),
                record,
                assignments,
                overwrite: sel.overwrite,
                bundle_sha256: Some(bundle_sha),
            });
        }

        let mut created = 0usize;
        let mut updated = 0usize;
        let mut skipped = 0usize;
        let mut conflict = 0usize;
        let mut failed = early_results.len();
        let mut relinked_total = 0usize;
        let mut config_version = env_snap.version;
        let mut imported_ids: Vec<String> = Vec::new();
        let mut final_items: Vec<SkillImportItemResult> = early_results;

        if !commit_items.is_empty() {
            let commit_url = format!("{base}{API_V2_PREFIX}/skills/import/commit");
            let resp = match self
                .http_client
                .post(&commit_url)
                .headers(auth_headers)
                .json(&SkillImportCommitRequest {
                    machine_id: machine_id.clone(),
                    items: commit_items,
                })
                .send()
                .await
            {
                Ok(r) => r,
                Err(err) => {
                    return err_cmd_result(
                        machine_id,
                        format!("commit skill import failed: {err}"),
                    );
                }
            };
            if !resp.status().is_success() {
                let st = resp.status();
                let body = resp.text().await.unwrap_or_default();
                return err_cmd_result(
                    machine_id,
                    format!("commit skill import HTTP {st}: {}", body.trim()),
                );
            }
            let srv_res: SkillImportCommitResponse = match resp.json().await {
                Ok(r) => r,
                Err(err) => {
                    return err_cmd_result(
                        machine_id,
                        format!("decode skill import response: {err}"),
                    );
                }
            };
            created = srv_res.created;
            updated = srv_res.updated;
            skipped = srv_res.skipped;
            conflict = srv_res.conflict;
            failed += srv_res.failed;
            config_version = srv_res.config_version;
            imported_ids = srv_res.imported_ids;
            warnings.extend(srv_res.warnings);

            for mut item in srv_res.items {
                let ok_status = matches!(
                    item.status,
                    SkillImportItemStatus::Created | SkillImportItemStatus::Updated
                );
                if ok_status {
                    if let Some((bytes, sha, paths, do_relink)) = local_packed.get(&item.slug) {
                        if self
                            .skill_engine()
                            .install_archive_to_central(&item.slug, bytes, &bundle_opts, true)
                            .is_ok()
                        {
                            self.skill_engine().record_central_bundle_sha(&item.slug, sha);
                            if *do_relink {
                                let sid = item.skill_id.as_deref().unwrap_or(&item.slug);
                                for p in paths {
                                    if self
                                        .skill_engine()
                                        .relink_imported_path(
                                            sid,
                                            &item.slug,
                                            p,
                                            Some(sha.as_str()),
                                        )
                                        .unwrap_or(false)
                                    {
                                        item.relinked += 1;
                                        relinked_total += 1;
                                    }
                                }
                            }
                        }
                    }
                }
                final_items.push(item);
            }

            let mut ver = config_version.saturating_sub(1);
            let (pending, sync_err) =
                sync_skills_once(&self.http_client, &cfg, &self.skill_engine(), &mut ver, true, true)
                    .await;
            report_skills_once(&self.http_client, &cfg, &self.skill_engine(), pending, sync_err)
                .await;
        }

        let imported = created + updated;
        let payload = serde_json::json!({
            "ok": failed == 0 || imported > 0,
            "imported": imported,
            "created": created,
            "updated": updated,
            "skipped": skipped,
            "conflict": conflict,
            "failed": failed,
            "relinked": relinked_total,
            "uploaded_bundles": uploaded_bundles,
            "config_version": config_version,
            "imported_ids": imported_ids,
            "items": final_items,
            "warnings": warnings,
        });
        ok_cmd_result(machine_id, serde_json::to_string(&payload).ok())
    }

    async fn execute_skill_fetch_source(
        &self,
        sp: SkillCommandPayload,
        cfg: MonitorConfig,
        machine_id: String,
    ) -> CommandResultRequest {
        let env_snap = self.skill_engine().envelope_snapshot();
        let source = sp
            .source_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|sid| env_snap.sources.iter().find(|s| s.id == sid).cloned());

        let source_input = sp
            .source_input
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| source.as_ref().map(|s| s.repo_url.clone()).filter(|u| !u.trim().is_empty()));
        let Some(input) = source_input else {
            return err_cmd_result(machine_id, String::from("source_input is required"));
        };

        let mut resolver_cfg = MarketResolverConfig {
            settings: env_snap.settings.clone(),
            allow_local_fetch: true,
            allow_private_net_for_fetch: source.as_ref().is_some_and(|s| s.allow_private_net),
            ..MarketResolverConfig::default()
        };
        if let Some(ref src) = source {
            if src.auth_type != SkillSourceAuthType::None {
                if let Some(ref sec_name) = src.secret_name {
                    if let Some(tok) = env_snap
                        .resolved_secrets
                        .get(sec_name)
                        .filter(|s| !s.trim().is_empty())
                    {
                        resolver_cfg.auth_type = src.auth_type;
                        resolver_cfg.auth_token = Some(tok.clone());
                    }
                }
            }
        }

        let fetch_req = SkillFetchRequest {
            source_input: input,
            source_id: sp.source_id.clone(),
            git_ref: sp
                .git_ref
                .clone()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| source.as_ref().and_then(|s| s.default_branch.clone())),
            subpath: sp
                .subpath
                .clone()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| source.as_ref().and_then(|s| s.subpath.clone())),
            fetcher_machine_id: Some(machine_id.clone()),
        };

        let resolver = DefaultSkillSourceResolver::new(resolver_cfg);
        let (mut preview, bundle_bytes) = match resolver.fetch_preview_with_bundle(&fetch_req).await
        {
            Ok(pair) => pair,
            Err(err) => return err_cmd_result(machine_id, err.to_string()),
        };

        if let Some(ref src) = source {
            if preview.origin.source_id.is_none() {
                preview.origin.source_id = Some(src.id.clone());
            }
        }
        preview.origin.fetcher_machine_id = Some(machine_id.clone());

        let mut uploaded_bundle = false;
        if sp.upload_bundle {
            if let Some(bytes) = bundle_bytes {
                let sha = preview.bundle.sha256.trim().to_ascii_lowercase();
                let base = cfg.server_url.trim().trim_end_matches('/');
                let key = cfg.key.trim();
                if !sha.is_empty() && !base.is_empty() && !key.is_empty() {
                    let up_url = format!("{base}{API_V2_PREFIX}/skills/bundles/{sha}");
                    match self
                        .http_client
                        .post(&up_url)
                        .headers(build_api_auth_headers(key))
                        .header(CONTENT_TYPE, "application/gzip")
                        .body(bytes)
                        .send()
                        .await
                    {
                        Ok(r) if r.status().is_success() => {
                            uploaded_bundle = true;
                        }
                        Ok(r) => {
                            let st = r.status();
                            let body = r.text().await.unwrap_or_default();
                            return err_cmd_result(
                                machine_id,
                                format!("upload fetched skill bundle HTTP {st}: {}", body.trim()),
                            );
                        }
                        Err(err) => {
                            return err_cmd_result(
                                machine_id,
                                format!("upload fetched skill bundle failed: {err}"),
                            );
                        }
                    }
                }
            }
        }

        if let Some(md) = preview.markdown_body.take() {
            let (cut, trunc) = truncate_utf8_bytes(&md, MAX_COMMAND_TEXT_BYTES);
            preview.markdown_body = Some(cut.to_owned());
            if trunc {
                preview.truncated = true;
            }
        }

        let res_payload = serde_json::json!({
            "ok": true,
            "machine_id": machine_id,
            "uploaded_bundle": uploaded_bundle,
            "preview": preview,
        });
        ok_cmd_result(machine_id, serde_json::to_string(&res_payload).ok())
    }

    async fn execute_skill_resolve_conflict(
        &self,
        sp: SkillCommandPayload,
        cfg: MonitorConfig,
        machine_id: String,
    ) -> CommandResultRequest {
        let Some(conflict_id) = sp
            .conflict_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
        else {
            return err_cmd_result(machine_id, String::from("conflict_id is required"));
        };
        let Some(action) = sp.conflict_action else {
            return err_cmd_result(machine_id, String::from("conflict_action is required"));
        };
        let hint = ConflictResolveHint {
            skill_id: sp.skill_id.clone(),
            skill_slug: sp.skill_slug.clone(),
            client_id: sp.client_id.clone(),
            target_key: sp.target_key.clone(),
            target_path: sp.target_path.clone(),
        };

        let eng = self.skill_engine();
        let resolve_out = tokio::task::spawn_blocking(move || {
            eng.resolve_conflict_with_bundle(&conflict_id, action, Some(&hint))
        })
        .await;

        let (mut res, adopted_bundle) = match resolve_out {
            Ok(Ok(pair)) => pair,
            Ok(Err(err)) => return err_cmd_result(machine_id, err.to_string()),
            Err(err) => return err_cmd_result(machine_id, err.to_string()),
        };

        // AdoptToHub 模式下将新归档上传至中心库并回写对应 SkillRecord，推送新配置版本。
        if action == SkillConflictAction::AdoptToHub {
            if let (Some(bytes), Some(sha)) = (adopted_bundle, res.adopted_bundle_sha256.clone()) {
                let base = cfg.server_url.trim().trim_end_matches('/');
                let key = cfg.key.trim();
                if !base.is_empty() && !key.is_empty() {
                    let headers = build_api_auth_headers(key);
                    let up_url = format!("{base}{API_V2_PREFIX}/skills/bundles/{sha}");
                    let up_ok = self
                        .http_client
                        .post(&up_url)
                        .headers(headers.clone())
                        .header(CONTENT_TYPE, "application/gzip")
                        .body(bytes)
                        .send()
                        .await
                        .is_ok_and(|r| r.status().is_success());
                    if !up_ok {
                        return err_cmd_result(
                            machine_id,
                            String::from("adopt_to_hub 上传新技能包至服务端失败"),
                        );
                    }

                    let env = self.skill_engine().envelope_snapshot();
                    if let Some(mut rec) = env
                        .skills
                        .iter()
                        .find(|r| {
                            res.skill_id.as_deref() == Some(r.id.as_str())
                                || r.slug == res.skill_slug
                        })
                        .cloned()
                    {
                        rec.bundle_sha256 = Some(sha.clone());
                        if res.adopted_tree_sha256.is_some() {
                            rec.tree_sha256 = res.adopted_tree_sha256.clone();
                        }
                        if let Some(ref audit) = res.audit {
                            rec.audit = audit.clone();
                        }
                        rec.updated_at_ms = now_timestamp_ms();
                        let put_url = format!("{base}{API_V2_PREFIX}/skills/{}", rec.id);
                        if let Ok(r) = self
                            .http_client
                            .put(&put_url)
                            .headers(headers)
                            .json(&rec)
                            .send()
                            .await
                        {
                            if let Ok(mut_resp) = r.json::<SkillMutationResponse>().await {
                                res.config_version = mut_resp.version;
                            }
                        }
                    }
                    self.skill_engine()
                        .record_central_bundle_sha(&res.skill_slug, &sha);
                }
            }
        }

        report_skills_once(&self.http_client, &cfg, &self.skill_engine(), Vec::new(), None).await;
        if let Err(_full) = self.skill_wake_tx.try_send(()) {}
        ok_cmd_result(machine_id, serde_json::to_string(&res).ok())
    }

    async fn execute_skill_check_updates(
        &self,
        sp: SkillCommandPayload,
        machine_id: String,
    ) -> CommandResultRequest {
        let now_ms = now_timestamp_ms();
        let env = self.skill_engine().envelope_snapshot();
        if env.skills.is_empty() {
            return ok_cmd_result(
                machine_id,
                serde_json::to_string(&SkillCheckUpdatesResponse {
                    ok: true,
                    checked_count: 0,
                    updates_found: 0,
                    items: Vec::new(),
                    checked_at_ms: now_ms,
                })
                .ok(),
            );
        }

        let filter: std::collections::HashSet<&str> = sp
            .skill_ids
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .collect();
        let targets: Vec<SkillRecord> = env
            .skills
            .into_iter()
            .filter(|r| filter.is_empty() || filter.contains(r.id.as_str()))
            .collect();
        let sources_by_id: BTreeMap<String, core_types::skill::SkillSource> = env
            .sources
            .into_iter()
            .map(|s| (s.id.clone(), s))
            .collect();
        let secrets = env.resolved_secrets;

        let sem = Arc::new(tokio::sync::Semaphore::new(4));
        let mut join_set = tokio::task::JoinSet::new();
        for (idx, rec) in targets.into_iter().enumerate() {
            let source = rec
                .origin
                .source_id
                .as_deref()
                .and_then(|sid| sources_by_id.get(sid))
                .cloned();
            let (auth_type, allow_priv, tok) = if let Some(ref s) = source {
                let t = s
                    .secret_name
                    .as_deref()
                    .and_then(|k| secrets.get(k))
                    .cloned();
                (s.auth_type, s.allow_private_net, t)
            } else {
                (SkillSourceAuthType::None, false, None)
            };
            let permit_sem = Arc::clone(&sem);
            join_set.spawn(async move {
                let _permit = permit_sem.acquire_owned().await.ok();
                let item =
                    check_remote_skill_update(&rec, auth_type, tok.as_deref(), allow_priv).await;
                (idx, item)
            });
        }

        let mut ordered: Vec<(usize, SkillUpdateCheckItem)> = Vec::new();
        while let Some(res) = join_set.join_next().await {
            if let Ok(entry) = res {
                ordered.push(entry);
            }
        }
        ordered.sort_by_key(|(idx, _)| *idx);
        let items: Vec<SkillUpdateCheckItem> = ordered.into_iter().map(|(_, i)| i).collect();
        let updates_found = items.iter().filter(|i| i.update_available).count();

        ok_cmd_result(
            machine_id,
            serde_json::to_string(&SkillCheckUpdatesResponse {
                ok: true,
                checked_count: items.len(),
                updates_found,
                items,
                checked_at_ms: now_ms,
            })
            .ok(),
        )
    }
}

impl ExternalCommandHandler for RemoteOpsHandler {
    fn handles(&self, cmd_type: CommandType) -> bool {
        is_mcp_command(cmd_type)
            || is_skill_command(cmd_type)
            || cmd_type == CommandType::FsListDirs
    }

    fn execute<'a>(&'a self, cmd: &'a MachineCommand) -> BoxFuture<'a, CommandResultRequest> {
        Box::pin(async move {
            let machine_id = self.read_cfg().machine_id;
            if cmd.command_type == CommandType::FsListDirs {
                let raw_path = cmd.payload.fs_path.clone();
                let show_hidden = cmd.payload.fs_show_hidden;
                match tokio::task::spawn_blocking(move || {
                    list_local_directories(raw_path.as_deref(), show_hidden)
                })
                .await
                {
                    Ok(Ok(val)) => ok_cmd_result(machine_id, serde_json::to_string(&val).ok()),
                    Ok(Err(err)) => err_cmd_result(machine_id, err),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            } else if is_mcp_command(cmd.command_type) {
                self.execute_mcp_command(cmd, machine_id).await
            } else if is_skill_command(cmd.command_type) {
                if !self.skills_enabled {
                    return err_cmd_result(
                        machine_id,
                        String::from("skills are disabled on this monitor"),
                    );
                }
                self.execute_skill_command(cmd, machine_id).await
            } else {
                err_cmd_result(
                    machine_id,
                    format!("unsupported external command: {:?}", cmd.command_type),
                )
            }
        })
    }
}

fn is_mcp_command(ct: CommandType) -> bool {
    matches!(
        ct,
        CommandType::McpSyncConfig
            | CommandType::McpGetStatus
            | CommandType::McpScanClients
            | CommandType::McpPreviewClient
            | CommandType::McpApplyClient
            | CommandType::McpUnapplyClient
            | CommandType::McpListSnapshots
            | CommandType::McpGetSnapshot
            | CommandType::McpRestoreSnapshot
            | CommandType::McpDeleteSnapshots
            | CommandType::McpImportClients
            | CommandType::McpTestUpstream
            | CommandType::McpTestTool
            | CommandType::McpReplayCall
            | CommandType::McpGetCallDetail
            | CommandType::McpGetServiceLogs
            | CommandType::McpClearServiceLogs
            | CommandType::McpWakeService
            | CommandType::McpSleepService
            | CommandType::McpSleepAllServices
            | CommandType::McpFlushPrefixCache
            | CommandType::McpDetectProxy
            | CommandType::McpTestProxy
    )
}

fn list_local_directories(
    raw_path: Option<&str>,
    show_hidden: bool,
) -> Result<serde_json::Value, String> {
    const MAX_ENTRIES: usize = 200;

    let mut shortcuts = Vec::new();
    let home = user_home_dir();
    if let Some(ref h) = home {
        shortcuts.push(serde_json::json!({
            "label": "主目录",
            "path": h.to_string_lossy(),
        }));
    }
    #[cfg(windows)]
    {
        for letter in b'A'..=b'Z' {
            let drive = format!("{}:\\", letter as char);
            if Path::new(&drive).exists() {
                shortcuts.push(serde_json::json!({
                    "label": drive,
                    "path": drive,
                }));
            }
        }
    }
    #[cfg(not(windows))]
    {
        shortcuts.push(serde_json::json!({
            "label": "/",
            "path": "/",
        }));
    }

    let trimmed = raw_path.unwrap_or("").trim();
    let target: PathBuf = if trimmed.is_empty() {
        home.clone().unwrap_or_else(|| {
            if cfg!(windows) {
                PathBuf::from("C:\\")
            } else {
                PathBuf::from("/")
            }
        })
    } else {
        expand_home_prefix(trimmed)
    };

    if !target.exists() {
        return Err(format!("目录不存在: {}", target.to_string_lossy()));
    }
    if !target.is_dir() {
        return Err(format!("目标不是目录: {}", target.to_string_lossy()));
    }

    let current_path = target.to_string_lossy().into_owned();
    let parent_path = target
        .parent()
        .map(|p| p.to_string_lossy().into_owned())
        .filter(|p| !p.is_empty() && p != &current_path);

    let rd = std::fs::read_dir(&target)
        .map_err(|e| format!("无法读取目录 {}: {e}", target.to_string_lossy()))?;

    let mut dirs: Vec<(String, String)> = Vec::new();
    for entry in rd.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !show_hidden && name.starts_with('.') {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        let is_dir = ft.is_dir() || (ft.is_symlink() && entry.path().is_dir());
        if !is_dir {
            continue;
        }
        dirs.push((name, entry.path().to_string_lossy().into_owned()));
    }

    dirs.sort_by(|a, b| a.0.to_lowercase().cmp(&b.0.to_lowercase()));
    let truncated = dirs.len() > MAX_ENTRIES;
    if truncated {
        dirs.truncate(MAX_ENTRIES);
    }

    let entries: Vec<serde_json::Value> = dirs
        .into_iter()
        .map(|(name, path)| serde_json::json!({ "name": name, "path": path }))
        .collect();

    Ok(serde_json::json!({
        "current_path": current_path,
        "parent_path": parent_path,
        "shortcuts": shortcuts,
        "entries": entries,
        "truncated": truncated,
    }))
}

fn is_skill_command(ct: CommandType) -> bool {
    matches!(
        ct,
        CommandType::SkillScan
            | CommandType::SkillImportCommit
            | CommandType::SkillPreviewApply
            | CommandType::SkillFetchSource
            | CommandType::SkillReadFile
            | CommandType::SkillResolveConflict
            | CommandType::SkillCheckUpdates
            | CommandType::SkillListSnapshots
            | CommandType::SkillRestoreSnapshot
    )
}

fn resolve_mcp_service_id(mp: &McpCommandPayload) -> String {
    if let Some(sid) = mp
        .service_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return sid.to_owned();
    }
    if let Some(uid) = mp
        .upstream_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let sc = mp
            .scope
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(MCP_SCOPE_GLOBAL);
        return format_mcp_service_id(sc, uid);
    }
    String::new()
}

fn clamp_cmd_timeout(sec: Option<u32>) -> Duration {
    let s = sec
        .filter(|&v| v > 0)
        .unwrap_or(DEFAULT_CMD_TIMEOUT_SEC)
        .min(MAX_CMD_TIMEOUT_SEC);
    Duration::from_secs(u64::from(s))
}

fn bound_preview_fields(
    res: &mut core_types::mcp::McpClientPreviewResult,
    redactor: &mcp_gateway::redact::Redactor,
) {
    let mut truncated = res.truncated;
    for field in [
        &mut res.current_content,
        &mut res.proposed_content,
        &mut res.diff_text,
    ] {
        if let Some(text) = field.as_mut() {
            let redacted = mcp_gateway::redact::redact_config_text(&redactor.redact_error_text(text));
            let (cut, t) = truncate_utf8_bytes(&redacted, MAX_COMMAND_TEXT_BYTES);
            *text = cut.to_owned();
            if t {
                truncated = true;
            }
        }
    }
    res.truncated = truncated;
}

fn bound_tool_test_result(res: &mut core_types::mcp::McpToolTestResult) {
    if let Some(s) = res.redacted_request.take() {
        let (cut, t) = truncate_utf8_bytes(&s, MAX_COMMAND_TEXT_BYTES);
        res.redacted_request = Some(cut.to_owned());
        if t {
            res.truncated = true;
        }
    }
    if let Some(s) = res.redacted_response.take() {
        let (cut, t) = truncate_utf8_bytes(&s, MAX_COMMAND_TEXT_BYTES);
        res.redacted_response = Some(cut.to_owned());
        if t {
            res.truncated = true;
        }
    }
    if let Some(s) = res.error.take() {
        let (cut, t) = truncate_utf8_bytes(&s, 4 * 1024);
        res.error = Some(cut.to_owned());
        if t {
            res.truncated = true;
        }
    }
    if let Some(ref sc) = res.structured_content {
        if serde_json::to_vec(sc).map_or(0, |b| b.len()) > MAX_STRUCTURED_CONTENT_BYTES {
            res.structured_content = None;
            res.truncated = true;
        }
    }
    if !res.content.is_empty() {
        let mut remaining = MAX_COMMAND_TEXT_BYTES;
        let mut bounded = Vec::with_capacity(res.content.len());
        for mut blk in std::mem::take(&mut res.content) {
            if remaining == 0 {
                res.truncated = true;
                break;
            }
            if let Some(t) = blk.text.take() {
                let (cut, tr) = truncate_utf8_bytes(&t, remaining);
                remaining = remaining.saturating_sub(cut.len());
                blk.text = Some(cut.to_owned());
                if tr {
                    res.truncated = true;
                }
            }
            if let Some(d) = blk.data.take() {
                if remaining == 0 {
                    blk.data = None;
                    res.truncated = true;
                } else {
                    let (cut, tr) = truncate_utf8_bytes(&d, remaining);
                    remaining = remaining.saturating_sub(cut.len());
                    blk.data = Some(cut.to_owned());
                    if tr {
                        res.truncated = true;
                    }
                }
            }
            bounded.push(blk);
        }
        res.content = bounded;
    }
}

fn marshal_bounded_skill_scan(mut res: SkillScanResult) -> Option<String> {
    let encoded = serde_json::to_string(&res).ok()?;
    if encoded.len() <= MAX_SKILL_RESULT_BYTES {
        return Some(encoded);
    }
    // 超出 240 KiB 时优先裁剪候选描述与警告，确保返回合法 JSON 不被服务端腰斩。
    for cand in &mut res.candidates {
        cand.warnings.clear();
        cand.audit.findings.clear();
        if let Some(desc) = cand.description.take() {
            let (cut, _) = truncate_utf8_bytes(&desc, 160);
            cand.description = Some(cut.to_owned());
        }
    }
    let second = serde_json::to_string(&res).ok()?;
    if second.len() <= MAX_SKILL_RESULT_BYTES {
        return Some(second);
    }
    while res.candidates.len() > 32 {
        res.candidates.pop();
        if let Ok(s) = serde_json::to_string(&res) {
            if s.len() <= MAX_SKILL_RESULT_BYTES {
                return Some(s);
            }
        }
    }
    serde_json::to_string(&res).ok()
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, OnceLock, RwLock};

    use core_types::command::{
        CommandPayload, CommandStatus, CommandType, MachineCommand,
    };
    use core_types::mcp::{McpCommandPayload, McpDetectedProxyInfo};
    use core_types::skill::{SkillCommandPayload, SkillScanResult};
    use providers::config::MonitorConfig;
    use providers::runner::ExternalCommandHandler;
    use tokio::sync::mpsc;

    use super::RemoteOpsHandler;

    #[tokio::test]
    async fn remote_ops_handler_covers_all_32_commands_and_executes_scan_and_detect_proxy(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let cfg = MonitorConfig {
            machine_id: String::from("m-test"),
            machine_name: String::from("Test Box"),
            ..MonitorConfig::default()
        };
        let shared_cfg = Arc::new(RwLock::new(cfg));
        let skill_engine = Arc::new(OnceLock::new());
        let (mcp_wake_tx, _mcp_rx) = mpsc::channel(4);
        let (skill_wake_tx, _skill_rx) = mpsc::channel(4);
        let handler = RemoteOpsHandler::new(
            shared_cfg,
            None,
            skill_engine,
            true,
            mcp_wake_tx,
            skill_wake_tx,
            dir.path().join("mcp"),
        );

        let handled = [
            CommandType::McpSyncConfig,
            CommandType::McpGetStatus,
            CommandType::McpScanClients,
            CommandType::McpPreviewClient,
            CommandType::McpApplyClient,
            CommandType::McpUnapplyClient,
            CommandType::McpListSnapshots,
            CommandType::McpGetSnapshot,
            CommandType::McpRestoreSnapshot,
            CommandType::McpDeleteSnapshots,
            CommandType::McpImportClients,
            CommandType::McpTestUpstream,
            CommandType::McpTestTool,
            CommandType::McpReplayCall,
            CommandType::McpGetCallDetail,
            CommandType::McpGetServiceLogs,
            CommandType::McpClearServiceLogs,
            CommandType::McpWakeService,
            CommandType::McpSleepService,
            CommandType::McpSleepAllServices,
            CommandType::McpFlushPrefixCache,
            CommandType::McpDetectProxy,
            CommandType::McpTestProxy,
            CommandType::SkillScan,
            CommandType::SkillImportCommit,
            CommandType::SkillPreviewApply,
            CommandType::SkillFetchSource,
            CommandType::SkillReadFile,
            CommandType::SkillResolveConflict,
            CommandType::SkillCheckUpdates,
            CommandType::SkillListSnapshots,
            CommandType::SkillRestoreSnapshot,
            CommandType::FsListDirs,
        ];
        assert_eq!(handled.len(), 33);
        for ct in handled {
            assert!(handler.handles(ct), "expected RemoteOpsHandler to handle {ct:?}");
        }
        for other in [
            CommandType::SelfUpdate,
            CommandType::UpdateUsageConfig,
            CommandType::RescanUsage,
            CommandType::GetUsageConfig,
            CommandType::GetStatusConfig,
            CommandType::SetupStatusHooks,
            CommandType::RefreshQuota,
            CommandType::GetQuotaConfig,
            CommandType::UpdateQuotaConfig,
        ] {
            assert!(!handler.handles(other), "unexpected handle for {other:?}");
        }

        let proxy_cmd = MachineCommand {
            id: String::from("cmd-proxy"),
            machine_id: String::from("m-test"),
            app: String::from("mcp"),
            command_type: CommandType::McpDetectProxy,
            payload: CommandPayload {
                mcp: Some(Box::new(McpCommandPayload::default())),
                ..CommandPayload::default()
            },
            status: CommandStatus::Running,
            stage: None,
            stage_message: None,
            progress: 0,
            error_message: None,
            result_json: None,
            created_at_ms: 1,
            updated_at_ms: Some(1),
            started_at_ms: Some(1),
            finished_at_ms: None,
            lease_until_ms: Some(60_000),
        };
        let proxy_res = handler.execute(&proxy_cmd).await;
        assert_eq!(proxy_res.status, CommandStatus::Succeeded);
        let proxy_json = proxy_res.result_json.ok_or("missing proxy result json")?;
        let _parsed_proxy: McpDetectedProxyInfo = serde_json::from_str(&proxy_json)?;

        let scan_cmd = MachineCommand {
            id: String::from("cmd-scan"),
            machine_id: String::from("m-test"),
            app: String::from("skills"),
            command_type: CommandType::SkillScan,
            payload: CommandPayload {
                skill: Some(Box::new(SkillCommandPayload::default())),
                ..CommandPayload::default()
            },
            status: CommandStatus::Running,
            stage: None,
            stage_message: None,
            progress: 0,
            error_message: None,
            result_json: None,
            created_at_ms: 1,
            updated_at_ms: Some(1),
            started_at_ms: Some(1),
            finished_at_ms: None,
            lease_until_ms: Some(60_000),
        };
        let scan_res = handler.execute(&scan_cmd).await;
        assert_eq!(scan_res.status, CommandStatus::Succeeded);
        let scan_json = scan_res.result_json.ok_or("missing skill scan json")?;
        let parsed_scan: SkillScanResult = serde_json::from_str(&scan_json)?;
        assert_eq!(parsed_scan.machine_id, "m-test");
        Ok(())
    }
}
