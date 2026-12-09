package skillclients

import (
	"fmt"
	"path/filepath"
	"strings"
	"unicode"
)

// DeployMode 描述将受管技能从中央库投影到目标代理目录的分发方式。
type DeployMode string

const (
	DeployModeAuto     DeployMode = "auto"     // 按平台与代理自适应（Unix 软链 / Windows 软链→联接→副本）
	DeployModeSymlink  DeployMode = "symlink"  // 符号链接
	DeployModeJunction DeployMode = "junction" // Windows NTFS 目录联接
	DeployModeCopy     DeployMode = "copy"     // 带 .agent-status-skill.json 清单的受管副本
)

// Scope 描述技能目录所属作用域。
type Scope string

const (
	ScopeGlobal  Scope = "global"
	ScopeProject Scope = "project"
)

// OriginKind 区分目标技能根目录的物理来源环境。
type OriginKind string

const (
	OriginNative      OriginKind = "native"       // 本机原生全局目录
	OriginOrcaAccount OriginKind = "orca_account" // Orca 托管多账号或独立槽位目录
	OriginWSL         OriginKind = "wsl"          // Windows 宿主访问的 WSL 发行版目录
	OriginProject     OriginKind = "project"      // 注册逻辑项目下的项目级目录
	OriginCustom      OriginKind = "custom"       // 用户自定义代理目录
)

const (
	// UniversalProjectRelPath 是 agentskills.io 生态通用的项目级技能相对路径。
	UniversalProjectRelPath = ".agents/skills"
	// DefaultMaxRecursiveDepth 为支持子目录分类递归扫描的代理设置的默认安全深度上限。
	DefaultMaxRecursiveDepth = 4
)

// CoreMCPPresetIDs 列出全部 19 个与 internal/mcpclients 对齐的核心预设代理规范 ID。
var CoreMCPPresetIDs = []string{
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
}

// AdditionalMonitoredPresetIDs 列出其余 11 个主流受监测编码代理的规范 ID。
var AdditionalMonitoredPresetIDs = []string{
	"copilot",
	"omp",
	"qwen",
	"openclaw",
	"hermes",
	"roo",
	"kilo",
	"amp",
	"droid",
	"goose",
	"grok",
}

// CustomSkillClientSpec 描述用户自定义的代理技能目录配置。
type CustomSkillClientSpec struct {
	ID                    string     `json:"id"`
	DisplayName           string     `json:"display_name"`
	GlobalDir             string     `json:"global_dir"`
	ProjectRelDir         string     `json:"project_rel_dir,omitempty"`
	DefaultDeployMode     DeployMode `json:"default_deploy_mode,omitempty"`
	ReadsUniversalGlobal  bool       `json:"reads_universal_global,omitempty"`
	ReadsUniversalProject bool       `json:"reads_universal_project,omitempty"`
	MaxScanDepth          int        `json:"max_scan_depth,omitempty"`
	ReloadHint            string     `json:"reload_hint,omitempty"`
	Notes                 string     `json:"notes,omitempty"`
}

// SkillClientSpec 描述单个编码代理的技能路径规则、环境变量覆写、扫描约束与默认分发策略。
type SkillClientSpec struct {
	ID                     string     `json:"id"`
	DisplayName            string     `json:"display_name"`
	CoreMCPPreset          bool       `json:"core_mcp_preset"`
	Custom                 bool       `json:"custom,omitempty"`
	EnvVars                []string   `json:"env_vars,omitempty"`
	Aliases                []string   `json:"aliases,omitempty"`
	ProjectRelPaths        []string   `json:"project_rel_paths,omitempty"`
	ReadsUniversalGlobal   bool       `json:"reads_universal_global"`
	ReadsUniversalProject  bool       `json:"reads_universal_project"`
	UsesUniversalAsPrimary bool       `json:"uses_universal_as_primary,omitempty"`
	MaxScanDepth           int        `json:"max_scan_depth"`
	DefaultDeployMode      DeployMode `json:"default_deploy_mode"`
	ProjectDeployMode      DeployMode `json:"project_deploy_mode,omitempty"`
	MutatesSkillFiles      bool       `json:"mutates_skill_files,omitempty"`
	ReservedNames          []string   `json:"reserved_names,omitempty"`
	ReloadHint             string     `json:"reload_hint,omitempty"`
	Notes                  string     `json:"notes,omitempty"`

	globalResolver func(env Env) ([]resolvedGlobalCandidate, []string)
}

type resolvedGlobalCandidate struct {
	Label       string
	Path        string
	Primary     bool
	Universal   bool
	CheckDirs   []string // 用于判断该候选变体对应代理是否已安装
	ForceOrigin OriginKind
}

// SkillTargetRoot 表示某个编码代理在具体环境下的一个物理技能根目录。
type SkillTargetRoot struct {
	ClientID          string     `json:"client_id"`
	DisplayName       string     `json:"display_name"`
	Label             string     `json:"label"`
	Path              string     `json:"path"`
	CanonicalPath     string     `json:"canonical_path,omitempty"`
	Scope             Scope      `json:"scope"`
	Origin            OriginKind `json:"origin"`
	Primary           bool       `json:"primary"`
	Universal         bool       `json:"universal,omitempty"`
	CrossBoundary     bool       `json:"cross_boundary,omitempty"`
	EffectiveMode     DeployMode `json:"effective_mode"`
	AccountID         string     `json:"account_id,omitempty"`
	WSLDistro         string     `json:"wsl_distro,omitempty"`
	WSLUser           string     `json:"wsl_user,omitempty"`
	ProjectID         string     `json:"project_id,omitempty"`
	ProjectRoot       string     `json:"project_root,omitempty"`
	Exists            bool       `json:"exists"`
	Installed         bool       `json:"installed"`
	MaxScanDepth      int        `json:"max_scan_depth"`
	SharedWithClients []string   `json:"shared_with_clients,omitempty"`
}

func homeSub(env Env, elems ...string) string {
	if env.HomeDir == "" {
		return ""
	}
	return joinOSPath(env.GOOS, env.HomeDir, elems...)
}

func appDataSub(env Env, elems ...string) string {
	if env.AppDataDir == "" {
		return ""
	}
	return joinOSPath(env.GOOS, env.AppDataDir, elems...)
}

func configDirForOS(env Env) string {
	if env.GOOS == "linux" {
		return effectiveXDGConfigHome(env)
	}
	return homeSub(env, ".config")
}

func envOrHomeDir(env Env, envKey string, fallbackRel ...string) string {
	if v := env.LookupEnv(envKey); v != "" {
		return expandUserPath(env, v)
	}
	return homeSub(env, fallbackRel...)
}

func universalGlobalCandidate(env Env, baseHome string, primary bool, label string) resolvedGlobalCandidate {
	return resolvedGlobalCandidate{
		Label:     label,
		Path:      joinOSPath(env.GOOS, baseHome, ".agents", "skills"),
		Primary:   primary,
		Universal: true,
	}
}

