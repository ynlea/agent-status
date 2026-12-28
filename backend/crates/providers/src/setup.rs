//! 26 个编码代理本地探测、21 个钩子/插件幂等安装与卸载（含备份与非受管文件保护）及 `qingya doctor` 自检引擎。

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use chrono::Utc;
use core_types::command::{
    AgentStatusMode, DoctorReport, MonitorStatusAgentInfo, MonitorStatusConfigSnapshot,
    MonitorStatusOpResult,
};
use core_types::common::{now_timestamp_ms, sanitize_agent_slug};
use core_types::session::{MarkerEntry, SessionState, StateConfidence};
use serde_json::{json, Map, Value};
use sys::fs_atomic::write_atomic_mode;
use sys::relaunch::resolve_startup_executable;

use crate::config::{MonitorConfig, SharedMonitorConfig};
use crate::markers::{read_marker, remove_marker, write_marker_atomic};
use crate::orca_wsl::{current_goos, user_home_dir};
use crate::plugins::{
    amp_plugin_ts, hermes_plugin_py, hermes_plugin_yaml, is_managed_file_content, omp_plugin_js,
    openclaw_plugin_js, opencode_plugin_js, pi_family_plugin_js, MANAGED_BLOCK_END,
    MANAGED_BLOCK_START, MANAGED_CMD_MARKER, MANAGED_SENTINEL,
};
use crate::{
    agent_capabilities, agent_supports_subagent, lookup_agent_descriptor, HookSetupManager,
    ProviderError, CODING_AGENT_CATALOG,
};

const MACOS_LAUNCHD_LABEL: &str = "com.qingya.monitor";

fn xml_escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

fn launchd_domain() -> Option<String> {
    let uid = Command::new("id")
        .arg("-u")
        .output()
        .ok()
        .filter(|out| out.status.success())
        .and_then(|out| String::from_utf8(out.stdout).ok())?
        .trim()
        .to_owned();
    (!uid.is_empty()).then(|| format!("gui/{uid}"))
}

/// `setup` / `doctor` 执行路径覆写选项（便于 CLI 与跨平台单测沙箱隔离）。
#[derive(Debug, Clone, Default)]
pub struct SetupOptions {
    pub home_dir: Option<PathBuf>,
    pub work_dir: Option<PathBuf>,
    pub binary_path: Option<PathBuf>,
    pub markers_dir: Option<PathBuf>,
    pub goos: Option<String>,
    pub xdg_config_home: Option<PathBuf>,
    pub app_data: Option<PathBuf>,
}

impl SetupOptions {
    fn home(&self) -> Option<PathBuf> {
        self.home_dir.clone().or_else(user_home_dir)
    }

    fn work_dir(&self) -> Option<PathBuf> {
        self.work_dir
            .clone()
            .or_else(|| std::env::current_dir().ok())
    }

    fn goos(&self) -> String {
        self.goos
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| String::from(current_goos()))
    }

    fn binary(&self) -> String {
        if let Some(ref b) = self.binary_path {
            if !b.as_os_str().is_empty() {
                return b.display().to_string();
            }
        }
        resolve_startup_executable()
            .map(|p| p.display().to_string())
            .unwrap_or_else(|_| String::from("qingya"))
    }

    fn xdg_config(&self, home: &Path) -> PathBuf {
        if let Some(ref x) = self.xdg_config_home {
            return x.clone();
        }
        if self.home_dir.is_none() {
            if let Ok(env_val) = std::env::var("XDG_CONFIG_HOME") {
                if !env_val.trim().is_empty() {
                    return PathBuf::from(env_val.trim());
                }
            }
        }
        home.join(".config")
    }

    fn app_data(&self) -> Option<PathBuf> {
        if let Some(ref a) = self.app_data {
            return Some(a.clone());
        }
        if self.home_dir.is_none() {
            if let Ok(env_val) = std::env::var("APPDATA") {
                if !env_val.trim().is_empty() {
                    return Some(PathBuf::from(env_val.trim()));
                }
            }
        }
        None
    }
}

/// 面向 26 个代理的默认 `HookSetupManager` 实现。
pub struct DefaultHookSetupManager {
    pub cfg: Option<SharedMonitorConfig>,
    pub opts: SetupOptions,
}

impl DefaultHookSetupManager {
    pub fn new(cfg: Option<SharedMonitorConfig>, opts: SetupOptions) -> Self {
        Self { cfg, opts }
    }

    fn config_snapshot(&self) -> Option<MonitorConfig> {
        self.cfg
            .as_ref()
            .and_then(|lock| lock.read().ok().map(|g| g.clone()))
    }

    pub fn autostart_enabled(&self) -> bool {
        let Some(_cfg) = self.config_snapshot() else {
            return false;
        };
        match self.opts.goos().as_str() {
            "windows" => Command::new("schtasks")
                .args(["/Query", "/TN", "QingyaMonitor"])
                .output()
                .map(|out| out.status.success())
                .unwrap_or(false),
            "linux" => Command::new("systemctl")
                .args(["--user", "is-enabled", "qingya-monitor.service"])
                .output()
                .map(|out| out.status.success())
                .unwrap_or(false),
            "darwin" | "macos" => {
                let Some(home) = self.opts.home() else {
                    return false;
                };
                let Some(domain) = launchd_domain() else {
                    return false;
                };
                let target = format!("{domain}/{MACOS_LAUNCHD_LABEL}");
                Command::new("launchctl")
                    .args(["print", &target])
                    .current_dir(home)
                    .output()
                    .map(|out| out.status.success())
                    .unwrap_or(false)
            }
            _ => false,
        }
    }

