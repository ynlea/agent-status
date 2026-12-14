use std::io::{self, Write};
use std::path::PathBuf;
use std::sync::{Arc, RwLock};
use std::time::Duration;

use core_types::common::{API_V2_PREFIX, HEADER_AUTH_KEY};
use core_types::mcp::{McpConfigSyncEnvelope, MCP_DEFAULT_SERVER_KEY};
use core_types::skill::SkillConfigSyncEnvelope;
use mcp_gateway::clients::presets::ClientEnv;
use mcp_gateway::clients::LocalClientDialectManager;
use mcp_gateway::server::{GatewayRuntimeOptions, McpGatewayRuntime};
use mcp_gateway::{McpClientDialectManager, McpGatewayController};
use providers::config::MonitorConfig;
use providers::setup::{run_status_doctor, DefaultHookSetupManager, SetupOptions};
use providers::{HookSetupManager, CODING_AGENT_CATALOG};
use reqwest::header::{HeaderMap, HeaderValue, AUTHORIZATION};
use skills::{LocalSkillProjectionEngine, SkillEnv, SkillProjectionEngine};

use crate::cli::{DoctorArgs, McpArgs, McpSubcommand, SetupArgs, SkillArgs, SkillSubcommand};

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

fn build_auth_headers(key: &str) -> HeaderMap {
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

fn build_mcp_dialect_manager(cfg: &MonitorConfig) -> anyhow::Result<LocalClientDialectManager> {
    let data_dir = if cfg.mcp_data_dir.trim().is_empty() {
        PathBuf::from(".agent-status/mcp")
    } else {
        PathBuf::from(cfg.mcp_data_dir.trim())
    };
    let snapshot_dir = data_dir.join("snapshots");
    let host = cfg.effective_mcp_listen_host();
    let port = cfg.effective_mcp_port();
    let gateway_url = format!("http://{host}:{port}/mcp");
    let opts = GatewayRuntimeOptions::new(cfg.machine_id.clone(), data_dir);
    let rt = McpGatewayRuntime::new(opts)?;
    let token = rt
        .fallback_entry_token()
        .token
        .clone()
        .unwrap_or_default();

    Ok(LocalClientDialectManager::new(
        ClientEnv::detect(),
        snapshot_dir,
        cfg.machine_id.clone(),
        gateway_url,
        token,
    ))
}

/// 异步执行 `qingya mcp <subcommand>` 全部 8 项运维命令。
pub async fn run_mcp(args: McpArgs) -> anyhow::Result<()> {
    let cfg = MonitorConfig::load_for_local_server(&args.config).unwrap_or_default();
    let manager = build_mcp_dialect_manager(&cfg)?;
    let mut stdout = io::stdout().lock();

    match args.action {
        McpSubcommand::Status { json } => {
            let data_dir = if cfg.mcp_data_dir.trim().is_empty() {
                PathBuf::from(".agent-status/mcp")
            } else {
                PathBuf::from(cfg.mcp_data_dir.trim())
            };
            let rt = McpGatewayRuntime::new(GatewayRuntimeOptions::new(
                cfg.machine_id.clone(),
                data_dir,
            ))?;
            let summary = rt.machine_summary();
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&summary)?)?;
            } else {
                writeln!(
                    stdout,
                    "MCP 网关状态: enabled={} state={:?} listen={}:{}",
                    summary.enabled,
                    summary.state,
                    cfg.effective_mcp_listen_host(),
                    cfg.effective_mcp_port()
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
                .headers(build_auth_headers(&cfg.key))
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            if json {
                writeln!(stdout, "{}", serde_json::to_string_pretty(&env)?)?;
            } else {
                writeln!(
                    stdout,
                    "已拉取 MCP 配置信封 version={} upstreams={} projects={}",
                    env.version,
                    env.upstreams.len(),
                    env.projects.len()
                )?;
            }
        }
        McpSubcommand::Detect { json } => {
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
            dry_run,
            json,
        } => {
            let server_key = {
                let s = cfg.effective_mcp_server_key();
                if s.is_empty() {
                    String::from(MCP_DEFAULT_SERVER_KEY)
                } else {
                    s
                }
            };
            if dry_run {
                let preview = manager.preview_client(&client, None, &server_key)?;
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
                let applied = manager.apply_client(&client, None, &server_key, false)?;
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
        McpSubcommand::Snapshots { json } => {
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
            manager.restore_snapshot(&snapshot_id, None)?;
            if json {
                writeln!(
                    stdout,
                    "{}",
                    serde_json::json!({"ok": true, "snapshot_id": snapshot_id})
                )?;
            } else {
                writeln!(stdout, "已按快照 {snapshot_id} 完成配置回滚")?;
            }
        }
        McpSubcommand::SleepAll { include_always_on } => {
            let data_dir = if cfg.mcp_data_dir.trim().is_empty() {
                PathBuf::from(".agent-status/mcp")
            } else {
                PathBuf::from(cfg.mcp_data_dir.trim())
            };
            let rt = McpGatewayRuntime::new(GatewayRuntimeOptions::new(
                cfg.machine_id.clone(),
                data_dir,
            ))?;
            let count = rt.sleep_all(include_always_on).await?;
            writeln!(stdout, "已休眠 {count} 个上游 MCP 实例")?;
        }
    }
    stdout.flush()?;
    Ok(())
}

/// 异步执行 `qingya skill <subcommand>` 全部 6 项运维命令。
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
                    .timeout(Duration::from_secs(15))
                    .build()?;
                let url = format!("{base}{API_V2_PREFIX}/skills/sync?machine_id={machine_id}");
                let env: SkillConfigSyncEnvelope = client
                    .get(&url)
                    .headers(build_auth_headers(&cfg.key))
                    .send()
                    .await?
                    .error_for_status()?
                    .json()
                    .await?;
                engine.set_envelope(env);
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
    }
    stdout.flush()?;
    Ok(())
}
