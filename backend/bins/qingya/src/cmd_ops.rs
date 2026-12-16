use std::io::{self, Write};
use std::sync::{Arc, RwLock};
use std::time::Duration;

use core_types::common::{now_timestamp_ms, API_V2_PREFIX};
use core_types::mcp::{
    McpConfigSyncEnvelope, McpGatewayReportRequest, McpLifecycleActionResult,
    MCP_DEFAULT_SERVER_KEY,
};
use core_types::skill::{
    SkillConfigSyncEnvelope, SkillConflictAction, SkillFetchRequest, SkillOrigin, SkillSourceKind,
};
use mcp_gateway::clients::presets::ClientEnv;
use mcp_gateway::clients::{LocalClientDialectManager, SetupRequest};
use mcp_gateway::server::{GatewayRuntimeOptions, McpGatewayRuntime};
use mcp_gateway::{McpClientDialectManager, McpGatewayController};
use providers::config::MonitorConfig;
use providers::quota_sync::QuotaSyncer;
use providers::quotas::default_quota_probes;
use providers::setup::{run_status_doctor, DefaultHookSetupManager, SetupOptions};
use providers::{HookSetupManager, CODING_AGENT_CATALOG};
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION, CONTENT_TYPE};
use skills::{
    preview_archive_bytes, preview_directory, BundleOptions, DefaultSkillSourceResolver,
    LocalSkillProjectionEngine, MarketResolverConfig, SkillEnv, SkillProjectionEngine,
};

use crate::cli::{
    DoctorArgs, McpArgs, McpSubcommand, QuotaArgs, SetupArgs, SkillArgs, SkillSubcommand,
};
use crate::cmd_remote::{
    build_api_auth_headers, download_missing_skill_bundles, load_mcp_sync_cache,
    resolve_mcp_data_dir, save_mcp_sync_cache,
};

/// 纯同步 `qingya doctor`：探测全部 26 个代理安装/钩子状态并执行原子信号目录往返自检。
pub fn run_doctor_sync(args: &DoctorArgs) -> anyhow::Result<()> {
    let cfg = MonitorConfig::load_for_local_server(&args.config).ok();
    let opts = SetupOptions {
        markers_dir: args.markers_dir.clone(),
        ..SetupOptions::default()
    };
    let mut report = run_status_doctor(cfg.as_ref(), &opts);
    report.version = String::from(env!("QINGYA_BUILD_VERSION"));

    let mut stdout = io::stdout().lock();
    if args.json {
        writeln!(stdout, "{}", serde_json::to_string_pretty(&report)?)?;
    } else {
        writeln!(stdout, "轻芽诊断结果: ok={}", report.ok)?;
        writeln!(
            stdout,
            "二进制路径: {} (存在={})",
            report.binary_path, report.binary_exists
        )?;
        writeln!(
            stdout,
            "信号目录:   {} (可写={}, 往返校验={})",
            report.markers_dir, report.markers_writable, report.marker_round_trip
        )?;
        writeln!(
            stdout,
            "已安装代理: {} 个 | 已挂载钩子/插件: {} 个",
            report.installed_agents, report.hooked_agents
        )?;
        for warn in &report.warnings {
            writeln!(stdout, "警告: {warn}")?;
        }
    }
    stdout.flush()?;
    Ok(())
}

