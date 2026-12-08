package mcpclients

import (
	"fmt"
	"strings"
	"unicode"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// BaseKind 表示客户端配置文件的基准目录类型。
type BaseKind string

const (
	BaseHome    BaseKind = "home"
	BaseAppData BaseKind = "app_data"
)

// Dialect 表示写入客户端配置文件的 7 种 MCP 网关条目方言。
type Dialect string

const (
	DialectTypeHttpUrl    Dialect = "type_http_url"
	DialectBareUrl        Dialect = "bare_url"
	DialectServerUrl      Dialect = "server_url"
	DialectHttpUrl        Dialect = "http_url"
	DialectOpenCodeRemote Dialect = "opencode_remote"
	DialectKimiHttp       Dialect = "kimi_http"
	DialectCodexToml      Dialect = "codex_toml"
)

// ClientSpec 描述一个预设客户端的配置路径、容器结构、写入方言与别名集合。
type ClientSpec struct {
	ID            string
	DisplayName   string
	Format        string
	Supported     bool
	Base          BaseKind
	RelPath       []string
	ContainerPath []string
	Dialect       Dialect
	Aliases       []string
	InstallCheck  []string // 相对 Base 目录的客户端主目录路径，用于检测是否已安装
}

// ClientTarget 表示某个客户端的一个候选配置文件目标。
type ClientTarget struct {
	Label string
	Path  string
}

var supportedClientSpecs = []ClientSpec{
	{
		ID:            "claude-code",
		DisplayName:   "Claude Code",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".claude.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"claude-code", "claude code", "claude", "cc"},
		InstallCheck:  []string{".claude"},
	},
	{
		ID:            "codex",
		DisplayName:   "Codex",
		Format:        apitypes.MCPClientFormatTOML,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".codex", "config.toml"},
		ContainerPath: []string{"mcp_servers"},
		Dialect:       DialectCodexToml,
		Aliases:       []string{"codex", "codex-mcp-client", "openai-codex", "openai codex"},
		InstallCheck:  []string{".codex"},
	},
	{
		ID:            "cursor",
		DisplayName:   "Cursor",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".cursor", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectBareUrl,
		Aliases:       []string{"cursor", "cursor-agent", "cursor-local", "cursor-cli", "cursor cli", "cursor-vscode"},
		InstallCheck:  []string{".cursor"},
	},
	{
		ID:            "antigravity",
		DisplayName:   "Antigravity",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".gemini", "config", "mcp_config.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectServerUrl,
		Aliases:       []string{"antigravity", "antigravity-app", "antigravity-agent", "antigravity-cli", "agy"},
		InstallCheck:  []string{".gemini", "config"},
	},
	{
		ID:            "windsurf",
		DisplayName:   "Windsurf",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".codeium", "windsurf", "mcp_config.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectServerUrl,
		Aliases:       []string{"windsurf", "windsurf-ide", "codeium-windsurf"},
		InstallCheck:  []string{".codeium", "windsurf"},
	},
	{
		ID:            "vscode",
		DisplayName:   "VS Code",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseAppData,
		RelPath:       []string{"Code", "User", "mcp.json"},
		ContainerPath: []string{"servers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"vscode", "vs-code", "vs code", "visual-studio-code", "visual studio code"},
		InstallCheck:  []string{"Code"},
	},
	{
		ID:            "opencode",
		DisplayName:   "OpenCode",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".config", "opencode", "opencode.json"},
		ContainerPath: []string{"mcp"},
		Dialect:       DialectOpenCodeRemote,
		Aliases:       []string{"opencode", "open-code", "open code"},
		InstallCheck:  []string{".config", "opencode"},
	},
	{
		ID:            "gemini-cli",
		DisplayName:   "Gemini CLI",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".gemini", "settings.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectHttpUrl,
		Aliases:       []string{"gemini-cli", "gemini cli", "gemini"},
		InstallCheck:  []string{".gemini"},
	},
	{
		ID:            "kimi",
		DisplayName:   "Kimi",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".kimi-code", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectKimiHttp,
		Aliases:       []string{"kimi", "kimi-code", "kimi code", "kimi-cli", "kimi cli"},
		InstallCheck:  []string{".kimi-code"},
	},
	{
		ID:            "kiro-cli",
		DisplayName:   "Kiro CLI",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".kiro", "settings", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"kiro-cli", "kiro cli", "kiro", "kiro-ide", "kiro ide"},
		InstallCheck:  []string{".kiro"},
	},
	{
		ID:            "pi",
		DisplayName:   "pi",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".pi", "agent", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectBareUrl,
		Aliases:       []string{"pi", "pi-mcp-adapter", "pi-desktop"},
		InstallCheck:  []string{".pi"},
	},
	{
		ID:            "trae",
		DisplayName:   "Trae",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseAppData,
		RelPath:       []string{"Trae", "User", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectBareUrl,
		Aliases:       []string{"trae", "trae-ide", "trae ide", "trae-cn", "trae cn"},
		InstallCheck:  []string{"Trae"},
	},
	{
		ID:            "qoder",
		DisplayName:   "Qoder",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".qoder", "settings.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"qoder", "qoder-cli", "qoder cli", "qodercli", "qoder-cn"},
		InstallCheck:  []string{".qoder"},
	},
	{
		ID:            "zcode",
		DisplayName:   "ZCode",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".zcode", "cli", "config.json"},
		ContainerPath: []string{"mcp", "servers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"zcode", "z-code", "z code"},
		InstallCheck:  []string{".zcode"},
	},
	{
		ID:            "codebuddy",
		DisplayName:   "CodeBuddy",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".codebuddy", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"codebuddy", "code-buddy", "code buddy", "codebuddy-ai", "codebuddy-cli", "codebuddy cli"},
		InstallCheck:  []string{".codebuddy"},
	},
	{
		ID:            "workbuddy",
		DisplayName:   "WorkBuddy",
		Format:        apitypes.MCPClientFormatJSON,
		Supported:     true,
		Base:          BaseHome,
		RelPath:       []string{".workbuddy", "mcp.json"},
		ContainerPath: []string{"mcpServers"},
		Dialect:       DialectTypeHttpUrl,
		Aliases:       []string{"workbuddy", "workbuddy-ai", "work-buddy", "work buddy", "workbuddy ai", "workbuddyai", "workbuddy-intl"},
		InstallCheck:  []string{".workbuddy"},
	},
}