    pub fn set_autostart(&self, enabled: bool) -> Result<bool, ProviderError> {
        let cfg = self
            .config_snapshot()
            .ok_or_else(|| ProviderError::Config(String::from("监测端配置不可用")))?;
        let binary = self.opts.binary();
        let config_path = cfg
            .config_path
            .as_ref()
            .ok_or_else(|| ProviderError::Config(String::from("monitor.json 路径不可用")))?;

        match self.opts.goos().as_str() {
            "windows" => {
                if enabled {
                    let task_run = format!(
                        "\"{}\" monitor --config \"{}\"",
                        binary, config_path.display()
                    );
                    let out = Command::new("schtasks")
                        .args([
                            "/Create",
                            "/TN",
                            "QingyaMonitor",
                            "/TR",
                            &task_run,
                            "/SC",
                            "ONLOGON",
                            "/F",
                        ])
                        .output()
                        .map_err(|e| ProviderError::Config(format!("创建 Windows 计划任务失败: {e}")))?;
                    if !out.status.success() {
                        return Err(ProviderError::Config(String::from(
                            "创建 Windows 计划任务失败",
                        )));
                    }
                } else {
                    let _ = Command::new("schtasks")
                        .args(["/Delete", "/TN", "QingyaMonitor", "/F"])
                        .output();
                }
            }
            "linux" => {
                let home = self
                    .opts
                    .home()
                    .ok_or_else(|| ProviderError::Config(String::from("用户目录不可用")))?;
                let unit_dir = self.opts.xdg_config(&home).join("systemd/user");
                let unit = unit_dir.join("qingya-monitor.service");
                if enabled {
                    fs::create_dir_all(&unit_dir).map_err(|source| ProviderError::Io {
                        path: unit_dir.clone(),
                        source,
                    })?;
                    let content = format!(
                        "[Unit]\nDescription=轻芽 Qingya 监测端\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nEnvironment=QINGYA_SUPERVISED=1\nExecStart=\"{}\" monitor --config \"{}\"\nWorkingDirectory={}\nRestart=always\nRestartSec=3\n\n[Install]\nWantedBy=default.target\n",
                        binary,
                        config_path.display(),
                        config_path.parent().unwrap_or_else(|| Path::new("." )).display()
                    );
                    fs::write(&unit, content).map_err(|source| ProviderError::Io {
                        path: unit.clone(),
                        source,
                    })?;
                    let reload = Command::new("systemctl")
                        .args(["--user", "daemon-reload"])
                        .status()
                        .map_err(|e| ProviderError::Config(format!("刷新 systemd 配置失败: {e}")))?;
                    if !reload.success() {
                        return Err(ProviderError::Config(String::from("刷新 systemd 配置失败")));
                    }
                    let out = Command::new("systemctl")
                        .args(["--user", "enable", "--now", "qingya-monitor.service"])
                        .output()
                        .map_err(|e| ProviderError::Config(format!("启用 systemd 服务失败: {e}")))?;
                    if !out.status.success() {
                        return Err(ProviderError::Config(String::from("启用 systemd 服务失败")));
                    }
                } else {
                    let _ = Command::new("systemctl")
                        .args(["--user", "disable", "--now", "qingya-monitor.service"])
                        .output();
                }
            }
            "darwin" | "macos" => {
                let home = self
                    .opts
                    .home()
                    .ok_or_else(|| ProviderError::Config(String::from("用户目录不可用")))?;
                let domain = launchd_domain()
                    .ok_or_else(|| ProviderError::Config(String::from("无法获取 macOS 用户会话")))?;
                let launch_agents = home.join("Library/LaunchAgents");
                let plist = launch_agents.join(format!("{MACOS_LAUNCHD_LABEL}.plist"));
                let target = format!("{domain}/{MACOS_LAUNCHD_LABEL}");
                let _ = Command::new("launchctl").args(["bootout", &target]).output();
                if enabled {
                    fs::create_dir_all(&launch_agents).map_err(|source| ProviderError::Io {
                        path: launch_agents.clone(),
                        source,
                    })?;
                    let working_dir = config_path.parent().unwrap_or_else(|| Path::new("."));
                    let content = format!(
                        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict>\n<key>Label</key><string>{}</string>\n<key>ProgramArguments</key><array><string>{}</string><string>monitor</string><string>--config</string><string>{}</string></array>\n<key>WorkingDirectory</key><string>{}</string>\n<key>RunAtLoad</key><true/>\n<key>KeepAlive</key><true/>\n</dict></plist>\n",
                        MACOS_LAUNCHD_LABEL,
                        xml_escape(&binary),
                        xml_escape(&config_path.display().to_string()),
                        xml_escape(&working_dir.display().to_string()),
                    );
                    fs::write(&plist, content).map_err(|source| ProviderError::Io {
                        path: plist.clone(),
                        source,
                    })?;
                    let out = Command::new("launchctl")
                        .args(["bootstrap", &domain, &plist.display().to_string()])
                        .output()
                        .map_err(|e| ProviderError::Config(format!("加载 macOS 启动项失败: {e}")))?;
                    if !out.status.success() {
                        return Err(ProviderError::Config(String::from("加载 macOS 启动项失败")));
                    }
                    let out = Command::new("launchctl")
                        .args(["enable", &target])
                        .output()
                        .map_err(|e| ProviderError::Config(format!("启用 macOS 启动项失败: {e}")))?;
                    if !out.status.success() {
                        return Err(ProviderError::Config(String::from("启用 macOS 启动项失败")));
                    }
                } else if plist.exists() {
                    fs::remove_file(&plist).map_err(|source| ProviderError::Io {
                        path: plist,
                        source,
                    })?;
                }
            }
            _ => return Err(ProviderError::Config(String::from("当前平台不支持开机自启动"))),
        }
        Ok(self.autostart_enabled() == enabled)
    }
}

impl HookSetupManager for DefaultHookSetupManager {
    fn detect_agents(&self) -> Result<Vec<MonitorStatusAgentInfo>, ProviderError> {
        let cfg = self.config_snapshot();
        Ok(detect_status_agents(cfg.as_ref(), &self.opts))
    }

    fn setup_agent(&self, agent_slug: &str, uninstall: bool) -> MonitorStatusOpResult {
        if uninstall {
            uninstall_status_agent(agent_slug, &self.opts)
        } else {
            setup_status_agent(agent_slug, &self.opts)
        }
    }

    fn status_snapshot(&self, results: Vec<MonitorStatusOpResult>) -> MonitorStatusConfigSnapshot {
        let cfg = self.config_snapshot();
        build_status_config_snapshot(cfg.as_ref(), &self.opts, results)
    }

    fn run_doctor(&self) -> DoctorReport {
        let cfg = self.config_snapshot();
        run_status_doctor(cfg.as_ref(), &self.opts)
    }
}

/// 生成完整状态监控配置快照（覆盖全部 26 个代理的安装与挂载状态）。
pub fn build_status_config_snapshot(
    cfg: Option<&MonitorConfig>,
    opts: &SetupOptions,
    results: Vec<MonitorStatusOpResult>,
) -> MonitorStatusConfigSnapshot {
    let markers_dir = opts
        .markers_dir
        .clone()
        .or_else(|| cfg.map(MonitorConfig::effective_markers_dir))
        .map(|p| p.display().to_string());
    let (disabled, modes, config_path) = match cfg {
        Some(c) => (
            c.status_disabled_agents.clone(),
            c.status_modes.clone(),
            c.config_path.as_ref().map(|p| p.display().to_string()),
        ),
        None => (Vec::new(), BTreeMap::new(), None),
    };
    MonitorStatusConfigSnapshot {
        version: String::from(env!("CARGO_PKG_VERSION")),
        os: opts.goos(),
        arch: String::from(std::env::consts::ARCH),
        config_path,
        markers_dir,
        status_disabled_agents: disabled,
        status_modes: modes,
        agents: detect_status_agents(cfg, opts),
        results,
    }
}

