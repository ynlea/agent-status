use std::io::{self, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{Arc, RwLock};
use std::time::Duration;

use core_types::common::{now_timestamp_ms, API_V2_PREFIX, HEADER_AUTH_KEY};
use core_types::local::DEFAULT_LOCAL_DB_FILENAME;
use core_types::mcp::McpConfigSyncEnvelope;
use core_types::session::{ExchangePairingTokenRequest, ExchangePairingTokenResponse};
use core_types::skill::{SkillConfigSyncEnvelope, SkillReportRequest};
use mcp_gateway::server::{GatewayRuntimeOptions, McpGatewayRuntime};
use mcp_gateway::McpGatewayController;
use providers::config::{MonitorConfig, SharedMonitorConfig};
use providers::runner::MonitorRunner;
use providers::setup::{run_status_doctor, SetupOptions};
use providers::upgrade::UpgradeGuardDecision;
use rand::rngs::OsRng;
use rand::RngCore;
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION};
use server::{LocalEmbeddedServer, LocalServerOptions};
use skills::{LocalSkillProjectionEngine, SkillEnv, SkillProjectionEngine};
use store::SqliteStore;
use sys::fs_atomic::write_atomic_mode;
use sys::relaunch::resolve_startup_executable;
use tokio::sync::watch;

use crate::cli::{LocalArgs, MonitorArgs};
use crate::cmd_serve::shutdown_signal;

const AUX_SYNC_INTERVAL: Duration = Duration::from_secs(30);

/// 执行一次性配对令牌兑换，并原子写出 `0600` 权限的 `monitor.json`。
async fn execute_pairing(args: &MonitorArgs, token: &str) -> anyhow::Result<()> {
    let server_url = args
        .server
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("使用 --pair 时必须同时提供 --server <URL>"))?
        .trim_end_matches('/')
        .to_owned();

    let platform = if cfg!(target_os = "windows") {
        String::from("windows")
    } else if cfg!(target_os = "macos") {
        String::from("darwin")
    } else {
        String::from("linux")
    };

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()?;
    let url = format!("{server_url}{API_V2_PREFIX}/pairing/exchange");
    let resp = client
        .post(&url)
        .json(&ExchangePairingTokenRequest {
            token: token.trim().to_owned(),
            machine_id: args.machine_id.clone(),
            machine_name: args.name.clone(),
            platform: Some(platform.clone()),
            arch: Some(String::from(std::env::consts::ARCH)),
        })
        .send()
        .await?;

    if !resp.status().is_success() {
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        anyhow::bail!("配对令牌兑换失败 (HTTP {status}): {body}");
    }

    let exchanged: ExchangePairingTokenResponse = resp.json().await?;
    let mut cfg = if args.config.exists() {
        MonitorConfig::load_for_local_server(&args.config).unwrap_or_default()
    } else {
        MonitorConfig::default()
    };
    cfg.server_url = if exchanged.server_url.trim().is_empty() {
        server_url
    } else {
        exchanged.server_url
    };
    cfg.key = exchanged.key;
    cfg.machine_id = exchanged.machine_id;
    cfg.machine_name = exchanged.machine_name;
    cfg.platform = platform;

    let bytes = serde_json::to_vec_pretty(&cfg)?;
    write_atomic_mode(&args.config, &bytes, 0o600)?;

    let mut stdout = io::stdout().lock();
    writeln!(
        stdout,
        "配对成功：设备 {} ({}) 已写入 {}",
        cfg.machine_name,
        cfg.machine_id,
        args.config.display()
    )?;
    Ok(())
}

/// 启动本地回环 MCP 网关（若配置启用）及周期性 MCP + Skills 配置同步/状态回报协程。
async fn start_aux_runtimes(
    shared_cfg: SharedMonitorConfig,
    shutdown_rx: watch::Receiver<bool>,
) -> (Option<Arc<McpGatewayRuntime>>, tokio::task::JoinHandle<()>) {
    let snap = shared_cfg
        .read()
        .map(|g| g.clone())
        .unwrap_or_default();

    let mcp_runtime = if snap.mcp_enabled() {
        let data_dir = if snap.mcp_data_dir.trim().is_empty() {
            PathBuf::from(".agent-status/mcp")
        } else {
            PathBuf::from(snap.mcp_data_dir.trim())
        };
        let mut opts = GatewayRuntimeOptions::new(snap.machine_id.clone(), data_dir);
        opts.machine_name = Some(snap.machine_name.clone());
        opts.platform = Some(snap.platform.clone());

        match McpGatewayRuntime::new(opts) {
            Ok(rt) => {
                let host = snap.effective_mcp_listen_host();
                let port = snap.effective_mcp_port();
                let bind_str = format!("{host}:{port}");
                if let Ok(addr) = bind_str.parse::<SocketAddr>() {
                    match rt.start_listener(addr).await {
                        Ok(bound) => {
                            tracing::info!(addr = %bound, "本地 MCP 网关回环监听已启动");
                        }
                        Err(err) => {
                            tracing::warn!(addr = %bind_str, error = %err, "本地 MCP 网关绑定失败，将继续运行其余采集任务");
                        }
                    }
                }
                Some(rt)
            }
            Err(err) => {
                tracing::warn!(error = %err, "初始化本地 MCP 网关失败");
                None
            }
        }
    } else {
        None
    };

    let skill_engine = Arc::new(LocalSkillProjectionEngine::new(
        snap.machine_id.clone(),
        SkillEnv::detect(),
    ));

    let sync_mcp = mcp_runtime.clone();
    let sync_handle = tokio::spawn(run_aux_sync_loop(
        shared_cfg,
        sync_mcp,
        skill_engine,
        shutdown_rx,
    ));

    (mcp_runtime, sync_handle)
}