var builtinSkillClientSpecs = []SkillClientSpec{
	// === 19 个核心 MCP 客户端预设 ===
	{
		ID:                    "claude-code",
		DisplayName:           "Claude Code",
		CoreMCPPreset:         true,
		EnvVars:               []string{"CLAUDE_CONFIG_DIR"},
		Aliases:               []string{"claude-code", "claude code", "claude", "cc"},
		ProjectRelPaths:       []string{".claude/skills"},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: false,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReservedNames:         []string{"synced", ".trash", ".staging"},
		ReloadHint:            "实时监听生效，或执行 /reload-skills 重载",
		Notes:                 "CLAUDE_CONFIG_DIR 会完整替换 ~/.claude；禁止软链整个 skills 父目录，禁用技能名 synced",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			root := envOrHomeDir(env, "CLAUDE_CONFIG_DIR", ".claude")
			return []resolvedGlobalCandidate{
				{
					Label:     "Claude Code",
					Path:      joinOSPath(env.GOOS, root, "skills"),
					Primary:   true,
					CheckDirs: []string{root},
				},
			}, []string{root}
		},
	},
	{
		ID:                    "codex",
		DisplayName:           "Codex",
		CoreMCPPreset:         true,
		EnvVars:               []string{"CODEX_HOME"},
		Aliases:               []string{"codex", "codex-mcp-client", "openai-codex", "openai codex"},
		ProjectRelPaths:       []string{".codex/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "真实目录实时监听；软链更新后需重启 Codex 生效",
		Notes:                 "CODEX_HOME 仅切换 $CODEX_HOME/skills，不影响共享通用目录 ~/.agents/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			codexHome := envOrHomeDir(env, "CODEX_HOME", ".codex")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Codex",
					Path:      joinOSPath(env.GOOS, codexHome, "skills"),
					Primary:   true,
					CheckDirs: []string{codexHome},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Codex (Universal ~/.agents)"))
			}
			return cands, []string{codexHome}
		},
	},
	{
		ID:                    "cursor",
		DisplayName:           "Cursor",
		CoreMCPPreset:         true,
		Aliases:               []string{"cursor", "cursor-agent", "cursor-local", "cursor-cli", "cursor cli", "cursor-vscode"},
		ProjectRelPaths:       []string{".cursor/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          DefaultMaxRecursiveDepth,
		DefaultDeployMode:     DeployModeCopy, // 全局家目录软链在 Cursor 重启后已知失效，强制默认受管副本
		ProjectDeployMode:     DeployModeAuto,
		ReloadHint:            "通常需重启 Cursor 或重载窗口生效",
		Notes:                 "支持子目录分类递归扫描；家目录软链重启后易失效，全局作用域默认强制使用受管副本",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			cursorDir := homeSub(env, ".cursor")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Cursor",
					Path:      joinOSPath(env.GOOS, cursorDir, "skills"),
					Primary:   true,
					CheckDirs: []string{cursorDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Cursor (Universal ~/.agents)"))
			}
			return cands, []string{cursorDir}
		},
	},
	{
		ID:                    "antigravity",
		DisplayName:           "Antigravity",
		CoreMCPPreset:         true,
		Aliases:               []string{"antigravity", "antigravity-app", "antigravity-agent", "antigravity-cli", "agy"},
		ProjectRelPaths:       []string{UniversalProjectRelPath},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeCopy, // 路径围栏 + Windows NTFS 联接跳过缺陷，强制默认受管副本
		ReloadHint:            "App/IDE 每轮对话重读；CLI 需执行 /skills reload",
		Notes:                 "全局技能目录为 ~/.gemini/config/skills（CLI 另含 ~/.gemini/antigravity-cli/skills）；严格单层扫描，强制受管副本",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			cfgDir := homeSub(env, ".gemini", "config")
			cliDir := homeSub(env, ".gemini", "antigravity-cli")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Antigravity",
					Path:      joinOSPath(env.GOOS, cfgDir, "skills"),
					Primary:   true,
					CheckDirs: []string{cfgDir},
				},
				{
					Label:     "Antigravity CLI",
					Path:      joinOSPath(env.GOOS, cliDir, "skills"),
					Primary:   false,
					CheckDirs: []string{cliDir},
				},
			}
			return cands, []string{cfgDir, cliDir}
		},
	},
	{
		ID:                    "windsurf",
		DisplayName:           "Windsurf",
		CoreMCPPreset:         true,
		Aliases:               []string{"windsurf", "windsurf-ide", "codeium-windsurf"},
		ProjectRelPaths:       []string{".windsurf/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "外部写入后建议重启 Windsurf；手动调用为 @skill-name",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			wsDir := homeSub(env, ".codeium", "windsurf")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Windsurf",
					Path:      joinOSPath(env.GOOS, wsDir, "skills"),
					Primary:   true,
					CheckDirs: []string{wsDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Windsurf (Universal ~/.agents)"))
			}
			return cands, []string{wsDir}
		},
	},
	{
		ID:                    "vscode",
		DisplayName:           "VS Code",
		CoreMCPPreset:         true,
		EnvVars:               []string{"COPILOT_HOME"},
		Aliases:               []string{"vscode", "vs-code", "vs code", "visual-studio-code", "visual studio code"},
		ProjectRelPaths:       []string{".github/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "执行 /skills reload 或开启新会话生效",
		Notes:                 "VS Code 与 GitHub Copilot 共享 ~/.copilot/skills（项目级 .github/skills）",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			copilotHome := envOrHomeDir(env, "COPILOT_HOME", ".copilot")
			codeDir := appDataSub(env, "Code")
			checks := []string{codeDir, copilotHome}
			cands := []resolvedGlobalCandidate{
				{
					Label:     "VS Code",
					Path:      joinOSPath(env.GOOS, copilotHome, "skills"),
					Primary:   true,
					CheckDirs: checks,
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "VS Code (Universal ~/.agents)"))
			}
			return cands, checks
		},
	},
	{
		ID:                    "opencode",
		DisplayName:           "OpenCode",
		CoreMCPPreset:         true,
		EnvVars:               []string{"OPENCODE_CONFIG_DIR"},
		Aliases:               []string{"opencode", "open-code", "open code"},
		ProjectRelPaths:       []string{".opencode/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeCopy, // 社区多次反馈软链目录未遍历，强制默认受管副本
		ReloadHint:            "文件监听自动重载",
		Notes:                 "Windows 仍使用 %USERPROFILE%\\.config\\opencode\\skills（非 AppData）；因软链遍历限制默认使用受管副本",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			var cfgDir string
			if v := env.LookupEnv("OPENCODE_CONFIG_DIR"); v != "" {
				cfgDir = expandUserPath(env, v)
			} else if env.GOOS == "linux" {
				cfgDir = joinOSPath(env.GOOS, effectiveXDGConfigHome(env), "opencode")
			} else {
				// Windows 与 macOS 均固定落在 <Home>/.config/opencode
				cfgDir = homeSub(env, ".config", "opencode")
			}
			cands := []resolvedGlobalCandidate{
				{
					Label:     "OpenCode",
					Path:      joinOSPath(env.GOOS, cfgDir, "skills"),
					Primary:   true,
					CheckDirs: []string{cfgDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "OpenCode (Universal ~/.agents)"))
			}
			return cands, []string{cfgDir}
		},
	},
	{
		ID:                    "gemini-cli",
		DisplayName:           "Gemini CLI",
		CoreMCPPreset:         true,
		EnvVars:               []string{"GEMINI_CLI_HOME"},
		Aliases:               []string{"gemini-cli", "gemini cli", "gemini"},
		ProjectRelPaths:       []string{".gemini/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "执行 /skills reload 重载",
		Notes:                 "GEMINI_CLI_HOME 会同时平移基准目录下的 .gemini/skills 与 .agents/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			baseHome := env.HomeDir
			if v := env.LookupEnv("GEMINI_CLI_HOME"); v != "" {
				baseHome = expandUserPath(env, v)
			}
			geminiDir := joinOSPath(env.GOOS, baseHome, ".gemini")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Gemini CLI",
					Path:      joinOSPath(env.GOOS, geminiDir, "skills"),
					Primary:   true,
					CheckDirs: []string{geminiDir},
				},
			}
			if baseHome != "" {
				cands = append(cands, universalGlobalCandidate(env, baseHome, false, "Gemini CLI (Universal .agents)"))
			}
			return cands, []string{geminiDir}
		},
	},
	{
		ID:                    "kimi",
		DisplayName:           "Kimi",
		CoreMCPPreset:         true,
		Aliases:               []string{"kimi", "kimi-code", "kimi code", "kimi-cli", "kimi cli"},
		ProjectRelPaths:       []string{".kimi/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "开启新会话生效",
		Notes:                 "KIMI_SHARE_DIR 不影响技能目录路径；同时兼容 ~/.config/agents/skills 与 ~/.agents/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			kimiDir := homeSub(env, ".kimi")
			kimiCodeDir := homeSub(env, ".kimi-code")
			checks := []string{kimiDir, kimiCodeDir}
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Kimi",
					Path:      joinOSPath(env.GOOS, kimiDir, "skills"),
					Primary:   true,
					CheckDirs: checks,
				},
			}
			if cfg := configDirForOS(env); cfg != "" {
				cands = append(cands, resolvedGlobalCandidate{
					Label:     "Kimi (Config Agents)",
					Path:      joinOSPath(env.GOOS, cfg, "agents", "skills"),
					Primary:   false,
					CheckDirs: checks,
				})
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Kimi (Universal ~/.agents)"))
			}
			return cands, checks
		},
	},
	{
		ID:                    "kiro-cli",
		DisplayName:           "Kiro CLI",
		CoreMCPPreset:         true,
		Aliases:               []string{"kiro-cli", "kiro cli", "kiro", "kiro-ide", "kiro ide"},
		ProjectRelPaths:       []string{".kiro/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "启动时加载；自定义代理需显式在 resources 中声明",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			kiroDir := homeSub(env, ".kiro")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Kiro CLI",
					Path:      joinOSPath(env.GOOS, kiroDir, "skills"),
					Primary:   true,
					CheckDirs: []string{kiroDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Kiro CLI (Universal ~/.agents)"))
			}
			return cands, []string{kiroDir}
		},
	},
	{
		ID:                    "pi",
		DisplayName:           "pi",
		CoreMCPPreset:         true,
		EnvVars:               []string{"PI_CODING_AGENT_DIR"},
		Aliases:               []string{"pi", "pi-mcp-adapter", "pi-desktop"},
		ProjectRelPaths:       []string{".pi/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "执行 /reload 实时重载",
		Notes:                 "支持 PI_CODING_AGENT_DIR 覆写默认 ~/.pi/agent 根目录",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			piAgentDir := envOrHomeDir(env, "PI_CODING_AGENT_DIR", ".pi", "agent")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "pi",
					Path:      joinOSPath(env.GOOS, piAgentDir, "skills"),
					Primary:   true,
					CheckDirs: []string{piAgentDir, homeSub(env, ".pi")},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "pi (Universal ~/.agents)"))
			}
			return cands, []string{piAgentDir, homeSub(env, ".pi")}
		},
	},
	{
		ID:                    "trae",
		DisplayName:           "Trae",
		CoreMCPPreset:         true,
		Aliases:               []string{"trae", "trae-ide", "trae ide", "trae-cn", "trae cn"},
		ProjectRelPaths:       []string{".trae/skills"},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: false,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "重启 Trae 或在设置中刷新技能列表",
		Notes:                 "注意路径差异：MCP 配置在 AppData，但技能全局目录固定位于 ~/.trae/skills 与 ~/.trae-cn/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			traeDir := homeSub(env, ".trae")
			traeCNDir := homeSub(env, ".trae-cn")
			appTrae := appDataSub(env, "Trae")
			appTraeCN := appDataSub(env, "Trae CN")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Trae",
					Path:      joinOSPath(env.GOOS, traeDir, "skills"),
					Primary:   true,
					CheckDirs: []string{traeDir, appTrae},
				},
				{
					Label:     "Trae CN",
					Path:      joinOSPath(env.GOOS, traeCNDir, "skills"),
					Primary:   false,
					CheckDirs: []string{traeCNDir, appTraeCN},
				},
			}
			return cands, []string{traeDir, traeCNDir, appTrae, appTraeCN}
		},
	},
	{
		ID:                    "qoder",
		DisplayName:           "Qoder",
		CoreMCPPreset:         true,
		Aliases:               []string{"qoder", "qoder-cli", "qoder cli", "qodercli", "qoder-cn", "qoder cn"},
		ProjectRelPaths:       []string{".qoder/skills"},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: false,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "需重启 Qoder IDE 生效",
		Notes:                 "同时覆盖 ~/.qoder/skills 与中国版 ~/.qoder-cn/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			qoderDir := homeSub(env, ".qoder")
			qoderCNDir := homeSub(env, ".qoder-cn")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Qoder",
					Path:      joinOSPath(env.GOOS, qoderDir, "skills"),
					Primary:   true,
					CheckDirs: []string{qoderDir},
				},
				{
					Label:     "Qoder CN",
					Path:      joinOSPath(env.GOOS, qoderCNDir, "skills"),
					Primary:   false,
					CheckDirs: []string{qoderCNDir},
				},
			}
			return cands, []string{qoderDir, qoderCNDir}
		},
	},
	{
		ID:                    "zcode",
		DisplayName:           "ZCode",
		CoreMCPPreset:         true,
		Aliases:               []string{"zcode", "z-code", "z code"},
		ProjectRelPaths:       []string{".zcode/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "点击刷新生效；手动调用为 $skill-name",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			zcodeDir := homeSub(env, ".zcode")
			return []resolvedGlobalCandidate{
				{
					Label:     "ZCode",
					Path:      joinOSPath(env.GOOS, zcodeDir, "skills"),
					Primary:   true,
					CheckDirs: []string{zcodeDir},
				},
			}, []string{zcodeDir}
		},
	},
	{
		ID:                    "codebuddy",
		DisplayName:           "CodeBuddy",
		CoreMCPPreset:         true,
		Aliases:               []string{"codebuddy", "code-buddy", "code buddy", "codebuddy-ai", "codebuddy-cli", "codebuddy cli"},
		ProjectRelPaths:       []string{".codebuddy/skills"},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: false,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "执行 /skills 或开启新会话生效",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			cbDir := homeSub(env, ".codebuddy")
			return []resolvedGlobalCandidate{
				{
					Label:     "CodeBuddy",
					Path:      joinOSPath(env.GOOS, cbDir, "skills"),
					Primary:   true,
					CheckDirs: []string{cbDir},
				},
			}, []string{cbDir}
		},
	},
	{
		ID:                    "workbuddy",
		DisplayName:           "WorkBuddy",
		CoreMCPPreset:         true,
		EnvVars:               []string{"WORKBUDDY_AI_HOME"},
		Aliases:               []string{"workbuddy", "workbuddy-ai", "work-buddy", "work buddy", "workbuddy ai", "workbuddyai", "workbuddy-intl"},
		ProjectRelPaths:       []string{".workbuddy/skills"},
		ReadsUniversalGlobal:  false,
		ReadsUniversalProject: false,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeCopy, // 保守强制受管副本
		ReloadHint:            "需重启 WorkBuddy 应用生效",
		Notes:                 "默认保守采用受管副本模式；若存在 WORKBUDDY_AI_HOME 或 ~/.workbuddy-ai 也会纳入候选",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			wbDir := homeSub(env, ".workbuddy")
			checks := []string{wbDir}
			cands := []resolvedGlobalCandidate{
				{
					Label:     "WorkBuddy",
					Path:      joinOSPath(env.GOOS, wbDir, "skills"),
					Primary:   true,
					CheckDirs: []string{wbDir},
				},
			}
			aiEnv := env.LookupEnv("WORKBUDDY_AI_HOME")
			aiDir := homeSub(env, ".workbuddy-ai")
			if aiEnv != "" {
				aiDir = expandUserPath(env, aiEnv)
			}
			if aiEnv != "" || dirExists(aiDir) {
				checks = append(checks, aiDir)
				cands = append(cands, resolvedGlobalCandidate{
					Label:     "WorkBuddy AI",
					Path:      joinOSPath(env.GOOS, aiDir, "skills"),
					Primary:   false,
					CheckDirs: []string{aiDir},
				})
			}
			return cands, checks
		},
	},
	{
		ID:                    "dsh",
		DisplayName:           "DSH",
		CoreMCPPreset:         true,
		EnvVars:               []string{"DSH_HOME"},
		Aliases:               []string{"dsh", "deepseek-harness", "deepseek harness", "dsh-desktop"},
		ProjectRelPaths:       []string{".dsh/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReservedNames:         []string{".system"},
		ReloadHint:            "Chokidar 文件监听实时生效",
		Notes:                 "严格单层扫描，自动跳过 .system 目录",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			dshHome := envOrHomeDir(env, "DSH_HOME", ".dsh")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "DSH",
					Path:      joinOSPath(env.GOOS, dshHome, "skills"),
					Primary:   true,
					CheckDirs: []string{dshHome},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "DSH (Universal ~/.agents)"))
			}
			return cands, []string{dshHome}
		},
	},
	{
		ID:                    "cline",
		DisplayName:           "Cline",
		CoreMCPPreset:         true,
		EnvVars:               []string{"CLINE_DIR"},
		Aliases:               []string{"cline", "cline-cli", "cline cli", "claude-dev"},
		ProjectRelPaths:       []string{".cline/skills", ".clinerules/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeCopy, // Cline 插件开关会直接改写 SKILL.md 写入 disabled: true，必须隔离副本
		MutatesSkillFiles:     true,
		ReloadHint:            "自动监听生效（Cline 开关会改写 SKILL.md，已强制受管副本防污染中央库）",
		Notes:                 "全局优先级高于项目级；严格单层扫描；强制受管副本防止反向污染共享源",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			clineDir := envOrHomeDir(env, "CLINE_DIR", ".cline")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Cline",
					Path:      joinOSPath(env.GOOS, clineDir, "skills"),
					Primary:   true,
					CheckDirs: []string{clineDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Cline (Universal ~/.agents)"))
			}
			return cands, []string{clineDir}
		},
	},
	{
		ID:                     "zed",
		DisplayName:            "Zed",
		CoreMCPPreset:          true,
		Aliases:                []string{"zed", "zed-editor", "zed editor"},
		ProjectRelPaths:        []string{UniversalProjectRelPath},
		ReadsUniversalGlobal:   true,
		ReadsUniversalProject:  true,
		UsesUniversalAsPrimary: true,
		MaxScanDepth:           1,
		DefaultDeployMode:      DeployModeAuto,
		ReloadHint:             "立即热重载（Zed 仅读取 ~/.agents/skills 与 .agents/skills）",
		Notes:                  "唯一路径：全局 ~/.agents/skills，项目 .agents/skills；严格扁平单层，全部技能元信息总预算 50 KB",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			checks := []string{
				appDataSub(env, "Zed"),
				joinOSPath(env.GOOS, configDirForOS(env), "zed"),
				homeSub(env, ".local", "share", "zed"),
			}
			if env.HomeDir == "" {
				return nil, checks
			}
			c := universalGlobalCandidate(env, env.HomeDir, true, "Zed (~/.agents/skills)")
			c.CheckDirs = checks
			return []resolvedGlobalCandidate{c}, checks
		},
	},

	// === 11 个扩展受监测编码代理 ===
	{
		ID:                    "copilot",
		DisplayName:           "GitHub Copilot",
		CoreMCPPreset:         false,
		EnvVars:               []string{"COPILOT_HOME"},
		Aliases:               []string{"copilot", "github-copilot", "github copilot", "copilot-cli", "gh-copilot"},
		ProjectRelPaths:       []string{".github/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "执行 /skills reload 或开启新会话生效",
		Notes:                 "支持 COPILOT_HOME 覆写；与 VS Code 共享 ~/.copilot/skills 与 .github/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			copilotHome := envOrHomeDir(env, "COPILOT_HOME", ".copilot")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "GitHub Copilot",
					Path:      joinOSPath(env.GOOS, copilotHome, "skills"),
					Primary:   true,
					CheckDirs: []string{copilotHome},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "GitHub Copilot (Universal ~/.agents)"))
			}
			return cands, []string{copilotHome}
		},
	},
	{
		ID:                    "omp",
		DisplayName:           "Oh My Pi",
		CoreMCPPreset:         false,
		Aliases:               []string{"omp", "oh-my-pi", "oh my pi"},
		ProjectRelPaths:       []string{".omp/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "执行 /reload 实时重载",
		Notes:                 "固定使用 ~/.omp/agent/skills，不读取 PI_CODING_AGENT_DIR 以避免与 pi 重叠",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			ompDir := homeSub(env, ".omp", "agent")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Oh My Pi",
					Path:      joinOSPath(env.GOOS, ompDir, "skills"),
					Primary:   true,
					CheckDirs: []string{ompDir, homeSub(env, ".omp")},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Oh My Pi (Universal ~/.agents)"))
			}
			return cands, []string{ompDir, homeSub(env, ".omp")}
		},
	},
	{
		ID:                    "qwen",
		DisplayName:           "Qwen Code",
		CoreMCPPreset:         false,
		Aliases:               []string{"qwen", "qwen-code", "qwen code", "qwen-cli", "qwen cli"},
		ProjectRelPaths:       []string{".qwen/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "开启新会话生效",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			qwenDir := homeSub(env, ".qwen")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Qwen Code",
					Path:      joinOSPath(env.GOOS, qwenDir, "skills"),
					Primary:   true,
					CheckDirs: []string{qwenDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Qwen Code (Universal ~/.agents)"))
			}
			return cands, []string{qwenDir}
		},
	},
	{
		ID:                    "openclaw",
		DisplayName:           "OpenClaw",
		CoreMCPPreset:         false,
		EnvVars:               []string{"OPENCLAW_STATE_DIR"},
		Aliases:               []string{"openclaw", "open-claw", "open claw", "clawdbot", "moltbot", "moldbot"},
		ProjectRelPaths:       []string{".openclaw/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "开启新会话或重载工作区生效",
		Notes:                 "支持 OPENCLAW_STATE_DIR 覆写默认 ~/.openclaw 目录",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			ocDir := envOrHomeDir(env, "OPENCLAW_STATE_DIR", ".openclaw")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "OpenClaw",
					Path:      joinOSPath(env.GOOS, ocDir, "skills"),
					Primary:   true,
					CheckDirs: []string{ocDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "OpenClaw (Universal ~/.agents)"))
			}
			return cands, []string{ocDir}
		},
	},
	{
		ID:                    "hermes",
		DisplayName:           "Hermes",
		CoreMCPPreset:         false,
		EnvVars:               []string{"HERMES_HOME"},
		Aliases:               []string{"hermes", "hermes-agent", "hermes agent"},
		ProjectRelPaths:       []string{".hermes/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeCopy, // Hermes 可能在可写目录内直接修改技能，默认受管副本防污染
		MutatesSkillFiles:     true,
		ReloadHint:            "开启新会话生效（Hermes 可能改写可写技能，已默认使用受管副本防污染）",
		Notes:                 "支持 HERMES_HOME 覆写默认 ~/.hermes 目录",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			hermesDir := envOrHomeDir(env, "HERMES_HOME", ".hermes")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Hermes",
					Path:      joinOSPath(env.GOOS, hermesDir, "skills"),
					Primary:   true,
					CheckDirs: []string{hermesDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Hermes (Universal ~/.agents)"))
			}
			return cands, []string{hermesDir}
		},
	},
	{
		ID:                    "roo",
		DisplayName:           "Roo Code",
		CoreMCPPreset:         false,
		Aliases:               []string{"roo", "roo-code", "roo code", "roo-cline", "roocode"},
		ProjectRelPaths:       []string{".roo/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "自动监听或重载编辑器窗口生效",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			rooDir := homeSub(env, ".roo")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Roo Code",
					Path:      joinOSPath(env.GOOS, rooDir, "skills"),
					Primary:   true,
					CheckDirs: []string{rooDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Roo Code (Universal ~/.agents)"))
			}
			return cands, []string{rooDir}
		},
	},
	{
		ID:                    "kilo",
		DisplayName:           "Kilo Code",
		CoreMCPPreset:         false,
		Aliases:               []string{"kilo", "kilo-code", "kilo code", "kilocode"},
		ProjectRelPaths:       []string{".kilocode/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "自动监听或重载编辑器窗口生效",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			kiloDir := homeSub(env, ".kilocode")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Kilo Code",
					Path:      joinOSPath(env.GOOS, kiloDir, "skills"),
					Primary:   true,
					CheckDirs: []string{kiloDir, homeSub(env, ".local", "share", "kilo")},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Kilo Code (Universal ~/.agents)"))
			}
			return cands, []string{kiloDir, homeSub(env, ".local", "share", "kilo")}
		},
	},
	{
		ID:                    "amp",
		DisplayName:           "Amp",
		CoreMCPPreset:         false,
		Aliases:               []string{"amp", "amp-code", "amp code", "sourcegraph-amp"},
		ProjectRelPaths:       []string{UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "开启新会话生效",
		Notes:                 "全局默认读取 ~/.config/agents/skills（Linux 遵循 XDG_CONFIG_HOME）与 ~/.agents/skills",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			cfgDir := configDirForOS(env)
			checks := []string{
				homeSub(env, ".local", "share", "amp"),
				joinOSPath(env.GOOS, cfgDir, "amp"),
			}
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Amp",
					Path:      joinOSPath(env.GOOS, cfgDir, "agents", "skills"),
					Primary:   true,
					CheckDirs: checks,
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Amp (Universal ~/.agents)"))
			}
			return cands, checks
		},
	},
	{
		ID:                    "droid",
		DisplayName:           "Droid",
		CoreMCPPreset:         false,
		Aliases:               []string{"droid", "factory", "factory-droid", "factory droid"},
		ProjectRelPaths:       []string{".factory/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "开启新会话生效",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			factoryDir := homeSub(env, ".factory")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Droid",
					Path:      joinOSPath(env.GOOS, factoryDir, "skills"),
					Primary:   true,
					CheckDirs: []string{factoryDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Droid (Universal ~/.agents)"))
			}
			return cands, []string{factoryDir}
		},
	},
	{
		ID:                    "goose",
		DisplayName:           "Goose",
		CoreMCPPreset:         false,
		Aliases:               []string{"goose", "block-goose", "block goose"},
		ProjectRelPaths:       []string{".goose/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "重启 Goose 会话生效",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			gooseCfgDir := joinOSPath(env.GOOS, configDirForOS(env), "goose")
			checks := []string{
				gooseCfgDir,
				homeSub(env, ".local", "share", "goose"),
				appDataSub(env, "Block", "goose"),
			}
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Goose",
					Path:      joinOSPath(env.GOOS, gooseCfgDir, "skills"),
					Primary:   true,
					CheckDirs: checks,
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Goose (Universal ~/.agents)"))
			}
			return cands, checks
		},
	},
	{
		ID:                    "grok",
		DisplayName:           "Grok",
		CoreMCPPreset:         false,
		EnvVars:               []string{"GROK_HOME"},
		Aliases:               []string{"grok", "grok-cli", "grok cli"},
		ProjectRelPaths:       []string{".grok/skills", UniversalProjectRelPath},
		ReadsUniversalGlobal:  true,
		ReadsUniversalProject: true,
		MaxScanDepth:          1,
		DefaultDeployMode:     DeployModeAuto,
		ReloadHint:            "开启新会话生效",
		Notes:                 "支持 GROK_HOME 覆写默认 ~/.grok 目录",
		globalResolver: func(env Env) ([]resolvedGlobalCandidate, []string) {
			grokDir := envOrHomeDir(env, "GROK_HOME", ".grok")
			cands := []resolvedGlobalCandidate{
				{
					Label:     "Grok",
					Path:      joinOSPath(env.GOOS, grokDir, "skills"),
					Primary:   true,
					CheckDirs: []string{grokDir},
				},
			}
			if env.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(env, env.HomeDir, false, "Grok (Universal ~/.agents)"))
			}
			return cands, []string{grokDir}
		},
	},
}

