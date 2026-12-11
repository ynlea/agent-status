package mcp

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	entryTokenPrefix = "qy_ent_"
	fallbackTokenID  = "local-default"
)

// CompiledEntryToken 保存用于常量时间校验的入口令牌快照。
type CompiledEntryToken struct {
	Meta apitypes.MCPEntryToken
	Raw  string
	Hash [32]byte
}

// CompileEntryTokens 预计算所有可用入口令牌的 SHA-256 摘要，供常量时间鉴权使用。
func CompileEntryTokens(tokens []apitypes.MCPEntryToken) []CompiledEntryToken {
	out := make([]CompiledEntryToken, 0, len(tokens))
	for _, tok := range tokens {
		raw := strings.TrimSpace(tok.Token)
		if raw == "" {
			continue
		}
		meta := tok
		meta.Token = ""
		if meta.TokenSuffix == "" {
			meta.TokenSuffix = FormatTokenSuffix(raw)
		}
		out = append(out, CompiledEntryToken{
			Meta: meta,
			Raw:  raw,
			Hash: sha256.Sum256([]byte(raw)),
		})
	}
	return out
}

// GenerateEntryToken 生成格式为 qy_ent_<32hex> 的 128 位随机入口令牌。
func GenerateEntryToken() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate entry token: %w", err)
	}
	return entryTokenPrefix + hex.EncodeToString(raw[:]), nil
}

// FormatTokenSuffix 返回用于展示的令牌尾码（···xxxx）。
func FormatTokenSuffix(token string) string {
	t := strings.TrimSpace(token)
	if len(t) <= 4 {
		return "····"
	}
	return "···" + t[len(t)-4:]
}

// MatchEntryToken 对所有已配置入口令牌执行全量常量时间哈希比对（不提前退出）。
func MatchEntryToken(tokens []CompiledEntryToken, candidate string) (*CompiledEntryToken, bool) {
	cand := strings.TrimSpace(candidate)
	if cand == "" || len(tokens) == 0 {
		return nil, false
	}
	candHash := sha256.Sum256([]byte(cand))
	matchedIdx := -1
	for i := range tokens {
		if subtle.ConstantTimeCompare(tokens[i].Hash[:], candHash[:]) == 1 {
			if matchedIdx == -1 {
				matchedIdx = i
			}
		}
	}
	if matchedIdx < 0 {
		return nil, false
	}
	matched := tokens[matchedIdx]
	return &matched, true
}

// fallbackTokenFile 是首次离线启动时在本地落盘的兜底默认入口令牌结构。
type fallbackTokenFile struct {
	Token apitypes.MCPEntryToken `json:"token"`
}

// LoadOrCreateFallbackToken 加载或自动生成本地默认入口令牌并原子落盘（权限 0600）。
// 若 path 为空，则仅在内存中生成临时默认令牌。
func LoadOrCreateFallbackToken(path string) (apitypes.MCPEntryToken, error) {
	if strings.TrimSpace(path) != "" {
		if data, err := os.ReadFile(path); err == nil {
			var doc fallbackTokenFile
			if err := json.Unmarshal(data, &doc); err == nil && strings.TrimSpace(doc.Token.Token) != "" {
				if doc.Token.ID == "" {
					doc.Token.ID = fallbackTokenID
				}
				if doc.Token.Name == "" {
					doc.Token.Name = "default"
				}
				if doc.Token.TokenSuffix == "" {
					doc.Token.TokenSuffix = FormatTokenSuffix(doc.Token.Token)
				}
				doc.Token.IsDefault = true
				return doc.Token, nil
			}
		}
	}

	raw, err := GenerateEntryToken()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	now := time.Now().UTC()
	tok := apitypes.MCPEntryToken{
		ID:          fallbackTokenID,
		Name:        "default",
		Token:       raw,
		TokenSuffix: FormatTokenSuffix(raw),
		IsDefault:   true,
		CreatedAt:   now,
		UpdatedAt:   now,
	}

	if strings.TrimSpace(path) != "" {
		if err := writeFileAtomic0600(path, fallbackTokenFile{Token: tok}); err != nil {
			return tok, err
		}
	}
	return tok, nil
}

func writeFileAtomic0600(path string, v any) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	tmp := fmt.Sprintf("%s.tmp.%d", path, time.Now().UnixNano())
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	if err := os.Chmod(tmp, 0o600); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