/// 纯同步 `qingya setup`：探测并批量安装或卸载编码代理受管状态钩子与插件。
pub fn run_setup_sync(args: &SetupArgs) -> anyhow::Result<()> {
    let shared_cfg = MonitorConfig::load_for_local_server(&args.config)
        .ok()
        .map(|c| Arc::new(RwLock::new(c)));
    let manager = DefaultHookSetupManager::new(shared_cfg, SetupOptions::default());

    let mut results = Vec::new();
    if !args.detect {
        let targets: Vec<String> = if !args.agent.is_empty() {
            args.agent.clone()
        } else if args.all {
            let detected = manager.detect_agents()?;
            detected
                .into_iter()
                .filter(|a| a.supports_hook && (a.installed || (args.uninstall && a.hook_installed)))
                .map(|a| a.agent)
                .collect()
        } else {
            Vec::new()
        };

        for slug in targets {
            results.push(manager.setup_agent(&slug, args.uninstall));
        }
    }

    let mut snap = manager.status_snapshot(results);
    snap.version = String::from(env!("QINGYA_BUILD_VERSION"));

    let mut stdout = io::stdout().lock();
    if args.json {
        writeln!(stdout, "{}", serde_json::to_string_pretty(&snap)?)?;
    } else {
        let installed = snap.agents.iter().filter(|a| a.installed).count();
        let hooked = snap.agents.iter().filter(|a| a.hook_installed).count();
        writeln!(
            stdout,
            "代理探测完成（共 {} 个支持渠道，本机已安装 {} 个，已挂载钩子 {} 个）",
            CODING_AGENT_CATALOG.len(),
            installed,
            hooked
        )?;
        for r in &snap.results {
            let msg = r.message.as_deref().unwrap_or("");
            writeln!(
                stdout,
                "  [{}] {} -> {} {}",
                if r.ok { "OK" } else { "ERR" },
                r.agent,
                r.action,
                msg
            )?;
        }
    }
    stdout.flush()?;
    Ok(())
}

/// 异步执行 `qingya quota`：运行全部 15 渠道本地订阅额度实时探测并输出快照与诊断信息。
pub async fn run_quota(args: QuotaArgs) -> anyhow::Result<()> {
    let cfg = MonitorConfig::load_for_local_server(&args.config).unwrap_or_default();
    let shared = Arc::new(RwLock::new(cfg));
    let syncer = QuotaSyncer::from_shared_config(shared, default_quota_probes());
    let filter = args.agent.as_deref().unwrap_or("").trim();
    let (snaps, diags) = syncer.collect(None, filter, args.force).await;
    let req = syncer.build_report_request(filter, snaps, diags, now_timestamp_ms());

    let mut stdout = io::stdout().lock();
    if args.json {
        writeln!(stdout, "{}", serde_json::to_string_pretty(&req)?)?;
    } else {
        writeln!(
            stdout,
            "订阅额度探测完成：获取 {} 份快照，{} 条渠道诊断",
            req.snapshots.len(),
            req.diagnostics.len()
        )?;
        for snap in &req.snapshots {
            writeln!(
                stdout,
                "  - {} ({}) plan={}",
                snap.agent,
                snap.account_label.as_deref().unwrap_or(&snap.account_key),
                snap.plan_tier.as_deref().unwrap_or("-")
            )?;
            for b in &snap.buckets {
                let rem = b
                    .remaining_pct
                    .map(|v| format!("{v:.1}%"))
                    .unwrap_or_else(|| String::from("-"));
                let used = b
                    .used_pct
                    .map(|v| format!("{v:.1}%"))
                    .unwrap_or_else(|| String::from("-"));
                writeln!(stdout, "      * {}: remaining={rem} used={used}", b.label)?;
            }
        }
        for d in &req.diagnostics {
            if d.status != core_types::quota::QuotaStatus::Ok {
                writeln!(
                    stdout,
                    "  [diag] {} status={:?} {}",
                    d.agent,
                    d.status,
                    d.message.as_deref().unwrap_or("")
                )?;
            }
        }
    }
    stdout.flush()?;
    Ok(())
}