var (
	presetByID   map[string]SkillClientSpec
	aliasToCanon map[string]string
)

func init() {
	presetByID = make(map[string]SkillClientSpec, len(builtinSkillClientSpecs))
	aliasToCanon = make(map[string]string, len(builtinSkillClientSpecs)*6)
	for _, spec := range builtinSkillClientSpecs {
		presetByID[spec.ID] = spec
		aliasToCanon[strings.ToLower(spec.ID)] = spec.ID
		aliasToCanon[collapseClientAliasKey(spec.ID)] = spec.ID
		for _, alias := range spec.Aliases {
			low := strings.ToLower(strings.TrimSpace(alias))
			if low != "" {
				aliasToCanon[low] = spec.ID
			}
			collapsed := collapseClientAliasKey(alias)
			if collapsed != "" {
				aliasToCanon[collapsed] = spec.ID
			}
		}
	}
}

func cloneSkillClientSpec(s SkillClientSpec) SkillClientSpec {
	c := s
	if s.EnvVars != nil {
		c.EnvVars = append([]string(nil), s.EnvVars...)
	}
	if s.Aliases != nil {
		c.Aliases = append([]string(nil), s.Aliases...)
	}
	if s.ProjectRelPaths != nil {
		c.ProjectRelPaths = append([]string(nil), s.ProjectRelPaths...)
	}
	if s.ReservedNames != nil {
		c.ReservedNames = append([]string(nil), s.ReservedNames...)
	}
	return c
}