// 仅用于可见性/别名归一化的客户端预设（不支持自动写入）。
var unsupportedClientSpecs = []ClientSpec{
	{
		ID:          "dsh",
		DisplayName: "DSH",
		Format:      apitypes.MCPClientFormatJSON,
		Supported:   false,
		Aliases:     []string{"dsh", "deepseek-harness", "deepseek harness", "dsh-desktop"},
	},
	{
		ID:          "cline",
		DisplayName: "Cline",
		Format:      apitypes.MCPClientFormatJSON,
		Supported:   false,
		Aliases:     []string{"cline", "cline-cli", "cline cli", "claude-dev"},
	},
	{
		ID:          "zed",
		DisplayName: "Zed",
		Format:      apitypes.MCPClientFormatJSON,
		Supported:   false,
		Aliases:     []string{"zed", "zed-editor", "zed editor"},
	},
}

var (
	presetByID   map[string]ClientSpec
	aliasToCanon map[string]string
)

func init() {
	presetByID = make(map[string]ClientSpec, len(supportedClientSpecs)+len(unsupportedClientSpecs))
	aliasToCanon = make(map[string]string, 128)
	register := func(specs []ClientSpec) {
		for _, spec := range specs {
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
	register(supportedClientSpecs)
	register(unsupportedClientSpecs)
}

// SupportedPresets 返回全部 16 个支持一键接入的预设客户端规范副本。
func SupportedPresets() []ClientSpec {
	out := make([]ClientSpec, len(supportedClientSpecs))
	for i, s := range supportedClientSpecs {
		out[i] = cloneClientSpec(s)
	}
	return out
}

// AllPresets 返回 16 个支持接入预设 + 3 个仅可见性预设的完整列表。
func AllPresets() []ClientSpec {
	out := make([]ClientSpec, 0, len(supportedClientSpecs)+len(unsupportedClientSpecs))
	for _, s := range supportedClientSpecs {
		out = append(out, cloneClientSpec(s))
	}
	for _, s := range unsupportedClientSpecs {
		out = append(out, cloneClientSpec(s))
	}
	return out
}

func cloneClientSpec(s ClientSpec) ClientSpec {
	c := s
	if s.RelPath != nil {
		c.RelPath = append([]string(nil), s.RelPath...)
	}
	if s.ContainerPath != nil {
		c.ContainerPath = append([]string(nil), s.ContainerPath...)
	}
	if s.Aliases != nil {
		c.Aliases = append([]string(nil), s.Aliases...)
	}
	if s.InstallCheck != nil {
		c.InstallCheck = append([]string(nil), s.InstallCheck...)
	}
	return c
}

// collapseClientAliasKey 将空白、下划线与短横线统一折叠为单个短横线并转小写。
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

// ResolvePresetClientID 将客户端名称或别名解析为规范预设 ID（支持全部 19 个预设）。
func ResolvePresetClientID(raw string) (string, bool) {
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

// LookupPreset 按规范 ID 或别名查找客户端规范。
func LookupPreset(raw string) (ClientSpec, bool) {
	id, ok := ResolvePresetClientID(raw)
	if !ok {
		return ClientSpec{}, false
	}
	spec, exists := presetByID[id]
	if !exists {
		return ClientSpec{}, false
	}
	return cloneClientSpec(spec), true
}

// NormalizeVisibilityAgentID 归一化客户端可见性规则中的代理标识。
func NormalizeVisibilityAgentID(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.EqualFold(trimmed, "unknown") || strings.EqualFold(trimmed, "default") {
		return "unknown"
	}
	if id, ok := ResolvePresetClientID(trimmed); ok {
		return id
	}
	return strings.ToLower(trimmed)
}

// NormalizeClientKind 校验并规范化 client_kind（1..32 字符，仅 [a-z0-9-]，首尾不为 '-'）。
func NormalizeClientKind(raw string) (string, bool) {
	s := strings.ToLower(strings.TrimSpace(raw))
	if len(s) == 0 || len(s) > 32 {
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

func (s ClientSpec) baseDir(env Env) string {
	if s.Base == BaseAppData {
		return env.AppDataDir
	}
	return env.HomeDir
}

// CandidateTargets 返回指定客户端在目标环境下的全部用户级候选配置文件目标。
// 对 Trae 自动应用 Trae CN 规则（Windows 恒定包含，Linux/macOS 在目录或文件存在时追加）。
func CandidateTargets(clientID string, env Env) ([]ClientTarget, error) {
	spec, ok := LookupPreset(clientID)
	if !ok {
		return nil, fmt.Errorf("unknown client preset: %q", clientID)
	}
	if !spec.Supported {
		return nil, nil
	}
	nenv := env.normalized()
	base := spec.baseDir(nenv)
	if strings.TrimSpace(base) == "" {
		return nil, fmt.Errorf("cannot resolve base directory for client %q", spec.ID)
	}

	primary := joinOSPath(nenv.GOOS, base, spec.RelPath...)
	targets := []ClientTarget{
		{
			Label: spec.DisplayName + " (User)",
			Path:  primary,
		},
	}

	if spec.ID == "trae" {
		cnDir := joinOSPath(nenv.GOOS, base, "Trae CN")
		cnPath := joinOSPath(nenv.GOOS, cnDir, "User", "mcp.json")
		if nenv.GOOS == "windows" || pathExists(cnPath) || pathExists(cnDir) {
			targets = append(targets, ClientTarget{
				Label: "Trae CN (User)",
				Path:  cnPath,
			})
		}
	}
	return targets, nil
}

// CandidatePaths 返回指定客户端在目标环境下的候选配置文件路径列表。
func CandidatePaths(clientID string, env Env) ([]string, error) {
	targets, err := CandidateTargets(clientID, env)
	if err != nil {
		return nil, err
	}
	paths := make([]string, 0, len(targets))
	for _, t := range targets {
		paths = append(paths, t.Path)
	}
	return paths, nil
}

// ResolveWhitelistedPath 校验并返回允许操作的客户端配置文件路径，拒绝任意未在白名单内的路径或穿越路径。
func ResolveWhitelistedPath(clientID, requestedPath string, env Env) (ClientSpec, string, error) {
	spec, ok := LookupPreset(clientID)
	if !ok {
		return ClientSpec{}, "", fmt.Errorf("unknown client preset: %q", clientID)
	}
	if !spec.Supported {
		return spec, "", fmt.Errorf("client %q does not support automatic config setup", spec.ID)
	}

	nenv := env.normalized()
	candidates, err := CandidatePaths(spec.ID, nenv)
	if err != nil {
		return spec, "", err
	}
	if len(candidates) == 0 {
		return spec, "", fmt.Errorf("no candidate config paths resolved for client %q", spec.ID)
	}

	req := strings.TrimSpace(requestedPath)
	if req == "" {
		for _, c := range candidates {
			if isRegularFileExists(c) {
				return spec, c, nil
			}
		}
		return spec, candidates[0], nil
	}

	if hasParentTraversal(req) {
		return spec, "", fmt.Errorf("invalid target_path %q: path traversal not allowed", requestedPath)
	}
	normReq := normalizeComparePath(req, nenv.GOOS)
	for _, c := range candidates {
		if normalizeComparePath(c, nenv.GOOS) == normReq {
			return spec, c, nil
		}
	}
	return spec, "", fmt.Errorf("target_path %q is not in allowlist for client %q", requestedPath, spec.ID)
}

func isClientInstalled(spec ClientSpec, env Env, targets []ClientTarget) bool {
	for _, t := range targets {
		if isRegularFileExists(t.Path) {
			return true
		}
	}
	base := spec.baseDir(env)
	if base == "" {
		return false
	}
	if len(spec.InstallCheck) > 0 {
		checkPath := joinOSPath(env.GOOS, base, spec.InstallCheck...)
		if dirExists(checkPath) {
			return true
		}
	}
	if spec.ID == "trae" {
		cnDir := joinOSPath(env.GOOS, base, "Trae CN")
		if dirExists(cnDir) {
			return true
		}
	}
	return false
}
