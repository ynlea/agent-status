//! 轻芽开发机常驻采集协调器（`MonitorRunner`）：串联 `StateEngine`、`UsageSyncer`、`QuotaSyncer`、v2 HTTP 上报器、远程命令轮询、真实自更新事务与 `ManagedUpgradeGuard`。

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use core_types::command::{
    CommandProgressRequest, CommandResultRequest, CommandStage, CommandStatus, CommandType,
    CommandsPullRequest, CommandsPullResponse, MachineCommand,
};
use core_types::common::{now_timestamp_ms, API_V2_PREFIX, HEADER_AUTH_KEY};
use core_types::mcp::McpMachineSummary;
use core_types::quota::{QuotaReportRequest, QuotaReportResponse};
use core_types::session::{
    MonitorHeartbeatRequest, MonitorHeartbeatResponse, ReportRequest, ReportResponse, Session,
    SessionSyncRequest, SessionSyncResponse,
};
use core_types::usage::{UsageReportRequest, UsageReportResponse};
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION, CONTENT_TYPE, USER_AGENT};
use sha2::{Digest, Sha256};
use sys::relaunch::{
    is_supervised, needs_nonzero_exit_for_restart, spawn_detached, EXIT_CODE_LEGACY_SYSTEMD_RESTART,
};
use tokio::io::AsyncWriteExt;
use tokio::sync::{mpsc, watch};
use url::Url;

use crate::config::{MonitorConfig, SharedMonitorConfig};
use crate::quota_sync::QuotaSyncer;
use crate::quotas::default_quota_probes;
use crate::session_sync::SessionSyncer;
use crate::setup::{DefaultHookSetupManager, SetupOptions};
use crate::state_engine::{sessions_digest, SourceKey, StateEngine};
use crate::upgrade::{
    build_external_download_candidates, is_valid_sha256_hex, remove_upgrade_marker,
    replace_binary_with_rollback, resolve_self_update_url, save_upgrade_marker, sha256_file_hex,
    upgrade_verify_timeout, validate_upgrade_download_url, DownloadUrlKind, ManagedUpgradeGuard,
    UpgradeGuardDecision, UpgradeMarker, MAX_SELF_UPDATE_BYTES,
};
use crate::usage_sync::{AccountKeyResolver, UsageReporter, UsageSyncer};
use crate::{BoxFuture, HookSetupManager, ProviderError};

const HEARTBEAT_TIMEOUT: Duration = Duration::from_secs(15);
const USAGE_REPORT_TIMEOUT: Duration = Duration::from_secs(60);
const QUOTA_REPORT_TIMEOUT: Duration = Duration::from_secs(20);
const COMMAND_HTTP_TIMEOUT: Duration = Duration::from_secs(15);
const SELF_UPDATE_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const SELF_UPDATE_TOTAL_TIMEOUT: Duration = Duration::from_secs(180);

/// 供上层二进制注入的外部远程命令处理器（承载全部 23 条 `mcp_*` 与 9 条 `skill_*` 命令）。
pub trait ExternalCommandHandler: Send + Sync {
    fn handles(&self, cmd_type: CommandType) -> bool;
    fn execute<'a>(&'a self, cmd: &'a MachineCommand) -> BoxFuture<'a, CommandResultRequest>;
}

/// 供心跳上报注入本地 MCP 网关摘要的回调类型。
pub type McpSummaryProvider = Arc<dyn Fn() -> Option<McpMachineSummary> + Send + Sync>;

/// 自更新替换二进制并重启前执行的异步优雅排空回调（例如排空本地 MCP 网关）。
pub type PreRestartHook = Arc<dyn Fn() -> BoxFuture<'static, ()> + Send + Sync>;

enum ResponseEnvelope {
    Sync(core_types::session::SessionSyncResponse),
    Heartbeat(core_types::session::MonitorHeartbeatResponse),
}

/// 注入 `MonitorRunner` 的跨子系统协调钩子集合。
#[derive(Default)]
pub struct RunnerHooks {
    pub build_version: Option<String>,
    pub external_handler: Option<Arc<dyn ExternalCommandHandler>>,
    pub mcp_summary_provider: Option<McpSummaryProvider>,
    pub pre_restart_hook: Option<PreRestartHook>,
    pub mcp_wake_tx: Option<mpsc::Sender<()>>,
    pub skill_wake_tx: Option<mpsc::Sender<()>>,
    pub external_cmd_wake_rx: Option<mpsc::Receiver<()>>,
}

/// 轻芽 v2 中心服务端 HTTP 上报与命令轮询客户端。
#[derive(Clone)]
pub struct HttpMonitorClient {
    cfg: SharedMonitorConfig,
    client: reqwest::Client,
    build_version: String,
    binary_sha256: Option<String>,
    mcp_summary_provider: Option<McpSummaryProvider>,
}

impl HttpMonitorClient {
    pub fn new(cfg: SharedMonitorConfig) -> Result<Self, ProviderError> {
        Self::new_with_meta(cfg, String::from(env!("CARGO_PKG_VERSION")), None, None)
    }

    pub fn new_with_meta(
        cfg: SharedMonitorConfig,
        build_version: String,
        binary_sha256: Option<String>,
        mcp_summary_provider: Option<McpSummaryProvider>,
    ) -> Result<Self, ProviderError> {
        let client = reqwest::Client::builder()
            .timeout(USAGE_REPORT_TIMEOUT)
            .build()?;
        let ver = if build_version.trim().is_empty() {
            String::from(env!("CARGO_PKG_VERSION"))
        } else {
            build_version
        };
        Ok(Self {
            cfg,
            client,
            build_version: ver,
            binary_sha256,
            mcp_summary_provider,
        })
    }

    pub fn build_version(&self) -> &str {
        &self.build_version
    }

    pub fn binary_sha256(&self) -> Option<&str> {
        self.binary_sha256.as_deref()
    }

    pub fn mcp_summary(&self) -> Option<McpMachineSummary> {
        self.mcp_summary_provider
            .as_ref()
            .and_then(|provider| provider())
    }

    fn base_and_headers(&self) -> Result<(String, HeaderMap), ProviderError> {
        let snap = self.cfg.read().map(|g| g.clone()).unwrap_or_default();
        let base = snap.server_url.trim().trim_end_matches('/').to_owned();
        if base.is_empty() {
            return Err(ProviderError::Config(String::from("server_url 未配置")));
        }
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        let key = snap.key.trim();
        if !key.is_empty() {
            if let Ok(hv) = HeaderValue::from_str(key) {
                headers.insert(HEADER_AUTH_KEY, hv);
            }
            if let Ok(bv) = HeaderValue::from_str(&format!("Bearer {key}")) {
                headers.insert(AUTHORIZATION, bv);
            }
        }
        Ok((base, headers))
    }