// ---- 客户端别名、身份标识与可见性规则 ----

var presetClientAliasTable = map[string][]string{
	"claude-code": {"claude-code", "claude code", "claude", "cc"},
	"codex":       {"codex", "codex-mcp-client", "openai-codex", "openai codex"},
	"cursor":      {"cursor", "cursor-agent", "cursor-local", "cursor-cli", "cursor cli", "cursor-vscode"},
	"antigravity": {"antigravity", "antigravity-app", "antigravity-agent", "antigravity-cli", "antigravity-client", "agy"},
	"windsurf":    {"windsurf", "windsurf-ide", "codeium-windsurf"},
	"vscode":      {"vscode", "vs-code", "vs code", "visual-studio-code", "visual studio code"},
	"opencode":    {"opencode", "open-code", "open code"},
	"gemini-cli":  {"gemini-cli", "gemini cli", "gemini"},
	"kimi":        {"kimi", "kimi-code", "kimi code", "kimi-cli", "kimi cli"},
	"kiro-cli":    {"kiro-cli", "kiro cli", "kiro", "kiro-ide", "kiro ide"},
	"pi":          {"pi", "pi-mcp-adapter", "pi-desktop"},
	"trae":        {"trae", "trae-ide", "trae ide", "trae-cn", "trae cn"},
	"qoder":       {"qoder", "qoder-cli", "qoder cli", "qodercli", "qoder-cn"},
	"zcode":       {"zcode", "z-code", "z code"},
	"codebuddy":   {"codebuddy", "code-buddy", "code buddy", "codebuddy-ai", "codebuddy-cli", "codebuddy cli"},
	"workbuddy":   {"workbuddy", "workbuddy-ai", "work-buddy", "work buddy", "workbuddy ai", "workbuddyai", "workbuddy-intl"},
	// 仅可见性支持的预设客户端
	"dsh":   {"dsh", "deepseek-harness", "deepseek harness", "dsh-desktop"},
	"cline": {"cline", "cline-cli", "cline cli", "claude-dev"},
	"zed":   {"zed", "zed-editor", "zed editor"},
}

var presetClientLookup map[string]string

func init() {
	presetClientLookup = make(map[string]string, 128)
	for canonical, aliases := range presetClientAliasTable {
		presetClientLookup[strings.ToLower(canonical)] = canonical
		presetClientLookup[CollapseClientAliasKey(canonical)] = canonical
		for _, a := range aliases {
			presetClientLookup[strings.ToLower(strings.TrimSpace(a))] = canonical
			presetClientLookup[CollapseClientAliasKey(a)] = canonical
		}
	}
}

// CollapseClientAliasKey 按空白、下划线和连字符切分并小写折叠为短横线拼接形式。
func CollapseClientAliasKey(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	parts := strings.FieldsFunc(trimmed, func(r rune) bool {
		return unicode.IsSpace(r) || r == '_' || r == '-'
	})
	if len(parts) == 0 {
		return ""
	}
	for i := range parts {
		parts[i] = strings.ToLower(parts[i])
	}
	return strings.Join(parts, "-")
}

// ResolvePresetClientID 将客户端别名解析为规范预设 ID（支持全部 16 个接入预设及 3 个可见性预设）。
func ResolvePresetClientID(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", false
	}
	if id, ok := presetClientLookup[strings.ToLower(trimmed)]; ok {
		return id, true
	}
	if id, ok := presetClientLookup[CollapseClientAliasKey(trimmed)]; ok {
		return id, true
	}
	return "", false
}

// NormalizeVisibilityAgentID 规范化用于可见性与工具覆写匹配的客户端标识。
func NormalizeVisibilityAgentID(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "unknown"
	}
	lower := strings.ToLower(trimmed)
	if lower == "unknown" || lower == "default" {
		return "unknown"
	}
	if canonical, ok := ResolvePresetClientID(trimmed); ok {
		return canonical
	}
	return lower
}

// NormalizeClientKind 校验并规范化 client_kind（1..32 字符，仅允许 [a-z0-9-] 且首尾不能为 -）。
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

// ResolveClientIdentity 按优先级计算展示用会话身份（bound_agent > 非默认 token_name > clientInfo.name > "default"）。
func ResolveClientIdentity(boundAgent, tokenName, clientInfoName string) string {
	if s := strings.TrimSpace(boundAgent); s != "" {
		return s
	}
	if s := strings.TrimSpace(tokenName); s != "" && !strings.EqualFold(s, "default") {
		return s
	}
	if s := strings.TrimSpace(clientInfoName); s != "" {
		return s
	}
	return "default"
}

