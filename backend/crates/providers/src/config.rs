//! `monitor.json` 配置文件加载、原子更新与 26 个编码代理跨系统目录根路径解析。

use std::collections::BTreeMap;
use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};

use core_types::command::{
    AgentStatusMode, MonitorQuotaConfigSnapshot, MonitorUsageConfigSnapshot,
};
use core_types::common::ALL_QUOTA_AGENTS;
use core_types::quota::QuotaDiagnostic;
use foldhash::{HashSet, HashSetExt};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sys::fs_atomic::write_atomic;

use crate::orca_wsl::{
    current_goos, default_antigravity_roots, discover_wsl_homes_cached,
    expand_antigravity_override_roots, expand_home_path, merge_native_and_wsl_roots,
    orca_claude_project_roots, orca_codex_session_roots, orca_opencode_data_roots, user_home_dir,
    vscode_global_storage_task_roots,
};
use crate::ProviderError;

pub const WSL_MODE_BOTH: &str = "both";
pub const WSL_MODE_NATIVE_ONLY: &str = "native-only";
pub const WSL_MODE_WSL_ONLY: &str = "wsl-only";
pub const WSL_MODE_WSL_FIRST: &str = "wsl-first";
pub const WSL_MODE_NATIVE_FIRST: &str = "native-first";

pub const DEFAULT_MCP_LISTEN_HOST: &str = "127.0.0.1";
pub const DEFAULT_MCP_PORT: u16 = 18790;
pub const DEFAULT_MCP_SERVER_KEY: &str = "qingya";

/// 本地状态标记目录条目（标记是否为 Windows 跨边界读取的 WSL 目录）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MarkerRoot {
    pub dir: PathBuf,
    pub cross_boundary: bool,
}

/// 加载 `monitor.json` 时的校验选项。
#[derive(Debug, Clone, Copy, Default)]
pub struct LoadConfigOptions {
    /// 内嵌本地服务模式允许省略 `server_url`，但仍要求非空 `key`。
    pub allow_empty_server_url: bool,
}

/// 轻芽开发机采集端完整配置文件结构（与 `monitor.json` 一比一兼容）。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MonitorConfig {
    #[serde(default)]
    pub server_url: String,
    #[serde(default)]
    pub key: String,
    #[serde(default)]
    pub machine_id: String,
    #[serde(default)]
    pub machine_name: String,
    #[serde(default)]
    pub platform: String,

    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub codex_sessions_dir: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub pi_sessions_dir: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub markers_dir: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub status_disabled_agents: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub status_modes: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub report_interval_sec: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex_file_watch: Option<bool>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub claude_projects_dir: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub usage_state_file: String,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub usage_interval_sec: u32,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub usage_discover_sec: u32,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub usage_dirs: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub otel_files: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub otel_receiver_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub otel_receiver_listen: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub otel_receiver_file: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub usage_disabled_agents: Vec<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub usage_wsl_mode: String,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub quota_interval_sec: u32,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub quota_disabled_agents: Vec<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub quota_state_file: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub quota_push_dir: String,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_poll_sec: Option<u32>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skills_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub mcp_listen_host: String,
    #[serde(default, skip_serializing_if = "is_zero_u16")]
    pub mcp_port: u16,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub mcp_data_dir: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub mcp_server_key: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub skills_data_dir: String,

    #[serde(skip)]
    pub config_path: Option<PathBuf>,
    #[serde(skip)]
    pub usage_auto_discover: bool,
    #[serde(skip)]
    pub wsl_homes_override: Vec<PathBuf>,
    #[serde(skip)]
    pub home_dir_override: Option<PathBuf>,
}

const fn is_zero_u32(v: &u32) -> bool {
    *v == 0
}

const fn is_zero_u16(v: &u16) -> bool {
    *v == 0
}

/// 线程安全的共享配置句柄（供 `StateEngine`、`UsageSyncer`、`QuotaSyncer` 与远程配置热更新共用）。
pub type SharedMonitorConfig = Arc<RwLock<MonitorConfig>>;

pub fn normalize_wsl_mode(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "native-only" | "native" | "off" | "disabled" | "none" => WSL_MODE_NATIVE_ONLY,
        "wsl-only" | "wsl" => WSL_MODE_WSL_ONLY,
        "wsl-first" => WSL_MODE_WSL_FIRST,
        "native-first" => WSL_MODE_NATIVE_FIRST,
        _ => WSL_MODE_BOTH,
    }
}

pub fn normalize_status_mode(raw: &str) -> AgentStatusMode {
    match raw.trim().to_ascii_lowercase().as_str() {
        "hook" | "plugin" => AgentStatusMode::Hook,
        "file" | "passive" => AgentStatusMode::File,
        "off" | "disabled" | "none" => AgentStatusMode::Off,
        _ => AgentStatusMode::Auto,
    }
}

pub const fn status_mode_str(mode: AgentStatusMode) -> &'static str {
    match mode {
        AgentStatusMode::Auto => "auto",
        AgentStatusMode::Hook => "hook",
        AgentStatusMode::File => "file",
        AgentStatusMode::Off => "off",
    }
}

impl MonitorConfig {
    /// 加载独立监控端配置文件（要求 `server_url` 与 `key` 均非空）。
    pub fn load(path: &Path) -> Result<Self, ProviderError> {
        Self::load_with_options(path, LoadConfigOptions::default())
    }

    /// 加载内嵌本地服务模式配置（允许省略 `server_url`，但仍要求非空 `key`）。
    pub fn load_for_local_server(path: &Path) -> Result<Self, ProviderError> {
        Self::load_with_options(
            path,
            LoadConfigOptions {
                allow_empty_server_url: true,
            },
        )
    }

    /// 按指定校验策略加载配置文件并填充默认值（兼容 Windows PowerShell 5.1 写出的 UTF-8 BOM）。
    pub fn load_with_options(path: &Path, opts: LoadConfigOptions) -> Result<Self, ProviderError> {
        let raw = fs::read(path).map_err(|source| ProviderError::Io {
            path: path.to_path_buf(),
            source,
        })?;
        let trimmed = raw.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&raw);
        let mut cfg: Self = serde_json::from_slice(trimmed)?;

