use std::io::{self, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{Arc, OnceLock, RwLock};
use std::time::Duration;

use core_types::common::{now_timestamp_ms, API_V2_PREFIX};
use core_types::local::DEFAULT_LOCAL_DB_FILENAME;
use core_types::mcp::{McpGatewayState, McpMachineSummary, MCP_DEFAULT_SERVER_KEY};
use core_types::session::{ExchangePairingTokenRequest, ExchangePairingTokenResponse};
use mcp_gateway::server::{AgentSessionProvider, GatewayRuntimeOptions, McpGatewayRuntime};
use mcp_gateway::session_linker::AgentSessionCandidate;
use mcp_gateway::McpGatewayController;
use providers::config::{MonitorConfig, SharedMonitorConfig};
use providers::runner::{McpSummaryProvider, MonitorRunner, PreRestartHook, RunnerHooks};
use providers::setup::{run_status_doctor, SetupOptions};
use providers::state_engine::StateEngine;
use providers::upgrade::{ManagedUpgradeGuard, UpgradeGuardDecision};
use rand::rngs::OsRng;
use rand::RngCore;
use server::{LocalEmbeddedServer, LocalServerOptions};
use skills::LocalSkillProjectionEngine;
use store::SqliteStore;
use sys::fs_atomic::write_atomic_mode;
use sys::relaunch::resolve_startup_executable;
use tokio::sync::{mpsc, watch};

use crate::cli::{LocalArgs, MonitorArgs};
use crate::cmd_remote::{
    load_mcp_sync_cache, report_mcp_once, report_skills_once, resolve_mcp_data_dir, sync_mcp_once,
    sync_skills_once, RemoteOpsHandler,
};
use crate::cmd_serve::shutdown_signal;
use crate::cmd_ws::{run_monitor_ws_loop, MonitorWsOptions};

const AUX_SYNC_INTERVAL: Duration = Duration::from_secs(30);

/// 延迟绑定的 `StateEngine` -> `McpGatewayRuntime` 会话候选桥接器，支持 5 级 Peer-PID 会话关联。
struct LateStateEngineSessionProvider(Arc<OnceLock<Arc<StateEngine>>>);

impl AgentSessionProvider for LateStateEngineSessionProvider {
    fn snapshot_candidates(&self) -> Vec<AgentSessionCandidate> {
        let Some(engine) = self.0.get() else {
            return Vec::new();
        };
        let now_ms = now_timestamp_ms();
        engine
            .snapshot_link_candidates(now_ms)
            .into_iter()
            .map(|c| AgentSessionCandidate {
                session_id: c.session_id,
                agent: c.agent,
                display_name: String::new(),
                state: c.state,
                cwd: c.cwd,
                parent_session_id: String::new(),
                owner_pid: c.owner_pid,
                updated_at_ms: now_ms,
                started_at_ms: None,
            })
            .collect()
    }
}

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

struct WiredDaemon {
    runner: Arc<MonitorRunner>,
    mcp_runtime: Option<Arc<McpGatewayRuntime>>,
    aux_handle: Option<tokio::task::JoinHandle<()>>,
    prescan_handle: Option<tokio::task::JoinHandle<()>>,
    otel_handle: Option<tokio::task::JoinHandle<()>>,
    ws_handle: tokio::task::JoinHandle<()>,
}

/// 统一装配并启动采集端运行时：MCP 网关（含 5 级 Peer-PID 关联与缓存恢复）+ 技能引擎 + 32 条远端命令 + WebSocket 双向通道 + 辅助同步循环。
async fn build_and_start_wired_daemon(
    shared_cfg: SharedMonitorConfig,
    exe_path: PathBuf,
    local_server_mode: bool,
    shutdown_rx: watch::Receiver<bool>,
) -> anyhow::Result<WiredDaemon> {
    let snap = shared_cfg
        .read()
        .map(|g| g.clone())
        .unwrap_or_default();
    let skills_enabled = snap.skills_enabled();
    let mcp_data_dir = resolve_mcp_data_dir(&snap);
    let late_engine = Arc::new(OnceLock::<Arc<StateEngine>>::new());

    let mcp_runtime = if snap.mcp_enabled() {
        let mut opts = GatewayRuntimeOptions::new(snap.machine_id.clone(), mcp_data_dir.clone());
        opts.machine_name = Some(snap.machine_name.clone());
        opts.platform = Some(snap.platform.clone());
        opts.session_provider = Some(Arc::new(LateStateEngineSessionProvider(Arc::clone(
            &late_engine,
        ))));

        match McpGatewayRuntime::new(opts) {
            Ok(rt) => {
                rt.enable_managed_listener();
                if let Some(cached_env) = load_mcp_sync_cache(&mcp_data_dir) {
                    if let Err(err) = rt.apply_sync_envelope(cached_env).await {
                        tracing::debug!(error = %err, "加载本地缓存 MCP 信封失败，待远端同步覆盖");
                    }
                }
                if rt.effective_config().enabled {
                    // 远程单机配置是网关监听地址的权威来源；本地字段只作为没有远程缓存时的默认值。
                    let bind_str = rt.effective_config().listen_addr.clone();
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

    let skill_engine = Arc::new(OnceLock::<Arc<LocalSkillProjectionEngine>>::new());

    let (cmd_wake_tx, cmd_wake_rx) = mpsc::channel::<()>(16);
    let (mcp_wake_tx, mcp_wake_rx) = mpsc::channel::<()>(16);
    let (skill_wake_tx, skill_wake_rx) = mpsc::channel::<()>(16);

    let remote_handler = Arc::new(RemoteOpsHandler::new(
        Arc::clone(&shared_cfg),
        mcp_runtime.clone(),
        Arc::clone(&skill_engine),
        skills_enabled,
        mcp_wake_tx.clone(),
        skill_wake_tx.clone(),
        mcp_data_dir.clone(),
    ));

    let mcp_summary_provider: Option<McpSummaryProvider> = if let Some(rt) = mcp_runtime.clone() {
        Some(Arc::new(move || Some(rt.machine_summary())) as McpSummaryProvider)
    } else if !snap.mcp_enabled() {
        let listen_addr = format!(
            "{}:{}",
            snap.effective_mcp_listen_host(),
            snap.effective_mcp_port()
        );
        Some(Arc::new(move || {
            Some(McpMachineSummary {
                enabled: false,
                state: McpGatewayState::Disabled,
                listen_addr: Some(listen_addr.clone()),
                endpoint_url: Some(format!("http://{listen_addr}/mcp")),
                server_key: Some(String::from(MCP_DEFAULT_SERVER_KEY)),
                config_version: 0,
                config_hash: None,
                pending_sync_sessions: 0,
                active_sessions: 0,
                in_flight_calls: 0,
                upstream_count: 0,
                running_upstreams: 0,
                sleeping_upstreams: 0,
                failed_upstreams: 0,
                total_tools: 0,
                exposed_tools: 0,
                estimated_tokens: 0,
                total_memory_bytes: 0,
                last_error: None,
                updated_at_ms: now_timestamp_ms(),
            })
        }) as McpSummaryProvider)
    } else {
        None
    };

    let pre_restart_hook: Option<PreRestartHook> = mcp_runtime.clone().map(|rt| {
        Arc::new(move || {
            let rt_inner = Arc::clone(&rt);
            Box::pin(async move {
                if let Err(err) = rt_inner.shutdown().await {
                    tracing::warn!(error = %err, "自更新重启前排空本地 MCP 网关失败");
                }
            }) as providers::BoxFuture<'static, ()>
        }) as PreRestartHook
    });

    let prescan_handle = (mcp_runtime.is_some() || skills_enabled).then(|| {
        let handler = Arc::clone(&remote_handler);
        let mut rx = shutdown_rx.clone();
        tokio::spawn(async move {
            // 错峰 3 秒再预扫，确保启动基线与健康上报零争用；之后每 10 分钟增量刷新缓存。
            tokio::select! {
                changed = rx.changed() => {
                    if changed.is_err() || *rx.borrow() {
                        return;
                    }
                }
                () = tokio::time::sleep(Duration::from_secs(3)) => {}
            }
            handler.prescan_once().await;
            let mut ticker = tokio::time::interval(Duration::from_secs(600));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            let _ = ticker.tick().await;
            loop {
                tokio::select! {
                    changed = rx.changed() => {
                        if changed.is_err() || *rx.borrow() {
                            break;
                        }
                    }
                    _ = ticker.tick() => {
                        handler.prescan_once().await;
                    }
                }
            }
        })
    });

    let runner = Arc::new(MonitorRunner::new_with_hooks(
        Arc::clone(&shared_cfg),
        exe_path,
        local_server_mode,
        RunnerHooks {
            build_version: Some(String::from(env!("QINGYA_BUILD_VERSION"))),
            external_handler: Some(remote_handler),
            mcp_summary_provider,
            pre_restart_hook,
            mcp_wake_tx: Some(mcp_wake_tx.clone()),
            skill_wake_tx: Some(skill_wake_tx.clone()),
            external_cmd_wake_rx: Some(cmd_wake_rx),
        },
    )?);

    if late_engine.set(Arc::clone(&runner.state_engine)).is_err() {
        tracing::debug!("StateEngine 会话桥接器已绑定");
    }

    let aux_handle = (mcp_runtime.is_some() || skills_enabled).then(|| {
        tokio::spawn(run_aux_sync_loop(
            Arc::clone(&shared_cfg),
            mcp_runtime.clone(),
            skill_engine,
            skills_enabled,
            mcp_data_dir,
            mcp_wake_rx,
            skill_wake_rx,
            shutdown_rx.clone(),
        ))
    });

    let otel_handle = if snap.otel_receiver_enabled() {
        let listen = snap.effective_otel_receiver_listen();
        let out_file = snap.effective_otel_receiver_file();
        if out_file.as_os_str().is_empty() {
            tracing::warn!("OTLP 接收器落盘路径为空，跳过启动");
            None
        } else {
            let rx = shutdown_rx.clone();
            Some(tokio::spawn(async move {
                if let Err(err) =
                    providers::otel_receiver::run_otel_receiver(listen.clone(), out_file, rx).await
                {
                    tracing::warn!(listen = %listen, error = %err, "本地 OTLP 接收器停止");
                }
            }))
        }
    } else {
        None
    };

    let ws_handle = tokio::spawn(run_monitor_ws_loop(MonitorWsOptions {
        cfg: shared_cfg,
        build_version: runner.build_version.clone(),
        binary_sha256: runner.binary_sha256.clone(),
        mcp_runtime: mcp_runtime.clone(),
        cmd_wake_tx,
        mcp_wake_tx,
        skill_wake_tx,
        shutdown_rx,
    }));

    Ok(WiredDaemon {
        runner,
        mcp_runtime,
        aux_handle,
        prescan_handle,
        otel_handle,
        ws_handle,
    })
}

async fn run_aux_sync_loop(
    shared_cfg: SharedMonitorConfig,
    mcp_runtime: Option<Arc<McpGatewayRuntime>>,
    skill_engine: crate::cmd_remote::SharedSkillEngine,
    skills_enabled: bool,
    mcp_data_dir: PathBuf,
    mut mcp_wake_rx: mpsc::Receiver<()>,
    mut skill_wake_rx: mpsc::Receiver<()>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    let Ok(client) = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
    else {
        return;
    };

    let mut last_mcp_version: i64 = mcp_runtime
        .as_ref()
        .map_or(0, |rt| rt.effective_config().version);
    let mut last_skill_version: i64 = 0;

    let initial_delay = tokio::time::sleep(Duration::from_secs(1));
    tokio::pin!(initial_delay);
    let mut initial_done = false;
    let mut ticker = tokio::time::interval(AUX_SYNC_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let _ = ticker.tick().await;

    loop {
        let mut do_mcp = false;
        let mut do_skill = false;

        tokio::select! {
            changed = shutdown_rx.changed() => {
                if changed.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            () = &mut initial_delay, if !initial_done => {
                initial_done = true;
                do_mcp = true;
                do_skill = skills_enabled;
            }
            _ = ticker.tick() => {
                do_mcp = true;
                do_skill = skills_enabled;
            }
            Some(()) = mcp_wake_rx.recv() => {
                while mcp_wake_rx.try_recv().is_ok() {}
                do_mcp = true;
            }
            Some(()) = skill_wake_rx.recv() => {
                while skill_wake_rx.try_recv().is_ok() {}
                do_skill = skills_enabled;
            }
        }

        let cfg = shared_cfg.read().map(|g| g.clone()).unwrap_or_default();
        if do_mcp {
            if let Some(ref rt) = mcp_runtime {
                if let Err(err) =
                    sync_mcp_once(&client, &cfg, rt, &mcp_data_dir, &mut last_mcp_version, false)
                        .await
                {
                    tracing::debug!(error = %err, "同步 MCP 配置失败");
                }
                if let Err(err) = report_mcp_once(&client, &cfg, rt).await {
                    tracing::debug!(error = %err, "上报 MCP 网关状态失败");
                }
            }
        }
        if do_skill {
            let skill_engine = crate::cmd_remote::ensure_skill_engine(&skill_engine, &cfg);
            let (pending, last_err) = sync_skills_once(
                &client,
                &cfg,
                &skill_engine,
                &mut last_skill_version,
                false,
                true,
            )
            .await;
            report_skills_once(&client, &cfg, &skill_engine, pending, last_err).await;
        }
    }
}

/// 验证中心服务端 `/healthz` 连通性（用于自更新 `--self-check` 预检）。
async fn probe_server_healthz(server_url: &str) -> Result<(), String> {
    let base = server_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(String::from("server_url 为空"));
    }
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .build()
        .map_err(|e| format!("构造健康检查客户端失败: {e}"))?;
    let resp = client
        .get(format!("{base}/healthz"))
        .send()
        .await
        .map_err(|e| format!("服务端 /healthz 探测失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("服务端 /healthz 返回异常状态码 {}", resp.status()));
    }
    Ok(())
}

/// 运行开发机常驻采集端（`qingya monitor`），支持 `--pair`、`--self-check`、`--print-sessions`、`--once` 与守护回滚退出码 43。
pub async fn run_monitor(args: MonitorArgs) -> anyhow::Result<ExitCode> {
    if let Some(ref token) = args.pair {
        execute_pairing(&args, token).await?;
        if !args.start {
            return Ok(ExitCode::SUCCESS);
        }
    }

    let exe_path = resolve_startup_executable().unwrap_or_default();
    let guard_enabled = !args.self_check && !args.print_sessions && !args.once;
    let early_guard = ManagedUpgradeGuard::new(exe_path.clone(), guard_enabled);

    let cfg = match MonitorConfig::load(&args.config) {
        Ok(c) => c,
        Err(err) => {
            if let UpgradeGuardDecision::ExitRollbackRestart(code) =
                early_guard.trigger_rollback("新版本配置加载失败")
            {
                tracing::error!(error = %err, "新版本配置加载失败，已自动回滚旧版并请求重启");
                return Ok(ExitCode::from(u8::try_from(code).unwrap_or(43)));
            }
            return Err(err.into());
        }
    };

    if args.self_check {
        let mut report = run_status_doctor(Some(&cfg), &SetupOptions::default());
        report.version = String::from(env!("QINGYA_BUILD_VERSION"));
        let mut ok = report.ok;
        if let Err(err) = probe_server_healthz(&cfg.server_url).await {
            report.warnings.push(err);
            ok = false;
        }
        report.ok = ok;
        let mut stdout = io::stdout().lock();
        writeln!(stdout, "{}", serde_json::to_string_pretty(&report)?)?;
        return Ok(if report.ok {
            ExitCode::SUCCESS
        } else {
            ExitCode::FAILURE
        });
    }

    let shared_cfg: SharedMonitorConfig = Arc::new(RwLock::new(cfg));

    if args.print_sessions || args.once {
        let runner = Arc::new(MonitorRunner::new_with_hooks(
            Arc::clone(&shared_cfg),
            exe_path,
            false,
            RunnerHooks {
                build_version: Some(String::from(env!("QINGYA_BUILD_VERSION"))),
                ..RunnerHooks::default()
            },
        )?);
        if args.print_sessions {
            let sessions = runner.state_engine.snapshot_now();
            let mut stdout = io::stdout().lock();
            writeln!(stdout, "{}", serde_json::to_string_pretty(&sessions)?)?;
            return Ok(ExitCode::SUCCESS);
        }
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

    let wired =
        build_and_start_wired_daemon(shared_cfg, exe_path, false, shutdown_rx.clone()).await?;
    let decision = wired.runner.run_daemon(shutdown_rx).await;

    if let Err(err) = shutdown_tx.send(true) {
        tracing::debug!(error = %err, "关闭后台协程广播已结束");
    }
    sig_handle.abort();
    wired.ws_handle.abort();
    if let Some(otel_handle) = wired.otel_handle {
        otel_handle.abort();
    }
    if let Some(prescan_handle) = wired.prescan_handle {
        prescan_handle.abort();
    }
    if let Some(aux_handle) = wired.aux_handle {
        if let Err(err) = aux_handle.await {
            tracing::debug!(error = %err, "辅助同步协程回收异常");
        }
    }
    if let Some(rt) = wired.mcp_runtime {
        if let Err(err) = rt.shutdown().await {
            tracing::warn!(error = %err, "关闭本地 MCP 网关失败");
        }
    }

    match decision {
        UpgradeGuardDecision::ExitSelfUpdateRestart(code) => {
            let exit_u8 = u8::try_from(code).unwrap_or(0);
            Ok(ExitCode::from(exit_u8))
        }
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

    let wired =
        build_and_start_wired_daemon(shared_cfg, exe_path, true, shutdown_rx.clone()).await?;
    let _decision = wired.runner.run_daemon(shutdown_rx).await;

    // 确定性有序停机：先停辅助协程与本地 MCP 网关，最后关闭回环 HTTP/WS 并按 PID 校验清理就绪文件。
    if let Err(err) = shutdown_tx.send(true) {
        tracing::debug!(error = %err, "本地模式停机广播已完成");
    }
    sig_handle.abort();
    wired.ws_handle.abort();
    if let Some(otel_handle) = wired.otel_handle {
        otel_handle.abort();
    }
    if let Some(prescan_handle) = wired.prescan_handle {
        prescan_handle.abort();
    }
    if let Some(aux_handle) = wired.aux_handle {
        if let Err(err) = aux_handle.await {
            tracing::debug!(error = %err, "本地模式辅助协程回收异常");
        }
    }
    if let Some(rt) = wired.mcp_runtime {
        if let Err(err) = rt.shutdown().await {
            tracing::warn!(error = %err, "关闭本地 MCP 网关失败");
        }
    }
    local_srv.shutdown().await;

    Ok(ExitCode::SUCCESS)
}
