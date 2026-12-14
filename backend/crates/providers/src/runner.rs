//! 轻芽开发机常驻采集协调器（`MonitorRunner`）：串联 `StateEngine`、`UsageSyncer`、`QuotaSyncer`、v2 HTTP 上报器、远程命令轮询与 `ManagedUpgradeGuard`。

use std::sync::Arc;
use std::time::Duration;

use core_types::command::{
    CommandProgressRequest, CommandResultRequest, CommandStage, CommandStatus, CommandType,
    CommandsPullRequest, CommandsPullResponse, MachineCommand,
};
use core_types::common::{now_timestamp_ms, API_V2_PREFIX, HEADER_AUTH_KEY};
use core_types::quota::{QuotaReportRequest, QuotaReportResponse};
use core_types::session::{ReportRequest, ReportResponse, Session};
use core_types::usage::{UsageReportRequest, UsageReportResponse};
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION, CONTENT_TYPE};
use tokio::sync::{mpsc, watch};

use crate::config::{MonitorConfig, SharedMonitorConfig};
use crate::quota_sync::QuotaSyncer;
use crate::quotas::default_quota_probes;
use crate::setup::{DefaultHookSetupManager, SetupOptions};
use crate::state_engine::{sessions_digest, StateEngine};
use crate::upgrade::{ManagedUpgradeGuard, UpgradeGuardDecision, upgrade_verify_timeout};
use crate::usage_sync::{AccountKeyResolver, UsageReporter, UsageSyncer};
use crate::{BoxFuture, HookSetupManager, ProviderError};

const HEARTBEAT_TIMEOUT: Duration = Duration::from_secs(15);
const USAGE_REPORT_TIMEOUT: Duration = Duration::from_secs(60);
const QUOTA_REPORT_TIMEOUT: Duration = Duration::from_secs(20);
const COMMAND_HTTP_TIMEOUT: Duration = Duration::from_secs(15);

/// 轻芽 v2 中心服务端 HTTP 上报与命令轮询客户端。
#[derive(Clone)]
pub struct HttpMonitorClient {
    cfg: SharedMonitorConfig,
    client: reqwest::Client,
}

