//! 30 个内置编码代理的技能路径预设、别名映射、自定义客户端校验与跨平台分发降级链。

use std::sync::OnceLock;

use core_types::skill::{SkillClientEnv, SkillCustomClientConfig, SkillDeployMode};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use serde::{Deserialize, Serialize};

use crate::clients::env::{
    canonical_dir_key, dir_exists, effective_xdg_config_home, expand_user_path,
    is_absolute_cross_platform_path, is_cross_boundary_wsl_path, join_os_path,
    normalize_compare_path, normalize_slash_path, os_path_base, parse_wsl_home_path, SkillEnv,
};
use crate::clients::path_safety::validate_project_binding_root;
use crate::hash::has_windows_drive_prefix;
use crate::SkillError;

pub const UNIVERSAL_PROJECT_REL_PATH: &str = ".agents/skills";
pub const DEFAULT_MAX_RECURSIVE_DEPTH: usize = 4;

/// 技能目录作用域。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TargetScope {
    #[default]
    Global,
    Project,
}

/// 19 个核心 MCP 客户端对齐的规范代理 ID。
pub const CORE_MCP_PRESET_IDS: &[&str] = &[
    "claude-code",
    "codex",
    "cursor",
    "antigravity",
    "windsurf",
    "vscode",
    "opencode",
    "gemini-cli",
    "kimi",
    "kiro-cli",
    "pi",
    "trae",
    "qoder",
    "zcode",
    "codebuddy",
    "workbuddy",
    "dsh",
    "cline",
    "zed",
];

/// 11 个扩展受监测编码代理的规范 ID。
pub const ADDITIONAL_MONITORED_PRESET_IDS: &[&str] = &[
    "copilot", "omp", "qwen", "openclaw", "hermes", "roo", "kilo", "amp", "droid", "goose", "grok",
];

/// 已注册的逻辑项目根目录绑定。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectBinding {
    pub project_id: String,
    #[serde(default)]
    pub name: String,
    pub root_path: String,
    /// 仅用户显式开启后允许向项目目录写入受管技能；默认只读发现。
    #[serde(default)]
    pub write_enabled: bool,
}

/// 单个编码代理的技能路径规则与分发策略元数据。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkillClientSpec {
    pub id: String,
    pub display_name: String,
    pub core_mcp_preset: bool,
    #[serde(default)]
    pub custom: bool,
    #[serde(default)]
    pub env_vars: Vec<String>,
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default)]
    pub project_rel_paths: Vec<String>,
    pub reads_universal_global: bool,
    pub reads_universal_project: bool,
    #[serde(default)]
    pub uses_universal_as_primary: bool,
    pub max_scan_depth: usize,
    pub default_deploy_mode: SkillDeployMode,
    #[serde(default)]
    pub project_deploy_mode: Option<SkillDeployMode>,
    #[serde(default)]
    pub mutates_skill_files: bool,
    #[serde(default)]
    pub reserved_names: Vec<String>,
    #[serde(default)]
    pub reload_hint: String,
    #[serde(default)]
    pub notes: String,
    /// 仅自定义代理使用：保存原始 `global_path` 模板以便按目标环境展开。
    #[serde(skip)]
    pub(crate) custom_global_path: Option<String>,
}

/// 某个编码代理在具体环境下的物理技能根目录。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkillTargetRoot {
    pub client_id: String,
    pub display_name: String,
    pub label: String,
    pub path: String,
    pub canonical_path: String,
    pub scope: TargetScope,
    pub origin: SkillClientEnv,
    pub primary: bool,
    pub universal: bool,
    pub cross_boundary: bool,
    pub effective_mode: SkillDeployMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl_distro: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl_user: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_root: Option<String>,
    pub exists: bool,
    pub installed: bool,
    pub max_scan_depth: usize,
    #[serde(default)]
    pub shared_with_clients: Vec<String>,
}

struct ResolvedGlobalCandidate {
    label: String,
    path: String,
    primary: bool,
    universal: bool,
    check_dirs: Vec<String>,
    force_origin: Option<SkillClientEnv>,
}

struct PresetRegistry {
    ordered: Vec<SkillClientSpec>,
    by_id: HashMap<String, usize>,
    alias_to_id: HashMap<String, String>,
}

static REGISTRY: OnceLock<PresetRegistry> = OnceLock::new();

fn registry() -> &'static PresetRegistry {
    REGISTRY.get_or_init(|| {
        let ordered = build_builtin_specs();
        let mut by_id = HashMap::with_capacity(ordered.len());
        let mut alias_to_id = HashMap::with_capacity(ordered.len() * 6);
        for (idx, spec) in ordered.iter().enumerate() {
            by_id.insert(spec.id.clone(), idx);
            alias_to_id.insert(spec.id.to_ascii_lowercase(), spec.id.clone());
            alias_to_id.insert(collapse_client_alias_key(&spec.id), spec.id.clone());
            for alias in &spec.aliases {
                let low = alias.trim().to_ascii_lowercase();
                if !low.is_empty() {
                    alias_to_id.insert(low, spec.id.clone());
                }
                let collapsed = collapse_client_alias_key(alias);
                if !collapsed.is_empty() {
                    alias_to_id.insert(collapsed, spec.id.clone());
                }
            }
        }
        PresetRegistry {
            ordered,
            by_id,
            alias_to_id,
        }
    })
}

fn vec_str(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| (*s).to_owned()).collect()
}