// ResolveClientVisibilityID 按优先级计算可见性与覆写匹配的规范客户端 ID：
// client_kind > bound_agent > token_name > clientInfo.name > "unknown"。
func ResolveClientVisibilityID(clientKind, boundAgent, tokenName, clientInfoName string) string {
	candidates := []string{clientKind, boundAgent, tokenName, clientInfoName}
	for _, raw := range candidates {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		lower := strings.ToLower(trimmed)
		if lower == "default" || lower == "unknown" {
			continue
		}
		return NormalizeVisibilityAgentID(trimmed)
	}
	return "unknown"
}

// CanonicalMonitorAgentSlug 将网关客户端标识（如 claude-code / antigravity-client / gemini-cli）
// 归一化为监控侧 Session.Agent 标识（如 claude / antigravity / gemini）；无法识别时返回空串。
func CanonicalMonitorAgentSlug(raw string) string {
	norm := NormalizeVisibilityAgentID(raw)
	if norm == "" || norm == "unknown" || norm == "default" {
		return ""
	}
	switch norm {
	case "claude-code":
		return "claude"
	case "gemini-cli":
		return "gemini"
	case "kiro-cli":
		return "kiro"
	default:
		return norm
	}
}

// IsVisibleToAgent 判断上游服务是否对目标规范客户端可见。
// 规则：Deny 优先屏蔽；若 Only 非空则仅允许列表内代理可见；均为空时对全部客户端可见。
func IsVisibleToAgent(rules apitypes.MCPAgentVisibilityRules, normalizedClient string) bool {
	if len(rules.Only) == 0 && len(rules.Deny) == 0 {
		return true
	}
	client := NormalizeVisibilityAgentID(normalizedClient)
	if len(rules.Deny) > 0 && client != "unknown" {
		for _, entry := range rules.Deny {
			if NormalizeVisibilityAgentID(entry) == client {
				return false
			}
		}
	}
	if len(rules.Only) == 0 {
		return true
	}
	if client == "unknown" {
		return false
	}
	for _, entry := range rules.Only {
		if NormalizeVisibilityAgentID(entry) == client {
			return true
		}
	}
	return false
}

// WithAgentVisibility 计算单个代理开启或关闭可见性后的新规则，与前端 MCPAgentVisibilityRules.withAgentEnabled 保持一致。
func WithAgentVisibility(rules apitypes.MCPAgentVisibilityRules, clientID string, enabled bool) apitypes.MCPAgentVisibilityRules {
	target := NormalizeVisibilityAgentID(clientID)
	if target == "unknown" {
		return apitypes.MCPAgentVisibilityRules{
			Only: append([]string(nil), rules.Only...),
			Deny: append([]string(nil), rules.Deny...),
		}
	}
	nextOnly := append([]string(nil), rules.Only...)
	nextDeny := append([]string(nil), rules.Deny...)

	hasTarget := func(list []string) bool {
		for _, entry := range list {
			if NormalizeVisibilityAgentID(entry) == target {
				return true
			}
		}
		return false
	}
	removeTarget := func(list []string) []string {
		if len(list) == 0 {
			return nil
		}
		out := make([]string, 0, len(list))
		for _, entry := range list {
			if NormalizeVisibilityAgentID(entry) != target {
				out = append(out, entry)
			}
		}
		if len(out) == 0 {
			return nil
		}
		return out
	}

	if enabled {
		nextDeny = removeTarget(nextDeny)
		if len(nextOnly) > 0 && !hasTarget(nextOnly) {
			nextOnly = append(nextOnly, target)
		}
	} else {
		if len(nextOnly) > 0 {
			remaining := removeTarget(nextOnly)
			if len(remaining) > 0 {
				nextOnly = remaining
				nextDeny = removeTarget(nextDeny)
			} else if !hasTarget(nextDeny) {
				nextDeny = append(nextDeny, target)
			}
		} else if !hasTarget(nextDeny) {
			nextDeny = append(nextDeny, target)
		}
	}

	return apitypes.MCPAgentVisibilityRules{
		Only: nextOnly,
		Deny: nextDeny,
	}
}