/// 探测本机全部 26 个编码代理是否已安装以及是否已挂载轻芽受管钩子/插件。
pub fn detect_status_agents(
    cfg: Option<&MonitorConfig>,
    opts: &SetupOptions,
) -> Vec<MonitorStatusAgentInfo> {
    let home = opts.home();
    let work_dir = opts.work_dir();
    let goos = opts.goos();

    let mut out = Vec::with_capacity(CODING_AGENT_CATALOG.len());
    for desc in &CODING_AGENT_CATALOG {
        let cfg_paths = home
            .as_deref()
            .map(|h| agent_config_paths(desc.slug, h, work_dir.as_deref(), &goos, opts))
            .unwrap_or_default();
        let primary_path = cfg_paths.first().map(|p| p.display().to_string());
        let installed = home.as_deref().is_some_and(|h| {
            detect_agent_installed(desc.slug, h, work_dir.as_deref(), cfg, &cfg_paths)
        });
        let hook_installed = if desc.supports_hook {
            detect_hook_or_plugin_installed(desc.slug, &cfg_paths)
        } else {
            false
        };
        let (mode, disabled) = match cfg {
            Some(c) => (
                c.status_agent_mode(desc.slug),
                c.status_agent_disabled(desc.slug),
            ),
            None => (AgentStatusMode::Auto, false),
        };
        out.push(MonitorStatusAgentInfo {
            agent: desc.slug.to_owned(),
            paradigm: desc.paradigm,
            installed,
            hook_installed,
            supports_hook: desc.supports_hook,
            supports_confirm: desc.supports_confirm,
            supports_done: desc.supports_done,
            supports_subagent: agent_supports_subagent(desc.slug),
            mode,
            disabled,
            config_path: primary_path,
            note: None,
            capabilities: agent_capabilities(desc),
        });
    }
    out
}

/// 格式化钩子回调命令（Windows 下的 `codebuddy` 强制使用正斜杠 `/` 以兼容 Git Bash / POSIX Shell）。
pub fn format_hook_command(
    bin: &str,
    slug: &str,
    event: &str,
    goos: &str,
    force_slash: bool,
) -> String {
    let mut b = bin.trim().to_owned();
    if force_slash || (goos.eq_ignore_ascii_case("windows") && slug == "codebuddy") {
        b = b.replace('\\', "/");
    }
    if (b.contains(' ') || b.contains('\t')) && !b.starts_with('"') {
        b = format!("\"{b}\"");
    }
    if event.trim().is_empty() {
        format!("{b} hook --agent {slug}")
    } else {
        format!("{b} hook --agent {slug} --event {event}")
    }
}

/// 幂等安装单个代理的受管钩子或插件（自动创建带时间戳的 `0600` 备份，保留用户自定义配置）。
pub fn setup_status_agent(agent: &str, opts: &SetupOptions) -> MonitorStatusOpResult {
    let slug = sanitize_agent_slug(agent);
    let Some(desc) = lookup_agent_descriptor(&slug) else {
        return MonitorStatusOpResult {
            agent: slug.clone(),
            action: String::from("install"),
            ok: false,
            config_path: None,
            backup_path: None,
            message: Some(format!("不支持的代理类型: {slug}")),
        };
    };
    if !desc.supports_hook {
        return MonitorStatusOpResult {
            agent: slug,
            action: String::from("skip"),
            ok: true,
            config_path: None,
            backup_path: None,
            message: Some(String::from("该代理通过只读本地日志自动监控，无需写入配置")),
        };
    }

    let Some(home) = opts.home() else {
        return MonitorStatusOpResult {
            agent: slug,
            action: String::from("install"),
            ok: false,
            config_path: None,
            backup_path: None,
            message: Some(String::from("无法确定用户家目录")),
        };
    };
    let goos = opts.goos();
    let paths = agent_config_paths(&slug, &home, opts.work_dir().as_deref(), &goos, opts);
    let Some(primary) = paths.first() else {
        return MonitorStatusOpResult {
            agent: slug,
            action: String::from("install"),
            ok: false,
            config_path: None,
            backup_path: None,
            message: Some(String::from("无法确定配置路径")),
        };
    };
    let bin = opts.binary();

    match slug.as_str() {
        "claude" | "qwen" | "droid" | "grok" | "codebuddy" | "workbuddy" => {
            const EVENTS: [&str; 12] = [
                "SessionStart",
                "UserPromptSubmit",
                "PreToolUse",
                "PostToolUse",
                "PostToolUseFailure",
                "PermissionRequest",
                "Notification",
                "SubagentStart",
                "Stop",
                "SubagentStop",
                "StopFailure",
                "SessionEnd",
            ];
            install_json_nested_hooks(&slug, primary, &bin, &EVENTS, &goos, slug == "codebuddy")
        }
        "gemini" => {
            const EVENTS: [&str; 7] = [
                "SessionStart",
                "BeforeAgent",
                "BeforeTool",
                "AfterTool",
                "Notification",
                "AfterAgent",
                "SessionEnd",
            ];
            install_json_nested_hooks(&slug, primary, &bin, &EVENTS, &goos, false)
        }
        "copilot" => {
            // 安全红线：Copilot 将 permissionRequest 视为决策拦截器，绝不能挂载 permissionRequest。
            const EVENTS: [&str; 9] = [
                "sessionStart",
                "userPromptSubmitted",
                "preToolUse",
                "postToolUse",
                "notification",
                "subagentStart",
                "agentStop",
                "subagentStop",
                "sessionEnd",
            ];
            install_json_nested_hooks(&slug, primary, &bin, &EVENTS, &goos, false)
        }
        "antigravity" => {
            // 安全红线：Antigravity 严禁挂载 PreToolUse（空 {} 会静默拒绝工具调用）。
            install_antigravity_hooks(primary, &bin, &goos)
        }
        "kiro" => {
            const EVENTS: [&str; 5] = [
                "agentSpawn",
                "userPromptSubmit",
                "preToolUse",
                "postToolUse",
                "stop",
            ];
            install_json_flat_hooks(&slug, primary, &bin, &EVENTS, &goos)
        }
        "codex" => {
            const EVENTS: [&str; 5] = [
                "SessionStart",
                "UserPromptSubmit",
                "PermissionRequest",
                "Stop",
                "SessionEnd",
            ];
            install_toml_hooks(&slug, primary, &bin, &EVENTS, &goos)
        }
        "kimi" => {
            const EVENTS: [&str; 7] = [
                "SessionStart",
                "UserPromptSubmit",
                "PreToolUse",
                "PostToolUse",
                "PermissionRequest",
                "Stop",
                "SessionEnd",
            ];
            install_toml_hooks(&slug, primary, &bin, &EVENTS, &goos)
        }
        "goose" => {
            const EVENTS: [&str; 6] = [
                "SessionStart",
                "PrePrompt",
                "PreToolUse",
                "PostToolUse",
                "PostResponse",
                "SessionEnd",
            ];
            install_yaml_hooks(&slug, primary, &bin, &EVENTS, &goos)
        }
        "pi" => install_managed_plugin_file(&slug, primary, &pi_family_plugin_js("pi")),
        "omp" => install_managed_plugin_file(&slug, primary, &omp_plugin_js()),
        "omo" => install_managed_plugin_file(&slug, primary, &pi_family_plugin_js("omo")),
        "opencode" => {
            let content = opencode_plugin_js("opencode");
            let mut r1 = install_managed_plugin_file(&slug, primary, &content);
            if !r1.ok {
                return r1;
            }
            if let Some(second) = paths.get(1) {
                let r2 = install_managed_plugin_file(&slug, second, &content);
                if !r2.ok {
                    return r2;
                }
                r1.message = Some(String::from("已写入 OpenCode 1.x 与 2.x 插件路径"));
            }
            r1
        }
        "kilo" => install_managed_plugin_file(&slug, primary, &opencode_plugin_js("kilo")),
        "hermes" => {
            let mut r1 = install_managed_plugin_file(&slug, primary, &hermes_plugin_yaml());
            if !r1.ok {
                return r1;
            }
            if let Some(second) = paths.get(1) {
                let r2 = install_managed_plugin_file(&slug, second, &hermes_plugin_py());
                if !r2.ok {
                    return r2;
                }
                r1.message = Some(String::from("已写入 Hermes 插件（plugin.yaml + plugin.py）"));
            }
            r1
        }
        "openclaw" => install_managed_plugin_file(&slug, primary, &openclaw_plugin_js()),
        "amp" => install_managed_plugin_file(&slug, primary, &amp_plugin_ts()),
        _ => MonitorStatusOpResult {
            agent: slug,
            action: String::from("skip"),
            ok: true,
            config_path: None,
            backup_path: None,
            message: Some(String::from("无需安装")),
        },
    }
}