        cfg.server_url = cfg.server_url.trim().to_owned();
        cfg.key = cfg.key.trim().to_owned();
        if opts.allow_empty_server_url {
            if cfg.key.is_empty() {
                return Err(ProviderError::Config(String::from("key is required")));
            }
        } else if cfg.server_url.is_empty() || cfg.key.is_empty() {
            return Err(ProviderError::Config(String::from(
                "server_url and key are required",
            )));
        }

        let home = user_home_dir().unwrap_or_default();
        if cfg.machine_name.trim().is_empty() {
            cfg.machine_name = detect_hostname();
        }
        if cfg.machine_id.trim().is_empty() {
            cfg.machine_id = cfg.machine_name.clone();
        }
        if cfg.platform.trim().is_empty() {
            cfg.platform = String::from(if cfg!(target_os = "windows") {
                "windows"
            } else {
                "linux"
            });
        }
        if cfg.report_interval_sec == 0 {
            cfg.report_interval_sec = 60;
        }
        if cfg.markers_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.markers_dir = home
                .join(".agent-status")
                .join("markers")
                .display()
                .to_string();
        }
        if cfg.codex_sessions_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.codex_sessions_dir = home.join(".codex").join("sessions").display().to_string();
        }
        if cfg.pi_sessions_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.pi_sessions_dir = home
                .join(".pi")
                .join("agent")
                .join("sessions")
                .display()
                .to_string();
        }
        if cfg.claude_projects_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.claude_projects_dir = home.join(".claude").join("projects").display().to_string();
        }
        if cfg.usage_state_file.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.usage_state_file = home
                .join(".agent-status")
                .join("usage-cursors.json")
                .display()
                .to_string();
        }
        if cfg.usage_interval_sec == 0 {
            cfg.usage_interval_sec = 30;
        }
        if cfg.usage_discover_sec == 0 {
            cfg.usage_discover_sec = 600;
        }
        if cfg.quota_interval_sec == 0 {
            cfg.quota_interval_sec = 900;
        }
        if cfg.quota_state_file.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.quota_state_file = home
                .join(".agent-status")
                .join("quota-cache.json")
                .display()
                .to_string();
        }
        if cfg.quota_push_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.quota_push_dir = home
                .join(".agent-status")
                .join("quota-push")
                .display()
                .to_string();
        }
        if cfg.mcp_data_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.mcp_data_dir = home.join(".agent-status").join("mcp").display().to_string();
        }
        if cfg.skills_data_dir.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.skills_data_dir = home.join(".qingya").join("skills").display().to_string();
        }
        if cfg.command_poll_sec.is_none() {
            cfg.command_poll_sec = Some(30);
        }
        if cfg.otel_receiver_listen.trim().is_empty() {
            cfg.otel_receiver_listen = String::from("127.0.0.1:4318");
        }
        if cfg.otel_receiver_file.trim().is_empty() && !home.as_os_str().is_empty() {
            cfg.otel_receiver_file = home
                .join(".agent-status")
                .join("otel")
                .join("codex.jsonl")
                .display()
                .to_string();
        }

        cfg.config_path = Some(fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf()));
        cfg.usage_auto_discover = true;
        Ok(cfg)
    }

    pub fn home_dir(&self) -> Option<PathBuf> {
        self.home_dir_override.clone().or_else(user_home_dir)
    }

    pub fn usage_scan_enabled(&self) -> bool {
        self.usage_enabled.unwrap_or(true)
    }

    pub fn file_watch_enabled(&self) -> bool {
        self.codex_file_watch.unwrap_or(true)
    }

    pub fn quota_sync_enabled(&self) -> bool {
        self.quota_enabled.unwrap_or(false)
    }

    /// 本机 OTLP/HTTP 接收器默认开启，便于 Codex 等代理直接推送遥测。
    pub fn otel_receiver_enabled(&self) -> bool {
        self.otel_receiver_enabled.unwrap_or(true)
    }

    pub fn effective_otel_receiver_listen(&self) -> String {
        let raw = self.otel_receiver_listen.trim();
        if raw.is_empty() {
            String::from("127.0.0.1:4318")
        } else {
            raw.to_owned()
        }
    }

    /// OTLP 接收器落盘文件；未配置且无法定位家目录时返回空路径。
    pub fn effective_otel_receiver_file(&self) -> PathBuf {
        if !self.otel_receiver_file.trim().is_empty() {
            let home = self.home_dir();
            return expand_home_path(&self.otel_receiver_file, home.as_deref());
        }
        self.home_dir()
            .map(|h| h.join(".agent-status").join("otel").join("codex.jsonl"))
            .unwrap_or_default()
    }

    pub fn mcp_enabled(&self) -> bool {
        // 服务端 MCP 网关默认开启；只有显式写入 false 时才关闭本机网关。
        self.mcp_enabled.unwrap_or(true)
    }

    pub fn skills_enabled(&self) -> bool {
        // 默认开启技能管理与远程 skill_scan 探测；仅在显式写入 false 时关闭。
        self.skills_enabled.unwrap_or(true)
    }

    pub fn effective_report_interval_sec(&self) -> u32 {
        if self.report_interval_sec == 0 {
            60
        } else {
            self.report_interval_sec
        }
    }

    pub fn effective_usage_interval_sec(&self) -> u32 {
        if self.usage_interval_sec == 0 {
            30
        } else {
            self.usage_interval_sec.max(30)
        }
    }

    pub fn effective_usage_discover_sec(&self) -> u32 {
        if self.usage_discover_sec == 0 {
            600
        } else {
            self.usage_discover_sec
        }
    }

    pub fn effective_quota_interval_sec(&self) -> u32 {
        if self.quota_interval_sec == 0 {
            900
        } else {
            self.quota_interval_sec.max(900)
        }
    }

    pub fn effective_command_poll_sec(&self) -> u32 {
        self.command_poll_sec.unwrap_or(30)
    }

    pub fn effective_markers_dir(&self) -> PathBuf {
        let home = self.home_dir();
        if !self.markers_dir.trim().is_empty() {
            if let Some(first) = split_expanded_paths(&self.markers_dir, home.as_deref()).first() {
                return first.clone();
            }
            return expand_home_path(&self.markers_dir, home.as_deref());
        }
        home.map_or_else(
            || PathBuf::from(".agent-status").join("markers"),
            |h| h.join(".agent-status").join("markers"),
        )
    }

    pub fn effective_usage_state_file(&self) -> PathBuf {
        let home = self.home_dir();
        if !self.usage_state_file.trim().is_empty() {
            return expand_home_path(&self.usage_state_file, home.as_deref());
        }
        home.map_or_else(
            || PathBuf::from(".agent-status").join("usage-cursors.json"),
            |h| h.join(".agent-status").join("usage-cursors.json"),
        )
    }

    pub fn effective_quota_state_file(&self) -> PathBuf {
        let home = self.home_dir();
        if !self.quota_state_file.trim().is_empty() {
            return expand_home_path(&self.quota_state_file, home.as_deref());
        }
        home.map_or_else(
            || PathBuf::from(".agent-status").join("quota-cache.json"),
            |h| h.join(".agent-status").join("quota-cache.json"),
        )
    }

    pub fn effective_quota_push_dir(&self) -> PathBuf {
        let home = self.home_dir();
        if !self.quota_push_dir.trim().is_empty() {
            return expand_home_path(&self.quota_push_dir, home.as_deref());
        }
        home.map_or_else(
            || PathBuf::from(".agent-status").join("quota-push"),
            |h| h.join(".agent-status").join("quota-push"),
        )
    }

    pub fn effective_mcp_listen_host(&self) -> String {
        let h = self.mcp_listen_host.trim().trim_matches(['[', ']']);
        if h.is_empty() || h.eq_ignore_ascii_case("localhost") {
            return String::from(DEFAULT_MCP_LISTEN_HOST);
        }
        if let Ok(ip) = h.parse::<IpAddr>() {
            if ip.is_loopback() {
                return ip.to_string();
            }
        }
        String::from(DEFAULT_MCP_LISTEN_HOST)
    }

    pub fn effective_mcp_port(&self) -> u16 {
        if self.mcp_port >= 1024 {
            self.mcp_port
        } else {
            DEFAULT_MCP_PORT
        }
    }

    pub fn effective_mcp_server_key(&self) -> String {
        let trimmed = self.mcp_server_key.trim();
        if trimmed.is_empty() {
            String::from(DEFAULT_MCP_SERVER_KEY)
        } else {
            trimmed.to_owned()
        }
    }

    pub fn effective_wsl_mode(&self) -> &'static str {
        if !self.usage_wsl_mode.trim().is_empty() {
            return normalize_wsl_mode(&self.usage_wsl_mode);
        }
        if let Ok(env_val) = std::env::var("AGENT_STATUS_WSL_MODE") {
            if !env_val.trim().is_empty() {
                return normalize_wsl_mode(&env_val);
            }
        }
        WSL_MODE_BOTH
    }

    /// 返回全部状态标记目录（原生目录与 Windows 跨边界 WSL 目录）。
    pub fn markers_dirs(&self) -> Vec<MarkerRoot> {
        let native_dir = self.effective_markers_dir();
        let wsl_homes = self.effective_wsl_homes();
        let mode = self.effective_wsl_mode();
        if wsl_homes.is_empty() || mode == WSL_MODE_NATIVE_ONLY {
            return vec![MarkerRoot {
                dir: native_dir,
                cross_boundary: false,
            }];
        }

        let mut seen = HashSet::with_capacity(wsl_homes.len() + 1);
        let mut wsl_roots = Vec::with_capacity(wsl_homes.len());
        for wh in wsl_homes {
            let dir = wh.join(".agent-status").join("markers");
            if seen.insert(dir.clone()) {
                wsl_roots.push(MarkerRoot {
                    dir,
                    cross_boundary: true,
                });
            }
        }

        if mode == WSL_MODE_WSL_ONLY {
            return wsl_roots;
        }

        let mut out = Vec::with_capacity(1 + wsl_roots.len());
        if mode == WSL_MODE_WSL_FIRST {
            out.extend(wsl_roots);
            out.push(MarkerRoot {
                dir: native_dir,
                cross_boundary: false,
            });
        } else {
            out.push(MarkerRoot {
                dir: native_dir,
                cross_boundary: false,
            });
            out.extend(wsl_roots);
        }
        out
    }

    pub fn usage_agent_disabled(&self, agent: &str) -> bool {
        let want = agent.trim().to_ascii_lowercase();
        self.usage_disabled_agents
            .iter()
            .any(|item| item.trim().to_ascii_lowercase() == want)
    }

    pub fn quota_agent_disabled(&self, agent: &str) -> bool {
        let want = agent.trim().to_ascii_lowercase();
        self.quota_disabled_agents
            .iter()
            .any(|item| item.trim().to_ascii_lowercase() == want)
    }

    /// 状态监控禁用判定与 `usage_disabled_agents` 严格解耦。
    pub fn status_agent_disabled(&self, agent: &str) -> bool {
        let want = agent.trim().to_ascii_lowercase();
        if self
            .status_disabled_agents
            .iter()
            .any(|item| item.trim().to_ascii_lowercase() == want)
        {
            return true;
        }
        self.status_modes.iter().any(|(k, v)| {
            k.trim().to_ascii_lowercase() == want && normalize_status_mode(v) == AgentStatusMode::Off
        })
    }

    pub fn status_agent_mode(&self, agent: &str) -> AgentStatusMode {
        let want = agent.trim().to_ascii_lowercase();
        if self
            .status_disabled_agents
            .iter()
            .any(|item| item.trim().to_ascii_lowercase() == want)
        {
            return AgentStatusMode::Off;
        }
        for (k, v) in &self.status_modes {
            if k.trim().to_ascii_lowercase() == want {
                return normalize_status_mode(v);
            }
        }
        AgentStatusMode::Auto
    }

    pub fn usage_dir_override(&self, agent: &str) -> Vec<PathBuf> {
        let want = agent.trim().to_ascii_lowercase();
        let home = self.home_dir();
        for (k, v) in &self.usage_dirs {
            if k.trim().to_ascii_lowercase() == want {
                return split_expanded_paths(v, home.as_deref());
            }
        }
        Vec::new()
    }

    /// 解析指定代理的状态探测数据目录（不受 `usage_disabled_agents` 影响）。
    pub fn status_data_roots(&self, agent: &str) -> Vec<PathBuf> {
        if self.status_agent_disabled(agent) {
            return Vec::new();
        }
        self.resolve_agent_roots(agent)
    }

    /// 解析指定代理的用量扫描根目录（按 `usage_dirs` 覆写、Orca 多账号槽位与 WSL 模式合并）。
    pub fn usage_roots(&self, agent: &str) -> Vec<PathBuf> {
        if self.usage_agent_disabled(agent) {
            return Vec::new();
        }
        self.resolve_agent_roots(agent)
    }

    fn effective_wsl_homes(&self) -> Vec<PathBuf> {
        if !self.wsl_homes_override.is_empty() {
            return self.wsl_homes_override.clone();
        }
        if self.usage_auto_discover {
            return discover_wsl_homes_cached();
        }
        Vec::new()
    }

    fn resolve_agent_roots(&self, agent: &str) -> Vec<PathBuf> {
        let want = agent.trim().to_ascii_lowercase();
        let is_win = cfg!(target_os = "windows");
        let override_roots = self.usage_dir_override(&want);
        if !override_roots.is_empty() {
            if want == "antigravity" {
                return expand_antigravity_override_roots(&override_roots, is_win);
            }
            return override_roots;
        }

        let home = self.home_dir();
        let goos = current_goos();
        let app_data = std::env::var("APPDATA").ok();
        let xdg_cfg = std::env::var("XDG_CONFIG_HOME").ok();
        let orca_env = std::env::var("ORCA_USER_DATA_PATH").ok();

        let mut native_roots = match want.as_str() {
            "claude" => {
                let mut roots = split_expanded_paths(&self.claude_projects_dir, home.as_deref());
                if self.usage_auto_discover {
                    let extra = orca_claude_project_roots(
                        goos,
                        home.as_deref(),
                        app_data.as_deref(),
                        xdg_cfg.as_deref(),
                        orca_env.as_deref(),
                        &roots,
                    );
                    roots.extend(extra);
                }
                roots
            }
            "codex" => {
                let mut roots = split_expanded_paths(&self.codex_sessions_dir, home.as_deref());
                if self.usage_auto_discover {
                    let extra = orca_codex_session_roots(
                        goos,
                        home.as_deref(),
                        app_data.as_deref(),
                        xdg_cfg.as_deref(),
                        orca_env.as_deref(),
                        &roots,
                    );
                    roots.extend(extra);
                }
                roots
            }
            "pi" => split_expanded_paths(&self.pi_sessions_dir, home.as_deref()),
            _ => {
                if !self.usage_auto_discover && self.wsl_homes_override.is_empty() {
                    return Vec::new();
                }
                if self.usage_auto_discover {
                    default_usage_roots(&want, goos, home.as_deref())
                } else {
                    Vec::new()
                }
            }
        };

        let wsl_homes = self.effective_wsl_homes();
        if wsl_homes.is_empty() {
            return native_roots;
        }

        let mut wsl_roots = Vec::new();
        for wh in &wsl_homes {
            wsl_roots.extend(linux_default_usage_roots_for_home(wh, &want));
        }

        // 若单测注入了 wsl_homes_override 且未配置 native_roots，合并逻辑仍保持严格模式过滤。
        merge_native_and_wsl_roots(
            self.effective_wsl_mode(),
            std::mem::take(&mut native_roots),
            wsl_roots,
            is_win,
        )
    }

    pub fn usage_config_snapshot(&self) -> MonitorUsageConfigSnapshot {
        let mut disabled: Vec<String> = self
            .usage_disabled_agents
            .iter()
            .map(|a| a.trim().to_ascii_lowercase())
            .filter(|a| !a.is_empty())
            .collect();
        disabled.sort();
        disabled.dedup();

        MonitorUsageConfigSnapshot {
            version: String::from(env!("CARGO_PKG_VERSION")),
            os: String::from(current_goos()),
            arch: String::from(std::env::consts::ARCH),
            config_path: self
                .config_path
                .as_ref()
                .map(|p| p.display().to_string()),
            usage_enabled: self.usage_scan_enabled(),
            report_interval_sec: self.effective_report_interval_sec(),
            usage_interval_sec: self.effective_usage_interval_sec(),
            usage_discover_sec: self.effective_usage_discover_sec(),
            quota_enabled: self.quota_sync_enabled(),
            quota_interval_sec: self.effective_quota_interval_sec(),
            command_poll_sec: self.effective_command_poll_sec(),
            autostart_enabled: false,
            usage_disabled_agents: disabled,
            usage_wsl_mode: String::from(self.effective_wsl_mode()),
            usage_dirs: self.usage_dirs.clone(),
        }
    }

    pub fn apply_usage_update(
        &mut self,
        disabled: Option<&[String]>,
        usage_enabled: Option<bool>,
        report_interval_sec: Option<u32>,
        usage_interval_sec: Option<u32>,
        usage_discover_sec: Option<u32>,
        wsl_mode: Option<&str>,
        dirs: Option<&BTreeMap<String, String>>,
        clear_dirs: bool,
    ) -> MonitorUsageConfigSnapshot {
        if let Some(enabled) = usage_enabled {
            self.usage_enabled = Some(enabled);
        }
        if let Some(sec) = report_interval_sec {
            if sec > 0 {
                self.report_interval_sec = sec.max(5);
            }
        }
        if let Some(sec) = usage_interval_sec {
            if sec > 0 {
                self.usage_interval_sec = sec.max(30);
            }
        }
        if let Some(sec) = usage_discover_sec {
            if sec > 0 {
                self.usage_discover_sec = sec.max(30);
            }
        }
        if let Some(items) = disabled {
            let mut clean: Vec<String> = items
                .iter()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
                .collect();
            clean.sort();
            clean.dedup();
            self.usage_disabled_agents = clean;
        }
        if let Some(raw_mode) = wsl_mode {
            let trimmed = raw_mode.trim().to_ascii_lowercase();
            if trimmed.is_empty() || trimmed == "auto" {
                self.usage_wsl_mode = String::from(WSL_MODE_BOTH);
            } else {
                self.usage_wsl_mode = String::from(normalize_wsl_mode(&trimmed));
            }
        }
        if clear_dirs {
            self.usage_dirs.clear();
        }
        if let Some(dir_map) = dirs {
            for (k, v) in dir_map {
                let key = k.trim().to_ascii_lowercase();
                let val = v.trim();
                if key.is_empty() {
                    continue;
                }
                if val.is_empty() {
                    self.usage_dirs.remove(&key);
                } else {
                    self.usage_dirs.insert(key, val.to_owned());
                }
            }
        }
        self.usage_config_snapshot()
    }

    pub fn apply_status_update(
        &mut self,
        disabled: Option<&[String]>,
        modes: Option<&BTreeMap<String, String>>,
        clear_modes: bool,
    ) -> (Vec<String>, BTreeMap<String, String>) {
        if let Some(items) = disabled {
            let mut clean: Vec<String> = items
                .iter()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
                .collect();
            clean.sort();
            clean.dedup();
            self.status_disabled_agents = clean;
        }
        if clear_modes {
            self.status_modes.clear();
        }
        if let Some(mode_map) = modes {
            for (k, v) in mode_map {
                let key = k.trim().to_ascii_lowercase();
                if key.is_empty() {
                    continue;
                }
                let norm = normalize_status_mode(v);
                if norm == AgentStatusMode::Auto {
                    self.status_modes.remove(&key);
                } else {
                    self.status_modes
                        .insert(key, String::from(status_mode_str(norm)));
                }
            }
        }
        (self.status_disabled_agents.clone(), self.status_modes.clone())
    }

    pub fn quota_config_snapshot(&self, diags: Vec<QuotaDiagnostic>) -> MonitorQuotaConfigSnapshot {
        let mut disabled: Vec<String> = self
            .quota_disabled_agents
            .iter()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        disabled.sort();
        disabled.dedup();

        MonitorQuotaConfigSnapshot {
            version: String::from(env!("CARGO_PKG_VERSION")),
            os: String::from(current_goos()),
            arch: String::from(std::env::consts::ARCH),
            config_path: self
                .config_path
                .as_ref()
                .map(|p| p.display().to_string()),
            quota_enabled: self.quota_sync_enabled(),
            quota_interval_sec: self.effective_quota_interval_sec(),
            quota_disabled_agents: disabled,
            supported_agents: ALL_QUOTA_AGENTS.iter().map(|s| (*s).to_owned()).collect(),
            diagnostics: diags,
        }
    }

    pub fn apply_quota_update(
        &mut self,
        disabled: Option<&[String]>,
        interval_sec: Option<u32>,
    ) -> MonitorQuotaConfigSnapshot {
        if let Some(items) = disabled {
            let mut clean: Vec<String> = items
                .iter()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
                .collect();
            clean.sort();
            clean.dedup();
            self.quota_disabled_agents = clean;
        }
        if let Some(sec) = interval_sec {
            if sec > 0 {
                self.quota_interval_sec = sec.max(900);
            }
        }
        self.quota_config_snapshot(Vec::new())
    }

    /// 原子回写 `monitor.json` 中的用量、状态或额度配置字段，完整保留文件中其他自定义键。
    pub fn persist_mutable_fields(&self) -> Result<(), ProviderError> {
        let Some(path) = self.config_path.as_deref() else {
            return Ok(());
        };
        let mut root = match fs::read(path) {
            Ok(raw) => {
                let stripped = raw.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&raw);
                if stripped.iter().all(u8::is_ascii_whitespace) {
                    serde_json::Map::new()
                } else {
                    match serde_json::from_slice::<Value>(stripped)? {
                        Value::Object(map) => map,
                        _ => serde_json::Map::new(),
                    }
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => serde_json::Map::new(),
            Err(source) => {
                return Err(ProviderError::Io {
                    path: path.to_path_buf(),
                    source,
                });
            }
        };

        // 用量配置字段
        match self.usage_enabled {
            Some(enabled) => {
                root.insert(String::from("usage_enabled"), Value::Bool(enabled));
            }
            None => {
                root.remove("usage_enabled");
            }
        }
        if self.report_interval_sec > 0 && self.report_interval_sec != 60 {
            root.insert(
                String::from("report_interval_sec"),
                Value::from(self.report_interval_sec),
            );
        } else {
            root.remove("report_interval_sec");
        }
        if self.usage_interval_sec > 0 && self.usage_interval_sec != 30 {
            root.insert(
                String::from("usage_interval_sec"),
                Value::from(self.usage_interval_sec),
            );
        } else {
            root.remove("usage_interval_sec");
        }
        if self.usage_discover_sec > 0 && self.usage_discover_sec != 600 {
            root.insert(
                String::from("usage_discover_sec"),
                Value::from(self.usage_discover_sec),
            );
        } else {
            root.remove("usage_discover_sec");
        }
        if self.usage_disabled_agents.is_empty() {
            root.remove("usage_disabled_agents");
        } else {
            root.insert(
                String::from("usage_disabled_agents"),
                serde_json::to_value(&self.usage_disabled_agents)?,
            );
        }
        if self.usage_wsl_mode.trim().is_empty() || self.usage_wsl_mode == WSL_MODE_BOTH {
            root.remove("usage_wsl_mode");
        } else {
            root.insert(
                String::from("usage_wsl_mode"),
                Value::String(self.usage_wsl_mode.clone()),
            );
        }
        if self.usage_dirs.is_empty() {
            root.remove("usage_dirs");
        } else {
            root.insert(
                String::from("usage_dirs"),
                serde_json::to_value(&self.usage_dirs)?,
            );
        }

        // 状态配置字段
        if self.status_disabled_agents.is_empty() {
            root.remove("status_disabled_agents");
        } else {
            root.insert(
                String::from("status_disabled_agents"),
                serde_json::to_value(&self.status_disabled_agents)?,
            );
        }
        if self.status_modes.is_empty() {
            root.remove("status_modes");
        } else {
            root.insert(
                String::from("status_modes"),
                serde_json::to_value(&self.status_modes)?,
            );
        }

        // 额度配置字段：300 为默认值时不显式写出以保持配置文件精简。
        if self.quota_disabled_agents.is_empty() {
            root.remove("quota_disabled_agents");
        } else {
            root.insert(
                String::from("quota_disabled_agents"),
                serde_json::to_value(&self.quota_disabled_agents)?,
            );
        }
        if self.quota_interval_sec > 0 && self.quota_interval_sec != 900 {
            root.insert(
                String::from("quota_interval_sec"),
                Value::from(self.quota_interval_sec),
            );
        } else {
            root.remove("quota_interval_sec");
        }

        let mut encoded = serde_json::to_vec_pretty(&Value::Object(root))?;
        encoded.push(b'\n');
        write_atomic(path, &encoded)?;
        Ok(())
    }
}