func collapseClientAliasKey(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	parts := strings.FieldsFunc(trimmed, func(r rune) bool {
		return unicode.IsSpace(r) || r == '_' || r == '-'
	})
	for i := range parts {
		parts[i] = strings.ToLower(parts[i])
	}
	return strings.Join(parts, "-")
}

// NormalizeClientID 校验并归一化代理标识（1..48 字符，仅 [a-z0-9-]，首尾不为 '-'）。
func NormalizeClientID(raw string) (string, bool) {
	s := strings.ToLower(strings.TrimSpace(raw))
	if len(s) == 0 || len(s) > 48 {
		return "", false
	}
	if s[0] == '-' || s[len(s)-1] == '-' {
		return "", false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
			return "", false
		}
	}
	return s, true
}

// ResolveClientID 将内置代理名称或别名解析为规范预设 ID（支持全部 30 个内置预设）。
func ResolveClientID(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", false
	}
	if id, ok := aliasToCanon[strings.ToLower(trimmed)]; ok {
		return id, true
	}
	if id, ok := aliasToCanon[collapseClientAliasKey(trimmed)]; ok {
		return id, true
	}
	return "", false
}

// AllPresets 返回全部 30 个内置代理技能预设副本。
func AllPresets() []SkillClientSpec {
	out := make([]SkillClientSpec, len(builtinSkillClientSpecs))
	for i, s := range builtinSkillClientSpecs {
		out[i] = cloneSkillClientSpec(s)
	}
	return out
}