/// 干净卸载单个代理的受管钩子或插件，完整保留用户手工编写的配置与非受管插件。
pub fn uninstall_status_agent(agent: &str, opts: &SetupOptions) -> MonitorStatusOpResult {
    let slug = sanitize_agent_slug(agent);
    let Some(desc) = lookup_agent_descriptor(&slug) else {
        return MonitorStatusOpResult {
            agent: slug.clone(),
            action: String::from("uninstall"),
            ok: false,
            config_path: None,
            backup_path: None,
            message: Some(format!("不支持的代理类型: {slug}")),
        };
    };
    if !desc.supports_hook {
        return MonitorStatusOpResult {
            agent: slug,
            action: String::from("skip"),
            ok: true,
            config_path: None,
            backup_path: None,
            message: Some(String::from("该代理无受管配置")),
        };
    }

    let Some(home) = opts.home() else {
        return MonitorStatusOpResult {
            agent: slug,
            action: String::from("uninstall"),
            ok: false,
            config_path: None,
            backup_path: None,
            message: Some(String::from("无法确定用户家目录")),
        };
    };
    let goos = opts.goos();
    let paths = agent_config_paths(&slug, &home, opts.work_dir().as_deref(), &goos, opts);
    let Some(primary) = paths.first() else {
        return MonitorStatusOpResult {
            agent: slug,
            action: String::from("uninstall"),
            ok: false,
            config_path: None,
            backup_path: None,
            message: Some(String::from("无法确定配置路径")),
        };
    };

    match slug.as_str() {
        "claude" | "qwen" | "droid" | "grok" | "codebuddy" | "workbuddy" | "gemini"
        | "copilot" => uninstall_json_nested_hooks(&slug, primary),
        "antigravity" => uninstall_antigravity_hooks(primary),
        "kiro" => uninstall_json_flat_hooks(&slug, primary),
        "codex" | "kimi" | "goose" => uninstall_managed_block_file(&slug, primary),
        "pi" | "omp" | "omo" | "opencode" | "kilo" | "hermes" | "openclaw" | "amp" => {
            let mut removed = 0_usize;
            for p in &paths {
                let r = uninstall_managed_plugin_file(&slug, p);
                if !r.ok {
                    return r;
                }
                if r.config_path.is_some() {
                    removed += 1;
                }
            }
            MonitorStatusOpResult {
                agent: slug,
                action: String::from("uninstall"),
                ok: true,
                config_path: Some(primary.display().to_string()),
                backup_path: None,
                message: Some(if removed == 0 {
                    String::from("未发现已安装的受管插件")
                } else {
                    String::from("已清理受管插件文件")
                }),
            }
        }
        _ => MonitorStatusOpResult {
            agent: slug,
            action: String::from("skip"),
            ok: true,
            config_path: None,
            backup_path: None,
            message: Some(String::from("无需卸载")),
        },
    }
}

/// 执行 `qingya doctor` 本地自检（验证可执行文件、标记目录原子读写往返及 26 代理接入覆盖率）。
pub fn run_status_doctor(cfg: Option<&MonitorConfig>, opts: &SetupOptions) -> DoctorReport {
    let bin = opts.binary();
    let bin_path = Path::new(&bin);
    let bin_exists = fs::metadata(bin_path).is_ok_and(|m| m.is_file()) || look_in_path(&bin);

    let markers_dir = opts
        .markers_dir
        .clone()
        .or_else(|| cfg.map(MonitorConfig::effective_markers_dir))
        .or_else(|| opts.home().map(|h| h.join(".agent-status").join("markers")))
        .unwrap_or_else(|| PathBuf::from(".agent-status").join("markers"));

    let test_id = format!(
        "doctor-{}",
        Utc::now().timestamp_nanos_opt().unwrap_or_else(now_timestamp_ms)
    );
    let probe = MarkerEntry {
        agent: String::from("doctor"),
        session_id: test_id.clone(),
        parent_session_id: None,
        state: SessionState::Idle,
        confidence: StateConfidence::Exact,
        attention_reason: None,
        display_name: Some(String::from("doctor-probe")),
        message: None,
        last_assistant_message: None,
        cwd: None,
        pid: Some(std::process::id()),
        source: Some(String::from("doctor")),
        updated_at: now_timestamp_ms(),
        pending_approvals: 0,
        stop_fully_idle: true,
        waiting_background: false,
    };

    let mut writable = false;
    let mut round_trip = false;
    if write_marker_atomic(&markers_dir, probe).is_ok() {
        writable = true;
        if let Some(got) = read_marker(&markers_dir, "doctor", &test_id) {
            round_trip = got.session_id == test_id;
        }
        if let Err(_err) = remove_marker(&markers_dir, "doctor", &test_id) {
            // 忽略自检探针清理失败
        }
        if let Err(_err) = fs::remove_dir(markers_dir.join("doctor")) {
            // 目录非空时忽略
        }
    }

    let agents = detect_status_agents(cfg, opts);
    let mut installed_agents = 0_usize;
    let mut hooked_agents = 0_usize;
    let mut unhooked_editable = Vec::new();
    for a in &agents {
        if a.installed {
            installed_agents += 1;
            if a.supports_hook {
                if a.hook_installed {
                    hooked_agents += 1;
                } else {
                    unhooked_editable.push(a.agent.clone());
                }
            }
        }
    }

    let mut warnings = Vec::new();
    if !bin_exists {
        warnings.push(format!("未找到监控端可执行文件: {bin}"));
    }
    if !writable || !round_trip {
        warnings.push(format!(
            "本地信号目录不可写或读写校验失败: {}",
            markers_dir.display()
        ));
    }
    if !unhooked_editable.is_empty() {
        warnings.push(format!(
            "已检测到但尚未接入 Hook/插件的代理: {}",
            unhooked_editable.join(", ")
        ));
    }

    DoctorReport {
        ok: bin_exists && writable && round_trip,
        version: String::from(env!("CARGO_PKG_VERSION")),
        binary_path: bin,
        binary_exists: bin_exists,
        markers_dir: markers_dir.display().to_string(),
        markers_writable: writable,
        marker_round_trip: round_trip,
        installed_agents,
        hooked_agents,
        warnings,
    }
}