pub fn split_expanded_paths(raw: &str, home: Option<&Path>) -> Vec<PathBuf> {
    if raw.trim().is_empty() {
        return Vec::new();
    }
    let mut seen = HashSet::with_capacity(4);
    let mut out = Vec::new();
    for part in raw.split(',') {
        let trimmed = part.trim();
        if trimmed.is_empty() {
            continue;
        }
        let expanded = expand_home_path(trimmed, home);
        if seen.insert(expanded.clone()) {
            out.push(expanded);
        }
    }
    out
}

fn push_unique_path(dst: &mut Vec<PathBuf>, seen: &mut HashSet<PathBuf>, path: PathBuf) {
    if path.as_os_str().is_empty() {
        return;
    }
    if seen.insert(path.clone()) {
        dst.push(path);
    }
}

fn non_empty_env(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

/// 生成 26 个代理在宿主操作系统下的默认数据/日志根目录。
pub fn default_usage_roots(agent: &str, goos: &str, home: Option<&Path>) -> Vec<PathBuf> {
    let Some(h) = home.filter(|p| !p.as_os_str().is_empty()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen = HashSet::with_capacity(8);
    let app_data = non_empty_env("APPDATA");
    let local_app_data = non_empty_env("LOCALAPPDATA");
    let xdg_data = non_empty_env("XDG_DATA_HOME");
    let xdg_cfg = non_empty_env("XDG_CONFIG_HOME");
    let orca_env = non_empty_env("ORCA_USER_DATA_PATH");

    match agent.trim().to_ascii_lowercase().as_str() {
        "claude" => {
            push_unique_path(&mut out, &mut seen, h.join(".claude").join("projects"));
            for p in orca_claude_project_roots(
                goos,
                Some(h),
                app_data.as_deref(),
                xdg_cfg.as_deref(),
                orca_env.as_deref(),
                &out,
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "codex" => {
            push_unique_path(&mut out, &mut seen, h.join(".codex").join("sessions"));
            for p in orca_codex_session_roots(
                goos,
                Some(h),
                app_data.as_deref(),
                xdg_cfg.as_deref(),
                orca_env.as_deref(),
                &out,
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "pi" => push_unique_path(
            &mut out,
            &mut seen,
            h.join(".pi").join("agent").join("sessions"),
        ),
        "omp" => {
            // 固定扫描 ~/.omp，不读取 PI_CODING_AGENT_DIR，避免与 pi 双倍重复计数。
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".omp").join("agent").join("sessions"),
            );
        }
        "omo" => {
            if let Some(v) = non_empty_env("OMO_HOME") {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    PathBuf::from(v).join("agent").join("sessions"),
                );
            }
            if let Some(v) = non_empty_env("SENPI_CODING_AGENT_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("sessions"));
            }
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".omo").join("agent").join("sessions"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".senpi").join("agent").join("sessions"),
            );
        }
        "opencode" => {
            if let Some(v) = non_empty_env("OPENCODE_DATA_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else {
                if let Some(xdg) = xdg_data.as_deref() {
                    push_unique_path(&mut out, &mut seen, PathBuf::from(xdg).join("opencode"));
                }
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join(".local").join("share").join("opencode"),
                );
                if goos.eq_ignore_ascii_case("windows") {
                    if let Some(ad) = app_data.as_deref() {
                        push_unique_path(&mut out, &mut seen, PathBuf::from(ad).join("opencode"));
                    }
                }
            }
            for p in orca_opencode_data_roots(
                goos,
                Some(h),
                app_data.as_deref(),
                xdg_cfg.as_deref(),
                orca_env.as_deref(),
                &out,
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "gemini" => {
            if let Some(v) = non_empty_env("GEMINI_CLI_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("tmp"));
            }
            if let Some(v) = non_empty_env("GEMINI_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("tmp"));
            }
            push_unique_path(&mut out, &mut seen, h.join(".gemini").join("tmp"));
        }
        "dsh" => {
            if let Some(v) = non_empty_env("DSH_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("sessions"));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".dsh").join("sessions"));
            }
        }
        "antigravity" => {
            let gem_cli = non_empty_env("GEMINI_CLI_HOME");
            for p in default_antigravity_roots(
                goos,
                Some(h),
                gem_cli.as_deref(),
                app_data.as_deref(),
                xdg_cfg.as_deref(),
                orca_env.as_deref(),
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "copilot" => {
            if let Some(v) = non_empty_env("COPILOT_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".copilot"));
            }
        }
        "kimi" => {
            push_unique_path(&mut out, &mut seen, h.join(".kimi").join("sessions"));
            if let Some(v) = non_empty_env("KIMI_CODE_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("sessions"));
            }
            push_unique_path(&mut out, &mut seen, h.join(".kimi-code").join("sessions"));
        }
        "qwen" => {
            if let Some(v) = non_empty_env("QWEN_DATA_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("projects"));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".qwen").join("projects"));
            }
        }
        "openclaw" => {
            if let Some(v) = non_empty_env("OPENCLAW_STATE_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("agents"));
            } else {
                for dir in [".openclaw", ".clawdbot", ".moltbot", ".moldbot"] {
                    push_unique_path(&mut out, &mut seen, h.join(dir).join("agents"));
                }
            }
        }
        "hermes" => {
            if let Some(v) = non_empty_env("HERMES_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".hermes"));
            }
        }
        "cline" => {
            if let Some(v) = non_empty_env("CLINE_SESSION_DATA_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else if let Some(v) = non_empty_env("CLINE_DATA_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("sessions"));
            } else if let Some(v) = non_empty_env("CLINE_DIR") {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    PathBuf::from(v).join("data").join("sessions"),
                );
            } else {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join(".cline").join("data").join("sessions"),
                );
            }
            for p in vscode_global_storage_task_roots(
                goos,
                h,
                app_data.as_deref(),
                "saoudrizwan.claude-dev",
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "roo" => {
            for p in vscode_global_storage_task_roots(
                goos,
                h,
                app_data.as_deref(),
                "rooveterinaryinc.roo-cline",
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "kilo" => {
            if let Some(xdg) = xdg_data.as_deref() {
                push_unique_path(&mut out, &mut seen, PathBuf::from(xdg).join("kilo"));
            }
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".local").join("share").join("kilo"),
            );
            if goos.eq_ignore_ascii_case("windows") {
                if let Some(ad) = app_data.as_deref() {
                    push_unique_path(&mut out, &mut seen, PathBuf::from(ad).join("kilo"));
                }
            }
            for p in vscode_global_storage_task_roots(
                goos,
                h,
                app_data.as_deref(),
                "kilocode.kilo-code",
            ) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "amp" => {
            if let Some(v) = non_empty_env("AMP_DATA_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("threads"));
            }
            if let Some(xdg) = xdg_data.as_deref() {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    PathBuf::from(xdg).join("amp").join("threads"),
                );
            }
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".local").join("share").join("amp").join("threads"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".config")
                    .join("tokscale")
                    .join("amp-cache")
                    .join("threads"),
            );
        }
        "droid" => {
            if let Some(v) = non_empty_env("DROID_SESSIONS_DIR") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".factory").join("sessions"));
            }
        }
        "goose" => {
            if let Some(v) = non_empty_env("GOOSE_PATH_ROOT") {
                let p = PathBuf::from(&v);
                if p.is_absolute() {
                    push_unique_path(&mut out, &mut seen, p);
                    return out;
                }
            }
            if goos.eq_ignore_ascii_case("windows") {
                if let Some(ad) = app_data.as_deref() {
                    push_unique_path(
                        &mut out,
                        &mut seen,
                        PathBuf::from(ad).join("Block").join("goose"),
                    );
                }
            } else if goos.eq_ignore_ascii_case("darwin") {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join("Library").join("Application Support").join("goose"),
                );
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join("Library")
                        .join("Application Support")
                        .join("Block")
                        .join("goose"),
                );
            }
            if let Some(xdg) = xdg_data.as_deref() {
                push_unique_path(&mut out, &mut seen, PathBuf::from(xdg).join("goose"));
            }
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".local").join("share").join("goose"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".local").join("share").join("Block").join("goose"),
            );
        }
        "zed" => {
            if goos.eq_ignore_ascii_case("darwin") {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join("Library")
                        .join("Application Support")
                        .join("Zed")
                        .join("threads"),
                );
            } else if goos.eq_ignore_ascii_case("windows") {
                if let Some(lad) = local_app_data.as_deref() {
                    push_unique_path(
                        &mut out,
                        &mut seen,
                        PathBuf::from(lad).join("Zed").join("threads"),
                    );
                } else {
                    push_unique_path(
                        &mut out,
                        &mut seen,
                        h.join("AppData")
                            .join("Local")
                            .join("Zed")
                            .join("threads"),
                    );
                }
            } else {
                if let Some(xdg) = xdg_data.as_deref() {
                    push_unique_path(
                        &mut out,
                        &mut seen,
                        PathBuf::from(xdg).join("zed").join("threads"),
                    );
                }
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join(".local").join("share").join("zed").join("threads"),
                );
            }
        }
        "kiro" => {
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".kiro").join("sessions").join("cli"),
            );
            if goos.eq_ignore_ascii_case("darwin") {
                push_unique_path(
                    &mut out,
                    &mut seen,
                    h.join("Library")
                        .join("Application Support")
                        .join("kiro-cli"),
                );
            }
            if let Some(xdg) = xdg_data.as_deref() {
                push_unique_path(&mut out, &mut seen, PathBuf::from(xdg).join("kiro-cli"));
            }
            push_unique_path(
                &mut out,
                &mut seen,
                h.join(".local").join("share").join("kiro-cli"),
            );
        }
        "grok" => {
            if let Some(v) = non_empty_env("TOKENTRACKER_GROK_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else if let Some(v) = non_empty_env("GROK_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".grok"));
            }
        }
        "zcode" => push_unique_path(&mut out, &mut seen, h.join(".zcode")),
        "codebuddy" => {
            push_unique_path(&mut out, &mut seen, h.join(".codebuddy").join("projects"));
        }
        "workbuddy" => {
            push_unique_path(&mut out, &mut seen, h.join(".workbuddy").join("projects"));
            if let Some(v) = non_empty_env("WORKBUDDY_AI_HOME") {
                push_unique_path(&mut out, &mut seen, PathBuf::from(v).join("projects"));
            } else {
                push_unique_path(&mut out, &mut seen, h.join(".workbuddy-ai").join("projects"));
            }
        }
        _ => {}
    }

    out
}

