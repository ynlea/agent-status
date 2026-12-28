use std::fs;
use std::path::{Path, PathBuf};

use core_types::mcp::McpClientFormat;

use crate::tokens::resolve_preset_client_id;
use crate::McpGatewayError;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BaseKind {
    Home,
    AppData,
}

/// 8 种客户端 MCP 配置写入方言。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientDialect {
    TypeHttpUrl,
    BareUrl,
    ServerUrl,
    HttpUrl,
    OpenCodeRemote,
    KimiHttp,
    CodexToml,
    DshCordisYaml,
}

#[derive(Debug, Clone)]
pub struct ClientSpec {
    pub id: &'static str,
    pub display_name: &'static str,
    pub format: McpClientFormat,
    pub supported: bool,
    pub base: BaseKind,
    pub rel_path: &'static [&'static str],
    pub container_path: &'static [&'static str],
    pub dialect: ClientDialect,
    pub install_check: &'static [&'static str],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClientTarget {
    pub label: String,
    pub path: PathBuf,
    pub format: McpClientFormat,
}

/// 可注入的客户端目录环境，便于单元测试在临时目录内完整覆盖全部 17 个客户端。
#[derive(Debug, Clone)]
pub struct ClientEnv {
    pub home_dir: PathBuf,
    pub app_data_dir: PathBuf,
    pub is_windows: bool,
    pub dsh_home: Option<PathBuf>,
}

impl ClientEnv {
    pub fn detect() -> Self {
        let home_dir = std::env::var_os("HOME")
            .or_else(|| std::env::var_os("USERPROFILE"))
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));
        let app_data_dir = if cfg!(windows) {
            std::env::var_os("APPDATA")
                .map(PathBuf::from)
                .unwrap_or_else(|| home_dir.join("AppData").join("Roaming"))
        } else if cfg!(target_os = "macos") {
            home_dir.join("Library").join("Application Support")
        } else {
            std::env::var_os("XDG_CONFIG_HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|| home_dir.join(".config"))
        };
        let dsh_home = std::env::var_os("DSH_HOME")
            .map(|v| v.to_string_lossy().trim().to_owned())
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        Self {
            home_dir,
            app_data_dir,
            is_windows: cfg!(windows),
            dsh_home,
        }
    }

    pub fn for_test_root(root: &Path) -> Self {
        Self {
            home_dir: root.join("home"),
            app_data_dir: root.join("appdata"),
            is_windows: false,
            dsh_home: None,
        }
    }

    pub fn base_dir(&self, kind: BaseKind) -> &Path {
        match kind {
            BaseKind::Home => &self.home_dir,
            BaseKind::AppData => &self.app_data_dir,
        }
    }
}