// CoreMCPPresets 返回与 internal/mcpclients 对齐的 19 个核心预设副本。
func CoreMCPPresets() []SkillClientSpec {
	out := make([]SkillClientSpec, 0, len(CoreMCPPresetIDs))
	for _, s := range builtinSkillClientSpecs {
		if s.CoreMCPPreset {
			out = append(out, cloneSkillClientSpec(s))
		}
	}
	return out
}

// LookupPreset 按规范 ID 或别名查找内置代理预设。
func LookupPreset(raw string) (SkillClientSpec, bool) {
	id, ok := ResolveClientID(raw)
	if !ok {
		return SkillClientSpec{}, false
	}
	spec, exists := presetByID[id]
	if !exists {
		return SkillClientSpec{}, false
	}
	return cloneSkillClientSpec(spec), true
}

// ValidateCustomClientSpec 校验用户自定义代理配置并转换为标准 SkillClientSpec。
func ValidateCustomClientSpec(custom CustomSkillClientSpec, env Env) (SkillClientSpec, error) {
	id, ok := NormalizeClientID(custom.ID)
	if !ok {
		return SkillClientSpec{}, fmt.Errorf("%w: invalid custom client id %q", ErrInvalidPath, custom.ID)
	}
	if _, builtIn := ResolveClientID(id); builtIn {
		return SkillClientSpec{}, fmt.Errorf("%w: custom client id %q conflicts with built-in preset", ErrInvalidPath, id)
	}

	rawGlobal := strings.TrimSpace(custom.GlobalDir)
	if rawGlobal == "" {
		return SkillClientSpec{}, fmt.Errorf("%w: custom client %q requires global_dir", ErrInvalidPath, id)
	}
	if hasParentTraversal(rawGlobal) {
		return SkillClientSpec{}, fmt.Errorf("%w: custom client %q global_dir contains traversal", ErrPathTraversal, id)
	}

	nenv := env.normalized()
	expandedGlobal := expandUserPath(nenv, rawGlobal)
	if !isAbsoluteCrossPlatformPath(expandedGlobal) {
		return SkillClientSpec{}, fmt.Errorf("%w: custom client %q global_dir %q must be absolute or ~/ prefixed", ErrInvalidPath, id, rawGlobal)
	}

	var projRels []string
	if rel := strings.TrimSpace(custom.ProjectRelDir); rel != "" {
		cleanedRel, err := sanitizeRelativeDirPath(rel)
		if err != nil {
			return SkillClientSpec{}, fmt.Errorf("custom client %q project_rel_dir: %w", id, err)
		}
		projRels = append(projRels, cleanedRel)
	}
	if custom.ReadsUniversalProject {
		hasUni := false
		for _, r := range projRels {
			if r == UniversalProjectRelPath {
				hasUni = true
				break
			}
		}
		if !hasUni {
			projRels = append(projRels, UniversalProjectRelPath)
		}
	}

	display := strings.TrimSpace(custom.DisplayName)
	if display == "" {
		display = id
	}
	mode := normalizeDeployMode(custom.DefaultDeployMode)
	if mode == "" {
		mode = DeployModeAuto
	}
	depth := custom.MaxScanDepth
	if depth <= 0 {
		depth = 1
	}

	spec := SkillClientSpec{
		ID:                    id,
		DisplayName:           display,
		CoreMCPPreset:         false,
		Custom:                true,
		ProjectRelPaths:       projRels,
		ReadsUniversalGlobal:  custom.ReadsUniversalGlobal,
		ReadsUniversalProject: custom.ReadsUniversalProject,
		MaxScanDepth:          depth,
		DefaultDeployMode:     mode,
		ReloadHint:            strings.TrimSpace(custom.ReloadHint),
		Notes:                 strings.TrimSpace(custom.Notes),
		globalResolver: func(e Env) ([]resolvedGlobalCandidate, []string) {
			gPath := expandUserPath(e, rawGlobal)
			cands := []resolvedGlobalCandidate{
				{
					Label:       display,
					Path:        gPath,
					Primary:     true,
					CheckDirs:   []string{gPath},
					ForceOrigin: OriginCustom,
				},
			}
			if custom.ReadsUniversalGlobal && e.HomeDir != "" {
				cands = append(cands, universalGlobalCandidate(e, e.HomeDir, false, display+" (Universal ~/.agents)"))
			}
			return cands, []string{gPath}
		},
	}
	return spec, nil
}