/// 按标准 Linux 布局生成指定家目录（如 WSL 用户家目录）下对应代理的默认根目录。
pub fn linux_default_usage_roots_for_home(home: &Path, agent: &str) -> Vec<PathBuf> {
    if home.as_os_str().is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut seen = HashSet::with_capacity(6);
    match agent.trim().to_ascii_lowercase().as_str() {
        "claude" => {
            push_unique_path(&mut out, &mut seen, home.join(".claude").join("projects"));
            for p in orca_claude_project_roots("linux", Some(home), None, None, None, &out) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "codex" => {
            push_unique_path(&mut out, &mut seen, home.join(".codex").join("sessions"));
            for p in orca_codex_session_roots("linux", Some(home), None, None, None, &out) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "pi" => push_unique_path(
            &mut out,
            &mut seen,
            home.join(".pi").join("agent").join("sessions"),
        ),
        "omp" => push_unique_path(
            &mut out,
            &mut seen,
            home.join(".omp").join("agent").join("sessions"),
        ),
        "omo" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".omo").join("agent").join("sessions"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".senpi").join("agent").join("sessions"),
            );
        }
        "opencode" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".local").join("share").join("opencode"),
            );
            for p in orca_opencode_data_roots("linux", Some(home), None, None, None, &out) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "gemini" => push_unique_path(&mut out, &mut seen, home.join(".gemini").join("tmp")),
        "dsh" => push_unique_path(&mut out, &mut seen, home.join(".dsh").join("sessions")),
        "antigravity" => {
            for p in default_antigravity_roots("linux", Some(home), None, None, None, None) {
                push_unique_path(&mut out, &mut seen, p);
            }
        }
        "copilot" => push_unique_path(&mut out, &mut seen, home.join(".copilot")),
        "kimi" => {
            push_unique_path(&mut out, &mut seen, home.join(".kimi").join("sessions"));
            push_unique_path(&mut out, &mut seen, home.join(".kimi-code").join("sessions"));
        }
        "qwen" => push_unique_path(&mut out, &mut seen, home.join(".qwen").join("projects")),
        "openclaw" => {
            for dir in [".openclaw", ".clawdbot", ".moltbot", ".moldbot"] {
                push_unique_path(&mut out, &mut seen, home.join(dir).join("agents"));
            }
        }
        "hermes" => push_unique_path(&mut out, &mut seen, home.join(".hermes")),
        "cline" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".cline").join("data").join("sessions"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".vscode-server")
                    .join("data")
                    .join("User")
                    .join("globalStorage")
                    .join("saoudrizwan.claude-dev")
                    .join("tasks"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".config")
                    .join("Code")
                    .join("User")
                    .join("globalStorage")
                    .join("saoudrizwan.claude-dev")
                    .join("tasks"),
            );
        }
        "roo" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".vscode-server")
                    .join("data")
                    .join("User")
                    .join("globalStorage")
                    .join("rooveterinaryinc.roo-cline")
                    .join("tasks"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".config")
                    .join("Code")
                    .join("User")
                    .join("globalStorage")
                    .join("rooveterinaryinc.roo-cline")
                    .join("tasks"),
            );
        }
        "kilo" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".local").join("share").join("kilo"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".vscode-server")
                    .join("data")
                    .join("User")
                    .join("globalStorage")
                    .join("kilocode.kilo-code")
                    .join("tasks"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".config")
                    .join("Code")
                    .join("User")
                    .join("globalStorage")
                    .join("kilocode.kilo-code")
                    .join("tasks"),
            );
        }
        "amp" => push_unique_path(
            &mut out,
            &mut seen,
            home.join(".local").join("share").join("amp").join("threads"),
        ),
        "droid" => push_unique_path(&mut out, &mut seen, home.join(".factory").join("sessions")),
        "goose" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".local").join("share").join("goose"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".local")
                    .join("share")
                    .join("Block")
                    .join("goose"),
            );
        }
        "zed" => push_unique_path(
            &mut out,
            &mut seen,
            home.join(".local").join("share").join("zed").join("threads"),
        ),
        "kiro" => {
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".kiro").join("sessions").join("cli"),
            );
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".local").join("share").join("kiro-cli"),
            );
        }
        "grok" => push_unique_path(&mut out, &mut seen, home.join(".grok")),
        "zcode" => push_unique_path(&mut out, &mut seen, home.join(".zcode")),
        "codebuddy" => push_unique_path(&mut out, &mut seen, home.join(".codebuddy").join("projects")),
        "workbuddy" => {
            push_unique_path(&mut out, &mut seen, home.join(".workbuddy").join("projects"));
            push_unique_path(
                &mut out,
                &mut seen,
                home.join(".workbuddy-ai").join("projects"),
            );
        }
        _ => {}
    }
    out
}