/// 全部 17 个支持一键写入配置的预设客户端。
pub const SUPPORTED_CLIENT_SPECS: &[ClientSpec] = &[
    ClientSpec {
        id: "claude-code",
        display_name: "Claude Code",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".claude.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &[".claude"],
    },
    ClientSpec {
        id: "codex",
        display_name: "Codex",
        format: McpClientFormat::Toml,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".codex", "config.toml"],
        container_path: &["mcp_servers"],
        dialect: ClientDialect::CodexToml,
        install_check: &[".codex"],
    },
    ClientSpec {
        id: "cursor",
        display_name: "Cursor",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".cursor", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::BareUrl,
        install_check: &[".cursor"],
    },
    ClientSpec {
        id: "antigravity",
        display_name: "Antigravity",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".gemini", "config", "mcp_config.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::ServerUrl,
        install_check: &[".gemini", "config"],
    },
    ClientSpec {
        id: "windsurf",
        display_name: "Windsurf",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".codeium", "windsurf", "mcp_config.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::ServerUrl,
        install_check: &[".codeium", "windsurf"],
    },
    ClientSpec {
        id: "vscode",
        display_name: "VS Code",
        format: McpClientFormat::Jsonc,
        supported: true,
        base: BaseKind::AppData,
        rel_path: &["Code", "User", "mcp.json"],
        container_path: &["servers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &["Code"],
    },
    ClientSpec {
        id: "opencode",
        display_name: "OpenCode",
        format: McpClientFormat::Jsonc,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".config", "opencode", "opencode.json"],
        container_path: &["mcp"],
        dialect: ClientDialect::OpenCodeRemote,
        install_check: &[".config", "opencode"],
    },
    ClientSpec {
        id: "gemini-cli",
        display_name: "Gemini CLI",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".gemini", "settings.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::HttpUrl,
        install_check: &[".gemini"],
    },
    ClientSpec {
        id: "kimi",
        display_name: "Kimi",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".kimi-code", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::KimiHttp,
        install_check: &[".kimi-code"],
    },
    ClientSpec {
        id: "kiro-cli",
        display_name: "Kiro CLI",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".kiro", "settings", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &[".kiro"],
    },
    ClientSpec {
        id: "pi",
        display_name: "pi",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".pi", "agent", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::BareUrl,
        install_check: &[".pi"],
    },
    ClientSpec {
        id: "trae",
        display_name: "Trae",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::AppData,
        rel_path: &["Trae", "User", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::BareUrl,
        install_check: &["Trae"],
    },
    ClientSpec {
        id: "qoder",
        display_name: "Qoder",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".qoder", "settings.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &[".qoder"],
    },
    ClientSpec {
        id: "zcode",
        display_name: "ZCode",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".zcode", "cli", "config.json"],
        container_path: &["mcp", "servers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &[".zcode"],
    },
    ClientSpec {
        id: "codebuddy",
        display_name: "CodeBuddy",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".codebuddy", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &[".codebuddy"],
    },
    ClientSpec {
        id: "workbuddy",
        display_name: "WorkBuddy",
        format: McpClientFormat::Json,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".workbuddy", "mcp.json"],
        container_path: &["mcpServers"],
        dialect: ClientDialect::TypeHttpUrl,
        install_check: &[".workbuddy"],
    },
    ClientSpec {
        id: "dsh",
        display_name: "DSH",
        format: McpClientFormat::Yaml,
        supported: true,
        base: BaseKind::Home,
        rel_path: &[".dsh", "profiles", "desktop", "cordis.patch.yml"],
        container_path: &[],
        dialect: ClientDialect::DshCordisYaml,
        install_check: &[".dsh"],
    },
];

/// 2 个仅参与可见性与令牌归一化的客户端预设。
pub const VISIBILITY_ONLY_CLIENT_SPECS: &[ClientSpec] = &[
    ClientSpec {
        id: "cline",
        display_name: "Cline",
        format: McpClientFormat::Json,
        supported: false,
        base: BaseKind::Home,
        rel_path: &[],
        container_path: &[],
        dialect: ClientDialect::BareUrl,
        install_check: &[],
    },
    ClientSpec {
        id: "zed",
        display_name: "Zed",
        format: McpClientFormat::Json,
        supported: false,
        base: BaseKind::Home,
        rel_path: &[],
        container_path: &[],
        dialect: ClientDialect::BareUrl,
        install_check: &[],
    },
];

pub fn lookup_preset(raw: &str) -> Option<&'static ClientSpec> {
    let id = resolve_preset_client_id(raw)?;
    SUPPORTED_CLIENT_SPECS
        .iter()
        .chain(VISIBILITY_ONLY_CLIENT_SPECS.iter())
        .find(|s| s.id == id)
}

pub fn join_rel(base: &Path, segments: &[&str]) -> PathBuf {
    let mut out = base.to_path_buf();
    for seg in segments {
        out.push(seg);
    }
    out
}

pub fn normalize_slash_path(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/")
}