    pub async fn report_sessions(
        &self,
        sessions: Vec<Session>,
        full_snapshot: bool,
    ) -> Result<ReportResponse, ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let snap = self.cfg.read().map(|g| g.clone()).unwrap_or_default();
        let mcp_gateway = self.mcp_summary_provider.as_ref().and_then(|f| f());
        let req = ReportRequest {
            machine_id: snap.machine_id,
            machine_name: snap.machine_name,
            platform: snap.platform,
            arch: Some(String::from(std::env::consts::ARCH)),
            version: Some(self.build_version.clone()),
            binary_sha256: self.binary_sha256.clone(),
            sessions,
            reported_at_ms: now_timestamp_ms(),
            full_snapshot,
            mcp_gateway,
        };
        let url = format!("{base}{API_V2_PREFIX}/report");
        let resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(HEARTBEAT_TIMEOUT)
            .json(&req)
            .send()
            .await?
            .error_for_status()?;
        Ok(resp.json::<ReportResponse>().await?)
    }

    pub async fn sync_sessions(
        &self,
        req: SessionSyncRequest,
    ) -> Result<SessionSyncResponse, ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let url = format!("{base}{API_V2_PREFIX}/sessions/sync");
        let resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(HEARTBEAT_TIMEOUT)
            .json(&req)
            .send()
            .await?
            .error_for_status()?;
        Ok(resp.json::<SessionSyncResponse>().await?)
    }

    pub async fn monitor_heartbeat(
        &self,
        req: MonitorHeartbeatRequest,
    ) -> Result<MonitorHeartbeatResponse, ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let url = format!("{base}{API_V2_PREFIX}/monitor/heartbeat");
        let resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(HEARTBEAT_TIMEOUT)
            .json(&req)
            .send()
            .await?
            .error_for_status()?;
        Ok(resp.json::<MonitorHeartbeatResponse>().await?)
    }

    pub async fn report_quotas(
        &self,
        req: QuotaReportRequest,
    ) -> Result<QuotaReportResponse, ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let url = format!("{base}{API_V2_PREFIX}/quotas/report");
        let resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(QUOTA_REPORT_TIMEOUT)
            .json(&req)
            .send()
            .await?
            .error_for_status()?;
        Ok(resp.json::<QuotaReportResponse>().await?)
    }

    pub async fn pull_commands(&self, limit: usize) -> Result<Vec<MachineCommand>, ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let machine_id = self
            .cfg
            .read()
            .map(|g| g.machine_id.clone())
            .unwrap_or_default();
        let url = format!("{base}{API_V2_PREFIX}/commands/pull");
        let resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(COMMAND_HTTP_TIMEOUT)
            .json(&CommandsPullRequest {
                machine_id,
                limit: Some(limit.max(1)),
            })
            .send()
            .await?
            .error_for_status()?;
        let body = resp.json::<CommandsPullResponse>().await?;
        Ok(body.commands)
    }

    pub async fn report_command_progress(
        &self,
        cmd_id: &str,
        stage: CommandStage,
        message: Option<String>,
        progress: u8,
    ) -> Result<(), ProviderError> {
        self.report_command_progress_ext(cmd_id, stage, message, progress, None, None)
            .await
    }

    pub async fn report_command_progress_ext(
        &self,
        cmd_id: &str,
        stage: CommandStage,
        message: Option<String>,
        progress: u8,
        extend_sec: Option<u32>,
        result_json: Option<String>,
    ) -> Result<(), ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let machine_id = self
            .cfg
            .read()
            .map(|g| g.machine_id.clone())
            .unwrap_or_default();
        let url = format!("{base}{API_V2_PREFIX}/commands/{cmd_id}/progress");
        let _resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(COMMAND_HTTP_TIMEOUT)
            .json(&CommandProgressRequest {
                machine_id,
                stage,
                stage_message: message,
                progress,
                extend_sec,
                result_json,
            })
            .send()
            .await?
            .error_for_status()?;
        Ok(())
    }

    pub async fn complete_command(
        &self,
        cmd_id: &str,
        req: CommandResultRequest,
    ) -> Result<(), ProviderError> {
        let (base, headers) = self.base_and_headers()?;
        let url = format!("{base}{API_V2_PREFIX}/commands/{cmd_id}/result");
        let _resp = self
            .client
            .post(&url)
            .headers(headers)
            .timeout(COMMAND_HTTP_TIMEOUT)
            .json(&req)
            .send()
            .await?
            .error_for_status()?;
        Ok(())
    }
}

impl UsageReporter for HttpMonitorClient {
    fn report_usage<'a>(
        &'a self,
        req: UsageReportRequest,
    ) -> BoxFuture<'a, Result<UsageReportResponse, ProviderError>> {
        Box::pin(async move {
            let (base, headers) = self.base_and_headers()?;
            let url = format!("{base}{API_V2_PREFIX}/usage/report");
            let resp = self
                .client
                .post(&url)
                .headers(headers)
                .timeout(USAGE_REPORT_TIMEOUT)
                .json(&req)
                .send()
                .await?
                .error_for_status()?;
            Ok(resp.json::<UsageReportResponse>().await?)
        })
    }
}

struct QuotaAccountAdapter(Arc<QuotaSyncer>);

impl AccountKeyResolver for QuotaAccountAdapter {
    fn current_account_key(&self, agent: &str) -> Option<String> {
        self.0.current_account_key(agent)
    }
}

/// 开发机采集端完整异步运行协调器（状态引擎 + 双频用量同步 + 订阅额度探测 + 远程运维命令 + 升级回滚守卫）。
pub struct MonitorRunner {
    pub cfg: SharedMonitorConfig,
    pub exe_path: PathBuf,
    pub build_version: String,
    pub binary_sha256: Option<String>,
    pub state_engine: Arc<StateEngine>,
    pub usage_syncer: Arc<UsageSyncer>,
    pub quota_syncer: Arc<QuotaSyncer>,
    pub setup_manager: DefaultHookSetupManager,
    pub http_client: Arc<HttpMonitorClient>,
    pub upgrade_guard: Arc<ManagedUpgradeGuard>,
    pub session_syncer: Arc<tokio::sync::Mutex<SessionSyncer>>,
    pub local_server_mode: bool,
    external_handler: Option<Arc<dyn ExternalCommandHandler>>,
    pre_restart_hook: Option<PreRestartHook>,
    mcp_wake_tx: Option<mpsc::Sender<()>>,
    skill_wake_tx: Option<mpsc::Sender<()>>,
    external_cmd_wake_rx: Mutex<Option<mpsc::Receiver<()>>>,
    usage_wake_tx: Mutex<Option<mpsc::Sender<()>>>,
    usage_interval_tx: watch::Sender<u32>,
    report_interval_tx: watch::Sender<u32>,
    quota_interval_tx: watch::Sender<u32>,
}

impl MonitorRunner {
    pub fn new(
        cfg: SharedMonitorConfig,
        exe_path: PathBuf,
        local_server_mode: bool,
    ) -> Result<Self, ProviderError> {
        Self::new_with_hooks(cfg, exe_path, local_server_mode, RunnerHooks::default())
    }

    pub fn new_with_hooks(
        cfg: SharedMonitorConfig,
        exe_path: PathBuf,
        local_server_mode: bool,
        hooks: RunnerHooks,
    ) -> Result<Self, ProviderError> {
        let build_version = hooks
            .build_version
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| String::from(env!("CARGO_PKG_VERSION")));
        let binary_sha256 = sha256_file_hex(&exe_path);
        let http_client = Arc::new(HttpMonitorClient::new_with_meta(
            Arc::clone(&cfg),
            build_version.clone(),
            binary_sha256.clone(),
            hooks.mcp_summary_provider,
        )?);
        let state_engine = Arc::new(StateEngine::new(Arc::clone(&cfg)));
        let session_syncer = Arc::new(tokio::sync::Mutex::new(SessionSyncer::new(Arc::clone(
            &cfg,
        ))));
        let quota_syncer = Arc::new(QuotaSyncer::from_shared_config(
            Arc::clone(&cfg),
            default_quota_probes(),
        ));
        let acct_adapter = Arc::new(QuotaAccountAdapter(Arc::clone(&quota_syncer)));
        let usage_syncer = Arc::new(UsageSyncer::new(
            Arc::clone(&cfg),
            http_client.clone(),
            Some(acct_adapter),
        ));
        let setup_manager =
            DefaultHookSetupManager::new(Some(Arc::clone(&cfg)), SetupOptions::default());
        // local 桌面内嵌模式严格禁用自更新与退出码 43 守卫。
        let upgrade_guard = Arc::new(ManagedUpgradeGuard::new(
            exe_path.clone(),
            !local_server_mode,
        ));
        let init_quota_sec = cfg
            .read()
            .map(|g| g.effective_quota_interval_sec())
            .unwrap_or(900);
        let (quota_interval_tx, _) = watch::channel(init_quota_sec);
        let init_usage_sec = cfg
            .read()
            .map(|g| g.effective_usage_interval_sec())
            .unwrap_or(30);
        let (usage_interval_tx, _) = watch::channel(init_usage_sec);
        let init_report_sec = cfg
            .read()
            .map(|g| g.effective_report_interval_sec())
            .unwrap_or(60);
        let (report_interval_tx, _) = watch::channel(init_report_sec);