// AllSpecs 返回全部内置预设与 Env.CustomClients 中合法自定义代理的合并列表。
func AllSpecs(env Env) []SkillClientSpec {
	nenv := env.normalized()
	out := AllPresets()
	seenCustom := make(map[string]struct{}, len(nenv.CustomClients))
	for _, c := range nenv.CustomClients {
		spec, err := ValidateCustomClientSpec(c, nenv)
		if err != nil {
			continue
		}
		if _, dup := seenCustom[spec.ID]; dup {
			continue
		}
		seenCustom[spec.ID] = struct{}{}
		out = append(out, spec)
	}
	return out
}

// LookupSpec 同时支持查找内置预设（含别名）与 Env.CustomClients 中的自定义代理。
func LookupSpec(env Env, raw string) (SkillClientSpec, bool) {
	if spec, ok := LookupPreset(raw); ok {
		return spec, true
	}
	nenv := env.normalized()
	wantID, ok := NormalizeClientID(raw)
	if !ok {
		return SkillClientSpec{}, false
	}
	for _, c := range nenv.CustomClients {
		spec, err := ValidateCustomClientSpec(c, nenv)
		if err == nil && spec.ID == wantID {
			return spec, true
		}
	}
	return SkillClientSpec{}, false
}

func normalizeDeployMode(mode DeployMode) DeployMode {
	switch DeployMode(strings.ToLower(strings.TrimSpace(string(mode)))) {
	case DeployModeAuto:
		return DeployModeAuto
	case DeployModeSymlink:
		return DeployModeSymlink
	case DeployModeJunction:
		return DeployModeJunction
	case DeployModeCopy:
		return DeployModeCopy
	default:
		return ""
	}
}