fn build_builtin_specs() -> Vec<SkillClientSpec> {
    vec![
        // === 19 个核心 MCP 客户端预设 ===
        SkillClientSpec {
            id: "claude-code".to_owned(),
            display_name: "Claude Code".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["CLAUDE_CONFIG_DIR"]),
            aliases: vec_str(&["claude-code", "claude code", "claude", "cc"]),
            project_rel_paths: vec_str(&[".claude/skills"]),
            reads_universal_global: false,
            reads_universal_project: false,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: vec_str(&["synced", ".trash", ".staging"]),
            reload_hint: "实时监听生效，或执行 /reload-skills 重载".to_owned(),
            notes: "CLAUDE_CONFIG_DIR 会完整替换 ~/.claude；禁止软链整个 skills 父目录，禁用技能名 synced".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "codex".to_owned(),
            display_name: "Codex".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["CODEX_HOME"]),
            aliases: vec_str(&["codex", "codex-mcp-client", "openai-codex", "openai codex"]),
            project_rel_paths: vec_str(&[".codex/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "真实目录实时监听；软链更新后需重启 Codex 生效".to_owned(),
            notes: "CODEX_HOME 仅切换 $CODEX_HOME/skills，不影响共享通用目录 ~/.agents/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "cursor".to_owned(),
            display_name: "Cursor".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["cursor", "cursor-agent", "cursor-local", "cursor-cli", "cursor cli", "cursor-vscode"]),
            project_rel_paths: vec_str(&[".cursor/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: DEFAULT_MAX_RECURSIVE_DEPTH,
            // 全局家目录软链在 Cursor 重启后已知失效，全局作用域强制默认受管副本。
            default_deploy_mode: SkillDeployMode::Copy,
            project_deploy_mode: Some(SkillDeployMode::Auto),
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "通常需重启 Cursor 或重载窗口生效".to_owned(),
            notes: "支持子目录分类递归扫描；家目录软链重启后易失效，全局作用域默认强制使用受管副本".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "antigravity".to_owned(),
            display_name: "Antigravity".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["antigravity", "antigravity-app", "antigravity-agent", "antigravity-cli", "agy"]),
            project_rel_paths: vec_str(&[UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: false,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            // 路径围栏 + Windows NTFS 联接跳过缺陷，强制默认受管副本。
            default_deploy_mode: SkillDeployMode::Copy,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "App/IDE 每轮对话重读；CLI 需执行 /skills reload".to_owned(),
            notes: "全局技能目录为 ~/.gemini/config/skills（CLI 另含 ~/.gemini/antigravity-cli/skills）；严格单层扫描，强制受管副本".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "windsurf".to_owned(),
            display_name: "Windsurf".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["windsurf", "windsurf-ide", "codeium-windsurf"]),
            project_rel_paths: vec_str(&[".windsurf/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "外部写入后建议重启 Windsurf；手动调用为 @skill-name".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "vscode".to_owned(),
            display_name: "VS Code".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["COPILOT_HOME"]),
            aliases: vec_str(&["vscode", "vs-code", "vs code", "visual-studio-code", "visual studio code"]),
            project_rel_paths: vec_str(&[".github/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "执行 /skills reload 或开启新会话生效".to_owned(),
            notes: "VS Code 与 GitHub Copilot 共享 ~/.copilot/skills（项目级 .github/skills）".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "opencode".to_owned(),
            display_name: "OpenCode".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["OPENCODE_CONFIG_DIR"]),
            aliases: vec_str(&["opencode", "open-code", "open code"]),
            project_rel_paths: vec_str(&[".opencode/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            // OpenCode 目录遍历器跳过软链，强制默认受管副本。
            default_deploy_mode: SkillDeployMode::Copy,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "文件监听自动重载".to_owned(),
            notes: "Windows 仍使用 %USERPROFILE%\\.config\\opencode\\skills；因软链遍历限制默认使用受管副本".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "gemini-cli".to_owned(),
            display_name: "Gemini CLI".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["GEMINI_CLI_HOME"]),
            aliases: vec_str(&["gemini-cli", "gemini cli", "gemini"]),
            project_rel_paths: vec_str(&[".gemini/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "执行 /skills reload 重载".to_owned(),
            notes: "GEMINI_CLI_HOME 会同时平移基准目录下的 .gemini/skills 与 .agents/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "kimi".to_owned(),
            display_name: "Kimi".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["kimi", "kimi-code", "kimi code", "kimi-cli", "kimi cli"]),
            project_rel_paths: vec_str(&[".kimi/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话生效".to_owned(),
            notes: "同时兼容 ~/.config/agents/skills 与 ~/.agents/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "kiro-cli".to_owned(),
            display_name: "Kiro CLI".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["kiro-cli", "kiro cli", "kiro", "kiro-ide", "kiro ide"]),
            project_rel_paths: vec_str(&[".kiro/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "启动时加载；自定义代理需显式在 resources 中声明".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "pi".to_owned(),
            display_name: "pi".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["PI_CODING_AGENT_DIR"]),
            aliases: vec_str(&["pi", "pi-mcp-adapter", "pi-desktop"]),
            project_rel_paths: vec_str(&[".pi/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "执行 /reload 实时重载".to_owned(),
            notes: "支持 PI_CODING_AGENT_DIR 覆写默认 ~/.pi/agent 根目录".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "trae".to_owned(),
            display_name: "Trae".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["trae", "trae-ide", "trae ide", "trae-cn", "trae cn"]),
            project_rel_paths: vec_str(&[".trae/skills"]),
            reads_universal_global: false,
            reads_universal_project: false,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "重启 Trae 或在设置中刷新技能列表".to_owned(),
            notes: "技能全局目录固定位于 ~/.trae/skills 与 ~/.trae-cn/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "qoder".to_owned(),
            display_name: "Qoder".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["qoder", "qoder-cli", "qoder cli", "qodercli", "qoder-cn", "qoder cn"]),
            project_rel_paths: vec_str(&[".qoder/skills"]),
            reads_universal_global: false,
            reads_universal_project: false,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "需重启 Qoder IDE 生效".to_owned(),
            notes: "同时覆盖 ~/.qoder/skills 与中国版 ~/.qoder-cn/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "zcode".to_owned(),
            display_name: "ZCode".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["zcode", "z-code", "z code"]),
            project_rel_paths: vec_str(&[".zcode/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: false,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "点击刷新生效；手动调用为 $skill-name".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "codebuddy".to_owned(),
            display_name: "CodeBuddy".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["codebuddy", "code-buddy", "code buddy", "codebuddy-ai", "codebuddy-cli", "codebuddy cli"]),
            project_rel_paths: vec_str(&[".codebuddy/skills"]),
            reads_universal_global: false,
            reads_universal_project: false,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "执行 /skills 或开启新会话生效".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "workbuddy".to_owned(),
            display_name: "WorkBuddy".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["WORKBUDDY_AI_HOME"]),
            aliases: vec_str(&["workbuddy", "workbuddy-ai", "work-buddy", "work buddy", "workbuddy ai", "workbuddyai", "workbuddy-intl"]),
            project_rel_paths: vec_str(&[".workbuddy/skills"]),
            reads_universal_global: false,
            reads_universal_project: false,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            // WorkBuddy 强制默认受管副本。
            default_deploy_mode: SkillDeployMode::Copy,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "需重启 WorkBuddy 应用生效".to_owned(),
            notes: "默认保守采用受管副本模式；若存在 WORKBUDDY_AI_HOME 或 ~/.workbuddy-ai 也会纳入候选".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "dsh".to_owned(),
            display_name: "DSH".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["DSH_HOME"]),
            aliases: vec_str(&["dsh", "deepseek-harness", "deepseek harness", "dsh-desktop"]),
            project_rel_paths: vec_str(&[".dsh/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: vec_str(&[".system"]),
            reload_hint: "Chokidar 文件监听实时生效".to_owned(),
            notes: "严格单层扫描，自动跳过 .system 目录".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "cline".to_owned(),
            display_name: "Cline".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: vec_str(&["CLINE_DIR"]),
            aliases: vec_str(&["cline", "cline-cli", "cline cli", "claude-dev"]),
            project_rel_paths: vec_str(&[".cline/skills", ".clinerules/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            // Cline UI 开关会直接改写 SKILL.md 写入 disabled: true，必须隔离副本防污染中央库。
            default_deploy_mode: SkillDeployMode::Copy,
            project_deploy_mode: None,
            mutates_skill_files: true,
            reserved_names: Vec::new(),
            reload_hint: "自动监听生效（Cline 开关会改写 SKILL.md，已强制受管副本防污染中央库）".to_owned(),
            notes: "全局优先级高于项目级；严格单层扫描；强制受管副本防止反向污染共享源".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "zed".to_owned(),
            display_name: "Zed".to_owned(),
            core_mcp_preset: true,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["zed", "zed-editor", "zed editor"]),
            project_rel_paths: vec_str(&[UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: true,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "立即热重载（Zed 仅读取 ~/.agents/skills 与 .agents/skills）".to_owned(),
            notes: "唯一路径：全局 ~/.agents/skills，项目 .agents/skills".to_owned(),
            custom_global_path: None,
        },

        // === 11 个扩展受监测编码代理 ===
        SkillClientSpec {
            id: "copilot".to_owned(),
            display_name: "GitHub Copilot".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: vec_str(&["COPILOT_HOME"]),
            aliases: vec_str(&["copilot", "github-copilot", "github copilot", "copilot-cli", "gh-copilot"]),
            project_rel_paths: vec_str(&[".github/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "执行 /skills reload 或开启新会话生效".to_owned(),
            notes: "支持 COPILOT_HOME 覆写；与 VS Code 共享 ~/.copilot/skills 与 .github/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "omp".to_owned(),
            display_name: "Oh My Pi".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["omp", "oh-my-pi", "oh my pi"]),
            project_rel_paths: vec_str(&[".omp/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "执行 /reload 实时重载".to_owned(),
            notes: "固定使用 ~/.omp/agent/skills，不读取 PI_CODING_AGENT_DIR 以避免与 pi 重叠".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "qwen".to_owned(),
            display_name: "Qwen Code".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["qwen", "qwen-code", "qwen code", "qwen-cli", "qwen cli"]),
            project_rel_paths: vec_str(&[".qwen/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话生效".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "openclaw".to_owned(),
            display_name: "OpenClaw".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: vec_str(&["OPENCLAW_STATE_DIR"]),
            aliases: vec_str(&["openclaw", "open-claw", "open claw", "clawdbot", "moltbot", "moldbot"]),
            project_rel_paths: vec_str(&[".openclaw/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话或重载工作区生效".to_owned(),
            notes: "支持 OPENCLAW_STATE_DIR 覆写默认 ~/.openclaw 目录".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "hermes".to_owned(),
            display_name: "Hermes".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: vec_str(&["HERMES_HOME"]),
            aliases: vec_str(&["hermes", "hermes-agent", "hermes agent"]),
            project_rel_paths: vec_str(&[".hermes/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            // Hermes 可能就地改写可写技能文件，默认强制受管副本防污染中央库。
            default_deploy_mode: SkillDeployMode::Copy,
            project_deploy_mode: None,
            mutates_skill_files: true,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话生效（Hermes 可能改写可写技能，已默认使用受管副本防污染）".to_owned(),
            notes: "支持 HERMES_HOME 覆写默认 ~/.hermes 目录".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "roo".to_owned(),
            display_name: "Roo Code".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["roo", "roo-code", "roo code", "roo-cline", "roocode"]),
            project_rel_paths: vec_str(&[".roo/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "自动监听或重载编辑器窗口生效".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "kilo".to_owned(),
            display_name: "Kilo Code".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["kilo", "kilo-code", "kilo code", "kilocode"]),
            project_rel_paths: vec_str(&[".kilocode/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "自动监听或重载编辑器窗口生效".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "amp".to_owned(),
            display_name: "Amp".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["amp", "amp-code", "amp code", "sourcegraph-amp"]),
            project_rel_paths: vec_str(&[UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话生效".to_owned(),
            notes: "全局默认读取 ~/.config/agents/skills（Linux 遵循 XDG_CONFIG_HOME）与 ~/.agents/skills".to_owned(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "droid".to_owned(),
            display_name: "Droid".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["droid", "factory", "factory-droid", "factory droid"]),
            project_rel_paths: vec_str(&[".factory/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话生效".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "goose".to_owned(),
            display_name: "Goose".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: Vec::new(),
            aliases: vec_str(&["goose", "block-goose", "block goose"]),
            project_rel_paths: vec_str(&[".goose/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "重启 Goose 会话生效".to_owned(),
            notes: String::new(),
            custom_global_path: None,
        },
        SkillClientSpec {
            id: "grok".to_owned(),
            display_name: "Grok".to_owned(),
            core_mcp_preset: false,
            custom: false,
            env_vars: vec_str(&["GROK_HOME"]),
            aliases: vec_str(&["grok", "grok-cli", "grok cli"]),
            project_rel_paths: vec_str(&[".grok/skills", UNIVERSAL_PROJECT_REL_PATH]),
            reads_universal_global: true,
            reads_universal_project: true,
            uses_universal_as_primary: false,
            max_scan_depth: 1,
            default_deploy_mode: SkillDeployMode::Auto,
            project_deploy_mode: None,
            mutates_skill_files: false,
            reserved_names: Vec::new(),
            reload_hint: "开启新会话生效".to_owned(),
            notes: "支持 GROK_HOME 覆写默认 ~/.grok 目录".to_owned(),
            custom_global_path: None,
        },
    ]
}

fn collapse_client_alias_key(raw: &str) -> String {
    raw.trim()
        .split(|c: char| c.is_whitespace() || c == '_' || c == '-')
        .filter(|p| !p.is_empty())
        .map(str::to_ascii_lowercase)
        .collect::<Vec<String>>()
        .join("-")
}

/// 校验并归一化代理标识（1..=48 字符，仅 `[a-z0-9-]`，首尾不为 `'-'`）。
pub fn normalize_client_id(raw: &str) -> Option<String> {
    let s = raw.trim().to_ascii_lowercase();
    if s.is_empty() || s.len() > 48 || s.starts_with('-') || s.ends_with('-') {
        return None;
    }
    if s.bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        Some(s)
    } else {
        None
    }
}

/// 将内置代理名称或别名解析为规范预设 ID（支持全部 30 个内置预设）。
pub fn resolve_client_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let reg = registry();
    if let Some(id) = reg.alias_to_id.get(&trimmed.to_ascii_lowercase()) {
        return Some(id.clone());
    }
    reg.alias_to_id
        .get(&collapse_client_alias_key(trimmed))
        .cloned()
}

/// 返回全部 30 个内置代理技能预设。
pub fn all_presets() -> Vec<SkillClientSpec> {
    registry().ordered.clone()
}

/// 返回 19 个核心 MCP 预设。
pub fn core_mcp_presets() -> Vec<SkillClientSpec> {
    registry()
        .ordered
        .iter()
        .filter(|s| s.core_mcp_preset)
        .cloned()
        .collect()
}

/// 按规范 ID 或别名查找内置代理预设。
pub fn lookup_preset(raw: &str) -> Option<SkillClientSpec> {
    let id = resolve_client_id(raw)?;
    let reg = registry();
    let idx = *reg.by_id.get(&id)?;
    reg.ordered.get(idx).cloned()
}

/// 校验自定义代理配置并转换为标准 `SkillClientSpec`。
pub fn validate_custom_client_spec(
    custom: &SkillCustomClientConfig,
    env: &SkillEnv,
) -> Result<SkillClientSpec, SkillError> {
    let id = normalize_client_id(&custom.id).ok_or_else(|| {
        SkillError::InvalidSpec(format!("非法自定义代理 ID: {:?}", custom.id))
    })?;
    if resolve_client_id(&id).is_some() {
        return Err(SkillError::InvalidSpec(format!(
            "自定义代理 ID {id:?} 与内置预设冲突"
        )));
    }
    let raw_global = custom
        .global_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            SkillError::InvalidSpec(format!("自定义代理 {id:?} 缺少 global_path"))
        })?;
    if crate::clients::env::has_parent_traversal(raw_global) {
        return Err(SkillError::ArchiveUnsafe(format!(
            "自定义代理 {id:?} global_path 包含父目录穿越"
        )));
    }
    let nenv = env.normalized();
    let expanded_global = expand_user_path(&nenv, raw_global);
    if !is_absolute_cross_platform_path(&expanded_global) {
        return Err(SkillError::InvalidSpec(format!(
            "自定义代理 {id:?} global_path 必须为绝对路径或 ~/ 前缀: {raw_global:?}"
        )));
    }

    let mut project_rel_paths = Vec::new();
    if let Some(rel) = custom
        .project_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        project_rel_paths.push(sanitize_relative_dir_path(rel)?);
    }

    let display_name = if custom.display_name.trim().is_empty() {
        id.clone()
    } else {
        custom.display_name.trim().to_owned()
    };
    let max_scan_depth = if custom.max_scan_depth == 0 {
        1
    } else {
        custom.max_scan_depth
    };

    Ok(SkillClientSpec {
        id,
        display_name,
        core_mcp_preset: false,
        custom: true,
        env_vars: Vec::new(),
        aliases: Vec::new(),
        project_rel_paths,
        reads_universal_global: false,
        reads_universal_project: false,
        uses_universal_as_primary: false,
        max_scan_depth,
        default_deploy_mode: custom.deploy_mode,
        project_deploy_mode: None,
        mutates_skill_files: false,
        reserved_names: Vec::new(),
        reload_hint: String::new(),
        notes: custom.notes.clone().unwrap_or_default(),
        custom_global_path: Some(raw_global.to_owned()),
    })
}

/// 返回全部内置预设与 `env.custom_clients` 中合法自定义代理的合并列表。
pub fn all_specs(env: &SkillEnv) -> Vec<SkillClientSpec> {
    let nenv = env.normalized();
    let mut out = all_presets();
    let mut seen: HashSet<String> = HashSet::with_capacity(nenv.custom_clients.len());
    for c in &nenv.custom_clients {
        if !c.enabled {
            continue;
        }
        if let Ok(spec) = validate_custom_client_spec(c, &nenv) {
            if seen.insert(spec.id.clone()) {
                out.push(spec);
            }
        }
    }
    out
}

/// 同时支持查找内置预设（含别名）与自定义代理。
pub fn lookup_spec(env: &SkillEnv, raw: &str) -> Option<SkillClientSpec> {
    if let Some(spec) = lookup_preset(raw) {
        return Some(spec);
    }
    let nenv = env.normalized();
    let want_id = normalize_client_id(raw)?;
    for c in &nenv.custom_clients {
        if !c.enabled {
            continue;
        }
        if let Ok(spec) = validate_custom_client_spec(c, &nenv) {
            if spec.id == want_id {
                return Some(spec);
            }
        }
    }
    None
}

/// 计算某代理在给定作用域与跨界条件下的最终生效分发策略。
pub fn effective_deploy_mode(
    spec: &SkillClientSpec,
    scope: TargetScope,
    cross_boundary: bool,
    override_mode: Option<SkillDeployMode>,
) -> SkillDeployMode {
    // Windows -> WSL 跨文件系统边界无条件强制受管副本，防止 Linux 二进制无法解引用 NTFS 软链。
    if cross_boundary {
        return SkillDeployMode::Copy;
    }
    if let Some(ov) = override_mode {
        if ov != SkillDeployMode::Auto && ov != SkillDeployMode::External {
            return ov;
        }
    }
    if scope == TargetScope::Project {
        if let Some(pm) = spec.project_deploy_mode {
            if pm != SkillDeployMode::External {
                return pm;
            }
        }
    }
    if spec.default_deploy_mode == SkillDeployMode::External {
        SkillDeployMode::Auto
    } else {
        spec.default_deploy_mode
    }
}

/// 返回单技能投影时的跨平台降级尝试顺序：
/// - 跨界或强制 copy -> `[Copy]`
/// - `Auto` @ Unix -> `[Symlink]`
/// - `Auto` @ Windows -> `[Symlink, Junction, Copy]`
pub fn deploy_fallback_chain(
    mode: SkillDeployMode,
    target_os: &str,
    cross_boundary: bool,
) -> Vec<SkillDeployMode> {
    if cross_boundary {
        return vec![SkillDeployMode::Copy];
    }
    let is_windows = target_os.eq_ignore_ascii_case("windows");
    match mode {
        SkillDeployMode::Copy => vec![SkillDeployMode::Copy],
        SkillDeployMode::Symlink => vec![SkillDeployMode::Symlink],
        SkillDeployMode::Junction => {
            if is_windows {
                vec![SkillDeployMode::Junction, SkillDeployMode::Copy]
            } else {
                vec![SkillDeployMode::Symlink]
            }
        }
        SkillDeployMode::Auto | SkillDeployMode::External => {
            if is_windows {
                vec![
                    SkillDeployMode::Symlink,
                    SkillDeployMode::Junction,
                    SkillDeployMode::Copy,
                ]
            } else {
                vec![SkillDeployMode::Symlink]
            }
        }
    }
}

fn home_sub(env: &SkillEnv, elems: &[&str]) -> String {
    if env.home_dir.is_empty() {
        return String::new();
    }
    join_os_path(&env.target_os, &env.home_dir, elems)
}

fn app_data_sub(env: &SkillEnv, elems: &[&str]) -> String {
    if env.app_data_dir.is_empty() {
        return String::new();
    }
    join_os_path(&env.target_os, &env.app_data_dir, elems)
}

fn config_dir_for_os(env: &SkillEnv) -> String {
    if env.target_os == "linux" {
        effective_xdg_config_home(env)
    } else {
        home_sub(env, &[".config"])
    }
}

pub(crate) fn env_or_home_dir(env: &SkillEnv, env_key: &str, fallback_rel: &[&str]) -> String {
    let val = env.lookup_env(env_key);
    if !val.is_empty() {
        return expand_user_path(env, &val);
    }
    home_sub(env, fallback_rel)
}

fn universal_global_candidate(
    env: &SkillEnv,
    base_home: &str,
    primary: bool,
    label: &str,
) -> ResolvedGlobalCandidate {
    ResolvedGlobalCandidate {
        label: label.to_owned(),
        path: join_os_path(&env.target_os, base_home, &[".agents", "skills"]),
        primary,
        universal: true,
        check_dirs: Vec::new(),
        force_origin: None,
    }
}

fn resolve_global_candidates(
    spec: &SkillClientSpec,
    env: &SkillEnv,
) -> (Vec<ResolvedGlobalCandidate>, Vec<String>) {
    if let Some(ref raw_custom) = spec.custom_global_path {
        let g_path = expand_user_path(env, raw_custom);
        let cands = vec![ResolvedGlobalCandidate {
            label: spec.display_name.clone(),
            path: g_path.clone(),
            primary: true,
            universal: false,
            check_dirs: vec![g_path.clone()],
            force_origin: Some(SkillClientEnv::Custom),
        }];
        return (cands, vec![g_path]);
    }

    let mut cands = Vec::new();
    let mut checks = Vec::new();

    match spec.id.as_str() {
        "claude-code" => {
            let root = env_or_home_dir(env, "CLAUDE_CONFIG_DIR", &[".claude"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Claude Code".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            checks.push(root);
        }
        "codex" => {
            let root = env_or_home_dir(env, "CODEX_HOME", &[".codex"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Codex".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Codex (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "cursor" => {
            let root = home_sub(env, &[".cursor"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Cursor".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Cursor (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "antigravity" => {
            let cfg_dir = home_sub(env, &[".gemini", "config"]);
            let cli_dir = home_sub(env, &[".gemini", "antigravity-cli"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Antigravity".to_owned(),
                path: join_os_path(&env.target_os, &cfg_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![cfg_dir.clone()],
                force_origin: None,
            });
            cands.push(ResolvedGlobalCandidate {
                label: "Antigravity CLI".to_owned(),
                path: join_os_path(&env.target_os, &cli_dir, &["skills"]),
                primary: false,
                universal: false,
                check_dirs: vec![cli_dir.clone()],
                force_origin: None,
            });
            checks.extend([cfg_dir, cli_dir]);
        }
        "windsurf" => {
            let root = home_sub(env, &[".codeium", "windsurf"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Windsurf".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Windsurf (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "vscode" => {
            let copilot = env_or_home_dir(env, "COPILOT_HOME", &[".copilot"]);
            let code_dir = app_data_sub(env, &["Code"]);
            checks.extend([code_dir, copilot.clone()]);
            cands.push(ResolvedGlobalCandidate {
                label: "VS Code".to_owned(),
                path: join_os_path(&env.target_os, &copilot, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "VS Code (Universal ~/.agents)",
                ));
            }
        }
        "opencode" => {
            let env_oc = env.lookup_env("OPENCODE_CONFIG_DIR");
            let cfg_dir = if !env_oc.is_empty() {
                expand_user_path(env, &env_oc)
            } else if env.target_os == "linux" {
                join_os_path(&env.target_os, &effective_xdg_config_home(env), &["opencode"])
            } else {
                home_sub(env, &[".config", "opencode"])
            };
            cands.push(ResolvedGlobalCandidate {
                label: "OpenCode".to_owned(),
                path: join_os_path(&env.target_os, &cfg_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![cfg_dir.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "OpenCode (Universal ~/.agents)",
                ));
            }
            checks.push(cfg_dir);
        }
        "gemini-cli" => {
            let env_home = env.lookup_env("GEMINI_CLI_HOME");
            let base_home = if !env_home.is_empty() {
                expand_user_path(env, &env_home)
            } else {
                env.home_dir.clone()
            };
            let gemini_dir = join_os_path(&env.target_os, &base_home, &[".gemini"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Gemini CLI".to_owned(),
                path: join_os_path(&env.target_os, &gemini_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![gemini_dir.clone()],
                force_origin: None,
            });
            if !base_home.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &base_home,
                    false,
                    "Gemini CLI (Universal .agents)",
                ));
            }
            checks.push(gemini_dir);
        }
        "kimi" => {
            let kimi_dir = home_sub(env, &[".kimi"]);
            let kimi_code_dir = home_sub(env, &[".kimi-code"]);
            checks.extend([kimi_dir.clone(), kimi_code_dir]);
            cands.push(ResolvedGlobalCandidate {
                label: "Kimi".to_owned(),
                path: join_os_path(&env.target_os, &kimi_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            let cfg = config_dir_for_os(env);
            if !cfg.is_empty() {
                cands.push(ResolvedGlobalCandidate {
                    label: "Kimi (Config Agents)".to_owned(),
                    path: join_os_path(&env.target_os, &cfg, &["agents", "skills"]),
                    primary: false,
                    universal: false,
                    check_dirs: checks.clone(),
                    force_origin: None,
                });
            }
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Kimi (Universal ~/.agents)",
                ));
            }
        }
        "kiro-cli" => {
            let root = home_sub(env, &[".kiro"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Kiro CLI".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Kiro CLI (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "pi" => {
            let pi_agent = env_or_home_dir(env, "PI_CODING_AGENT_DIR", &[".pi", "agent"]);
            let pi_root = home_sub(env, &[".pi"]);
            checks.extend([pi_agent.clone(), pi_root]);
            cands.push(ResolvedGlobalCandidate {
                label: "pi".to_owned(),
                path: join_os_path(&env.target_os, &pi_agent, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "pi (Universal ~/.agents)",
                ));
            }
        }
        "trae" => {
            let trae_dir = home_sub(env, &[".trae"]);
            let trae_cn_dir = home_sub(env, &[".trae-cn"]);
            let app_trae = app_data_sub(env, &["Trae"]);
            let app_trae_cn = app_data_sub(env, &["Trae CN"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Trae".to_owned(),
                path: join_os_path(&env.target_os, &trae_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![trae_dir.clone(), app_trae.clone()],
                force_origin: None,
            });
            cands.push(ResolvedGlobalCandidate {
                label: "Trae CN".to_owned(),
                path: join_os_path(&env.target_os, &trae_cn_dir, &["skills"]),
                primary: false,
                universal: false,
                check_dirs: vec![trae_cn_dir.clone(), app_trae_cn.clone()],
                force_origin: None,
            });
            checks.extend([trae_dir, trae_cn_dir, app_trae, app_trae_cn]);
        }
        "qoder" => {
            let qoder_dir = home_sub(env, &[".qoder"]);
            let qoder_cn_dir = home_sub(env, &[".qoder-cn"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Qoder".to_owned(),
                path: join_os_path(&env.target_os, &qoder_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![qoder_dir.clone()],
                force_origin: None,
            });
            cands.push(ResolvedGlobalCandidate {
                label: "Qoder CN".to_owned(),
                path: join_os_path(&env.target_os, &qoder_cn_dir, &["skills"]),
                primary: false,
                universal: false,
                check_dirs: vec![qoder_cn_dir.clone()],
                force_origin: None,
            });
            checks.extend([qoder_dir, qoder_cn_dir]);
        }
        "zcode" => {
            let root = home_sub(env, &[".zcode"]);
            cands.push(ResolvedGlobalCandidate {
                label: "ZCode".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            checks.push(root);
        }
        "codebuddy" => {
            let root = home_sub(env, &[".codebuddy"]);
            cands.push(ResolvedGlobalCandidate {
                label: "CodeBuddy".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            checks.push(root);
        }
        "workbuddy" => {
            let wb_dir = home_sub(env, &[".workbuddy"]);
            checks.push(wb_dir.clone());
            cands.push(ResolvedGlobalCandidate {
                label: "WorkBuddy".to_owned(),
                path: join_os_path(&env.target_os, &wb_dir, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![wb_dir],
                force_origin: None,
            });
            let ai_env = env.lookup_env("WORKBUDDY_AI_HOME");
            let ai_dir = if !ai_env.is_empty() {
                expand_user_path(env, &ai_env)
            } else {
                home_sub(env, &[".workbuddy-ai"])
            };
            if !ai_env.is_empty() || dir_exists(&ai_dir) {
                checks.push(ai_dir.clone());
                cands.push(ResolvedGlobalCandidate {
                    label: "WorkBuddy AI".to_owned(),
                    path: join_os_path(&env.target_os, &ai_dir, &["skills"]),
                    primary: false,
                    universal: false,
                    check_dirs: vec![ai_dir],
                    force_origin: None,
                });
            }
        }
        "dsh" => {
            let root = env_or_home_dir(env, "DSH_HOME", &[".dsh"]);
            cands.push(ResolvedGlobalCandidate {
                label: "DSH".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "DSH (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "cline" => {
            let root = env_or_home_dir(env, "CLINE_DIR", &[".cline"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Cline".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Cline (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "zed" => {
            checks.extend([
                app_data_sub(env, &["Zed"]),
                join_os_path(&env.target_os, &config_dir_for_os(env), &["zed"]),
                home_sub(env, &[".local", "share", "zed"]),
            ]);
            if !env.home_dir.is_empty() {
                let mut u =
                    universal_global_candidate(env, &env.home_dir, true, "Zed (~/.agents/skills)");
                u.check_dirs = checks.clone();
                cands.push(u);
            }
        }
        "copilot" => {
            let root = env_or_home_dir(env, "COPILOT_HOME", &[".copilot"]);
            cands.push(ResolvedGlobalCandidate {
                label: "GitHub Copilot".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "GitHub Copilot (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "omp" => {
            let omp_agent = home_sub(env, &[".omp", "agent"]);
            let omp_root = home_sub(env, &[".omp"]);
            checks.extend([omp_agent.clone(), omp_root]);
            cands.push(ResolvedGlobalCandidate {
                label: "Oh My Pi".to_owned(),
                path: join_os_path(&env.target_os, &omp_agent, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Oh My Pi (Universal ~/.agents)",
                ));
            }
        }
        "qwen" => {
            let root = home_sub(env, &[".qwen"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Qwen Code".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Qwen Code (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "openclaw" => {
            let root = env_or_home_dir(env, "OPENCLAW_STATE_DIR", &[".openclaw"]);
            cands.push(ResolvedGlobalCandidate {
                label: "OpenClaw".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "OpenClaw (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "hermes" => {
            let root = env_or_home_dir(env, "HERMES_HOME", &[".hermes"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Hermes".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Hermes (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "roo" => {
            let root = home_sub(env, &[".roo"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Roo Code".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Roo Code (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "kilo" => {
            let root = home_sub(env, &[".kilocode"]);
            let share = home_sub(env, &[".local", "share", "kilo"]);
            checks.extend([root.clone(), share]);
            cands.push(ResolvedGlobalCandidate {
                label: "Kilo Code".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Kilo Code (Universal ~/.agents)",
                ));
            }
        }
        "amp" => {
            let cfg_dir = config_dir_for_os(env);
            checks.extend([
                home_sub(env, &[".local", "share", "amp"]),
                join_os_path(&env.target_os, &cfg_dir, &["amp"]),
            ]);
            cands.push(ResolvedGlobalCandidate {
                label: "Amp".to_owned(),
                path: join_os_path(&env.target_os, &cfg_dir, &["agents", "skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Amp (Universal ~/.agents)",
                ));
            }
        }
        "droid" => {
            let root = home_sub(env, &[".factory"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Droid".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Droid (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        "goose" => {
            let goose_cfg = join_os_path(&env.target_os, &config_dir_for_os(env), &["goose"]);
            checks.extend([
                goose_cfg.clone(),
                home_sub(env, &[".local", "share", "goose"]),
                app_data_sub(env, &["Block", "goose"]),
            ]);
            cands.push(ResolvedGlobalCandidate {
                label: "Goose".to_owned(),
                path: join_os_path(&env.target_os, &goose_cfg, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: checks.clone(),
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Goose (Universal ~/.agents)",
                ));
            }
        }
        "grok" => {
            let root = env_or_home_dir(env, "GROK_HOME", &[".grok"]);
            cands.push(ResolvedGlobalCandidate {
                label: "Grok".to_owned(),
                path: join_os_path(&env.target_os, &root, &["skills"]),
                primary: true,
                universal: false,
                check_dirs: vec![root.clone()],
                force_origin: None,
            });
            if !env.home_dir.is_empty() {
                cands.push(universal_global_candidate(
                    env,
                    &env.home_dir,
                    false,
                    "Grok (Universal ~/.agents)",
                ));
            }
            checks.push(root);
        }
        _ => {}
    }

    (cands, checks)
}

fn any_dir_exists(dirs: &[String]) -> bool {
    dirs.iter().any(|d| dir_exists(d))
}

/// 解析指定代理在目标环境下的全部全局技能根目录。
pub fn candidate_global_targets(
    client_id: &str,
    env: &SkillEnv,
) -> Result<Vec<SkillTargetRoot>, SkillError> {
    let nenv = env.normalized();
    let spec = lookup_spec(&nenv, client_id)
        .ok_or_else(|| SkillError::InvalidSpec(format!("未知技能代理: {client_id:?}")))?;
    let (cands, client_checks) = resolve_global_candidates(&spec, &nenv);
    if cands.is_empty() {
        return Err(SkillError::InvalidSpec(format!(
            "无法解析代理 {:?} 的全局技能目录",
            spec.id
        )));
    }

    let client_installed = any_dir_exists(&client_checks);
    let mut out = Vec::with_capacity(cands.len());
    let mut seen: HashSet<String> = HashSet::with_capacity(cands.len());

    for c in cands {
        let p = c.path.trim();
        if p.is_empty() {
            continue;
        }
        let dedupe_key = normalize_compare_path(p, &nenv.target_os);
        if !seen.insert(dedupe_key) {
            continue;
        }
        let exists = dir_exists(p);
        let cross_boundary = is_cross_boundary_wsl_path(p);
        let origin = c.force_origin.unwrap_or(if cross_boundary {
            SkillClientEnv::Wsl
        } else {
            SkillClientEnv::Native
        });
        let installed = if !c.universal {
            client_installed || exists || any_dir_exists(&c.check_dirs)
        } else if !c.check_dirs.is_empty() && any_dir_exists(&c.check_dirs) {
            true
        } else {
            client_installed
        };
        let depth = spec.max_scan_depth.max(1);
        let wsl_info = if cross_boundary {
            parse_wsl_home_path(p)
        } else {
            None
        };
        out.push(SkillTargetRoot {
            client_id: spec.id.clone(),
            display_name: spec.display_name.clone(),
            label: c.label,
            path: p.to_owned(),
            canonical_path: canonical_dir_key(p, &nenv.target_os),
            scope: TargetScope::Global,
            origin,
            primary: c.primary,
            universal: c.universal,
            cross_boundary,
            effective_mode: effective_deploy_mode(&spec, TargetScope::Global, cross_boundary, None),
            account_id: None,
            wsl_distro: wsl_info.as_ref().map(|w| w.distro.clone()),
            wsl_user: wsl_info.as_ref().map(|w| w.user.clone()),
            project_id: None,
            project_root: None,
            exists,
            installed,
            max_scan_depth: depth,
            shared_with_clients: Vec::new(),
        });
    }
    Ok(out)
}

/// 返回指定代理的全局候选技能目录路径列表。
pub fn candidate_global_paths(client_id: &str, env: &SkillEnv) -> Result<Vec<String>, SkillError> {
    let targets = candidate_global_targets(client_id, env)?;
    Ok(targets.into_iter().map(|t| t.path).collect())
}

/// 返回指定代理的首选主全局技能根目录。
pub fn primary_global_target(
    client_id: &str,
    env: &SkillEnv,
) -> Result<SkillTargetRoot, SkillError> {
    let targets = candidate_global_targets(client_id, env)?;
    if let Some(primary) = targets.iter().find(|t| t.primary) {
        return Ok(primary.clone());
    }
    targets
        .into_iter()
        .next()
        .ok_or_else(|| SkillError::InvalidSpec(format!("未解析出代理 {client_id:?} 的全局根目录")))
}

/// 解析指定代理在单个注册逻辑项目下的全部项目级技能根目录。
pub fn candidate_project_targets(
    client_id: &str,
    binding: &ProjectBinding,
    env: &SkillEnv,
) -> Result<Vec<SkillTargetRoot>, SkillError> {
    let nenv = env.normalized();
    let spec = lookup_spec(&nenv, client_id)
        .ok_or_else(|| SkillError::InvalidSpec(format!("未知技能代理: {client_id:?}")))?;
    let root_path = validate_project_binding_root(&binding.root_path)?;
    if spec.project_rel_paths.is_empty() {
        return Ok(Vec::new());
    }

    let cross_boundary = is_cross_boundary_wsl_path(&root_path);
    let depth = spec.max_scan_depth.max(1);
    let proj_label = if !binding.name.trim().is_empty() {
        binding.name.trim().to_owned()
    } else if !binding.project_id.trim().is_empty() {
        binding.project_id.trim().to_owned()
    } else {
        os_path_base(&root_path)
    };

    let mut out = Vec::with_capacity(spec.project_rel_paths.len());
    let mut seen: HashSet<String> = HashSet::with_capacity(spec.project_rel_paths.len());

    for (idx, rel) in spec.project_rel_paths.iter().enumerate() {
        let segs: Vec<&str> = rel.trim_matches('/').split('/').collect();
        let full_path = join_os_path(&nenv.target_os, &root_path, &segs);
        let key = normalize_compare_path(&full_path, &nenv.target_os);
        if !seen.insert(key) {
            continue;
        }
        let is_uni = rel == UNIVERSAL_PROJECT_REL_PATH;
        let exists = dir_exists(&full_path);
        let label = if is_uni && idx > 0 {
            format!("{} (Project {}: .agents)", spec.display_name, proj_label)
        } else {
            format!("{} (Project: {})", spec.display_name, proj_label)
        };
        let wsl_info = if cross_boundary {
            parse_wsl_home_path(&root_path)
        } else {
            None
        };
        out.push(SkillTargetRoot {
            client_id: spec.id.clone(),
            display_name: spec.display_name.clone(),
            label,
            path: full_path.clone(),
            canonical_path: canonical_dir_key(&full_path, &nenv.target_os),
            scope: TargetScope::Project,
            origin: SkillClientEnv::Project,
            primary: idx == 0,
            universal: is_uni,
            cross_boundary,
            effective_mode: effective_deploy_mode(&spec, TargetScope::Project, cross_boundary, None),
            account_id: None,
            wsl_distro: wsl_info.as_ref().map(|w| w.distro.clone()),
            wsl_user: wsl_info.as_ref().map(|w| w.user.clone()),
            project_id: (!binding.project_id.trim().is_empty())
                .then(|| binding.project_id.trim().to_owned()),
            project_root: Some(root_path.clone()),
            exists,
            installed: exists || dir_exists(&root_path),
            max_scan_depth: depth,
            shared_with_clients: Vec::new(),
        });
    }
    Ok(out)
}

fn sanitize_relative_dir_path(raw: &str) -> Result<String, SkillError> {
    let s = raw.trim();
    if s.is_empty() {
        return Err(SkillError::InvalidSpec("相对路径为空".to_owned()));
    }
    if crate::clients::env::has_parent_traversal(s) {
        return Err(SkillError::ArchiveUnsafe(format!("相对路径包含越界穿越: {raw:?}")));
    }
    if is_absolute_cross_platform_path(s) || s.starts_with('\\') || has_windows_drive_prefix(s) {
        return Err(SkillError::InvalidSpec(format!(
            "项目相对路径不能为绝对路径: {raw:?}"
        )));
    }
    let norm = normalize_slash_path(s);
    let trimmed = norm.trim_matches('/');
    if trimmed.is_empty() || trimmed == "." {
        return Err(SkillError::InvalidSpec(format!("非法相对路径: {raw:?}")));
    }
    Ok(trimmed.to_owned())
}