        Ok(Self {
            cfg,
            exe_path,
            build_version,
            binary_sha256,
            state_engine,
            usage_syncer,
            quota_syncer,
            setup_manager,
            http_client,
            upgrade_guard,
            session_syncer,
            local_server_mode,
            external_handler: hooks.external_handler,
            pre_restart_hook: hooks.pre_restart_hook,
            mcp_wake_tx: hooks.mcp_wake_tx,
            skill_wake_tx: hooks.skill_wake_tx,
            external_cmd_wake_rx: Mutex::new(hooks.external_cmd_wake_rx),
            usage_wake_tx: Mutex::new(None),
            usage_interval_tx,
            report_interval_tx,
            quota_interval_tx,
        })
    }

    /// 一次性全量同步模式（严格先采额度预热 `current_account_key`，再扫用量，最后上报实时会话）。
    pub async fn run_once(&self) -> Result<(), ProviderError> {
        let cfg_snap = self.cfg.read().map(|g| g.clone()).unwrap_or_default();
        if cfg_snap.quota_sync_enabled() {
            let (snaps, diags) = self.quota_syncer.collect(None, "", true).await;
            let req = self
                .quota_syncer
                .build_report_request("", snaps, diags, now_timestamp_ms());
            if let Err(err) = self.http_client.report_quotas(req).await {
                tracing::warn!(error = %err, "单次订阅额度上报失败");
            }
        }
        if cfg_snap.usage_scan_enabled() {
            let _count = self.usage_syncer.sync_once().await?;
        }
        let engine = Arc::clone(&self.state_engine);
        let sessions = tokio::task::spawn_blocking(move || engine.snapshot_now())
            .await
            .unwrap_or_default();
        let mut syncer = self.session_syncer.lock().await;
        let work = syncer.replace_sessions(sessions, true);
        let _resp = syncer.send(&self.http_client, work).await?;
        Ok(())
    }

    /// 常驻守护主循环（全链路有界通道，返回升级重启/回滚决策或正常退出）。
    pub async fn run_daemon(
        self: Arc<Self>,
        mut shutdown_rx: watch::Receiver<bool>,
    ) -> UpgradeGuardDecision {
        let startup_decision = self.upgrade_guard.on_startup();
        if startup_decision != UpgradeGuardDecision::Continue {
            return startup_decision;
        }

        let (activity_tx, mut activity_rx) = mpsc::channel::<()>(16);
        let (cmd_wake_tx, mut cmd_wake_rx) = mpsc::channel::<()>(16);
        let (healthy_tx, healthy_rx) = watch::channel::<bool>(false);
        let (restart_tx, mut restart_rx) = watch::channel::<Option<UpgradeGuardDecision>>(None);

        if let Ok(mut g) = self.usage_wake_tx.lock() {
            *g = Some(activity_tx.clone());
        }

        // 将外部 WebSocket 命令唤醒通道桥接到内部 cmd_wake_tx。
        let ext_cmd_rx = self
            .external_cmd_wake_rx
            .lock()
            .ok()
            .and_then(|mut g| g.take());
        let ext_bridge_handle = ext_cmd_rx.map(|mut rx| {
            let tx = cmd_wake_tx.clone();
            let mut sh = shutdown_rx.clone();
            tokio::spawn(async move {
                loop {
                    tokio::select! {
                        _ = sh.changed() => break,
                        item = rx.recv() => {
                            if item.is_none() {
                                break;
                            }
                            if let Err(_full) = tx.try_send(()) {}
                        }
                    }
                }
            })
        });

        // 1. 订阅额度独立后台协程（启动即拉一次基线，支持热更新 quota_interval_sec 动态调整周期）。
        let quota_runner = Arc::clone(&self);
        let mut quota_shutdown = shutdown_rx.clone();
        let mut quota_interval_rx = self.quota_interval_tx.subscribe();
        let quota_handle = tokio::spawn(async move {
            let cfg_snap = quota_runner
                .cfg
                .read()
                .map(|g| g.clone())
                .unwrap_or_default();
            if !cfg_snap.quota_sync_enabled() {
                return;
            }
            let mut cur_sec = (*quota_interval_rx.borrow()).max(900);
            let mut ticker = tokio::time::interval(Duration::from_secs(u64::from(cur_sec)));
            loop {
                tokio::select! {
                    _ = quota_shutdown.changed() => break,
                    Ok(()) = quota_interval_rx.changed() => {
                        let next_sec = (*quota_interval_rx.borrow()).max(900);
                        if next_sec != cur_sec {
                            cur_sec = next_sec;
                            let dur = Duration::from_secs(u64::from(cur_sec));
                            ticker = tokio::time::interval_at(tokio::time::Instant::now() + dur, dur);
                        }
                    }
                    _ = ticker.tick() => {
                        let (snaps, diags) = quota_runner.quota_syncer.collect(None, "", false).await;
                        let req = quota_runner.quota_syncer.build_report_request(
                            "",
                            snaps,
                            diags,
                            now_timestamp_ms(),
                        );
                        if let Err(err) = quota_runner.http_client.report_quotas(req).await {
                            tracing::warn!(error = %err, "订阅额度周期上报失败");
                        }
                    }
                }
            }
        });

        // 2. 双频增量用量同步后台协程（5s 轻量 Stat + 1200ms 防抖实时活动唤醒）。
        let usage_runner = Arc::clone(&self);
        let mut usage_shutdown = shutdown_rx.clone();
        let mut usage_interval_rx = self.usage_interval_tx.subscribe();
        let usage_handle = tokio::spawn(async move {
            let mut cur_sec = (*usage_interval_rx.borrow()).max(5);
            let mut fast_tick = tokio::time::interval(Duration::from_secs(u64::from(cur_sec)));
            let debounce = usage_runner.usage_syncer.live_debounce();
            loop {
                tokio::select! {
                    _ = usage_shutdown.changed() => break,
                    Ok(()) = usage_interval_rx.changed() => {
                        let next_sec = (*usage_interval_rx.borrow()).max(5);
                        if next_sec != cur_sec {
                            cur_sec = next_sec;
                            let dur = Duration::from_secs(u64::from(cur_sec));
                            fast_tick = tokio::time::interval_at(tokio::time::Instant::now() + dur, dur);
                        }
                    }
                    _ = fast_tick.tick() => {
                        if let Err(err) = usage_runner.usage_syncer.sync_once().await {
                            tracing::warn!(error = %err, "用量周期增量同步失败");
                        }
                    }
                    Some(()) = activity_rx.recv() => {
                        tokio::time::sleep(debounce).await;
                        while activity_rx.try_recv().is_ok() {}
                        usage_runner.usage_syncer.mark_live_discover_if_due(now_timestamp_ms());
                        if let Err(err) = usage_runner.usage_syncer.sync_once().await {
                            tracing::warn!(error = %err, "活动触发用量同步失败");
                        }
                    }
                }
            }
        });

        // 3. 远程命令轮询与实时唤醒执行协程。
        let cmd_runner = Arc::clone(&self);
        let mut cmd_shutdown = shutdown_rx.clone();
        let cmd_restart_tx = restart_tx.clone();
        let cmd_handle = tokio::spawn(async move {
            let poll_sec = cmd_runner
                .cfg
                .read()
                .map(|g| g.effective_command_poll_sec())
                .unwrap_or(30);
            let mut ticker = tokio::time::interval(Duration::from_secs(u64::from(poll_sec.max(1))));
            loop {
                tokio::select! {
                    _ = cmd_shutdown.changed() => break,
                    _ = ticker.tick(), if poll_sec > 0 => {
                        if let Some(dec) = cmd_runner.poll_and_execute_commands().await {
                            if let Err(_closed) = cmd_restart_tx.send(Some(dec)) {}
                            break;
                        }
                    }
                    Some(()) = cmd_wake_rx.recv() => {
                        while cmd_wake_rx.try_recv().is_ok() {}
                        if let Some(dec) = cmd_runner.poll_and_execute_commands().await {
                            if let Err(_closed) = cmd_restart_tx.send(Some(dec)) {}
                            break;
                        }
                    }
                }
            }
        });

        // 先建立监听器但暂不消费事件，确保启动完整扫描期间的变化不会丢失。
        let watcher_pair = self.state_engine.watch_native_markers().ok();
        let (_watcher_guard, mut marker_rx, marker_overflow) = match watcher_pair {
            Some((watcher, rx, overflow)) => (Some(watcher), Some(rx), Some(overflow)),
            None => (None, None, None),
        };

        // 启动时必须先完成完整扫描和基线确认，之后才处理 marker/Codex 增量事件。
        let startup_engine = Arc::clone(&self.state_engine);
        let startup_sessions = tokio::task::spawn_blocking(move || startup_engine.snapshot_now())
            .await
            .unwrap_or_default();
        let startup_digest = sessions_digest(&startup_sessions);
        let mut startup_baseline_confirmed = false;
        {
            let mut syncer = self.session_syncer.lock().await;
            let work = syncer.replace_sessions(startup_sessions, true);
            match syncer.send(&self.http_client, work).await {
                Ok(response) => {
                    tracing::debug!(
                        sequence = response.accepted_sequence,
                        "启动完整状态基线已确认"
                    );
                    startup_baseline_confirmed = !response.resync_required;
                    if startup_baseline_confirmed && !*healthy_rx.borrow() {
                        self.upgrade_guard.finalize_first_healthy_report();
                        if let Err(_err) = healthy_tx.send(true) {}
                    }
                }
                Err(err) => {
                    tracing::warn!(error = %err, "启动完整状态基线同步失败，将在后续事件中重试");
                }
            }
        }

        let heartbeat_sec = self
            .cfg
            .read()
            .map(|g| g.effective_report_interval_sec())
            .unwrap_or(60);
        let mut report_interval_rx = self.report_interval_tx.subscribe();
        let heartbeat_duration = Duration::from_secs(u64::from(heartbeat_sec.max(5)));
        let mut heartbeat_tick = tokio::time::interval_at(
            tokio::time::Instant::now() + heartbeat_duration,
            heartbeat_duration,
        );
        let calibration_duration = Duration::from_secs(120);
        let mut calibration_tick = tokio::time::interval_at(
            tokio::time::Instant::now() + calibration_duration,
            calibration_duration,
        );
        let verify_deadline = tokio::time::sleep(upgrade_verify_timeout());
        tokio::pin!(verify_deadline);

        let mut last_digest = startup_digest;
        let mut last_mcp_ver: i64 = -1;
        let mut last_skill_ver: i64 = -1;
        let mut final_decision = UpgradeGuardDecision::Continue;

        loop {
            let mut trigger_report = false;
            let mut force_heartbeat = false;
            let mut dirty_sources = std::collections::BTreeSet::new();

            tokio::select! {
                _ = shutdown_rx.changed() => break,
                Ok(()) = restart_rx.changed() => {
                    if let Some(dec) = restart_rx.borrow().clone() {
                        final_decision = dec;
                        break;
                    }
                }
                _ = &mut verify_deadline, if !*healthy_rx.borrow() => {
                    let dec = self.upgrade_guard.trigger_rollback("新版本在健康观察期内未能完成首次上报");
                    if dec != UpgradeGuardDecision::Continue {
                        final_decision = dec;
                        break;
                    }
                }
                _ = heartbeat_tick.tick() => {
                    trigger_report = true;
                    force_heartbeat = true;
                }
                Ok(()) = report_interval_rx.changed() => {
                    let sec = (*report_interval_rx.borrow()).max(5);
                    let dur = Duration::from_secs(u64::from(sec));
                    heartbeat_tick = tokio::time::interval_at(tokio::time::Instant::now() + dur, dur);
                }
                _ = calibration_tick.tick() => {
                    trigger_report = true;
                }
                Some(source) = async {
                    match marker_rx.as_mut() {
                        Some(rx) => rx.recv().await,
                        None => std::future::pending().await,
                    }
                } => {
                    dirty_sources.insert(source);
                    while let Some(next) = marker_rx.as_mut().and_then(|rx| rx.try_recv().ok()) {
                        dirty_sources.insert(next);
                    }
                    if marker_overflow
                        .as_ref()
                        .is_some_and(|overflow| overflow.swap(false, Ordering::AcqRel))
                    {
                        dirty_sources.clear();
                        dirty_sources.insert(SourceKey::All);
                    }
                    trigger_report = true;
                }
            }

            if trigger_report {
                if force_heartbeat && dirty_sources.is_empty() && startup_baseline_confirmed {
                    let response = {
                        let mut syncer = self.session_syncer.lock().await;
                        syncer
                            .heartbeat(&self.http_client)
                            .await
                            .map(ResponseEnvelope::Heartbeat)
                    };
                    match response {
                        Ok(ResponseEnvelope::Heartbeat(resp)) => {
                            if resp.pending_commands > 0 {
                                if let Err(_full) = cmd_wake_tx.try_send(()) {}
                            }
                            if resp.resync_required {
                                let eng = Arc::clone(&self.state_engine);
                                let sessions =
                                    tokio::task::spawn_blocking(move || eng.snapshot_now())
                                        .await
                                        .unwrap_or_default();
                                let mut syncer = self.session_syncer.lock().await;
                                let work = syncer.replace_sessions(sessions, true);
                                if let Err(err) = syncer.send(&self.http_client, work).await {
                                    tracing::warn!(error = %err, "心跳触发重新基线失败");
                                }
                            }
                        }
                        Err(err) => {
                            tracing::warn!(error = %err, "状态心跳上报失败");
                        }
                        Ok(ResponseEnvelope::Sync(_)) => {}
                    }
                    continue;
                }

                let engine = Arc::clone(&self.state_engine);
                let sessions = if !force_heartbeat && !dirty_sources.is_empty() {
                    let mut latest = Vec::new();
                    if startup_baseline_confirmed {
                        for source in dirty_sources {
                            let engine = Arc::clone(&engine);
                            let refreshed = match source {
                                SourceKey::All => {
                                    tokio::task::spawn_blocking(move || engine.snapshot_now()).await
                                }
                                SourceKey::Agent(agent) => tokio::task::spawn_blocking(move || {
                                    engine.snapshot_agent(&agent, now_timestamp_ms())
                                })
                                .await,
                                SourceKey::CodexPath(path) => tokio::task::spawn_blocking(move || {
                                    engine.snapshot_codex_path(&path, now_timestamp_ms())
                                })
                                .await,
                            };
                            match refreshed {
                                Ok(snapshot) => latest = snapshot,
                                Err(err) => {
                                    tracing::warn!(error = %err, "刷新状态来源失败");
                                    latest.clear();
                                    break;
                                }
                            }
                        }
                    } else {
                        latest = tokio::task::spawn_blocking(move || engine.snapshot_now())
                            .await
                            .unwrap_or_default();
                    }
                    latest
                } else {
                    tokio::task::spawn_blocking(move || engine.snapshot_now())
                        .await
                        .unwrap_or_default()
                };
                if sessions.is_empty() && !*healthy_rx.borrow() {
                    tracing::debug!("首次状态扫描结果为空");
                }
                let digest = sessions_digest(&sessions);
                if digest != last_digest || !startup_baseline_confirmed {
                    if digest != last_digest {
                        if let Err(_full) = activity_tx.try_send(()) {}
                    }
                    let response = {
                        let mut syncer = self.session_syncer.lock().await;
                        let work = syncer.replace_sessions(sessions, false);
                        syncer.send(&self.http_client, work).await.map(ResponseEnvelope::Sync)
                    };
                    match response {
                        Ok(ResponseEnvelope::Sync(resp)) => {
                            last_digest = digest;
                            if !resp.resync_required {
                                startup_baseline_confirmed = true;
                            }
                            if !*healthy_rx.borrow() {
                                let mut can_cleanup = true;
                                if let Some(marker) = self.upgrade_guard.peek_pending_marker() {
                                    if marker.rolled_back || marker.rollback_failed {
                                        can_cleanup =
                                            self.report_upgrade_marker_outcome(&marker).await;
                                    }
                                }
                                if can_cleanup {
                                    self.upgrade_guard.finalize_first_healthy_report();
                                    if let Err(_err) = healthy_tx.send(true) {}
                                }
                            }
                            if resp.pending_commands > 0 {
                                if let Err(_full) = cmd_wake_tx.try_send(()) {}
                            }
                            if resp.mcp_config_version > 0
                                && resp.mcp_config_version != last_mcp_ver
                            {
                                last_mcp_ver = resp.mcp_config_version;
                                if let Some(ref tx) = self.mcp_wake_tx {
                                    if let Err(_full) = tx.try_send(()) {}
                                }
                            }
                            if resp.skill_config_version > 0
                                && resp.skill_config_version != last_skill_ver
                            {
                                last_skill_ver = resp.skill_config_version;
                                if let Some(ref tx) = self.skill_wake_tx {
                                    if let Err(_full) = tx.try_send(()) {}
                                }
                            }
                        }
                        Ok(ResponseEnvelope::Heartbeat(resp)) => {
                            if resp.pending_commands > 0 {
                                if let Err(_full) = cmd_wake_tx.try_send(()) {}
                            }
                            if resp.resync_required {
                                let eng = Arc::clone(&self.state_engine);
                                let sessions =
                                    tokio::task::spawn_blocking(move || eng.snapshot_now())
                                        .await
                                        .unwrap_or_default();
                                let mut syncer = self.session_syncer.lock().await;
                                let work = syncer.replace_sessions(sessions, true);
                                if let Err(err) = syncer.send(&self.http_client, work).await {
                                    tracing::warn!(error = %err, "心跳触发重新基线失败");
                                }
                            }
                        }
                        Err(err) => {
                            tracing::warn!(error = %err, "状态心跳上报失败");
                        }
                    }
                }
            }
        }

        if let Some(h) = ext_bridge_handle {
            h.abort();
        }
        quota_handle.abort();
        usage_handle.abort();
        cmd_handle.abort();

        let final_sync = async {
            let engine = Arc::clone(&self.state_engine);
            let sessions = tokio::task::spawn_blocking(move || engine.snapshot_now())
                .await
                .unwrap_or_default();
            let mut syncer = self.session_syncer.lock().await;
            let work = syncer.replace_sessions(sessions, false);
            syncer.send(&self.http_client, work).await
        };
        match tokio::time::timeout(Duration::from_secs(3), final_sync).await {
            Ok(Ok(response)) => {
                tracing::debug!(
                    sequence = response.accepted_sequence,
                    resync_required = response.resync_required,
                    "退出前状态同步已确认"
                );
            }
            Ok(Err(err)) => {
                tracing::warn!(error = %err, "退出前状态同步失败，将依赖启动时重新基线");
            }
            Err(_) => {
                tracing::warn!("退出前状态同步超过 3 秒，保留已确认检查点");
            }
        }
        let syncer = self.session_syncer.lock().await;
        if let Err(err) = syncer.persist_checkpoint() {
            tracing::warn!(error = %err, "正常退出写入监测基线失败");
        }
        final_decision
    }

    async fn poll_and_execute_commands(&self) -> Option<UpgradeGuardDecision> {
        let commands = match self.http_client.pull_commands(4).await {
            Ok(cmds) => cmds,
            Err(err) => {
                tracing::debug!(error = %err, "拉取远程命令失败");
                return None;
            }
        };
        for cmd in commands {
            let is_self_update = cmd.command_type == CommandType::SelfUpdate;
            let res = self.execute_remote_command(&cmd).await;
            let succeeded = res.status == CommandStatus::Succeeded;
            let restart_scheduled = is_self_update
                && succeeded
                && res
                    .result_json
                    .as_deref()
                    .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
                    .and_then(|v| {
                        v.get("restart_scheduled")
                            .and_then(serde_json::Value::as_bool)
                    })
                    .unwrap_or(false);

            if let Err(err) = self.http_client.complete_command(&cmd.id, res).await {
                tracing::warn!(command_id = %cmd.id, error = %err, "回报远程命令结果失败");
            }

            if restart_scheduled {
                let exit_code = if is_supervised() {
                    if needs_nonzero_exit_for_restart() {
                        EXIT_CODE_LEGACY_SYSTEMD_RESTART
                    } else {
                        0
                    }
                } else {
                    let args: Vec<std::ffi::OsString> = std::env::args_os().skip(1).collect();
                    if let Err(err) = spawn_detached(&self.exe_path, &args, &[]) {
                        tracing::error!(error = %err, "独立模式拉起新版本进程失败");
                    }
                    0
                };
                return Some(UpgradeGuardDecision::ExitSelfUpdateRestart(exit_code));
            }
        }
        None
    }

    async fn report_upgrade_marker_outcome(&self, marker: &UpgradeMarker) -> bool {
        let machine_id = self
            .cfg
            .read()
            .map(|g| g.machine_id.clone())
            .unwrap_or_default();
        let status = if marker.rolled_back {
            CommandStatus::RolledBack
        } else {
            CommandStatus::Failed
        };
        let stage = if marker.rolled_back {
            Some(CommandStage::RolledBack)
        } else {
            Some(CommandStage::Failed)
        };
        let req = CommandResultRequest {
            machine_id,
            status,
            stage,
            stage_message: marker.rollback_err.clone(),
            error_message: marker.rollback_err.clone(),
            result_json: None,
        };
        match self
            .http_client
            .complete_command(&marker.command_id, req)
            .await
        {
            Ok(()) => true,
            Err(err) => {
                tracing::warn!(command_id = %marker.command_id, error = %err, "补报自更新回滚结果失败，保留标记等待下次重试");
                false
            }
        }
    }

    /// 执行单条中心下发的采集端远程运维命令并产出 `CommandResultRequest`。
    pub async fn execute_remote_command(&self, cmd: &MachineCommand) -> CommandResultRequest {
        let machine_id = self
            .cfg
            .read()
            .map(|g| g.machine_id.clone())
            .unwrap_or_default();

        if let Some(ref handler) = self.external_handler {
            if handler.handles(cmd.command_type) {
                return handler.execute(cmd).await;
            }
        }

        match cmd.command_type {
            CommandType::GetUsageConfig => {
                let mut snap = self
                    .cfg
                    .read()
                    .map(|g| g.usage_config_snapshot())
                    .unwrap_or_else(|_| MonitorConfig::default().usage_config_snapshot());
                snap.version = self.build_version.clone();
                snap.autostart_enabled = self.setup_manager.autostart_enabled();
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::UpdateUsageConfig => {
                let snap_res = self
                    .cfg
                    .write()
                    .map(|mut g| {
                        let mut s = g.apply_usage_update(
                            cmd.payload.usage_disabled_agents.as_deref(),
                            cmd.payload.usage_enabled,
                            cmd.payload.report_interval_sec,
                            cmd.payload.usage_interval_sec,
                            cmd.payload.usage_discover_sec,
                            cmd.payload.usage_wsl_mode.as_deref(),
                            (!cmd.payload.usage_dirs.is_empty()).then_some(&cmd.payload.usage_dirs),
                            cmd.payload.clear_usage_dirs,
                        );
                        s.version = self.build_version.clone();
                        let persist = g.persist_mutable_fields();
                        (s, persist)
                    })
                    .map_err(|_| ());
                match snap_res {
                    Ok((snap, Ok(()))) => {
                        if cmd.payload.reset_cursors {
                            if let Err(err) = self.usage_syncer.reset_cursors() {
                                return err_cmd_result(machine_id, err.to_string());
                            }
                        } else {
                            self.usage_syncer.force_discover();
                        }
                        if let Some(enabled) = cmd.payload.autostart_enabled {
                            if let Err(err) = self.setup_manager.set_autostart(enabled) {
                                return err_cmd_result(machine_id, err.to_string());
                            }
                        }
                        if let Ok(guard) = self.cfg.read() {
                            let _ = self.usage_interval_tx.send(guard.effective_usage_interval_sec());
                            let _ = self.report_interval_tx.send(guard.effective_report_interval_sec());
                        }
                        let mut snap = snap;
                        snap.autostart_enabled = self.setup_manager.autostart_enabled();
                        if let Ok(guard) = self.usage_wake_tx.lock() {
                            if let Some(ref tx) = *guard {
                                if let Err(_full) = tx.try_send(()) {}
                            }
                        }
                        ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
                    }
                    Ok((_, Err(err))) => err_cmd_result(machine_id, err.to_string()),
                    Err(_) => err_cmd_result(machine_id, String::from("配置锁异常")),
                }
            }
            CommandType::RescanUsage => {
                if let (Some(from_ms), Some(to_ms)) =
                    (cmd.payload.rescan_from_ms, cmd.payload.rescan_to_ms)
                {
                    if let Err(err) = self.usage_syncer.request_rescan_range(from_ms, to_ms) {
                        return err_cmd_result(machine_id, err.to_string());
                    }
                } else if cmd.payload.reset_cursors {
                    if let Err(err) = self.usage_syncer.reset_cursors() {
                        return err_cmd_result(machine_id, err.to_string());
                    }
                } else {
                    self.usage_syncer.force_discover();
                }
                match self.usage_syncer.sync_once().await {
                    Ok(count) => ok_cmd_result(
                        machine_id,
                        Some(format!(
                            "{{\"rescanned\":true,\"uploaded\":{count},\"from_ms\":{},\"to_ms\":{}}}",
                            cmd.payload.rescan_from_ms.unwrap_or(0),
                            cmd.payload.rescan_to_ms.unwrap_or(0)
                        )),
                    ),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::GetStatusConfig => {
                let mut snap = self.setup_manager.status_snapshot(Vec::new());
                snap.version = self.build_version.clone();
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::SetupStatusHooks => {
                if cmd.payload.status_disabled_agents.is_some()
                    || !cmd.payload.status_modes.is_empty()
                    || cmd.payload.clear_status_modes
                {
                    if let Ok(mut g) = self.cfg.write() {
                        let _updated = g.apply_status_update(
                            cmd.payload.status_disabled_agents.as_deref(),
                            (!cmd.payload.status_modes.is_empty())
                                .then_some(&cmd.payload.status_modes),
                            cmd.payload.clear_status_modes,
                        );
                        if let Err(err) = g.persist_mutable_fields() {
                            return err_cmd_result(machine_id, err.to_string());
                        }
                    }
                }
                let mut results = Vec::new();
                for agent in &cmd.payload.uninstall_agents {
                    results.push(self.setup_manager.setup_agent(agent, true));
                }
                let mut install_list: Vec<String> = Vec::new();
                if cmd.payload.install_all {
                    if let Ok(detected) = self.setup_manager.detect_agents() {
                        for info in detected {
                            if info.installed
                                && info.supports_hook
                                && !info.disabled
                                && !install_list.contains(&info.agent)
                            {
                                install_list.push(info.agent);
                            }
                        }
                    }
                }
                for agent in &cmd.payload.install_agents {
                    let clean = core_types::common::sanitize_agent_slug(agent);
                    if clean != "unknown" && !install_list.contains(&clean) {
                        install_list.push(clean);
                    }
                }
                for agent in install_list {
                    results.push(self.setup_manager.setup_agent(&agent, false));
                }
                let mut snap = self.setup_manager.status_snapshot(results);
                snap.version = self.build_version.clone();
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::RefreshQuota => {
                let filter = cmd.payload.quota_agent.as_deref().unwrap_or("");
                let (snaps, diags) = self.quota_syncer.collect(None, filter, true).await;
                let req = self.quota_syncer.build_report_request(
                    filter,
                    snaps,
                    diags,
                    now_timestamp_ms(),
                );
                if let Err(err) = self.http_client.report_quotas(req).await {
                    return err_cmd_result(machine_id, err.to_string());
                }
                ok_cmd_result(
                    machine_id,
                    serde_json::to_string(&serde_json::json!({
                        "refreshed": true,
                        "agent": filter,
                    }))
                    .ok(),
                )
            }
            CommandType::GetQuotaConfig => {
                let diags = self.quota_syncer.diagnostics();
                let mut snap = self
                    .cfg
                    .read()
                    .map(|g| g.quota_config_snapshot(diags))
                    .unwrap_or_else(|_| MonitorConfig::default().quota_config_snapshot(Vec::new()));
                snap.version = self.build_version.clone();
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::UpdateQuotaConfig => {
                let update_res = self
                    .cfg
                    .write()
                    .map(|mut g| {
                        let _ = g.apply_quota_update(
                            cmd.payload.quota_disabled_agents.as_deref(),
                            cmd.payload.quota_interval_sec,
                        );
                        let new_sec = g.effective_quota_interval_sec();
                        let persist = g.persist_mutable_fields();
                        (new_sec, persist)
                    })
                    .map_err(|_| ());
                match update_res {
                    Ok((new_sec, Ok(()))) => {
                        if let Err(_closed) = self.quota_interval_tx.send(new_sec) {}
                        let (snaps, diags) = self.quota_syncer.collect(None, "", true).await;
                        let req = self.quota_syncer.build_report_request(
                            "",
                            snaps,
                            diags,
                            now_timestamp_ms(),
                        );
                        if let Err(err) = self.http_client.report_quotas(req).await {
                            tracing::warn!(error = %err, "更新额度配置后强制刷新上报失败");
                        }
                        let fresh_diags = self.quota_syncer.diagnostics();
                        let mut snap = self
                            .cfg
                            .read()
                            .map(|g| g.quota_config_snapshot(fresh_diags))
                            .unwrap_or_else(|_| {
                                MonitorConfig::default().quota_config_snapshot(Vec::new())
                            });
                        snap.version = self.build_version.clone();
                        ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
                    }
                    Ok((_, Err(err))) => err_cmd_result(machine_id, err.to_string()),
                    Err(_) => err_cmd_result(machine_id, String::from("配置锁异常")),
                }
            }
            CommandType::SelfUpdate => self.execute_self_update_command(cmd, machine_id).await,
            _ => err_cmd_result(
                machine_id,
                format!("采集端未实现远程命令类型: {:?}", cmd.command_type),
            ),
        }
    }

    async fn report_progress_best_effort(
        &self,
        cmd_id: &str,
        stage: CommandStage,
        message: Option<String>,
        progress: u8,
        extend_sec: Option<u32>,
        result_json: Option<String>,
    ) {
        if let Err(err) = self
            .http_client
            .report_command_progress_ext(cmd_id, stage, message, progress, extend_sec, result_json)
            .await
        {
            tracing::debug!(command_id = %cmd_id, error = %err, "上报自更新阶段进度失败");
        }
    }

    async fn execute_self_update_command(
        &self,
        cmd: &MachineCommand,
        machine_id: String,
    ) -> CommandResultRequest {
        if self.local_server_mode {
            return err_cmd_result(
                machine_id,
                String::from("self_update is disabled in local-server mode"),
            );
        }
        if self.exe_path.as_os_str().is_empty() {
            return err_cmd_result(machine_id, String::from("无法解析当前可执行文件路径"));
        }

        let cfg_snap = self.cfg.read().map(|g| g.clone()).unwrap_or_default();
        let server_url = cfg_snap.server_url.trim().trim_end_matches('/').to_owned();
        let api_key = cfg_snap.key.trim().to_owned();

        let (resolved_url, url_kind) = match resolve_self_update_url(
            &server_url,
            cmd.payload.target_version.as_deref(),
            cmd.payload.download_url.as_deref(),
        ) {
            Ok(pair) => pair,
            Err(err) => return err_cmd_result(machine_id, err.to_string()),
        };

        let payload_sha = cmd
            .payload
            .sha256
            .as_deref()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        if let Some(ref s) = payload_sha {
            if !is_valid_sha256_hex(s) {
                return err_cmd_result(machine_id, String::from("无效的 sha256 校验摘要格式"));
            }
        }
        if url_kind == DownloadUrlKind::ExternalHttps && payload_sha.is_none() {
            return err_cmd_result(
                machine_id,
                String::from("外部 download_url 必须显式提供 64 位 sha256 校验摘要"),
            );
        }

        self.report_progress_best_effort(
            &cmd.id,
            CommandStage::Downloading,
            Some(String::from("正在准备下载新版本")),
            0,
            Some(180),
            None,
        )
        .await;

        let new_path = PathBuf::from(format!("{}.new", self.exe_path.display()));
        let mut expected_sha = payload_sha.clone();
        let mut to_version = cmd
            .payload
            .target_version
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("latest")
            .to_owned();
        let mut downloaded_bytes: u64 = 0;
        let mut got_sha = String::new();
        let mut external_url: Option<String> = None;

        match url_kind {
            DownloadUrlKind::TrustedServer => {
                let no_redir_client = match reqwest::Client::builder()
                    .redirect(reqwest::redirect::Policy::none())
                    .connect_timeout(SELF_UPDATE_CONNECT_TIMEOUT)
                    .timeout(SELF_UPDATE_TOTAL_TIMEOUT)
                    .build()
                {
                    Ok(c) => c,
                    Err(err) => {
                        return err_cmd_result(machine_id, format!("创建下载客户端失败: {err}"))
                    }
                };

                let mut cur_url = resolved_url.clone();
                let mut completed_from_server = false;
                let mut tried_redirect_fallback = false;

                for _hop in 0..5 {
                    let mut req = no_redir_client
                        .get(&cur_url)
                        .header(USER_AGENT, format!("qingya/{}", self.build_version));
                    if !api_key.is_empty() {
                        req = req
                            .header(AUTHORIZATION, format!("Bearer {api_key}"))
                            .header(HEADER_AUTH_KEY, api_key.as_str());
                    }
                    // 等待服务端拉取或转发安装包期间每 25s 续期一次租约，防止下载阶段误判超时。
                    let mut send_fut = std::pin::pin!(req.send());
                    let mut keepalive = tokio::time::interval(Duration::from_secs(25));
                    keepalive.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                    let _ = keepalive.tick().await;
                    let resp_res = loop {
                        tokio::select! {
                            res = &mut send_fut => break res,
                            _ = keepalive.tick() => {
                                self.report_progress_best_effort(
                                    &cmd.id,
                                    CommandStage::Downloading,
                                    Some(String::from("正在等待服务端准备安装包")),
                                    2,
                                    Some(180),
                                    None,
                                )
                                .await;
                            }
                        }
                    };
                    let resp = match resp_res {
                        Ok(r) => r,
                        Err(err) => {
                            if !tried_redirect_fallback && cur_url.contains("proxy=1") {
                                tried_redirect_fallback = true;
                                cur_url = cur_url.replace("proxy=1", "proxy=0");
                                self.report_progress_best_effort(
                                    &cmd.id,
                                    CommandStage::Downloading,
                                    Some(String::from("服务端代理下载超时，切换直连/加速源")),
                                    3,
                                    Some(180),
                                    None,
                                )
                                .await;
                                continue;
                            }
                            return err_cmd_result(
                                machine_id,
                                format!("从服务端下载新版本失败: {err}"),
                            );
                        }
                    };
                    let status = resp.status();

                    let hdr_sha = resp
                        .headers()
                        .get("x-checksum-sha256")
                        .or_else(|| resp.headers().get("x-content-sha256"))
                        .and_then(|v| v.to_str().ok())
                        .map(|s| s.trim().to_ascii_lowercase())
                        .filter(|s| !s.is_empty());
                    let hdr_ver = resp
                        .headers()
                        .get("x-release-version")
                        .and_then(|v| v.to_str().ok())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned);

                    if let Some(ref hs) = hdr_sha {
                        if !is_valid_sha256_hex(hs) {
                            return err_cmd_result(
                                machine_id,
                                String::from("服务端返回非法 sha256 校验头"),
                            );
                        }
                        if let Some(ref ps) = payload_sha {
                            if ps != hs {
                                return err_cmd_result(
                                    machine_id,
                                    String::from("命令载荷与服务端返回的 sha256 校验摘要不一致"),
                                );
                            }
                        }
                        if expected_sha.is_none() {
                            expected_sha = Some(hs.clone());
                        }
                    }
                    if let Some(hv) = hdr_ver {
                        to_version = hv;
                    }

                    if status.is_redirection() {
                        let Some(loc) = resp
                            .headers()
                            .get(reqwest::header::LOCATION)
                            .and_then(|v| v.to_str().ok())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        else {
                            return err_cmd_result(
                                machine_id,
                                String::from("服务端重定向响应缺少 Location 头"),
                            );
                        };
                        let next_url = match Url::parse(&cur_url).and_then(|u| u.join(loc)) {
                            Ok(u) => u.to_string(),
                            Err(err) => {
                                return err_cmd_result(
                                    machine_id,
                                    format!("解析服务端重定向地址失败: {err}"),
                                );
                            }
                        };
                        match validate_upgrade_download_url(&server_url, &next_url) {
                            Ok(DownloadUrlKind::TrustedServer) => {
                                cur_url = next_url;
                                continue;
                            }
                            Ok(DownloadUrlKind::ExternalHttps) => {
                                external_url = Some(next_url);
                                break;
                            }
                            Err(err) => return err_cmd_result(machine_id, err.to_string()),
                        }
                    }

                    if !status.is_success() {
                        if !tried_redirect_fallback
                            && cur_url.contains("proxy=1")
                            && status.is_server_error()
                        {
                            tried_redirect_fallback = true;
                            cur_url = cur_url.replace("proxy=1", "proxy=0");
                            self.report_progress_best_effort(
                                &cmd.id,
                                CommandStage::Downloading,
                                Some(String::from("服务端代理下载异常，切换直连/加速源")),
                                3,
                                Some(180),
                                None,
                            )
                            .await;
                            continue;
                        }
                        let body = resp.text().await.unwrap_or_default();
                        return err_cmd_result(
                            machine_id,
                            format!("下载新版本失败 (HTTP {status}): {}", body.trim()),
                        );
                    }

                    match self
                        .stream_response_to_file(&cmd.id, resp, &new_path, "服务端")
                        .await
                    {
                        Ok((n, sha)) => {
                            downloaded_bytes = n;
                            got_sha = sha;
                            completed_from_server = true;
                            break;
                        }
                        Err(err) => return err_cmd_result(machine_id, err),
                    }
                }

                if !completed_from_server && external_url.is_none() {
                    return err_cmd_result(machine_id, String::from("服务端重定向次数过多"));
                }
            }
            DownloadUrlKind::ExternalHttps => {
                external_url = Some(resolved_url);
            }
        }

        if let Some(ext_url) = external_url {
            let candidates = build_external_download_candidates(&ext_url);
            let ext_client = match reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::custom(|attempt| {
                    if attempt.previous().len() >= 10 {
                        attempt.error("too many redirects")
                    } else if !attempt.url().scheme().eq_ignore_ascii_case("https") {
                        attempt.error("refusing redirect to non-https external url")
                    } else {
                        attempt.follow()
                    }
                }))
                .connect_timeout(SELF_UPDATE_CONNECT_TIMEOUT)
                .timeout(SELF_UPDATE_TOTAL_TIMEOUT)
                .build()
            {
                Ok(c) => c,
                Err(err) => {
                    return err_cmd_result(machine_id, format!("创建外部下载客户端失败: {err}"))
                }
            };

            let mut last_err = String::from("未能从任何下载源拉取新版本");
            let mut ok_dl = false;
            for (label, cand_url) in candidates {
                self.report_progress_best_effort(
                    &cmd.id,
                    CommandStage::Downloading,
                    Some(format!("正在通过 {label} 下载新版本")),
                    5,
                    Some(180),
                    None,
                )
                .await;
                let resp = match ext_client
                    .get(&cand_url)
                    .header(USER_AGENT, format!("qingya/{}", self.build_version))
                    .send()
                    .await
                {
                    Ok(r) => r,
                    Err(err) => {
                        last_err = format!("{label}: {err}");
                        continue;
                    }
                };
                if !resp.status().is_success() {
                    last_err = format!("{label}: HTTP {}", resp.status());
                    continue;
                }
                match self
                    .stream_response_to_file(&cmd.id, resp, &new_path, &label)
                    .await
                {
                    Ok((n, sha)) => {
                        downloaded_bytes = n;
                        got_sha = sha;
                        ok_dl = true;
                        break;
                    }
                    Err(err) => {
                        last_err = format!("{label}: {err}");
                    }
                }
            }
            if !ok_dl {
                if let Err(_e) = std::fs::remove_file(&new_path) {}
                return err_cmd_result(machine_id, last_err);
            }
        }

        // 步骤 2：校验 SHA-256 与试跑预检
        self.report_progress_best_effort(
            &cmd.id,
            CommandStage::Verifying,
            Some(String::from("正在校验文件哈希并执行新版本自检")),
            95,
            Some(60),
            None,
        )
        .await;

        if let Some(ref exp) = expected_sha {
            if got_sha != *exp {
                if let Err(_e) = std::fs::remove_file(&new_path) {}
                return err_cmd_result(
                    machine_id,
                    format!("sha256 校验不匹配: 期望 {exp}，实际 {got_sha}"),
                );
            }
        } else if url_kind == DownloadUrlKind::ExternalHttps {
            if let Err(_e) = std::fs::remove_file(&new_path) {}
            return err_cmd_result(machine_id, String::from("缺少有效的 sha256 校验摘要"));
        }

        if let Err(err) =
            run_staged_binary_preflight(&new_path, cfg_snap.config_path.as_deref()).await
        {
            if let Err(_e) = std::fs::remove_file(&new_path) {}
            return err_cmd_result(machine_id, err);
        }

        // 步骤 3：排空本地网关、落盘升级事务标记并原子替换二进制
        self.report_progress_best_effort(
            &cmd.id,
            CommandStage::Restarting,
            Some(String::from("自检通过，正在替换程序并准备重启")),
            98,
            Some(90),
            None,
        )
        .await;

        if let Some(ref hook) = self.pre_restart_hook {
            hook().await;
        }

        let bak_path = format!("{}.bak", self.exe_path.display());
        let marker = UpgradeMarker {
            command_id: cmd.id.clone(),
            machine_id: machine_id.clone(),
            from_version: self.build_version.clone(),
            to_version: to_version.clone(),
            from_sha256: self.binary_sha256.clone(),
            to_sha256: Some(got_sha.clone()),
            backup_path: bak_path,
            started_at_ms: now_timestamp_ms(),
            boot_count: 0,
            rolled_back: false,
            rollback_failed: false,
            rollback_err: None,
        };
        if let Err(err) = save_upgrade_marker(&self.exe_path, &marker) {
            if let Err(_e) = std::fs::remove_file(&new_path) {}
            return err_cmd_result(machine_id, format!("写入升级标记失败: {err}"));
        }

        if let Err(err) = replace_binary_with_rollback(&self.exe_path, &new_path) {
            remove_upgrade_marker(&self.exe_path);
            if let Err(_e) = std::fs::remove_file(&new_path) {}
            return err_cmd_result(machine_id, format!("原子替换二进制失败: {err}"));
        }

        let res_json = serde_json::json!({
            "from_version": self.build_version,
            "to_version": to_version,
            "from_sha256": self.binary_sha256,
            "sha256": got_sha,
            "bytes": downloaded_bytes,
            "restart_scheduled": true,
        })
        .to_string();

        self.report_progress_best_effort(
            &cmd.id,
            CommandStage::AwaitingOnline,
            Some(String::from("替换完成，正在重启并等待新版本上线")),
            100,
            Some(90),
            Some(res_json.clone()),
        )
        .await;

        // 返回 Succeeded + Stage::Restarting + restart_scheduled=true，由服务端延后至新版本心跳上线再终态完成。
        CommandResultRequest {
            machine_id,
            status: CommandStatus::Succeeded,
            stage: Some(CommandStage::Restarting),
            stage_message: Some(String::from("替换完成，正在重启并等待新版本上线")),
            error_message: None,
            result_json: Some(res_json),
        }
    }

    async fn stream_response_to_file(
        &self,
        cmd_id: &str,
        mut resp: reqwest::Response,
        dest: &Path,
        source_label: &str,
    ) -> Result<(u64, String), String> {
        let total = resp.content_length().unwrap_or(0);
        if total > MAX_SELF_UPDATE_BYTES {
            return Err(format!("安装包体积超限 ({total} bytes)"));
        }
        if let Err(_e) = std::fs::remove_file(dest) {}
        let mut file = tokio::fs::File::create(dest)
            .await
            .map_err(|err| format!("创建暂存安装包失败: {err}"))?;
        let mut hasher = Sha256::new();
        let mut written: u64 = 0;
        let mut last_pct: u8 = 0;
        let mut last_report = Instant::now();

        loop {
            let chunk_opt = tokio::time::timeout(Duration::from_secs(30), resp.chunk())
                .await
                .map_err(|_| format!("{source_label} 下载停滞超时"))?
                .map_err(|err| format!("读取下载流失败: {err}"))?;
            let Some(chunk) = chunk_opt else {
                break;
            };
            written = written.saturating_add(chunk.len() as u64);
            if written > MAX_SELF_UPDATE_BYTES {
                drop(file);
                if let Err(_e) = std::fs::remove_file(dest) {}
                return Err(format!(
                    "安装包体积超过上限 ({MAX_SELF_UPDATE_BYTES} bytes)"
                ));
            }
            hasher.update(&chunk);
            file.write_all(&chunk)
                .await
                .map_err(|err| format!("写入暂存安装包失败: {err}"))?;

            let pct = written.saturating_mul(90).checked_div(total).map_or_else(
                || last_pct.min(85),
                |p| u8::try_from(p.min(90)).unwrap_or(90),
            );
            if pct >= last_pct.saturating_add(10) || last_report.elapsed() >= Duration::from_secs(1)
            {
                last_pct = pct;
                last_report = Instant::now();
                let msg = if total > 0 {
                    format!(
                        "正在从 {source_label} 下载（{:.1} / {:.1} MB）",
                        written as f64 / (1024.0 * 1024.0),
                        total as f64 / (1024.0 * 1024.0)
                    )
                } else {
                    format!(
                        "正在从 {source_label} 下载（已下载 {:.1} MB）",
                        written as f64 / (1024.0 * 1024.0)
                    )
                };
                self.report_progress_best_effort(
                    cmd_id,
                    CommandStage::Downloading,
                    Some(msg),
                    pct,
                    Some(180),
                    None,
                )
                .await;
            }
        }

        file.sync_all()
            .await
            .map_err(|err| format!("刷盘暂存安装包失败: {err}"))?;
        drop(file);

        if written == 0 {
            if let Err(_e) = std::fs::remove_file(dest) {}
            return Err(String::from("下载的安装包为空"));
        }
        Ok((written, hex::encode(hasher.finalize())))
    }
}

async fn run_staged_binary_preflight(
    staged_path: &Path,
    config_path: Option<&Path>,
) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(staged_path, std::fs::Permissions::from_mode(0o755))
            .map_err(|err| format!("设置新程序执行权限失败: {err}"))?;
    }

    let mut cmd = tokio::process::Command::new(staged_path);
    if let Some(cfg) = config_path.filter(|p| !p.as_os_str().is_empty()) {
        cmd.args(["monitor", "--self-check", "--config"]).arg(cfg);
    } else {
        cmd.arg("--version");
    }
    let out = tokio::time::timeout(Duration::from_secs(15), cmd.output())
        .await
        .map_err(|_| String::from("新版本试跑自检超时"))?
        .map_err(|err| format!("启动新版本自检进程失败: {err}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let detail = if !stderr.trim().is_empty() {
            stderr.trim()
        } else {
            stdout.trim()
        };
        let brief: String = detail.chars().take(220).collect();
        return Err(if brief.is_empty() {
            format!("新版本试跑自检失败 (exit {})", out.status)
        } else {
            format!("新版本试跑自检失败: {brief}")
        });
    }
    Ok(())
}

pub fn ok_cmd_result(machine_id: String, result_json: Option<String>) -> CommandResultRequest {
    CommandResultRequest {
        machine_id,
        status: CommandStatus::Succeeded,
        stage: Some(CommandStage::Completed),
        stage_message: None,
        error_message: None,
        result_json,
    }
}

pub fn err_cmd_result(machine_id: String, err_msg: String) -> CommandResultRequest {
    CommandResultRequest {
        machine_id,
        status: CommandStatus::Failed,
        stage: Some(CommandStage::Failed),
        stage_message: Some(err_msg.clone()),
        error_message: Some(err_msg),
        result_json: None,
    }
}