pub fn normalize_compare_path(raw: &str, is_windows: bool) -> String {
    let mut s = raw.trim().replace('\\', "/");
    while s.contains("//") && !s.starts_with("//") {
        s = s.replace("//", "/");
    }
    if s.len() > 1 {
        let trimmed = s.trim_end_matches('/');
        if !trimmed.is_empty() {
            s = trimmed.to_owned();
        }
    }
    if is_windows {
        s = s.to_ascii_lowercase();
    }
    s
}

pub fn has_parent_traversal(raw: &str) -> bool {
    raw.replace('\\', "/")
        .split('/')
        .any(|seg| seg == "..")
}

pub fn candidate_targets(
    client_id: &str,
    env: &ClientEnv,
) -> Result<Vec<ClientTarget>, McpGatewayError> {
    let Some(spec) = lookup_preset(client_id) else {
        return Err(McpGatewayError::ClientConfig(format!(
            "unknown client preset: {client_id:?}"
        )));
    };
    if !spec.supported {
        return Ok(Vec::new());
    }
    if spec.id == "dsh" {
        let dsh_home = resolve_dsh_home(env);
        let profiles_dir = dsh_home.join("profiles");
        let mut profiles: Vec<(u8, String, PathBuf)> = Vec::new();
        if let Ok(entries) = fs::read_dir(&profiles_dir) {
            for ent in entries.flatten() {
                let p = ent.path();
                if !p.is_dir() {
                    continue;
                }
                let name = ent.file_name().to_string_lossy().to_string();
                let priority = match name.as_str() {
                    "desktop" => 0,
                    "web" => 1,
                    _ => 2,
                };
                profiles.push((priority, name, p.join("cordis.patch.yml")));
            }
        }
        profiles.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
        if profiles.is_empty() {
            return Ok(vec![ClientTarget {
                label: String::from("DSH (desktop)"),
                path: join_rel(&dsh_home, &["profiles", "desktop", "cordis.patch.yml"]),
                format: McpClientFormat::Yaml,
            }]);
        }
        return Ok(profiles
            .into_iter()
            .map(|(_, name, path)| ClientTarget {
                label: format!("DSH ({name})"),
                path,
                format: McpClientFormat::Yaml,
            })
            .collect());
    }
    let base = env.base_dir(spec.base);
    let primary = join_rel(base, spec.rel_path);
    let mut targets = vec![ClientTarget {
        label: format!("{} (User)", spec.display_name),
        path: primary,
        format: spec.format,
    }];

    match spec.id {
        "trae" => {
            let cn_dir = base.join("Trae CN");
            let cn_path = join_rel(&cn_dir, &["User", "mcp.json"]);
            if env.is_windows || cn_path.is_file() || cn_dir.is_dir() {
                targets.push(ClientTarget {
                    label: String::from("Trae CN (User)"),
                    path: cn_path,
                    format: McpClientFormat::Json,
                });
            }
        }
        "opencode" => {
            let jsonc_path = join_rel(&env.home_dir, &[".config", "opencode", "opencode.jsonc"]);
            if jsonc_path.is_file() {
                targets.push(ClientTarget {
                    label: String::from("OpenCode (JSONC)"),
                    path: jsonc_path,
                    format: McpClientFormat::Jsonc,
                });
            }
        }
        "antigravity" => {
            let legacy_agy = join_rel(&env.home_dir, &[".gemini", "antigravity", "mcp_config.json"]);
            if legacy_agy.is_file() || legacy_agy.parent().is_some_and(Path::is_dir) {
                targets.push(ClientTarget {
                    label: String::from("Antigravity (Legacy)"),
                    path: legacy_agy,
                    format: McpClientFormat::Json,
                });
            }
            let orca_dir = join_rel(&env.home_dir, &[".orca", "agy-sessions"]);
            if let Ok(entries) = fs::read_dir(&orca_dir) {
                let mut slots: Vec<PathBuf> = entries
                    .flatten()
                    .map(|e| e.path().join("mcp_config.json"))
                    .filter(|p| p.parent().is_some_and(Path::is_dir))
                    .collect();
                slots.sort();
                for slot_path in slots {
                    targets.push(ClientTarget {
                        label: String::from("Antigravity (Orca Slot)"),
                        path: slot_path,
                        format: McpClientFormat::Json,
                    });
                }
            }
        }
        "codex" => {
            for rel in [[".orca", "codex-sessions"], [".orca", "codex"]] {
                let orca_dir = join_rel(&env.home_dir, &rel);
                if let Ok(entries) = fs::read_dir(&orca_dir) {
                    let mut slots: Vec<PathBuf> = entries
                        .flatten()
                        .map(|e| e.path().join("config.toml"))
                        .filter(|p| p.is_file())
                        .collect();
                    slots.sort();
                    for slot_path in slots {
                        targets.push(ClientTarget {
                            label: String::from("Codex (Orca Slot)"),
                            path: slot_path,
                            format: McpClientFormat::Toml,
                        });
                    }
                }
            }
        }
        "kimi" => {
            let alt = join_rel(&env.home_dir, &[".kimi", "mcp.json"]);
            if alt.is_file() {
                targets.push(ClientTarget {
                    label: String::from("Kimi (.kimi)"),
                    path: alt,
                    format: McpClientFormat::Json,
                });
            }
        }
        _ => {}
    }

    Ok(targets)
}