async fn run_aux_sync_loop(
    shared_cfg: SharedMonitorConfig,
    mcp_runtime: Option<Arc<McpGatewayRuntime>>,
    skill_engine: Arc<LocalSkillProjectionEngine>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    let Ok(client) = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
    else {
        return;
    };

    let mut last_mcp_version: i64 = 0;
    let mut last_skill_version: i64 = 0;
    let mut ticker = tokio::time::interval(AUX_SYNC_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // 跳过启动瞬间首跳，避免在本地服务/采集端冷启动时立刻叠加额外扫描与网络开销。
    let _ = ticker.tick().await;

    loop {
        tokio::select! {
            changed = shutdown_rx.changed() => {
                if changed.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            _ = ticker.tick() => {
                let mut cancel_rx = shutdown_rx.clone();
                tokio::select! {
                    changed = cancel_rx.changed() => {
                        if changed.is_err() || *cancel_rx.borrow() {
                            break;
                        }
                    }
                    () = run_aux_sync_once(
                        &client,
                        &shared_cfg,
                        &mcp_runtime,
                        &skill_engine,
                        &mut last_mcp_version,
                        &mut last_skill_version,
                    ) => {}
                }
            }
        }
    }
}

async fn run_aux_sync_once(
    client: &reqwest::Client,
    shared_cfg: &SharedMonitorConfig,
    mcp_runtime: &Option<Arc<McpGatewayRuntime>>,
    skill_engine: &Arc<LocalSkillProjectionEngine>,
    last_mcp_version: &mut i64,
    last_skill_version: &mut i64,
) {
    let cfg = shared_cfg.read().map(|g| g.clone()).unwrap_or_default();
    let base = cfg.server_url.trim().trim_end_matches('/').to_owned();
    let key = cfg.key.trim().to_owned();
    if base.is_empty() || key.is_empty() || cfg.machine_id.trim().is_empty() {
        return;
    }

    let mut headers = HeaderMap::new();
    if let Ok(hv) = HeaderValue::from_str(&key) {
        headers.insert(HEADER_AUTH_KEY, hv);
    }
    if let Ok(bv) = HeaderValue::from_str(&format!("Bearer {key}")) {
        headers.insert(AUTHORIZATION, bv);
    }

    // 1. 同步 MCP 网关配置并上报运行摘要与脱敏调用日志
    if let Some(ref rt) = mcp_runtime {
        let sync_url = format!(
            "{base}{API_V2_PREFIX}/mcp/sync?machine_id={}&version={}",
            cfg.machine_id, *last_mcp_version
        );
        if let Ok(resp) = client.get(&sync_url).headers(headers.clone()).send().await {
            if resp.status() == reqwest::StatusCode::OK {
                if let Ok(env) = resp.json::<McpConfigSyncEnvelope>().await {
                    let ver = env.version;
                    if rt.apply_sync_envelope(env).await.is_ok() {
                        *last_mcp_version = ver;
                    }
                }
            }
        }

        let report_req = rt.build_report_request();
        let report_url = format!("{base}{API_V2_PREFIX}/mcp/report");
        if let Err(err) = client
            .post(&report_url)
            .headers(headers.clone())
            .json(&report_req)
            .send()
            .await
        {
            tracing::debug!(error = %err, "周期上报 MCP 网关状态失败");
        }
    }

    // 2. 同步技能投影配置并汇报扫描状态
    let skill_sync_url = format!(
        "{base}{API_V2_PREFIX}/skills/sync?machine_id={}&version={}",
        cfg.machine_id, *last_skill_version
    );
    if let Ok(resp) = client
        .get(&skill_sync_url)
        .headers(headers.clone())
        .send()
        .await
    {
        if resp.status() == reqwest::StatusCode::OK {
            if let Ok(env) = resp.json::<SkillConfigSyncEnvelope>().await {
                *last_skill_version = env.version;
                skill_engine.set_envelope(env);
                if let Err(err) = skill_engine.preview_or_apply(true) {
                    tracing::debug!(error = %err, "自动应用技能投影失败");
                }
            }
        }
    }

    if let Ok(scan) = skill_engine.scan_targets(true, true, true) {
        let managed_count: usize = scan.clients.iter().map(|c| c.managed_count).sum();
        let unmanaged_count: usize = scan.clients.iter().map(|c| c.unmanaged_count).sum();
        let conflict_count = scan.conflicts.len();
        let sync_state = if conflict_count > 0 {
            core_types::skill::SkillSyncState::Conflict
        } else {
            core_types::skill::SkillSyncState::Synced
        };
        let now_ms = now_timestamp_ms();
        let report = SkillReportRequest {
            machine_id: cfg.machine_id.clone(),
            machine_name: Some(cfg.machine_name.clone()),
            platform: Some(cfg.platform.clone()),
            reported_at_ms: now_ms,
            status: core_types::skill::SkillMachineStatus {
                machine_id: cfg.machine_id.clone(),
                machine_name: Some(cfg.machine_name.clone()),
                platform: Some(cfg.platform.clone()),
                online: true,
                sync_state,
                config_version: *last_skill_version,
                config_hash: None,
                central_store_dir: scan.central_store_dir,
                managed_skill_count: managed_count,
                deployed_count: managed_count,
                unmanaged_count,
                conflict_count,
                snapshot_count: skill_engine
                    .list_snapshots()
                    .map_or(0, |r| r.items.len()),
                pending_bundles: Vec::new(),
                clients: scan.clients,
                universal_dir: scan.universal_dir.map(Box::new),
                conflicts: scan.conflicts,
                last_error: None,
                last_synced_at_ms: Some(now_ms),
                updated_at_ms: now_ms,
            },
        };
        let skill_report_url = format!("{base}{API_V2_PREFIX}/skills/report");
        if let Err(err) = client
            .post(&skill_report_url)
            .headers(headers)
            .json(&report)
            .send()
            .await
        {
            tracing::debug!(error = %err, "周期上报技能投影状态失败");
        }
    }
}

/// 运行开发机常驻采集端（`qingya monitor`），支持 `--pair`、`--self-check`、`--print-sessions`、`--once` 与守护回滚退出码 43。
pub async fn run_monitor(args: MonitorArgs) -> anyhow::Result<ExitCode> {
    if let Some(ref token) = args.pair {
        execute_pairing(&args, token).await?;
        if !args.start {
            return Ok(ExitCode::SUCCESS);
        }
    }

    let cfg = MonitorConfig::load(&args.config)?;
    if args.self_check {
        let report = run_status_doctor(Some(&cfg), &SetupOptions::default());
        let mut stdout = io::stdout().lock();
        writeln!(stdout, "{}", serde_json::to_string_pretty(&report)?)?;
        return Ok(if report.ok {
            ExitCode::SUCCESS
        } else {
            ExitCode::FAILURE
        });
    }

    let shared_cfg: SharedMonitorConfig = Arc::new(RwLock::new(cfg));
    let exe_path = resolve_startup_executable().unwrap_or_default();
    let runner = Arc::new(MonitorRunner::new(Arc::clone(&shared_cfg), exe_path, false)?);

    if args.print_sessions {
        let sessions = runner.state_engine.snapshot_now();
        let mut stdout = io::stdout().lock();
        writeln!(stdout, "{}", serde_json::to_string_pretty(&sessions)?)?;
        return Ok(ExitCode::SUCCESS);
    }

    if args.once {
        runner.run_once().await?;
        return Ok(ExitCode::SUCCESS);
    }

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let sig_tx = shutdown_tx.clone();
    let sig_handle = tokio::spawn(async move {
        shutdown_signal().await;
        if let Err(err) = sig_tx.send(true) {
            tracing::debug!(error = %err, "停机信号无接收端");
        }
    });

    let (mcp_runtime, aux_handle) = start_aux_runtimes(shared_cfg, shutdown_rx.clone()).await;
    let decision = runner.run_daemon(shutdown_rx).await;

    if let Err(err) = shutdown_tx.send(true) {
        tracing::debug!(error = %err, "关闭后台协程广播已结束");
    }
    sig_handle.abort();
    if let Err(err) = aux_handle.await {
        tracing::debug!(error = %err, "辅助同步协程回收异常");
    }
    if let Some(rt) = mcp_runtime {
        if let Err(err) = rt.shutdown().await {
            tracing::warn!(error = %err, "关闭本地 MCP 网关失败");
        }
    }

    match decision {
        UpgradeGuardDecision::ExitRollbackRestart(code) => {
            let exit_u8 = u8::try_from(code).unwrap_or(43);
            Ok(ExitCode::from(exit_u8))
        }
        UpgradeGuardDecision::RollbackFailedKeepRunning(msg) => {
            tracing::error!(reason = %msg, "自更新回滚失败");
            Ok(ExitCode::FAILURE)
        }
        UpgradeGuardDecision::Continue => Ok(ExitCode::SUCCESS),
    }
}

fn generate_random_hex_key() -> String {
    let mut buf = [0_u8; 24];
    OsRng.fill_bytes(&mut buf);
    hex::encode(buf)
}

fn load_or_init_local_config(path: &Path) -> anyhow::Result<MonitorConfig> {
    if path.exists() {
        return Ok(MonitorConfig::load_for_local_server(path)?);
    }
    let cfg = MonitorConfig {
        key: generate_random_hex_key(),
        platform: String::from(if cfg!(target_os = "windows") {
            "windows"
        } else {
            "linux"
        }),
        ..MonitorConfig::default()
    };
    let bytes = serde_json::to_vec_pretty(&cfg)?;
    write_atomic_mode(path, &bytes, 0o600)?;
    Ok(MonitorConfig::load_for_local_server(path)?)
}

/// 运行桌面客户端内嵌单进程模式（`qingya local`）：同进程托管回环服务端 + 本机采集器 + MCP 网关 + 原子就绪文件。
pub async fn run_local(args: LocalArgs) -> anyhow::Result<ExitCode> {
    let mut cfg = load_or_init_local_config(&args.config)?;

    let db_path = args.db.unwrap_or_else(|| {
        args.config
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map_or_else(
                || PathBuf::from(DEFAULT_LOCAL_DB_FILENAME),
                |p| p.join(DEFAULT_LOCAL_DB_FILENAME),
            )
    });

    let store = Arc::new(SqliteStore::open_with_readers(&db_path, 2)?.with_secret_key(&cfg.key)?);
    let local_srv = LocalEmbeddedServer::start(
        store,
        LocalServerOptions {
            listen_addr: args.addr,
            auth_key: cfg.key.clone(),
            secret_key: Some(cfg.key.clone()),
            db_path,
            ready_file: args.ready_file,
            machine_id: cfg.machine_id.clone(),
            version: String::from(env!("QINGYA_BUILD_VERSION")),
            pricing_sync_enabled: false,
            ..LocalServerOptions::default()
        },
    )
    .await?;

    // 将内存中的采集端目标地址指向刚刚绑定的回环内嵌服务端，不改动磁盘上的配置文件。
    cfg.server_url = local_srv.base_url.clone();
    let shared_cfg: SharedMonitorConfig = Arc::new(RwLock::new(cfg));
    let exe_path = resolve_startup_executable().unwrap_or_default();
    let runner = Arc::new(MonitorRunner::new(Arc::clone(&shared_cfg), exe_path, true)?);

    tracing::info!(
        version = env!("QINGYA_BUILD_VERSION"),
        base_url = %local_srv.base_url,
        machine_id = %local_srv.ready_info.machine_id,
        "桌面内嵌单进程模式已就绪"
    );

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let sig_tx = shutdown_tx.clone();
    let sig_handle = tokio::spawn(async move {
        shutdown_signal().await;
        if let Err(err) = sig_tx.send(true) {
            tracing::debug!(error = %err, "本地模式停机信号无接收端");
        }
    });

    let (mcp_runtime, aux_handle) = start_aux_runtimes(shared_cfg, shutdown_rx.clone()).await;
    let _decision = runner.run_daemon(shutdown_rx).await;

    // 确定性有序停机：先停辅助协程与本地 MCP 网关，最后关闭回环 HTTP/WS 并按 PID 校验清理就绪文件。
    if let Err(err) = shutdown_tx.send(true) {
        tracing::debug!(error = %err, "本地模式停机广播已完成");
    }
    sig_handle.abort();
    if let Err(err) = aux_handle.await {
        tracing::debug!(error = %err, "本地模式辅助协程回收异常");
    }
    if let Some(rt) = mcp_runtime {
        if let Err(err) = rt.shutdown().await {
            tracing::warn!(error = %err, "关闭本地 MCP 网关失败");
        }
    }
    local_srv.shutdown().await;

    Ok(ExitCode::SUCCESS)
}