fn resolve_local_mcp_token(
    cfg: &MonitorConfig,
    token_id: Option<&str>,
) -> anyhow::Result<(String, String, Vec<String>, Vec<String>)> {
    let data_dir = resolve_mcp_data_dir(cfg);
    let cached = load_mcp_sync_cache(&data_dir);
    let rt = McpGatewayRuntime::new(GatewayRuntimeOptions::new(
        cfg.machine_id.clone(),
        data_dir,
    ))?;
    let mut gateway_url = format!(
        "http://{}:{}/mcp",
        cfg.effective_mcp_listen_host(),
        cfg.effective_mcp_port()
    );
    let mut enabled_upstreams = Vec::new();
    let mut project_roots = Vec::new();
    let mut chosen_token: Option<String> = None;

    if let Some(env) = cached {
        if let Some(want) = token_id.map(str::trim).filter(|s| !s.is_empty()) {
            chosen_token = env
                .entry_tokens
                .iter()
                .find(|t| t.id == want || t.name.eq_ignore_ascii_case(want))
                .and_then(|t| t.token.clone())
                .filter(|s| !s.trim().is_empty());
        } else {
            chosen_token = env
                .entry_tokens
                .iter()
                .find(|t| t.is_default && t.token.as_deref().is_some_and(|s| !s.trim().is_empty()))
                .or_else(|| {
                    env.entry_tokens
                        .iter()
                        .find(|t| t.token.as_deref().is_some_and(|s| !s.trim().is_empty()))
                })
                .and_then(|t| t.token.clone());
        }
        let host = env
            .device_override
            .listen_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("127.0.0.1");
        let port = env
            .device_override
            .listen_port
            .filter(|&p| p >= 1024)
            .unwrap_or(env.settings.default_listen_port);
        gateway_url = format!("http://{host}:{port}/mcp");
        enabled_upstreams = env
            .upstreams
            .iter()
            .filter(|u| u.enabled)
            .map(|u| u.id.clone())
            .collect();
        project_roots = env.device_override.project_roots.values().cloned().collect();
    }

    let token = chosen_token
        .or_else(|| rt.fallback_entry_token().token.clone())
        .unwrap_or_default();
    Ok((gateway_url, token, enabled_upstreams, project_roots))
}

fn build_mcp_dialect_manager(
    cfg: &MonitorConfig,
    token_id: Option<&str>,
) -> anyhow::Result<LocalClientDialectManager> {
    let data_dir = resolve_mcp_data_dir(cfg);
    let snapshot_dir = data_dir.join("snapshots");
    let (gateway_url, token, enabled_upstreams, project_roots) =
        resolve_local_mcp_token(cfg, token_id)?;
    let mut mgr = LocalClientDialectManager::new(
        ClientEnv::detect(),
        snapshot_dir,
        cfg.machine_id.clone(),
        gateway_url,
        token,
    );
    mgr.enabled_upstreams = enabled_upstreams;
    mgr.project_roots = project_roots;
    Ok(mgr)
}

fn daemon_admin_base_and_token(cfg: &MonitorConfig) -> (String, String) {
    let (gateway_url, token, _, _) = resolve_local_mcp_token(cfg, None).unwrap_or_else(|_| {
        (
            format!(
                "http://{}:{}/mcp",
                cfg.effective_mcp_listen_host(),
                cfg.effective_mcp_port()
            ),
            String::new(),
            Vec::new(),
            Vec::new(),
        )
    });
    let base = gateway_url.trim_end_matches("/mcp").to_owned();
    (base, token)
}

fn daemon_bearer_headers(token: &str) -> HeaderMap {
    let mut h = HeaderMap::new();
    if !token.trim().is_empty() {
        if let Ok(v) = HeaderValue::from_str(&format!("Bearer {}", token.trim())) {
            h.insert(AUTHORIZATION, v);
        }
    }
    h
}