// EffectiveDeployMode 计算某代理在给定作用域与跨界条件下的最终生效分发策略。
// 规则：
// 1. 跨文件系统边界（如 Windows 访问 WSL UNC 路径）无条件强制 copy；
// 2. 非跨界场景若显式指定非 auto 覆盖策略，则使用覆盖策略；
// 3. 否则采用代理声明的 DefaultDeployMode（项目作用域优先读取 ProjectDeployMode）。
func EffectiveDeployMode(spec SkillClientSpec, scope Scope, crossBoundary bool, override DeployMode) DeployMode {
	if crossBoundary {
		return DeployModeCopy
	}
	if ov := normalizeDeployMode(override); ov != "" && ov != DeployModeAuto {
		return ov
	}
	if scope == ScopeProject && spec.ProjectDeployMode != "" {
		if m := normalizeDeployMode(spec.ProjectDeployMode); m != "" {
			return m
		}
	}
	if m := normalizeDeployMode(spec.DefaultDeployMode); m != "" {
		return m
	}
	return DeployModeAuto
}

// DeployFallbackChain 返回执行单技能投影时的跨平台降级尝试顺序：
// - 跨界或强制 copy -> [copy]
// - auto @ Unix -> [symlink]
// - auto @ Windows -> [symlink, junction, copy]
func DeployFallbackChain(mode DeployMode, goos string, crossBoundary bool) []DeployMode {
	if crossBoundary {
		return []DeployMode{DeployModeCopy}
	}
	g := strings.ToLower(strings.TrimSpace(goos))
	switch normalizeDeployMode(mode) {
	case DeployModeCopy:
		return []DeployMode{DeployModeCopy}
	case DeployModeSymlink:
		return []DeployMode{DeployModeSymlink}
	case DeployModeJunction:
		if g == "windows" {
			return []DeployMode{DeployModeJunction, DeployModeCopy}
		}
		return []DeployMode{DeployModeSymlink}
	default:
		if g == "windows" {
			return []DeployMode{DeployModeSymlink, DeployModeJunction, DeployModeCopy}
		}
		return []DeployMode{DeployModeSymlink}
	}
}

func anyDirExists(dirs []string) bool {
	for _, d := range dirs {
		if dirExists(d) {
			return true
		}
	}
	return false
}