impl HttpMonitorClient {
    pub fn new(cfg: SharedMonitorConfig) -> Result<Self, ProviderError> {
        let client = reqwest::Client::builder()
            .timeout(USAGE_REPORT_TIMEOUT)
            .build()?;
        Ok(Self { cfg, client })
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
        let req = ReportRequest {
            machine_id: snap.machine_id,
            machine_name: snap.machine_name,
            platform: snap.platform,
            arch: Some(String::from(std::env::consts::ARCH)),
            version: Some(String::from(env!("CARGO_PKG_VERSION"))),
            binary_sha256: None,
            sessions,
            reported_at_ms: now_timestamp_ms(),
            full_snapshot,
            mcp_gateway: None,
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
                extend_sec: None,
                result_json: None,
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
    pub state_engine: Arc<StateEngine>,
    pub usage_syncer: Arc<UsageSyncer>,
    pub quota_syncer: Arc<QuotaSyncer>,
    pub setup_manager: DefaultHookSetupManager,
    pub http_client: Arc<HttpMonitorClient>,
    pub upgrade_guard: Arc<ManagedUpgradeGuard>,
    pub local_server_mode: bool,
}

impl MonitorRunner {
    pub fn new(
        cfg: SharedMonitorConfig,
        exe_path: std::path::PathBuf,
        local_server_mode: bool,
    ) -> Result<Self, ProviderError> {
        let http_client = Arc::new(HttpMonitorClient::new(Arc::clone(&cfg))?);
        let state_engine = Arc::new(StateEngine::new(Arc::clone(&cfg)));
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
        let setup_manager = DefaultHookSetupManager::new(Some(Arc::clone(&cfg)), SetupOptions::default());
        // local 桌面内嵌模式严格禁用自更新与退出码 43 守卫。
        let upgrade_guard = Arc::new(ManagedUpgradeGuard::new(exe_path, !local_server_mode));

        Ok(Self {
            cfg,
            state_engine,
            usage_syncer,
            quota_syncer,
            setup_manager,
            http_client,
            upgrade_guard,
            local_server_mode,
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
        let sessions = self.state_engine.snapshot_now();
        let _resp = self.http_client.report_sessions(sessions, true).await?;
        Ok(())
    }

    /// 常驻守护主循环（全链路有界通道，返回升级回滚决策或正常退出）。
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

        // 1. 订阅额度独立后台协程（启动即拉一次基线，随后按 quota_interval_sec 定期探测，不阻塞状态与用量）。
        let quota_runner = Arc::clone(&self);
        let mut quota_shutdown = shutdown_rx.clone();
        let quota_handle = tokio::spawn(async move {
            let cfg_snap = quota_runner.cfg.read().map(|g| g.clone()).unwrap_or_default();
            if !cfg_snap.quota_sync_enabled() {
                return;
            }
            let interval = Duration::from_secs(u64::from(cfg_snap.effective_quota_interval_sec()));
            let mut ticker = tokio::time::interval(interval);
            loop {
                tokio::select! {
                    _ = quota_shutdown.changed() => break,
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
        let usage_handle = tokio::spawn(async move {
            let mut fast_tick = tokio::time::interval(usage_runner.usage_syncer.fast_check_interval());
            let debounce = usage_runner.usage_syncer.live_debounce();
            loop {
                tokio::select! {
                    _ = usage_shutdown.changed() => break,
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

        // 3. 远程命令轮询后台协程。
        let cmd_runner = Arc::clone(&self);
        let mut cmd_shutdown = shutdown_rx.clone();
        let cmd_handle = tokio::spawn(async move {
            let poll_sec = cmd_runner
                .cfg
                .read()
                .map(|g| g.effective_command_poll_sec())
                .unwrap_or(5);
            let mut ticker = tokio::time::interval(Duration::from_secs(u64::from(poll_sec.max(1))));
            loop {
                tokio::select! {
                    _ = cmd_shutdown.changed() => break,
                    _ = ticker.tick(), if poll_sec > 0 => {
                        cmd_runner.poll_and_execute_commands().await;
                    }
                    Some(()) = cmd_wake_rx.recv() => {
                        cmd_runner.poll_and_execute_commands().await;
                    }
                }
            }
        });

        // 4. 主循环：本地 marker notify 监听 + 5 秒快扫 + 心跳保活 + 升级健康观察期超时看门狗。
        let watcher_pair = self.state_engine.watch_native_markers().ok();
        let (_watcher_guard, mut marker_rx) = match watcher_pair {
            Some((w, rx)) => (Some(w), Some(rx)),
            None => (None, None),
        };

        let heartbeat_sec = self
            .cfg
            .read()
            .map(|g| g.effective_report_interval_sec())
            .unwrap_or(60);
        let mut sweep_tick = tokio::time::interval(Duration::from_secs(5));
        let mut heartbeat_tick = tokio::time::interval(Duration::from_secs(u64::from(heartbeat_sec)));
        let verify_deadline = tokio::time::sleep(upgrade_verify_timeout());
        tokio::pin!(verify_deadline);

        let mut last_digest = String::new();
        let mut rollback_decision = UpgradeGuardDecision::Continue;

        loop {
            let mut trigger_report = false;
            let mut force_heartbeat = false;

            tokio::select! {
                _ = shutdown_rx.changed() => break,
                _ = &mut verify_deadline, if !*healthy_rx.borrow() => {
                    let dec = self.upgrade_guard.trigger_rollback("新版本在健康观察期内未能完成首次上报");
                    if dec != UpgradeGuardDecision::Continue {
                        rollback_decision = dec;
                        break;
                    }
                }
                _ = sweep_tick.tick() => {
                    let _changed = self.state_engine.poll_active_codex(now_timestamp_ms());
                    trigger_report = true;
                }
                _ = heartbeat_tick.tick() => {
                    trigger_report = true;
                    force_heartbeat = true;
                }
                Some(()) = async {
                    match marker_rx.as_mut() {
                        Some(rx) => rx.recv().await,
                        None => std::future::pending().await,
                    }
                } => {
                    trigger_report = true;
                }
            }

            if trigger_report {
                let sessions = self.state_engine.snapshot_now();
                let digest = sessions_digest(&sessions);
                if force_heartbeat || digest != last_digest {
                    if digest != last_digest {
                        if let Err(_full) = activity_tx.try_send(()) {}
                    }
                    match self.http_client.report_sessions(sessions, true).await {
                        Ok(resp) => {
                            last_digest = digest;
                            if !*healthy_rx.borrow() {
                                if let Err(_err) = healthy_tx.send(true) {}
                                if let Some(marker) = self.upgrade_guard.on_first_healthy_report() {
                                    if marker.rolled_back || marker.rollback_failed {
                                        self.report_upgrade_marker_outcome(&marker).await;
                                    }
                                }
                            }
                            if resp.pending_commands > 0 {
                                if let Err(_full) = cmd_wake_tx.try_send(()) {}
                            }
                        }
                        Err(err) => {
                            tracing::warn!(error = %err, "状态心跳上报失败");
                        }
                    }
                }
            }
        }

        quota_handle.abort();
        usage_handle.abort();
        cmd_handle.abort();
        rollback_decision
    }

    async fn poll_and_execute_commands(&self) {
        let commands = match self.http_client.pull_commands(4).await {
            Ok(cmds) => cmds,
            Err(err) => {
                tracing::debug!(error = %err, "拉取远程命令失败");
                return;
            }
        };
        for cmd in commands {
            let res = self.execute_remote_command(&cmd).await;
            if let Err(err) = self.http_client.complete_command(&cmd.id, res).await {
                tracing::warn!(command_id = %cmd.id, error = %err, "回报远程命令结果失败");
            }
        }
    }

    async fn report_upgrade_marker_outcome(&self, marker: &crate::upgrade::UpgradeMarker) {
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
        if let Err(err) = self.http_client.complete_command(&marker.command_id, req).await {
            tracing::warn!(command_id = %marker.command_id, error = %err, "补报自更新回滚结果失败");
        }
    }

    /// 执行单条中心下发的采集端远程运维命令并产出 `CommandResultRequest`。
    pub async fn execute_remote_command(&self, cmd: &MachineCommand) -> CommandResultRequest {
        let machine_id = self
            .cfg
            .read()
            .map(|g| g.machine_id.clone())
            .unwrap_or_default();

        match cmd.command_type {
            CommandType::GetUsageConfig => {
                let snap = self
                    .cfg
                    .read()
                    .map(|g| g.usage_config_snapshot())
                    .unwrap_or_else(|_| MonitorConfig::default().usage_config_snapshot());
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::UpdateUsageConfig => {
                let snap_res = self
                    .cfg
                    .write()
                    .map(|mut g| {
                        let s = g.apply_usage_update(
                            cmd.payload.usage_disabled_agents.as_deref(),
                            cmd.payload.usage_wsl_mode.as_deref(),
                            (!cmd.payload.usage_dirs.is_empty()).then_some(&cmd.payload.usage_dirs),
                            cmd.payload.clear_usage_dirs,
                        );
                        let persist = g.persist_mutable_fields();
                        (s, persist)
                    })
                    .map_err(|_| ());
                match snap_res {
                    Ok((snap, Ok(()))) => {
                        self.usage_syncer.force_discover();
                        ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
                    }
                    Ok((_, Err(err))) => err_cmd_result(machine_id, err.to_string()),
                    Err(_) => err_cmd_result(machine_id, String::from("配置锁异常")),
                }
            }
            CommandType::RescanUsage => {
                if cmd.payload.reset_cursors {
                    if let Err(err) = self.usage_syncer.reset_cursors() {
                        return err_cmd_result(machine_id, err.to_string());
                    }
                } else {
                    self.usage_syncer.force_discover();
                }
                match self.usage_syncer.sync_once().await {
                    Ok(count) => ok_cmd_result(
                        machine_id,
                        Some(format!("{{\"rescanned\":true,\"uploaded\":{count}}}")),
                    ),
                    Err(err) => err_cmd_result(machine_id, err.to_string()),
                }
            }
            CommandType::GetStatusConfig => {
                let snap = self.setup_manager.status_snapshot(Vec::new());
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
                if cmd.payload.install_all {
                    if let Ok(detected) = self.setup_manager.detect_agents() {
                        for info in detected {
                            if info.installed && info.supports_hook {
                                results.push(self.setup_manager.setup_agent(&info.agent, false));
                            }
                        }
                    }
                } else {
                    for agent in &cmd.payload.install_agents {
                        results.push(self.setup_manager.setup_agent(agent, false));
                    }
                }
                let snap = self.setup_manager.status_snapshot(results);
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::RefreshQuota => {
                let filter = cmd.payload.quota_agent.as_deref().unwrap_or("");
                let (snaps, diags) = self.quota_syncer.collect(None, filter, true).await;
                let req = self
                    .quota_syncer
                    .build_report_request(filter, snaps, diags, now_timestamp_ms());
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
                let snap = self
                    .cfg
                    .read()
                    .map(|g| g.quota_config_snapshot(diags))
                    .unwrap_or_else(|_| MonitorConfig::default().quota_config_snapshot(Vec::new()));
                ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
            }
            CommandType::UpdateQuotaConfig => {
                let update_res = self
                    .cfg
                    .write()
                    .map(|mut g| {
                        let s = g.apply_quota_update(
                            cmd.payload.quota_disabled_agents.as_deref(),
                            cmd.payload.quota_interval_sec,
                        );
                        let persist = g.persist_mutable_fields();
                        (s, persist)
                    })
                    .map_err(|_| ());
                match update_res {
                    Ok((snap, Ok(()))) => {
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
                        ok_cmd_result(machine_id, serde_json::to_string(&snap).ok())
                    }
                    Ok((_, Err(err))) => err_cmd_result(machine_id, err.to_string()),
                    Err(_) => err_cmd_result(machine_id, String::from("配置锁异常")),
                }
            }
            CommandType::SelfUpdate => {
                if self.local_server_mode {
                    return err_cmd_result(
                        machine_id,
                        String::from("self_update is disabled in local-server mode"),
                    );
                }
                let Some(url) = cmd.payload.download_url.as_deref() else {
                    return err_cmd_result(machine_id, String::from("缺少 download_url"));
                };
                let server_url = self
                    .cfg
                    .read()
                    .map(|g| g.server_url.clone())
                    .unwrap_or_default();
                if let Err(err) = crate::upgrade::validate_upgrade_download_url(&server_url, url) {
                    return err_cmd_result(machine_id, err.to_string());
                }
                ok_cmd_result(
                    machine_id,
                    Some(String::from("{\"validated\":true}")),
                )
            }
            _ => err_cmd_result(
                machine_id,
                format!("采集端未实现远程命令类型: {:?}", cmd.command_type),
            ),
        }
    }
}

fn ok_cmd_result(machine_id: String, result_json: Option<String>) -> CommandResultRequest {
    CommandResultRequest {
        machine_id,
        status: CommandStatus::Succeeded,
        stage: Some(CommandStage::Completed),
        stage_message: None,
        error_message: None,
        result_json,
    }
}

fn err_cmd_result(machine_id: String, err_msg: String) -> CommandResultRequest {
    CommandResultRequest {
        machine_id,
        status: CommandStatus::Failed,
        stage: Some(CommandStage::Failed),
        stage_message: Some(err_msg.clone()),
        error_message: Some(err_msg),
        result_json: None,
    }
}