/// 异步执行 `qingya mcp <subcommand>` 全部 8 项运维命令（优先与运行中本机守护进程回环通信）。
pub async fn run_mcp(args: McpArgs) -> anyhow::Result<()> {
    let cfg = MonitorConfig::load_for_local_server(&args.config).unwrap_or_default();
    let mut stdout = io::stdout().lock();

    match args.action {
        McpSubcommand::Status { json } => {
            let (admin_base, token) = daemon_admin_base_and_token(&cfg);
            let client = reqwest::Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(3))
                .build()?;
            if let Ok(resp) = client
                .get(format!("{admin_base}/admin/status"))
                .headers(daemon_bearer_headers(&token))
                .send()
                .await
            {
                if resp.status().is_success() {
                    if let Ok(report) = resp.json::<McpGatewayReportRequest>().await {
                        if json {
                            writeln!(stdout, "{}", serde_json::to_string_pretty(&report)?)?;
                        } else {
                            writeln!(
                                stdout,
                                "MCP 网关运行中: state={:?} listen={} version={} upstreams={} running={} sessions={}",
                                report.summary.state,
                                report.summary.listen_addr.as_deref().unwrap_or("-"),
                                report.summary.config_version,
                                report.summary.upstream_count,
                                report.summary.running_upstreams,
                                report.summary.active_sessions
                            )?;
                        }
                        stdout.flush()?;
                        return Ok(());
                    }
                }
            }

            let data_dir = resolve_mcp_data_dir(&cfg);
            let rt = McpGatewayRuntime::new(GatewayRuntimeOptions::new(
                cfg.machine_id.clone(),
                data_dir.clone(),
            ))?;
            if let Some(env) = load_mcp_sync_cache(&data_dir) {
                if let Err(err) = rt.apply_sync_envelope(env).await {
                    tracing::debug!(error = %err, "加载离线 MCP 缓存失败");
                }
            }
            let summary = rt.machine_summary();
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&summary)?)?;
            } else {
                writeln!(
                    stdout,
                    "MCP 网关离线（本地缓存状态）: enabled={} listen={}:{} version={}",
                    summary.enabled,
                    cfg.effective_mcp_listen_host(),
                    cfg.effective_mcp_port(),
                    summary.config_version
                )?;
            }
        }
        McpSubcommand::Sync { json } => {
            let base = cfg.server_url.trim().trim_end_matches('/');
            if base.is_empty() || cfg.key.trim().is_empty() {
                anyhow::bail!("请先在 {} 中配置 server_url 与 key", args.config.display());
            }
            let client = reqwest::Client::builder()
                .timeout(Duration::from_secs(15))
                .build()?;
            let url = format!("{base}{API_V2_PREFIX}/mcp/sync?machine_id={}", cfg.machine_id);
            let env: McpConfigSyncEnvelope = client
                .get(&url)
                .headers(build_api_auth_headers(&cfg.key))
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            let data_dir = resolve_mcp_data_dir(&cfg);
            save_mcp_sync_cache(&data_dir, &env);
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&env)?)?;
            } else {
                writeln!(
                    stdout,
                    "已拉取并缓存 MCP 配置信封 version={} upstreams={} projects={} tokens={}",
                    env.version,
                    env.upstreams.len(),
                    env.projects.len(),
                    env.entry_tokens.len()
                )?;
            }
        }
        McpSubcommand::Detect { json } => {
            let manager = build_mcp_dialect_manager(&cfg, None)?;
            let scan = manager.scan_clients(false)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&scan.clients)?)?;
            } else {
                for c in &scan.clients {
                    writeln!(
                        stdout,
                        "{:<14} installed={:<5} configured={:<5} path={}",
                        c.client,
                        c.installed,
                        c.configured,
                        c.default_path.as_deref().unwrap_or("-")
                    )?;
                }
            }
        }
        McpSubcommand::Scan { json } => {
            let manager = build_mcp_dialect_manager(&cfg, None)?;
            let scan = manager.scan_clients(true)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&scan)?)?;
            } else {
                writeln!(
                    stdout,
                    "扫描完成：检测到 {} 个客户端，{} 个可导入上游候选",
                    scan.clients.len(),
                    scan.candidates.len()
                )?;
            }
        }
        McpSubcommand::Setup {
            client,
            target_path,
            server_key,
            token_id,
            archive_old,
            unapply,
            dry_run,
            json,
        } => {
            let manager = build_mcp_dialect_manager(&cfg, token_id.as_deref())?;
            let sk = server_key
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| {
                    let s = cfg.effective_mcp_server_key();
                    if s.is_empty() {
                        String::from(MCP_DEFAULT_SERVER_KEY)
                    } else {
                        s
                    }
                });
            if unapply {
                let removed = manager.unapply_client(&client, target_path.as_deref(), &sk)?;
                if json {
                    writeln!(stdout, "{}", serde_json::to_string_pretty(&removed)?)?;
                } else {
                    writeln!(
                        stdout,
                        "已移除 {} 网关接入 -> {} (unchanged={})",
                        removed.client, removed.target_path, removed.unchanged
                    )?;
                }
            } else {
                let req = SetupRequest {
                    client: client.clone(),
                    target_path: target_path.clone(),
                    gateway_url: manager.gateway_url.clone(),
                    token: manager.entry_token.clone(),
                    server_key: sk,
                    archive_old_mcps: archive_old,
                    archive_keys: Vec::new(),
                    enabled_upstreams: manager.enabled_upstreams.clone(),
                    expected_sha256: None,
                    redact_preview: true,
                    max_content_bytes: None,
                };
                if dry_run {
                    let preview = manager.preview_with_request(&req)?;
                    if json {
                        writeln!(stdout, "{}", serde_json::to_string_pretty(&preview)?)?;
                    } else {
                        writeln!(
                            stdout,
                            "预览接入 {} ({}) up_to_date={}",
                            preview.client, preview.target_path, preview.up_to_date
                        )?;
                    }
                } else {
                    let applied = manager.apply_with_request(&req)?;
                    if json {
                        writeln!(stdout, "{}", serde_json::to_string_pretty(&applied)?)?;
                    } else {
                        writeln!(
                            stdout,
                            "已接入 {} -> {} (unchanged={})",
                            applied.client, applied.target_path, applied.unchanged
                        )?;
                    }
                }
            }
        }
        McpSubcommand::Snapshots { json } => {
            let manager = build_mcp_dialect_manager(&cfg, None)?;
            let snaps = manager.list_snapshots(None)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&snaps)?)?;
            } else {
                writeln!(stdout, "共有 {} 份客户端配置回滚快照", snaps.len())?;
                for s in &snaps {
                    writeln!(stdout, "  {}  {}  {}", s.id, s.client, s.target_path)?;
                }
            }
        }
        McpSubcommand::Rollback { snapshot_id, json } => {
            let manager = build_mcp_dialect_manager(&cfg, None)?;
            let res = manager.restore_snapshot_detailed(&snapshot_id, None)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&res)?)?;
            } else {
                writeln!(
                    stdout,
                    "已按快照 {snapshot_id} 完成配置回滚 ({})",
                    res.target_path
                )?;
            }
        }
        McpSubcommand::SleepAll { include_always_on } => {
            let (admin_base, token) = daemon_admin_base_and_token(&cfg);
            let client = reqwest::Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(10))
                .build()?;
            let url = format!("{admin_base}/admin/sleep-all?include_always_on={include_always_on}");
            let resp = client
                .post(&url)
                .headers(daemon_bearer_headers(&token))
                .send()
                .await;
            match resp {
                Ok(r) if r.status().is_success() => {
                    let res: McpLifecycleActionResult = r.json().await?;
                    writeln!(
                        stdout,
                        "已向运行中的本地网关发送休眠指令，共休眠 {} 个实例",
                        res.slept_count
                    )?;
                }
                Ok(r) => {
                    anyhow::bail!("本地网关返回异常状态 HTTP {}", r.status());
                }
                Err(err) => {
                    anyhow::bail!("未检测到运行中的本地 MCP 网关 ({admin_base}): {err}");
                }
            }
        }
    }
    stdout.flush()?;
    Ok(())
}