fn look_in_path(bin: &str) -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    for dir in std::env::split_paths(&path_var) {
        if fs::metadata(dir.join(bin)).is_ok_and(|m| m.is_file()) {
            return true;
        }
    }
    false
}

fn agent_config_paths(
    slug: &str,
    home: &Path,
    work_dir: Option<&Path>,
    goos: &str,
    opts: &SetupOptions,
) -> Vec<PathBuf> {
    let xdg_cfg = opts.xdg_config(home);
    match slug {
        "claude" => vec![home.join(".claude").join("settings.json")],
        "codex" => vec![home.join(".codex").join("config.toml")],
        "gemini" => vec![home.join(".gemini").join("settings.json")],
        "copilot" => vec![home.join(".copilot").join("hooks.json")],
        "kimi" => vec![home.join(".kimi-code").join("config.toml")],
        "qwen" => vec![home.join(".qwen").join("settings.json")],
        "droid" => vec![home.join(".factory").join("settings.json")],
        "grok" => vec![home.join(".grok").join("settings.json")],
        "codebuddy" => vec![home.join(".codebuddy").join("settings.json")],
        "workbuddy" => vec![home.join(".workbuddy").join("settings.json")],
        "antigravity" => vec![home.join(".gemini").join("config").join("hooks.json")],
        "kiro" => vec![home.join(".kiro").join("settings").join("hooks.json")],
        "goose" => {
            if goos.eq_ignore_ascii_case("windows") {
                if let Some(ad) = opts.app_data() {
                    return vec![ad
                        .join("Block")
                        .join("goose")
                        .join("config")
                        .join("config.yaml")];
                }
            }
            vec![xdg_cfg.join("goose").join("config.yaml")]
        }
        "pi" => vec![home
            .join(".pi")
            .join("agent")
            .join("extensions")
            .join("agent-status.js")],
        "omp" => vec![home
            .join(".omp")
            .join("agent")
            .join("extensions")
            .join("agent-status.js")],
        "omo" => vec![home
            .join(".omo")
            .join("agent")
            .join("extensions")
            .join("agent-status.js")],
        "opencode" => vec![
            xdg_cfg
                .join("opencode")
                .join("plugin")
                .join("agent-status.js"),
            xdg_cfg
                .join("opencode")
                .join("plugins")
                .join("agent-status")
                .join("tui.js"),
        ],
        "kilo" => vec![xdg_cfg.join("kilo").join("plugin").join("agent-status.js")],
        "hermes" => vec![
            home.join(".hermes")
                .join("plugins")
                .join("agent-status")
                .join("plugin.yaml"),
            home.join(".hermes")
                .join("plugins")
                .join("agent-status")
                .join("plugin.py"),
        ],
        "openclaw" => vec![home
            .join(".openclaw")
            .join("plugins")
            .join("agent-status.js")],
        "amp" => {
            let base = work_dir.unwrap_or(home);
            vec![base.join(".amp").join("plugins").join("agent-status.ts")]
        }
        _ => Vec::new(),
    }
}

fn detect_agent_installed(
    slug: &str,
    home: &Path,
    work_dir: Option<&Path>,
    cfg: Option<&MonitorConfig>,
    cfg_paths: &[PathBuf],
) -> bool {
    let check_dirs: Vec<PathBuf> = match slug {
        "claude" => vec![home.join(".claude")],
        "codex" => vec![home.join(".codex")],
        "gemini" => vec![home.join(".gemini")],
        "dsh" => {
            let mut dirs = vec![home.join(".dsh")];
            if let Ok(raw) = std::env::var("DSH_HOME") {
                let trimmed = raw.trim();
                if !trimmed.is_empty() {
                    dirs.push(PathBuf::from(trimmed));
                }
            }
            dirs
        }
        "copilot" => vec![home.join(".copilot")],
        "kimi" => vec![home.join(".kimi-code"), home.join(".kimi")],
        "qwen" => vec![home.join(".qwen")],
        "droid" => vec![home.join(".factory")],
        "grok" => vec![home.join(".grok")],
        "codebuddy" => vec![home.join(".codebuddy")],
        "workbuddy" => vec![home.join(".workbuddy"), home.join(".workbuddy-ai")],
        "antigravity" => vec![
            home.join(".gemini").join("antigravity-cli"),
            home.join(".gemini").join("antigravity"),
        ],
        "kiro" => vec![home.join(".kiro")],
        "goose" => vec![
            home.join(".config").join("goose"),
            home.join(".local").join("share").join("goose"),
        ],
        "pi" => vec![home.join(".pi")],
        "omp" => vec![home.join(".omp")],
        "omo" => vec![home.join(".omo"), home.join(".senpi")],
        "opencode" => vec![
            home.join(".config").join("opencode"),
            home.join(".local").join("share").join("opencode"),
        ],
        "kilo" => vec![
            home.join(".config").join("kilo"),
            home.join(".local").join("share").join("kilo"),
        ],
        "hermes" => vec![home.join(".hermes")],
        "openclaw" => vec![home.join(".openclaw"), home.join(".clawdbot")],
        "amp" => {
            let mut v = vec![home.join(".local").join("share").join("amp")];
            if let Some(wd) = work_dir {
                v.push(wd.join(".amp"));
            }
            v
        }
        "cline" => vec![home.join(".cline")],
        "roo" => crate::orca_wsl::vscode_global_storage_task_roots(
            current_goos(),
            home,
            None,
            "rooveterinaryinc.roo-cline",
        ),
        "zed" => vec![
            home.join(".local").join("share").join("zed"),
            home.join("Library").join("Application Support").join("Zed"),
        ],
        "zcode" => vec![home.join(".zcode")],
        _ => Vec::new(),
    };

    if check_dirs.iter().any(|d| d.exists()) || cfg_paths.iter().any(|p| p.exists()) {
        return true;
    }
    if let Some(c) = cfg {
        return c.status_data_roots(slug).iter().any(|r| r.exists());
    }
    false
}

fn detect_hook_or_plugin_installed(slug: &str, cfg_paths: &[PathBuf]) -> bool {
    let needle = format!("{MANAGED_CMD_MARKER}{slug}");
    for p in cfg_paths {
        if let Ok(text) = fs::read_to_string(p) {
            if text.contains(MANAGED_SENTINEL) || text.contains(&needle) {
                return true;
            }
        }
    }
    false
}