// CandidateGlobalTargets 解析指定代理在目标环境下的全部原生（或自定义）全局技能根目录。
func CandidateGlobalTargets(clientID string, env Env) ([]SkillTargetRoot, error) {
	nenv := env.normalized()
	spec, ok := LookupSpec(nenv, clientID)
	if !ok {
		return nil, fmt.Errorf("unknown skill client: %q", clientID)
	}
	if spec.globalResolver == nil {
		return nil, fmt.Errorf("skill client %q has no global path resolver", spec.ID)
	}

	cands, clientCheckDirs := spec.globalResolver(nenv)
	if len(cands) == 0 {
		return nil, fmt.Errorf("cannot resolve global skill directories for client %q", spec.ID)
	}

	clientInstalled := anyDirExists(clientCheckDirs)
	out := make([]SkillTargetRoot, 0, len(cands))
	seen := make(map[string]struct{}, len(cands))
	for _, c := range cands {
		p := strings.TrimSpace(c.Path)
		if p == "" {
			continue
		}
		dedupeKey := normalizeComparePath(p, nenv.GOOS)
		if _, dup := seen[dedupeKey]; dup {
			continue
		}
		seen[dedupeKey] = struct{}{}

		exists := dirExists(p)
		crossBoundary := IsCrossBoundaryWSLPath(p)
		origin := OriginNative
		if c.ForceOrigin != "" {
			origin = c.ForceOrigin
		} else if crossBoundary {
			origin = OriginWSL
		}

		installed := clientInstalled
		if !c.Universal {
			if exists || anyDirExists(c.CheckDirs) {
				installed = true
			}
		} else if len(c.CheckDirs) > 0 && anyDirExists(c.CheckDirs) {
			installed = true
		}

		depth := spec.MaxScanDepth
		if depth <= 0 {
			depth = 1
		}

		target := SkillTargetRoot{
			ClientID:      spec.ID,
			DisplayName:   spec.DisplayName,
			Label:         c.Label,
			Path:          p,
			CanonicalPath: canonicalDirKey(p, nenv.GOOS),
			Scope:         ScopeGlobal,
			Origin:        origin,
			Primary:       c.Primary,
			Universal:     c.Universal,
			CrossBoundary: crossBoundary,
			EffectiveMode: EffectiveDeployMode(spec, ScopeGlobal, crossBoundary, ""),
			Exists:        exists,
			Installed:     installed,
			MaxScanDepth:  depth,
		}
		if crossBoundary {
			if wh, ok := ParseWSLHomePath(p); ok {
				target.WSLDistro = wh.Distro
				target.WSLUser = wh.User
			}
		}
		out = append(out, target)
	}
	return out, nil
}

// CandidateGlobalPaths 返回指定代理的全局候选技能目录路径列表。
func CandidateGlobalPaths(clientID string, env Env) ([]string, error) {
	targets, err := CandidateGlobalTargets(clientID, env)
	if err != nil {
		return nil, err
	}
	paths := make([]string, 0, len(targets))
	for _, t := range targets {
		paths = append(paths, t.Path)
	}
	return paths, nil
}

// PrimaryGlobalTarget 返回指定代理的首选主部署全局技能目录。
func PrimaryGlobalTarget(clientID string, env Env) (SkillTargetRoot, error) {
	targets, err := CandidateGlobalTargets(clientID, env)
	if err != nil {
		return SkillTargetRoot{}, err
	}
	for _, t := range targets {
		if t.Primary {
			return t, nil
		}
	}
	if len(targets) == 0 {
		return SkillTargetRoot{}, fmt.Errorf("no global skill root resolved for client %q", clientID)
	}
	return targets[0], nil
}

// CandidateProjectTargets 解析指定代理在单个注册逻辑项目下的全部项目级技能目录。
func CandidateProjectTargets(clientID string, binding ProjectBinding, env Env) ([]SkillTargetRoot, error) {
	nenv := env.normalized()
	spec, ok := LookupSpec(nenv, clientID)
	if !ok {
		return nil, fmt.Errorf("unknown skill client: %q", clientID)
	}
	rootPath, err := validateProjectBindingRoot(binding.RootPath)
	if err != nil {
		return nil, err
	}
	if len(spec.ProjectRelPaths) == 0 {
		return nil, nil
	}

	crossBoundary := IsCrossBoundaryWSLPath(rootPath)
	depth := spec.MaxScanDepth
	if depth <= 0 {
		depth = 1
	}

	projLabel := strings.TrimSpace(binding.Name)
	if projLabel == "" {
		projLabel = strings.TrimSpace(binding.ProjectID)
	}
	if projLabel == "" {
		projLabel = osPathBase(rootPath)
	}

	out := make([]SkillTargetRoot, 0, len(spec.ProjectRelPaths))
	seen := make(map[string]struct{}, len(spec.ProjectRelPaths))
	for idx, rel := range spec.ProjectRelPaths {
		segs := strings.Split(strings.Trim(rel, "/"), "/")
		fullPath := joinOSPath(nenv.GOOS, rootPath, segs...)
		key := normalizeComparePath(fullPath, nenv.GOOS)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}

		isUni := rel == UniversalProjectRelPath
		exists := dirExists(fullPath)
		label := fmt.Sprintf("%s (Project: %s)", spec.DisplayName, projLabel)
		if isUni && idx > 0 {
			label = fmt.Sprintf("%s (Project %s: .agents)", spec.DisplayName, projLabel)
		}
		target := SkillTargetRoot{
			ClientID:      spec.ID,
			DisplayName:   spec.DisplayName,
			Label:         label,
			Path:          fullPath,
			CanonicalPath: canonicalDirKey(fullPath, nenv.GOOS),
			Scope:         ScopeProject,
			Origin:        OriginProject,
			Primary:       idx == 0,
			Universal:     isUni,
			CrossBoundary: crossBoundary,
			EffectiveMode: EffectiveDeployMode(spec, ScopeProject, crossBoundary, ""),
			ProjectID:     strings.TrimSpace(binding.ProjectID),
			ProjectRoot:   rootPath,
			Exists:        exists,
			Installed:     exists || dirExists(rootPath),
			MaxScanDepth:  depth,
		}
		if crossBoundary {
			if wh, ok := ParseWSLHomePath(rootPath); ok {
				target.WSLDistro = wh.Distro
				target.WSLUser = wh.User
			}
		}
		out = append(out, target)
	}
	return out, nil
}

func isAbsoluteCrossPlatformPath(p string) bool {
	if strings.TrimSpace(p) == "" {
		return false
	}
	if filepath.IsAbs(p) || strings.HasPrefix(p, "/") || strings.HasPrefix(p, `\\`) {
		return true
	}
	if len(p) >= 3 && isASCIIAlpha(p[0]) && p[1] == ':' && (p[2] == '\\' || p[2] == '/') {
		return true
	}
	return false
}

func sanitizeRelativeDirPath(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", fmt.Errorf("%w: empty relative path", ErrInvalidPath)
	}
	if hasParentTraversal(s) {
		return "", fmt.Errorf("%w: %q", ErrPathTraversal, raw)
	}
	if isAbsoluteCrossPlatformPath(s) || strings.HasPrefix(s, `\`) || (len(s) >= 2 && isASCIIAlpha(s[0]) && s[1] == ':') {
		return "", fmt.Errorf("%w: relative path cannot be absolute: %q", ErrInvalidPath, raw)
	}
	norm := strings.Trim(normalizeSlashPath(s), "/")
	if norm == "" || norm == "." {
		return "", fmt.Errorf("%w: invalid relative path %q", ErrInvalidPath, raw)
	}
	return norm, nil
}