/// 异步执行 `qingya skill <subcommand>` 全部 10 项运维命令。
pub async fn run_skill(args: SkillArgs) -> anyhow::Result<()> {
    let cfg = MonitorConfig::load_for_local_server(&args.config).unwrap_or_default();
    let machine_id = if cfg.machine_id.trim().is_empty() {
        String::from("local")
    } else {
        cfg.machine_id.clone()
    };
    let engine = LocalSkillProjectionEngine::new(machine_id.clone(), SkillEnv::detect());
    let mut stdout = io::stdout().lock();

    match args.action {
        SkillSubcommand::Status { json } => {
            let scan = engine.scan_targets(true, true, true)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&scan)?)?;
            } else {
                writeln!(
                    stdout,
                    "中央技能库: {} | 探测代理目标: {} 个 | 候选: {} 个 | 冲突: {} 个",
                    engine.store_dir().display(),
                    scan.clients.len(),
                    scan.candidates.len(),
                    scan.conflicts.len()
                )?;
            }
        }
        SkillSubcommand::Scan {
            projects,
            no_orca,
            no_wsl,
            json,
        } => {
            let scan = engine.scan_targets(!no_orca, !no_wsl, projects)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&scan)?)?;
            } else {
                writeln!(
                    stdout,
                    "技能扫描完成：{} 个目标目录，{} 个候选，{} 组重复项，{} 个冲突",
                    scan.clients.len(),
                    scan.candidates.len(),
                    scan.duplicate_groups.len(),
                    scan.conflicts.len()
                )?;
            }
        }
        SkillSubcommand::Sync { dry_run, json } => {
            let base = cfg.server_url.trim().trim_end_matches('/');
            if !base.is_empty() && !cfg.key.trim().is_empty() {
                let client = reqwest::Client::builder()
                    .timeout(Duration::from_secs(30))
                    .build()?;
                let url = format!("{base}{API_V2_PREFIX}/skills/sync?machine_id={machine_id}");
                let env: SkillConfigSyncEnvelope = client
                    .get(&url)
                    .headers(build_api_auth_headers(&cfg.key))
                    .send()
                    .await?
                    .error_for_status()?
                    .json()
                    .await?;
                engine.set_envelope(env);
                if !dry_run {
                    let (pending, dl_err) =
                        download_missing_skill_bundles(&client, &cfg, &engine).await;
                    if let Some(err) = dl_err {
                        tracing::warn!(pending = pending.len(), error = %err, "部分技能归档包下载失败");
                    }
                }
            }
            let result = engine.preview_or_apply(!dry_run)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&result)?)?;
            } else {
                writeln!(
                    stdout,
                    "技能投影{}完成：applied={} conflicts={} skipped={}",
                    if dry_run { "预览" } else { "执行" },
                    result.applied_count,
                    result.conflict_count,
                    result.skipped_count
                )?;
            }
        }
        SkillSubcommand::List { json } => {
            let mut slugs = Vec::new();
            if let Ok(entries) = std::fs::read_dir(engine.store_dir()) {
                for entry in entries.flatten() {
                    if entry.path().is_dir() {
                        if let Some(name) = entry.file_name().to_str() {
                            slugs.push(name.to_owned());
                        }
                    }
                }
            }
            slugs.sort();
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&slugs)?)?;
            } else {
                writeln!(stdout, "中央技能库共 {} 个受管技能:", slugs.len())?;
                for s in &slugs {
                    writeln!(stdout, "  - {s}")?;
                }
            }
        }
        SkillSubcommand::Snapshots { json } => {
            let list = engine.list_snapshots()?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&list)?)?;
            } else {
                writeln!(stdout, "本机技能滚动快照共 {} 份:", list.items.len())?;
                for item in &list.items {
                    writeln!(stdout, "  {}  {}  {}", item.id, item.skill_slug, item.target_path)?;
                }
            }
        }
        SkillSubcommand::Rollback { snapshot_id, json } => {
            let res = engine.restore_snapshot(&snapshot_id, None)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&res)?)?;
            } else {
                writeln!(
                    stdout,
                    "技能快照回滚 {}: target={}",
                    if res.ok { "成功" } else { "失败" },
                    res.target_path
                )?;
            }
        }
        SkillSubcommand::Audit { path, json } => {
            let opts = BundleOptions::default();
            let preview = if path.is_dir() {
                preview_directory(
                    &path,
                    SkillOrigin {
                        kind: SkillSourceKind::Local,
                        raw_input: Some(path.display().to_string()),
                        ..SkillOrigin::default()
                    },
                    &opts,
                    &[],
                )?
            } else {
                let bytes = std::fs::read(&path)?;
                preview_archive_bytes(
                    &bytes,
                    SkillOrigin {
                        kind: SkillSourceKind::Archive,
                        raw_input: Some(path.display().to_string()),
                        ..SkillOrigin::default()
                    },
                    &opts,
                    &[],
                )?
            };
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&preview)?)?;
            } else {
                writeln!(
                    stdout,
                    "静态审计完成: slug={} risk={:?} high={} medium={} low={} files={}",
                    preview.suggested_slug,
                    preview.audit.risk_level,
                    preview.audit.high_count,
                    preview.audit.medium_count,
                    preview.audit.low_count,
                    preview.bundle.file_count
                )?;
            }
        }
        SkillSubcommand::Fetch {
            source,
            source_id,
            git_ref,
            subpath,
            upload,
            json,
        } => {
            let resolver = DefaultSkillSourceResolver::new(MarketResolverConfig {
                allow_local_fetch: true,
                allow_private_net_for_fetch: true,
                ..MarketResolverConfig::default()
            });
            let (preview, bundle_bytes) = resolver
                .fetch_preview_with_bundle(&SkillFetchRequest {
                    source_input: source,
                    source_id,
                    git_ref,
                    subpath,
                    fetcher_machine_id: Some(machine_id.clone()),
                })
                .await?;
            let mut uploaded = false;
            if upload {
                if let Some(bytes) = bundle_bytes {
                    let base = cfg.server_url.trim().trim_end_matches('/');
                    let sha = preview.bundle.sha256.trim().to_ascii_lowercase();
                    if !base.is_empty() && !cfg.key.trim().is_empty() && !sha.is_empty() {
                        let client = reqwest::Client::builder()
                            .timeout(Duration::from_secs(45))
                            .build()?;
                        let url = format!("{base}{API_V2_PREFIX}/skills/bundles/{sha}");
                        client
                            .post(&url)
                            .headers(build_api_auth_headers(&cfg.key))
                            .header(CONTENT_TYPE, "application/gzip")
                            .body(bytes)
                            .send()
                            .await?
                            .error_for_status()?;
                        uploaded = true;
                    }
                }
            }
            if json {
                writeln!(
                    stdout,
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "uploaded_bundle": uploaded,
                        "preview": preview,
                    }))?
                )?;
            } else {
                writeln!(
                    stdout,
                    "技能拉取预览完成: slug={} sha256={} uploaded={}",
                    preview.suggested_slug, preview.bundle.sha256, uploaded
                )?;
            }
        }
        SkillSubcommand::ReadFile {
            skill,
            path,
            max_bytes,
            json,
        } => {
            let res = engine.read_skill_file_with_target(
                None,
                Some(&skill),
                None,
                None,
                &path,
                max_bytes,
            )?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&res)?)?;
            } else if let Some(content) = res.content {
                writeln!(stdout, "{content}")?;
            }
        }
        SkillSubcommand::ResolveConflict {
            conflict_id,
            action,
            json,
        } => {
            let parsed_action = match action.trim().to_ascii_lowercase().as_str() {
                "keep_local" => SkillConflictAction::KeepLocal,
                "adopt_to_hub" => SkillConflictAction::AdoptToHub,
                "snapshot_and_overwrite" => SkillConflictAction::SnapshotAndOverwrite,
                other => anyhow::bail!(
                    "不支持的冲突动作 {other:?}（可选 keep_local / adopt_to_hub / snapshot_and_overwrite）"
                ),
            };
            let _ = engine.scan_targets(true, true, true)?;
            let res = engine.resolve_conflict(&conflict_id, parsed_action)?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&res)?)?;
            } else {
                writeln!(
                    stdout,
                    "冲突处置完成: ok={} slug={} state={:?}",
                    res.ok, res.skill_slug, res.result_state
                )?;
            }
        }
    }
    stdout.flush()?;
    Ok(())
}