fn detect_hostname() -> String {
    if let Ok(raw) = fs::read_to_string("/etc/hostname") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return trimmed.to_owned();
        }
    }
    for key in ["HOSTNAME", "COMPUTERNAME"] {
        if let Some(val) = non_empty_env(key) {
            return val;
        }
    }
    String::from("unknown-host")
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{MonitorConfig, WSL_MODE_WSL_ONLY};

    #[test]
    fn load_config_strips_bom_and_preserves_explicit_zero_poll_and_decoupled_status(
    ) -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let cfg_path = dir.path().join("monitor.json");
        let mut raw = vec![0xEF, 0xBB, 0xBF];
        raw.extend_from_slice(
            br#"{
                "server_url": "https://status.example.com",
                "key": "secret-key",
                "command_poll_sec": 0,
                "usage_disabled_agents": ["claude"],
                "quota_interval_sec": 30
            }"#,
        );
        fs::write(&cfg_path, raw)?;

        let mut cfg = MonitorConfig::load(&cfg_path)?;
        assert_eq!(cfg.effective_command_poll_sec(), 0);
        assert!(cfg.usage_agent_disabled("claude"));
        // 状态监控配置与 usage_disabled_agents 严格解耦。
        assert!(!cfg.status_agent_disabled("claude"));
        assert_eq!(cfg.effective_quota_interval_sec(), 900);

        cfg.apply_usage_update(None, None, None, None, None, Some("wsl-only"), None, false);
        assert_eq!(cfg.effective_wsl_mode(), WSL_MODE_WSL_ONLY);
        cfg.persist_mutable_fields()?;

        let reloaded = MonitorConfig::load(&cfg_path)?;
        assert_eq!(reloaded.effective_wsl_mode(), WSL_MODE_WSL_ONLY);
        Ok(())
    }

    #[test]
    fn mcp_gateway_defaults_to_enabled_but_honors_explicit_disable() {
        let cfg = MonitorConfig::default();
        assert!(cfg.mcp_enabled());

        let disabled = MonitorConfig {
            mcp_enabled: Some(false),
            ..MonitorConfig::default()
        };
        assert!(!disabled.mcp_enabled());
    }

    #[test]
    fn skills_sync_defaults_to_enabled_but_honors_explicit_disable() {
        let cfg = MonitorConfig::default();
        assert!(cfg.skills_enabled());

        let disabled = MonitorConfig {
            skills_enabled: Some(false),
            ..MonitorConfig::default()
        };
        assert!(!disabled.skills_enabled());
    }

    #[test]
    fn usage_collection_defaults_on_but_honors_explicit_disable() {
        let cfg = MonitorConfig::default();
        assert!(cfg.usage_scan_enabled());

        let disabled = MonitorConfig {
            usage_enabled: Some(false),
            ..MonitorConfig::default()
        };
        assert!(!disabled.usage_scan_enabled());
    }
}