fn is_managed_hook_command(cmd: &str, slug: &str) -> bool {
    let needle = format!("{MANAGED_CMD_MARKER}{slug}");
    cmd.contains(&needle) || cmd.contains("claude-hook")
}

fn backup_if_exists(path: &Path) -> Result<Option<String>, std::io::Error> {
    let data = match fs::read(path) {
        Ok(d) => d,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err),
    };
    let stamp = Utc::now().format("%Y%m%d-%H%M%S");
    let bak = PathBuf::from(format!("{}.bak.{stamp}", path.display()));
    if let Err(err) = write_atomic_mode(&bak, &data, 0o600) {
        return Err(std::io::Error::other(err.to_string()));
    }
    Ok(Some(bak.display().to_string()))
}

fn read_json_object_file(path: &Path) -> Result<Map<String, Value>, String> {
    let raw = match fs::read(path) {
        Ok(d) => d,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(err) => return Err(format!("读取配置失败: {err}")),
    };
    let stripped = raw.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&raw);
    if stripped.iter().all(u8::is_ascii_whitespace) {
        return Ok(Map::new());
    }
    match serde_json::from_slice::<Value>(stripped) {
        Ok(Value::Object(map)) => Ok(map),
        Ok(_) => Err(String::from("JSON 根节点必须是对象")),
        Err(err) => Err(format!("解析 JSON 配置失败: {err}")),
    }
}

fn write_json_object_atomic(path: &Path, root: &Map<String, Value>) -> Result<(), String> {
    let mut encoded = serde_json::to_vec_pretty(&Value::Object(root.clone()))
        .map_err(|err| format!("序列化 JSON 失败: {err}"))?;
    encoded.push(b'\n');
    write_atomic_mode(path, &encoded, 0o600).map_err(|err| format!("写入配置失败: {err}"))
}