/// 严格按候选路径白名单校验并解析目标配置文件路径，拒绝路径穿越与白名单外任意写盘。
pub fn resolve_whitelisted_path(
    client_id: &str,
    requested_path: Option<&str>,
    env: &ClientEnv,
) -> Result<(&'static ClientSpec, PathBuf), McpGatewayError> {
    let Some(spec) = lookup_preset(client_id) else {
        return Err(McpGatewayError::ClientConfig(format!(
            "unknown client preset: {client_id:?}"
        )));
    };
    if !spec.supported {
        return Err(McpGatewayError::ClientConfig(format!(
            "client {:?} does not support automatic config setup",
            spec.id
        )));
    }
    let targets = candidate_targets(spec.id, env)?;
    let Some(first) = targets.first() else {
        return Err(McpGatewayError::ClientConfig(format!(
            "no candidate config paths resolved for client {:?}",
            spec.id
        )));
    };

    let req = requested_path.map(str::trim).unwrap_or("");
    if req.is_empty() {
        for t in &targets {
            if t.path.is_file() {
                return Ok((spec, t.path.clone()));
            }
        }
        return Ok((spec, first.path.clone()));
    }

    if has_parent_traversal(req) {
        return Err(McpGatewayError::ClientConfig(format!(
            "invalid target_path {req:?}: path traversal not allowed"
        )));
    }
    let norm_req = normalize_compare_path(req, env.is_windows);
    for t in &targets {
        if normalize_compare_path(&normalize_slash_path(&t.path), env.is_windows) == norm_req {
            return Ok((spec, t.path.clone()));
        }
    }

    Err(McpGatewayError::ClientConfig(format!(
        "target_path {req:?} is not in allowlist for client {:?}",
        spec.id
    )))
}

pub fn is_client_installed(spec: &ClientSpec, env: &ClientEnv, targets: &[ClientTarget]) -> bool {
    if targets.iter().any(|t| t.path.is_file()) {
        return true;
    }
    let base = env.base_dir(spec.base);
    if !spec.install_check.is_empty() && join_rel(base, spec.install_check).is_dir() {
        return true;
    }
    if spec.id == "dsh" && resolve_dsh_home(env).is_dir() {
        return true;
    }
    if spec.id == "trae" && base.join("Trae CN").is_dir() {
        return true;
    }
    false
}

/// 解析 DeepSeek Harness 数据根目录（优先 `DSH_HOME`，否则回退 `~/.dsh`）。
pub fn resolve_dsh_home(env: &ClientEnv) -> PathBuf {
    if let Some(ref dh) = env.dsh_home {
        if !dh.as_os_str().is_empty() {
            return dh.clone();
        }
    }
    env.home_dir.join(".dsh")
}
