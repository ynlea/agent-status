package mcp

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ValidateAliasSuffix 校验工具别名后缀格式：^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$。
func ValidateAliasSuffix(raw string) bool {
	s := strings.TrimSpace(raw)
	if len(s) == 0 || len(s) > 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isAlphaNum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if i == 0 && !isAlphaNum {
			return false
		}
		if !isAlphaNum && c != '.' && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

// NormalizeOverrideClientID 规范化工具覆写中的客户端作用域标识（all/unknown/default 返回空）。
func NormalizeOverrideClientID(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	lower := strings.ToLower(s)
	if lower == "all" || lower == "unknown" || lower == "default" {
		return ""
	}
	return NormalizeVisibilityAgentID(s)
}

func overrideMatchesService(recordServiceID, targetServiceID, scope, upstreamID string) bool {
	rec := strings.TrimSpace(recordServiceID)
	if rec == "" {
		return false
	}
	if rec == targetServiceID {
		return true
	}
	// 兼容旧式全局无前缀 service_id（"<upstream>" 与 "global/<upstream>" 等价）
	if scope == apitypes.MCPScopeGlobal && rec == upstreamID {
		return true
	}
	return false
}

func overrideSourceRank(src string) int {
	switch src {
	case apitypes.MCPOverrideSourceClient:
		return 2
	case apitypes.MCPOverrideSourceDefault:
		return 1
	default:
		return 0
	}
}

// ResolveToolOverride 按字段独立的两级优先级（client > default > upstream）解析生效工具名、描述与词元估算。
func ResolveToolOverride(
	serviceID, scope, upstreamID, originalToolName, upstreamDesc, clientID string,
	budget int,
	overrides []apitypes.MCPToolOverride,
	schema json.RawMessage,
) apitypes.MCPResolvedToolOverride {
	if scope == "" {
		if sc, up, ok := apitypes.ParseMCPServiceID(serviceID); ok {
			scope = sc
			if upstreamID == "" {
				upstreamID = up
			}
		} else {
			scope = apitypes.MCPScopeGlobal
		}
	}
	if serviceID == "" {
		serviceID = apitypes.MCPServiceID(scope, upstreamID)
	}

	normClient := NormalizeOverrideClientID(clientID)

	var defaultRec, clientRec *apitypes.MCPToolOverride
	for i := range overrides {
		rec := &overrides[i]
		if rec.OriginalToolName != originalToolName {
			continue
		}
		if !overrideMatchesService(rec.ServiceID, serviceID, scope, upstreamID) {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(rec.ScopeType)) {
		case apitypes.MCPOverrideScopeDefault:
			if strings.TrimSpace(rec.ScopeID) == "" {
				defaultRec = rec
			}
		case apitypes.MCPOverrideScopeClient:
			if normClient != "" && NormalizeOverrideClientID(rec.ScopeID) == normClient {
				clientRec = rec
			}
		}
	}

	// 字段独立解析 alias_suffix（client > default > upstream）
	aliasSuffix := ""
	aliasSource := apitypes.MCPOverrideSourceUpstream
	if defaultRec != nil {
		if a := strings.TrimSpace(defaultRec.AliasSuffix); a != "" {
			aliasSuffix = a
			aliasSource = apitypes.MCPOverrideSourceDefault
		}
	}
	if clientRec != nil {
		if a := strings.TrimSpace(clientRec.AliasSuffix); a != "" {
			aliasSuffix = a
			aliasSource = apitypes.MCPOverrideSourceClient
		}
	}

	// 字段独立解析 description（client > default > upstream）
	effectiveDesc := strings.TrimSpace(upstreamDesc)
	descSource := apitypes.MCPOverrideSourceUpstream
	if defaultRec != nil {
		if d := strings.TrimSpace(defaultRec.Description); d != "" {
			effectiveDesc = d
			descSource = apitypes.MCPOverrideSourceDefault
		}
	}
	if clientRec != nil {
		if d := strings.TrimSpace(clientRec.Description); d != "" {
			effectiveDesc = d
			descSource = apitypes.MCPOverrideSourceClient
		}
	}

	overrideSource := aliasSource
	if overrideSourceRank(descSource) > overrideSourceRank(overrideSource) {
		overrideSource = descSource
	}

	origExposed := FormatExposedToolName(upstreamID, originalToolName, budget)
	effectiveSuffix := originalToolName
	if aliasSuffix != "" {
		effectiveSuffix = aliasSuffix
	}
	effectiveName := FormatExposedToolName(upstreamID, effectiveSuffix, budget)

	origTokens := EstimateToolTokens(origExposed, upstreamDesc, schema)
	effTokens := EstimateToolTokens(effectiveName, effectiveDesc, schema)

	return apitypes.MCPResolvedToolOverride{
		OriginalName:            originalToolName,
		ExposedName:             origExposed,
		EffectiveName:           effectiveName,
		AliasSuffix:             aliasSuffix,
		EffectiveDescription:    effectiveDesc,
		OverrideSource:          overrideSource,
		AliasSource:             aliasSource,
		DescriptionSource:       descSource,
		EstimatedTokens:         effTokens,
		OriginalEstimatedTokens: origTokens,
	}
}

// ValidateToolOverrideConflicts 校验单个上游服务在默认及所有客户端作用域下是否存在别名/截断名/保留元工具冲突。
func ValidateToolOverrideConflicts(
	serviceID, scope, upstreamID string,
	catalogTools []string,
	overrides []apitypes.MCPToolOverride,
	budget int,
) error {
	if scope == "" {
		if sc, up, ok := apitypes.ParseMCPServiceID(serviceID); ok {
			scope = sc
			if upstreamID == "" {
				upstreamID = up
			}
		} else {
			scope = apitypes.MCPScopeGlobal
		}
	}
	if serviceID == "" {
		serviceID = apitypes.MCPServiceID(scope, upstreamID)
	}

	toolSet := make(map[string]struct{}, len(catalogTools)+len(overrides))
	for _, t := range catalogTools {
		if strings.TrimSpace(t) != "" {
			toolSet[t] = struct{}{}
		}
	}
	clientSet := make(map[string]struct{})
	for _, rec := range overrides {
		if !overrideMatchesService(rec.ServiceID, serviceID, scope, upstreamID) {
			continue
		}
		if rec.OriginalToolName != "" {
			toolSet[rec.OriginalToolName] = struct{}{}
		}
		if a := strings.TrimSpace(rec.AliasSuffix); a != "" && !ValidateAliasSuffix(a) {
			return fmt.Errorf("invalid alias_suffix %q for tool %q", a, rec.OriginalToolName)
		}
		if strings.EqualFold(rec.ScopeType, apitypes.MCPOverrideScopeClient) {
			if cid := NormalizeOverrideClientID(rec.ScopeID); cid != "" {
				clientSet[cid] = struct{}{}
			}
		}
	}

	tools := make([]string, 0, len(toolSet))
	for t := range toolSet {
		tools = append(tools, t)
	}
	sort.Strings(tools)

	evalClients := []string{""}
	clients := make([]string, 0, len(clientSet))
	for cid := range clientSet {
		clients = append(clients, cid)
	}
	sort.Strings(clients)
	evalClients = append(evalClients, clients...)

	for _, cid := range evalClients {
		seenSuffix := make(map[string]string, len(tools))
		seenEffective := make(map[string]string, len(tools))
		scopeLabel := "default"
		if cid != "" {
			scopeLabel = "client:" + cid
		}
		for _, orig := range tools {
			res := ResolveToolOverride(serviceID, scope, upstreamID, orig, "", cid, budget, overrides, nil)
			if res.EffectiveName == apitypes.MCPMetaToolUseProject || res.EffectiveName == apitypes.MCPMetaToolCallTool {
				return fmt.Errorf("tool override conflict (%s): %q collides with reserved meta-tool %q", scopeLabel, orig, res.EffectiveName)
			}
			effSuffix := orig
			if res.AliasSuffix != "" {
				effSuffix = res.AliasSuffix
			}
			if prev, dup := seenSuffix[effSuffix]; dup && prev != orig {
				return fmt.Errorf("tool override conflict (%s): tools %q and %q share effective suffix %q", scopeLabel, prev, orig, effSuffix)
			}
			seenSuffix[effSuffix] = orig

			if prev, dup := seenEffective[res.EffectiveName]; dup && prev != orig {
				return fmt.Errorf("tool override conflict (%s): tools %q and %q collide on exposed name %q", scopeLabel, prev, orig, res.EffectiveName)
			}
			seenEffective[res.EffectiveName] = orig
		}
	}
	return nil
}