fn install_json_nested_hooks(
    slug: &str,
    path: &Path,
    bin: &str,
    events: &[&str],
    goos: &str,
    force_slash: bool,
) -> MonitorStatusOpResult {
    let mut root = match read_json_object_file(path) {
        Ok(m) => m,
        Err(msg) => return op_err(slug, "install", path, msg),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err(slug, "install", path, format!("备份配置失败: {err}")),
    };

    let hooks_val = root
        .entry(String::from("hooks"))
        .or_insert_with(|| Value::Object(Map::new()));
    if !hooks_val.is_object() {
        *hooks_val = Value::Object(Map::new());
    }
    if let Some(hooks_map) = hooks_val.as_object_mut() {
        for &ev in events {
            let mut groups: Vec<Value> = hooks_map
                .get(ev)
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            strip_managed_nested_groups(&mut groups, slug);
            let cmd = format_hook_command(bin, slug, ev, goos, force_slash);
            groups.push(json!({
                "hooks": [{
                    "type": "command",
                    "command": cmd,
                }]
            }));
            hooks_map.insert(ev.to_owned(), Value::Array(groups));
        }
    }

    if let Err(msg) = write_json_object_atomic(path, &root) {
        return op_err(slug, "install", path, msg);
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("install"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已幂等写入受管 Hook")),
    }
}

fn uninstall_json_nested_hooks(slug: &str, path: &Path) -> MonitorStatusOpResult {
    if !path.exists() {
        return MonitorStatusOpResult {
            agent: slug.to_owned(),
            action: String::from("uninstall"),
            ok: true,
            config_path: Some(path.display().to_string()),
            backup_path: None,
            message: Some(String::from("配置文件不存在，无需清理")),
        };
    }
    let mut root = match read_json_object_file(path) {
        Ok(m) => m,
        Err(msg) => return op_err(slug, "uninstall", path, msg),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err(slug, "uninstall", path, format!("备份配置失败: {err}")),
    };

    if let Some(hooks_map) = root.get_mut("hooks").and_then(Value::as_object_mut) {
        let keys: Vec<String> = hooks_map.keys().cloned().collect();
        for key in keys {
            if let Some(arr) = hooks_map.get_mut(&key).and_then(Value::as_array_mut) {
                strip_managed_nested_groups(arr, slug);
                if arr.is_empty() {
                    hooks_map.remove(&key);
                }
            }
        }
    }

    if let Err(msg) = write_json_object_atomic(path, &root) {
        return op_err(slug, "uninstall", path, msg);
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("uninstall"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已卸载受管 Hook，保留用户配置")),
    }
}

fn strip_managed_nested_groups(groups: &mut Vec<Value>, slug: &str) {
    groups.retain_mut(|group| {
        let Some(obj) = group.as_object_mut() else {
            return true;
        };
        if let Some(inner) = obj.get_mut("hooks").and_then(Value::as_array_mut) {
            inner.retain(|h| {
                let cmd = h
                    .as_object()
                    .and_then(|m| m.get("command"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                !is_managed_hook_command(cmd, slug)
            });
            return !inner.is_empty();
        }
        if let Some(cmd) = obj.get("command").and_then(Value::as_str) {
            return !is_managed_hook_command(cmd, slug);
        }
        true
    });
}

fn install_antigravity_hooks(path: &Path, bin: &str, goos: &str) -> MonitorStatusOpResult {
    let mut root = match read_json_object_file(path) {
        Ok(m) => m,
        Err(msg) => return op_err("antigravity", "install", path, msg),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err("antigravity", "install", path, format!("备份配置失败: {err}")),
    };

    let pre_cmd = format_hook_command(bin, "antigravity", "PreInvocation", goos, false);
    let stop_cmd = format_hook_command(bin, "antigravity", "Stop", goos, false);
    root.insert(
        String::from("agent-status"),
        json!({
            "PreInvocation": [{"type": "command", "command": pre_cmd, "timeout": 10}],
            "Stop": [{"type": "command", "command": stop_cmd, "timeout": 10}],
        }),
    );

    if let Err(msg) = write_json_object_atomic(path, &root) {
        return op_err("antigravity", "install", path, msg);
    }
    MonitorStatusOpResult {
        agent: String::from("antigravity"),
        action: String::from("install"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已写入 Antigravity 顶层 agent-status 钩子分组")),
    }
}

fn uninstall_antigravity_hooks(path: &Path) -> MonitorStatusOpResult {
    if !path.exists() {
        return MonitorStatusOpResult {
            agent: String::from("antigravity"),
            action: String::from("uninstall"),
            ok: true,
            config_path: Some(path.display().to_string()),
            backup_path: None,
            message: Some(String::from("配置文件不存在，无需清理")),
        };
    }
    let mut root = match read_json_object_file(path) {
        Ok(m) => m,
        Err(msg) => return op_err("antigravity", "uninstall", path, msg),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => {
            return op_err(
                "antigravity",
                "uninstall",
                path,
                format!("备份配置失败: {err}"),
            );
        }
    };

    root.remove("agent-status");
    if let Err(msg) = write_json_object_atomic(path, &root) {
        return op_err("antigravity", "uninstall", path, msg);
    }
    MonitorStatusOpResult {
        agent: String::from("antigravity"),
        action: String::from("uninstall"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已移除 Antigravity 受管分组")),
    }
}

fn install_json_flat_hooks(
    slug: &str,
    path: &Path,
    bin: &str,
    events: &[&str],
    goos: &str,
) -> MonitorStatusOpResult {
    let mut root = match read_json_object_file(path) {
        Ok(m) => m,
        Err(msg) => return op_err(slug, "install", path, msg),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err(slug, "install", path, format!("备份配置失败: {err}")),
    };

    let hooks_val = root
        .entry(String::from("hooks"))
        .or_insert_with(|| Value::Object(Map::new()));
    if !hooks_val.is_object() {
        *hooks_val = Value::Object(Map::new());
    }
    if let Some(hooks_map) = hooks_val.as_object_mut() {
        for &ev in events {
            let mut items: Vec<Value> = hooks_map
                .get(ev)
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            items.retain(|h| {
                let cmd = h
                    .as_object()
                    .and_then(|m| m.get("command"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                !is_managed_hook_command(cmd, slug)
            });
            let cmd = format_hook_command(bin, slug, ev, goos, false);
            items.push(json!({ "command": cmd }));
            hooks_map.insert(ev.to_owned(), Value::Array(items));
        }
    }

    if let Err(msg) = write_json_object_atomic(path, &root) {
        return op_err(slug, "install", path, msg);
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("install"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已幂等写入扁平 JSON Hook")),
    }
}

fn uninstall_json_flat_hooks(slug: &str, path: &Path) -> MonitorStatusOpResult {
    if !path.exists() {
        return MonitorStatusOpResult {
            agent: slug.to_owned(),
            action: String::from("uninstall"),
            ok: true,
            config_path: Some(path.display().to_string()),
            backup_path: None,
            message: Some(String::from("配置文件不存在")),
        };
    }
    let mut root = match read_json_object_file(path) {
        Ok(m) => m,
        Err(msg) => return op_err(slug, "uninstall", path, msg),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err(slug, "uninstall", path, format!("备份配置失败: {err}")),
    };

    if let Some(hooks_map) = root.get_mut("hooks").and_then(Value::as_object_mut) {
        let keys: Vec<String> = hooks_map.keys().cloned().collect();
        for key in keys {
            if let Some(items) = hooks_map.get_mut(&key).and_then(Value::as_array_mut) {
                items.retain(|h| {
                    let cmd = h
                        .as_object()
                        .and_then(|m| m.get("command"))
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    !is_managed_hook_command(cmd, slug)
                });
                if items.is_empty() {
                    hooks_map.remove(&key);
                }
            }
        }
    }

    if let Err(msg) = write_json_object_atomic(path, &root) {
        return op_err(slug, "uninstall", path, msg);
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("uninstall"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已卸载扁平 JSON 受管 Hook")),
    }
}

fn install_toml_hooks(
    slug: &str,
    path: &Path,
    bin: &str,
    events: &[&str],
    goos: &str,
) -> MonitorStatusOpResult {
    let mut block = String::new();
    block.push_str(MANAGED_BLOCK_START);
    block.push('\n');
    for &ev in events {
        let cmd = format_hook_command(bin, slug, ev, goos, false)
            .replace('\\', "\\\\")
            .replace('"', "\\\"");
        block.push_str(&format!("[[hooks.{ev}]]\ncommand = \"{cmd}\"\n"));
    }
    block.push_str(MANAGED_BLOCK_END);
    block.push('\n');
    upsert_managed_block_file(slug, path, &block)
}

fn install_yaml_hooks(
    slug: &str,
    path: &Path,
    bin: &str,
    events: &[&str],
    goos: &str,
) -> MonitorStatusOpResult {
    let mut block = String::new();
    block.push_str(MANAGED_BLOCK_START);
    block.push('\n');
    block.push_str("hooks:\n");
    for &ev in events {
        let cmd = format_hook_command(bin, slug, ev, goos, false)
            .replace('\\', "\\\\")
            .replace('"', "\\\"");
        block.push_str(&format!("  {ev}:\n    - command: \"{cmd}\"\n"));
    }
    block.push_str(MANAGED_BLOCK_END);
    block.push('\n');
    upsert_managed_block_file(slug, path, &block)
}

fn upsert_managed_block_file(slug: &str, path: &Path, block: &str) -> MonitorStatusOpResult {
    let existing = match fs::read_to_string(path) {
        Ok(s) => s,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(err) => return op_err(slug, "install", path, format!("读取配置文件失败: {err}")),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err(slug, "install", path, format!("备份配置失败: {err}")),
    };

    let stripped = strip_managed_block(&existing);
    let mut next = stripped.trim_end().to_owned();
    if !next.is_empty() {
        next.push_str("\n\n");
    }
    next.push_str(block);

    if let Err(err) = write_atomic_mode(path, next.as_bytes(), 0o600) {
        return op_err(slug, "install", path, format!("写入配置失败: {err}"));
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("install"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已幂等更新受管配置块")),
    }
}

fn uninstall_managed_block_file(slug: &str, path: &Path) -> MonitorStatusOpResult {
    let existing = match fs::read_to_string(path) {
        Ok(s) => s,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return MonitorStatusOpResult {
                agent: slug.to_owned(),
                action: String::from("uninstall"),
                ok: true,
                config_path: Some(path.display().to_string()),
                backup_path: None,
                message: Some(String::from("配置文件不存在")),
            };
        }
        Err(err) => return op_err(slug, "uninstall", path, format!("读取配置失败: {err}")),
    };
    let backup = match backup_if_exists(path) {
        Ok(b) => b,
        Err(err) => return op_err(slug, "uninstall", path, format!("备份配置失败: {err}")),
    };

    let cleaned = strip_managed_block(&existing);
    let mut out = cleaned.trim_end().to_owned();
    if !out.is_empty() {
        out.push('\n');
    }
    if let Err(err) = write_atomic_mode(path, out.as_bytes(), 0o600) {
        return op_err(slug, "uninstall", path, format!("写回配置失败: {err}"));
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("uninstall"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已移除受管配置块")),
    }
}

fn strip_managed_block(content: &str) -> String {
    let mut out = String::with_capacity(content.len());
    let mut in_block = false;
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed == MANAGED_BLOCK_START {
            in_block = true;
            continue;
        }
        if trimmed == MANAGED_BLOCK_END {
            in_block = false;
            continue;
        }
        if !in_block {
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}

fn install_managed_plugin_file(slug: &str, path: &Path, content: &str) -> MonitorStatusOpResult {
    let mut backup = None;
    if path.exists() {
        let existing = match fs::read_to_string(path) {
            Ok(s) => s,
            Err(err) => return op_err(slug, "install", path, format!("读取既有插件失败: {err}")),
        };
        // 严禁覆盖用户自建且不含受管哨兵的插件文件。
        if !is_managed_file_content(&existing) {
            return op_err(
                slug,
                "install",
                path,
                String::from("目标路径已存在非受管用户插件，已拒绝覆盖"),
            );
        }
        match backup_if_exists(path) {
            Ok(b) => backup = b,
            Err(err) => return op_err(slug, "install", path, format!("备份插件失败: {err}")),
        }
    }

    if let Err(err) = write_atomic_mode(path, content.as_bytes(), 0o644) {
        return op_err(slug, "install", path, format!("写入插件失败: {err}"));
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("install"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: backup,
        message: Some(String::from("已写入受管插件文件")),
    }
}

fn uninstall_managed_plugin_file(slug: &str, path: &Path) -> MonitorStatusOpResult {
    if !path.exists() {
        return MonitorStatusOpResult {
            agent: slug.to_owned(),
            action: String::from("uninstall"),
            ok: true,
            config_path: None,
            backup_path: None,
            message: Some(String::from("未发现受管插件")),
        };
    }
    let existing = match fs::read_to_string(path) {
        Ok(s) => s,
        Err(err) => return op_err(slug, "uninstall", path, format!("读取插件失败: {err}")),
    };
    if !is_managed_file_content(&existing) {
        return op_err(
            slug,
            "uninstall",
            path,
            String::from("目标文件非受管插件，已拒绝删除"),
        );
    }
    if let Err(err) = fs::remove_file(path) {
        return op_err(slug, "uninstall", path, format!("清理插件文件失败: {err}"));
    }
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: String::from("uninstall"),
        ok: true,
        config_path: Some(path.display().to_string()),
        backup_path: None,
        message: Some(String::from("已清理受管插件文件")),
    }
}

fn op_err(slug: &str, action: &str, path: &Path, message: String) -> MonitorStatusOpResult {
    MonitorStatusOpResult {
        agent: slug.to_owned(),
        action: action.to_owned(),
        ok: false,
        config_path: Some(path.display().to_string()),
        backup_path: None,
        message: Some(message),
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{
        format_hook_command, run_status_doctor, setup_status_agent, uninstall_status_agent,
        SetupOptions,
    };

    #[test]
    fn setup_idempotency_safety_bans_codebuddy_slash_and_unmanaged_guard(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let home = dir.path().join("home");
        fs::create_dir_all(&home)?;
        let fake_bin = dir.path().join("qingya");
        fs::write(&fake_bin, b"#!/bin/sh\n")?;

        let opts = SetupOptions {
            home_dir: Some(home.clone()),
            work_dir: Some(dir.path().to_path_buf()),
            binary_path: Some(fake_bin.clone()),
            markers_dir: Some(home.join(".agent-status").join("markers")),
            goos: Some(String::from("linux")),
            xdg_config_home: Some(home.join(".config")),
            app_data: None,
        };

        // 1. Copilot 绝不写入 permissionRequest
        let cop = setup_status_agent("copilot", &opts);
        assert!(cop.ok);
        let cop_raw = fs::read_to_string(home.join(".copilot").join("hooks.json"))?;
        assert!(!cop_raw.contains("permissionRequest"));
        assert!(cop_raw.contains("notification"));

        // 2. Antigravity 仅写入顶层 agent-status 的 PreInvocation 和 Stop（绝不写 PreToolUse）并保留兄弟键
        let ag_hooks = home.join(".gemini").join("config").join("hooks.json");
        fs::create_dir_all(ag_hooks.parent().ok_or("no parent")?)?;
        fs::write(&ag_hooks, r#"{"user-group":{"Stop":[]}}"#)?;
        let ag = setup_status_agent("antigravity", &opts);
        assert!(ag.ok);
        let ag_raw = fs::read_to_string(&ag_hooks)?;
        assert!(ag_raw.contains("user-group"));
        assert!(ag_raw.contains("PreInvocation"));
        assert!(!ag_raw.contains("PreToolUse"));

        // 3. CodeBuddy Windows 路径强制正斜杠
        let cb_cmd = format_hook_command(
            r"C:\Program Files\Qingya\qingya.exe",
            "codebuddy",
            "Stop",
            "windows",
            true,
        );
        assert!(cb_cmd.starts_with("\"C:/Program Files/Qingya/qingya.exe\""));

        // 4. OpenCode 双路径写入（1.x + 2.x）及重复安装幂等性
        let oc1 = setup_status_agent("opencode", &opts);
        assert!(oc1.ok);
        assert!(home
            .join(".config")
            .join("opencode")
            .join("plugin")
            .join("agent-status.js")
            .is_file());
        assert!(home
            .join(".config")
            .join("opencode")
            .join("plugins")
            .join("agent-status")
            .join("tui.js")
            .is_file());
        let oc2 = setup_status_agent("opencode", &opts);
        assert!(oc2.ok);

        // 5. 非受管用户插件绝对保护（安装与卸载都必须拒绝）
        let pi_plugin = home
            .join(".pi")
            .join("agent")
            .join("extensions")
            .join("agent-status.js");
        fs::create_dir_all(pi_plugin.parent().ok_or("no parent")?)?;
        fs::write(&pi_plugin, "// user custom plugin\nexport default () => {};\n")?;
        let pi_install = setup_status_agent("pi", &opts);
        assert!(!pi_install.ok);
        let pi_uninstall = uninstall_status_agent("pi", &opts);
        assert!(!pi_uninstall.ok);
        assert!(pi_plugin.is_file());

        // 6. Codex TOML 幂等安装与卸载保留用户原配置
        let codex_cfg = home.join(".codex").join("config.toml");
        fs::create_dir_all(codex_cfg.parent().ok_or("no parent")?)?;
        fs::write(&codex_cfg, "model = \"gpt-5.2\"\n")?;
        assert!(setup_status_agent("codex", &opts).ok);
        assert!(setup_status_agent("codex", &opts).ok);
        let toml_after = fs::read_to_string(&codex_cfg)?;
        assert_eq!(toml_after.matches("# agent-status-managed:start").count(), 1);
        assert!(uninstall_status_agent("codex", &opts).ok);
        let toml_clean = fs::read_to_string(&codex_cfg)?;
        assert!(toml_clean.contains("model = \"gpt-5.2\""));
        assert!(!toml_clean.contains("agent-status-managed"));

        // 7. DeepSeek Harness 走只读结构化日志，不再写入无效的 ~/.dsh/settings.json
        let dsh_res = setup_status_agent("dsh", &opts);
        assert!(dsh_res.ok);
        assert_eq!(dsh_res.action, "skip");
        assert!(!home.join(".dsh").join("settings.json").exists());

        // 8. Doctor 往返自检
        let report = run_status_doctor(None, &opts);
        assert!(report.ok);
        assert!(report.marker_round_trip);
        assert!(report.hooked_agents >= 3);
        Ok(())
    }
}
