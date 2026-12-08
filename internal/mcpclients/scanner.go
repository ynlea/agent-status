package mcpclients

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ScanOptions 控制客户端配置只读扫描的范围、去重上下文与已有服务冲突检测。
type ScanOptions struct {
	MachineID         string
	GatewayURL        string
	ServerKey         string
	IncludeUserFiles  *bool
	IncludeCandidates *bool
	ProjectRoots      []string
	EnabledUpstreams  []string
	ExistingGlobalIDs map[string]bool
	ExistingDeviceIDs map[string]bool
}

// ConflictSource 描述跨客户端同名冲突组中的单个来源条目。
type ConflictSource struct {
	CandidateID      string     `json:"candidate_id"`
	SourceLabel      string     `json:"source_label"`
	ClientName       string     `json:"client_name"`
	ScopeKind        string     `json:"scope_kind"` // user | project
	SourcePath       string     `json:"source_path"`
	SourceModifiedAt *time.Time `json:"source_modified_at,omitempty"`
	Fingerprint      string     `json:"fingerprint"`
	EndpointSummary  string     `json:"endpoint_summary"`
}

// ConflictGroup 描述在多个客户端或配置文件中发现的同名服务（含是否定义存在差异）。
type ConflictGroup struct {
	SuggestedScope string           `json:"suggested_scope"`
	SuggestedID    string           `json:"suggested_id"`
	HasDifference  bool             `json:"has_difference"`
	Sources        []ConflictSource `json:"sources"`
}

// ScannedCandidate 保存扫描提取的完整元数据与未脱敏定义（供导入提交阶段构建加密密钥）。
type ScannedCandidate struct {
	Candidate          apitypes.MCPImportCandidate
	RawDefinition      apitypes.MCPUpstreamTemplate
	Fingerprint        string
	ScopeKind          string
	SuggestedProjectID string
	SourceLabel        string
	SourceModifiedAt   *time.Time
	Warnings           []string
}

// ScanReport 汇总探测结果、脱敏导入候选、未脱敏原始候选与跨客户端冲突分组。
type ScanReport struct {
	Result         apitypes.MCPClientScanResult
	ConflictGroups []ConflictGroup
	RawCandidates  []ScannedCandidate
	Warnings       []string
}

type projectJSONSource struct {
	relPath       []string
	containerPath []string
	clientID      string
	label         string
}

// 与 Zevan 保持一致的 18 个项目级 JSON/JSONC 配置来源。
var projectJSONSources = []projectJSONSource{
	{relPath: []string{".mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "claude-code", label: "Claude Code (Project)"},
	{relPath: []string{"opencode.json"}, containerPath: []string{"mcp"}, clientID: "opencode", label: "OpenCode (Project)"},
	{relPath: []string{".pi", "mcp-adapter.json"}, containerPath: []string{"mcpServers"}, clientID: "pi", label: "pi (Project)"},
	{relPath: []string{".pi", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "pi", label: "pi (Project)"},
	{relPath: []string{".zcode", "config.json"}, containerPath: []string{"mcp", "servers"}, clientID: "zcode", label: "ZCode (Project)"},
	{relPath: []string{".qoder", "settings.local.json"}, containerPath: []string{"mcpServers"}, clientID: "qoder", label: "Qoder (Project)"},
	{relPath: []string{".qoder", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "qoder", label: "Qoder (Project)"},
	{relPath: []string{".agents", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "agents", label: "Agents (Project)"},
	{relPath: []string{".cursor", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "cursor", label: "Cursor (Project)"},
	{relPath: []string{".vscode", "mcp.json"}, containerPath: []string{"servers"}, clientID: "vscode", label: "VS Code (Project)"},
	{relPath: []string{".gemini", "settings.json"}, containerPath: []string{"mcpServers"}, clientID: "gemini-cli", label: "Gemini CLI (Project)"},
	{relPath: []string{".windsurf", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "windsurf", label: "Windsurf (Project)"},
	{relPath: []string{".workbuddy", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "workbuddy", label: "WorkBuddy (Project)"},
	{relPath: []string{".kimi", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "kimi", label: "Kimi (Project)"},
	{relPath: []string{".codebuddy", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "codebuddy", label: "CodeBuddy (Project)"},
	{relPath: []string{".kiro", "settings", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "kiro-cli", label: "Kiro CLI (Project)"},
	{relPath: []string{".trae", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "trae", label: "Trae (Project)"},
	{relPath: []string{".dsh", "mcp.json"}, containerPath: []string{"mcpServers"}, clientID: "dsh", label: "DSH (Project)"},
}

// ScanClients 探测全部 16 个预设客户端并扫描可导入 MCP 服务，返回协议约定的 MCPClientScanResult。
func ScanClients(env Env, opts ScanOptions) (apitypes.MCPClientScanResult, error) {
	report, err := ScanDetailed(env, opts)
	if err != nil {
		return apitypes.MCPClientScanResult{}, err
	}
	return report.Result, nil
}

// ScanDetailed 执行只读扫描并返回完整脱敏候选、原始未脱敏候选、冲突分组与告警信息。
func ScanDetailed(env Env, opts ScanOptions) (ScanReport, error) {
	nenv := env.normalized()
	serverKey := effectiveServerKey(opts.ServerKey)
	gatewayURL := strings.TrimSpace(opts.GatewayURL)
	if gatewayURL == "" {
		gatewayURL = defaultGatewayURL()
	}

	includeUser := opts.IncludeUserFiles == nil || *opts.IncludeUserFiles
	includeCandidates := opts.IncludeCandidates == nil || *opts.IncludeCandidates

	clients := DetectClients(nenv, gatewayURL, serverKey, opts.EnabledUpstreams)
	report := ScanReport{
		Result: apitypes.MCPClientScanResult{
			MachineID:  opts.MachineID,
			MCPBaseURL: gatewayURL,
			Clients:    clients,
			Candidates: []apitypes.MCPImportCandidate{},
			ScannedAt:  time.Now().UTC(),
		},
	}
	if !includeCandidates {
		return report, nil
	}

	projectRootFilter := make(map[string]bool, len(opts.ProjectRoots))
	for _, r := range opts.ProjectRoots {
		norm := normalizeComparePath(r, nenv.GOOS)
		if norm != "" {
			projectRootFilter[norm] = true
		}
	}

	var allScanned []ScannedCandidate
	addScanned := func(sc ScannedCandidate) {
		allScanned = append(allScanned, sc)
	}

	// 1. 扫描 16 个预设客户端的用户级配置文件
	if includeUser {
		for _, spec := range supportedClientSpecs {
			targets, err := CandidateTargets(spec.ID, nenv)
			if err != nil {
				continue
			}
			for _, t := range targets {
				raw, exists, err := ReadBoundedFile(t.Path)
				if err != nil {
					report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", t.Path, err))
					continue
				}
				if !exists {
					continue
				}
				modTime := fileModTime(t.Path)

				if spec.Dialect == DialectCodexToml || spec.Format == apitypes.MCPClientFormatTOML {
					servers, err := extractTOMLMCPServers(raw)
					if err != nil {
						report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", t.Path, err))
						continue
					}
					for _, k := range sortedMapKeys(servers) {
						normalized := convertCodexEntry(servers[k])
						if sc, ok := buildScannedCandidate(spec.ID, t.Label, t.Path, "user", "", k, normalized, modTime, serverKey, gatewayURL, opts); ok {
							addScanned(sc)
						}
					}
					continue
				}

				val, err := ParseOrderedJSONC(raw)
				if err != nil {
					report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", t.Path, err))
					continue
				}
				rootObj, ok := val.(*OrderedObject)
				if !ok {
					continue
				}

				// 顶层容器扫描
				if tableObj := lookupOrderedContainer(rootObj, spec.ContainerPath); tableObj != nil {
					for _, entry := range tableObj.Entries() {
						entryMap, ok := orderedToPlain(entry.Value).(map[string]any)
						if !ok {
							continue
						}
						if sc, ok := buildScannedCandidate(spec.ID, t.Label, t.Path, "user", "", entry.Key, entryMap, modTime, serverKey, gatewayURL, opts); ok {
							addScanned(sc)
						}
					}
				}

				// Claude Code 特有：~/.claude.json 内的 projects.<proj_path>.mcpServers
				if spec.ID == "claude-code" {
					if projectsRaw, exists := rootObj.Get("projects"); exists {
						if projectsObj, ok := projectsRaw.(*OrderedObject); ok {
							for _, projEntry := range projectsObj.Entries() {
								projPath := strings.TrimSpace(projEntry.Key)
								if projPath == "" {
									continue
								}
								if len(projectRootFilter) > 0 && !projectRootFilter[normalizeComparePath(projPath, nenv.GOOS)] {
									continue
								}
								projObj, ok := projEntry.Value.(*OrderedObject)
								if !ok {
									continue
								}
								mcpObj := lookupOrderedContainer(projObj, []string{"mcpServers"})
								if mcpObj == nil {
									continue
								}
								projID := SuggestProjectID(projPath)
								for _, entry := range mcpObj.Entries() {
									entryMap, ok := orderedToPlain(entry.Value).(map[string]any)
									if !ok {
										continue
									}
									if sc, ok := buildScannedCandidate("claude-code", "Claude Code (local scope)", t.Path, "project", projID, entry.Key, entryMap, modTime, serverKey, gatewayURL, opts); ok {
										addScanned(sc)
									}
								}
							}
						}
					}
				}
			}
		}
	}

	// 2. 扫描显式传入的项目工作区配置文件
	for _, root := range opts.ProjectRoots {
		trimmedRoot := strings.TrimSpace(root)
		if trimmedRoot == "" {
			continue
		}
		projID := SuggestProjectID(trimmedRoot)

		// 18 个项目 JSON/JSONC 配置来源
		for _, src := range projectJSONSources {
			filePath := joinOSPath(nenv.GOOS, trimmedRoot, src.relPath...)
			raw, exists, err := ReadBoundedFile(filePath)
			if err != nil {
				report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", filePath, err))
				continue
			}
			if !exists {
				continue
			}
			val, err := ParseOrderedJSONC(raw)
			if err != nil {
				report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", filePath, err))
				continue
			}
			rootObj, ok := val.(*OrderedObject)
			if !ok {
				continue
			}
			tableObj := lookupOrderedContainer(rootObj, src.containerPath)
			if tableObj == nil {
				continue
			}
			modTime := fileModTime(filePath)
			for _, entry := range tableObj.Entries() {
				entryMap, ok := orderedToPlain(entry.Value).(map[string]any)
				if !ok {
					continue
				}
				if sc, ok := buildScannedCandidate(src.clientID, src.label, filePath, "project", projID, entry.Key, entryMap, modTime, serverKey, gatewayURL, opts); ok {
					addScanned(sc)
				}
			}
		}

		// 项目级 Codex TOML：<root>/.codex/config.toml
		codexProjPath := joinOSPath(nenv.GOOS, trimmedRoot, ".codex", "config.toml")
		if raw, exists, err := ReadBoundedFile(codexProjPath); err == nil && exists {
			if servers, err := extractTOMLMCPServers(raw); err == nil {
				modTime := fileModTime(codexProjPath)
				for _, k := range sortedMapKeys(servers) {
					normalized := convertCodexEntry(servers[k])
					if sc, ok := buildScannedCandidate("codex", "Codex (Project)", codexProjPath, "project", projID, k, normalized, modTime, serverKey, gatewayURL, opts); ok {
						addScanned(sc)
					}
				}
			} else {
				report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", codexProjPath, err))
			}
		}

		// 逐服务 JSON 目录：<root>/.agents/servers/*.json
		agentsDir := joinOSPath(nenv.GOOS, trimmedRoot, ".agents", "servers")
		if entries, err := os.ReadDir(agentsDir); err == nil {
			for _, de := range entries {
				if de.IsDir() || !strings.HasSuffix(strings.ToLower(de.Name()), ".json") {
					continue
				}
				filePath := filepath.Join(agentsDir, de.Name())
				raw, exists, err := ReadBoundedFile(filePath)
				if err != nil || !exists {
					continue
				}
				val, err := ParseOrderedJSONC(raw)
				if err != nil {
					report.Warnings = append(report.Warnings, fmt.Sprintf("%s: %v", filePath, err))
					continue
				}
				rootObj, ok := val.(*OrderedObject)
				if !ok {
					continue
				}
				modTime := fileModTime(filePath)
				if tableObj := lookupOrderedContainer(rootObj, []string{"mcpServers"}); tableObj != nil {
					for _, entry := range tableObj.Entries() {
						entryMap, ok := orderedToPlain(entry.Value).(map[string]any)
						if !ok {
							continue
						}
						if sc, ok := buildScannedCandidate("agents", "Agents (Project)", filePath, "project", projID, entry.Key, entryMap, modTime, serverKey, gatewayURL, opts); ok {
							addScanned(sc)
						}
					}
				} else {
					entryMap, ok := orderedToPlain(rootObj).(map[string]any)
					if !ok {
						continue
					}
					rawName := strings.TrimSuffix(de.Name(), filepath.Ext(de.Name()))
					if n, ok := entryMap["name"].(string); ok && strings.TrimSpace(n) != "" {
						rawName = strings.TrimSpace(n)
					}
					if sc, ok := buildScannedCandidate("agents", "Agents (Project)", filePath, "project", projID, rawName, entryMap, modTime, serverKey, gatewayURL, opts); ok {
						addScanned(sc)
					}
				}
			}
		}
	}

	// 3. 构建冲突分组并按 (suggested_id, fingerprint) 去重候选列表
	report.RawCandidates = allScanned
	report.ConflictGroups = buildConflictGroups(allScanned)

	dedupSeen := make(map[string]bool, len(allScanned))
	for _, sc := range allScanned {
		dedupKey := sc.Candidate.SuggestedID + "\x00" + sc.Fingerprint
		if dedupSeen[dedupKey] {
			continue
		}
		dedupSeen[dedupKey] = true
		report.Result.Candidates = append(report.Result.Candidates, sc.Candidate)
		report.Warnings = append(report.Warnings, sc.Warnings...)
	}

	return report, nil
}

// BuildImportCommit 根据用户在预览中确认的选择重新读取未脱敏配置，按需抽离密钥并生成服务端提交载荷。
func BuildImportCommit(env Env, opts ScanOptions, selections []apitypes.MCPImportSelection) (apitypes.MCPImportCommitRequest, []string, error) {
	report, err := ScanDetailed(env, opts)
	if err != nil {
		return apitypes.MCPImportCommitRequest{}, nil, err
	}

	byID := make(map[string]ScannedCandidate, len(report.RawCandidates))
	for _, sc := range report.RawCandidates {
		if _, exists := byID[sc.Candidate.ID]; !exists {
			byID[sc.Candidate.ID] = sc
		}
	}

	req := apitypes.MCPImportCommitRequest{
		MachineID: opts.MachineID,
	}
	var warnings []string

	for _, sel := range selections {
		sc, found := findScannedForSelection(sel, byID, report.RawCandidates, env.normalized().GOOS)
		if !found {
			warnings = append(warnings, fmt.Sprintf("candidate %q not found on disk", sel.CandidateID))
			continue
		}

		def := sc.RawDefinition
		upstreamID := strings.TrimSpace(sel.UpstreamID)
		if upstreamID == "" {
			upstreamID = sc.Candidate.SuggestedID
		}
		if !apitypes.ValidMCPSlug(upstreamID) {
			sanitized, _ := SanitizeUpstreamID(upstreamID)
			upstreamID = sanitized
		}
		def.ID = upstreamID

		target := strings.ToLower(strings.TrimSpace(sel.Target))
		if target == "" {
			target = sc.Candidate.DefaultTarget
		}

		if sel.Overwrite {
			req.Overwrite = true
		}

		secretScope := apitypes.MCPScopeGlobal
		if target == apitypes.MCPImportTargetDeviceOverride && strings.TrimSpace(opts.MachineID) != "" {
			secretScope = "machine:" + strings.TrimSpace(opts.MachineID)
		}

		if sel.ExtractSecrets {
			var extracted []apitypes.MCPImportCommitSecret
			def, extracted = ExtractSecretsFromUpstream(def, upstreamID, secretScope)
			req.Secrets = append(req.Secrets, extracted...)
		}

		switch target {
		case apitypes.MCPImportTargetGlobal:
			def.Scope = apitypes.MCPScopeGlobal
			req.GlobalUpstreams = append(req.GlobalUpstreams, def)
		case apitypes.MCPImportTargetProject:
			pid := strings.TrimSpace(sel.ProjectID)
			if pid == "" {
				pid = sc.SuggestedProjectID
			}
			if pid == "" {
				warnings = append(warnings, fmt.Sprintf("candidate %q requested project target without project_id; falling back to device_override", upstreamID))
				def.Scope = apitypes.MCPScopeGlobal
				req.DeviceLocalUpstreams = append(req.DeviceLocalUpstreams, def)
			} else {
				def.Scope = pid
				req.ProjectUpstreams = append(req.ProjectUpstreams, def)
			}
		default:
			def.Scope = apitypes.MCPScopeGlobal
			req.DeviceLocalUpstreams = append(req.DeviceLocalUpstreams, def)
		}
	}

	return req, warnings, nil
}

func findScannedForSelection(sel apitypes.MCPImportSelection, byID map[string]ScannedCandidate, all []ScannedCandidate, goos string) (ScannedCandidate, bool) {
	if sel.CandidateID != "" {
		if sc, ok := byID[sel.CandidateID]; ok {
			return sc, true
		}
	}
	normSelPath := normalizeComparePath(sel.SourcePath, goos)
	for _, sc := range all {
		if sel.SourceClient != "" && !strings.EqualFold(sc.Candidate.SourceClient, sel.SourceClient) {
			continue
		}
		if normSelPath != "" && normalizeComparePath(sc.Candidate.SourcePath, goos) != normSelPath {
			continue
		}
		if sel.RawName != "" && sc.Candidate.RawName != sel.RawName {
			continue
		}
		if sel.SourceClient != "" || normSelPath != "" || sel.RawName != "" {
			return sc, true
		}
	}
	return ScannedCandidate{}, false
}

func buildScannedCandidate(
	sourceClient, sourceLabel, sourcePath, scopeKind, suggestedProjectID, rawName string,
	entryMap map[string]any,
	modTime *time.Time,
	serverKey, gatewayURL string,
	opts ScanOptions,
) (ScannedCandidate, bool) {
	// 1. 优先识别并跳过网关自身条目，严禁导入自己。
	entryURL := extractMapURL(entryMap)
	if IsGatewayEntry(rawName, entryURL, serverKey, gatewayURL) {
		return ScannedCandidate{}, false
	}

	// 2. 按 Zevan 协议规范解析 stdio / streamable_http / sse 条目。
	def, warnings, ok := convertJSONEntry(rawName, entryMap, scopeKind)
	if !ok {
		return ScannedCandidate{}, false
	}

	fp := ComputeCandidateFingerprint(def)
	isRemote := classifyIsRemoteService(def)
	defaultTarget := apitypes.MCPImportTargetDeviceOverride
	if isRemote {
		defaultTarget = apitypes.MCPImportTargetGlobal
	}

	redactedDef, detectedSecrets := RedactUpstreamDefinition(def)

	conflict := apitypes.MCPImportConflictNone
	if opts.ExistingGlobalIDs[def.ID] {
		conflict = apitypes.MCPImportConflictExistsGlobal
	} else if opts.ExistingDeviceIDs[def.ID] {
		conflict = apitypes.MCPImportConflictExistsDevice
	}

	candID := fmt.Sprintf("%s:%s:%s", sourceClient, def.ID, fp)
	cand := apitypes.MCPImportCandidate{
		ID:                 candID,
		SourceClient:       sourceClient,
		SourcePath:         normalizeSlashPath(sourcePath),
		RawName:            rawName,
		SuggestedID:        def.ID,
		Transport:          def.Transport,
		IsRemote:           isRemote,
		DefaultTarget:      defaultTarget,
		RedactedDefinition: redactedDef,
		DetectedSecrets:    detectedSecrets,
		Conflict:           conflict,
	}

	return ScannedCandidate{
		Candidate:          cand,
		RawDefinition:      def,
		Fingerprint:        fp,
		ScopeKind:          scopeKind,
		SuggestedProjectID: suggestedProjectID,
		SourceLabel:        sourceLabel,
		SourceModifiedAt:   modTime,
		Warnings:           warnings,
	}, true
}

// classifyIsRemoteService 判定服务是否属于跨设备共享的远程服务：
// - stdio 本地进程一律归为本机设备覆写（false -> device_override）；
// - HTTP/SSE 若指向非回环远程地址归为全局模板（true -> global），指向本机回环地址则归为本机设备覆写。
func classifyIsRemoteService(def apitypes.MCPUpstreamTemplate) bool {
	transport := apitypes.NormalizeMCPTransport(def.Transport)
	if transport == apitypes.MCPTransportStdio {
		return false
	}
	u, err := url.Parse(strings.TrimSpace(def.URL))
	if err != nil || u == nil {
		return false
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return false
	}
	return !isLocalOrLoopbackHost(u.Hostname())
}

// convertCodexEntry 将 Codex TOML 特有字段预归一化为通用 JSON 服务条目。
func convertCodexEntry(raw map[string]any) map[string]any {
	out := make(map[string]any, len(raw))
	for k, v := range raw {
		out[k] = v
	}

	// 请求头合并优先级：headers < http_headers < env_http_headers < bearer_token_env_var
	headers := make(map[string]any)
	for k, v := range extractStringMap(raw["headers"]) {
		headers[k] = v
	}
	for k, v := range extractStringMap(raw["http_headers"]) {
		headers[k] = v
	}
	for k, v := range extractStringMap(raw["httpHeaders"]) {
		headers[k] = v
	}
	for k, varName := range extractStringMap(raw["env_http_headers"]) {
		if trimmed := strings.TrimSpace(varName); trimmed != "" {
			headers[k] = "${" + trimmed + "}"
		}
	}
	if bearerVar, ok := raw["bearer_token_env_var"].(string); ok && strings.TrimSpace(bearerVar) != "" {
		headers["Authorization"] = "Bearer ${" + strings.TrimSpace(bearerVar) + "}"
	}
	if len(headers) > 0 {
		out["headers"] = headers
	}
	delete(out, "http_headers")
	delete(out, "httpHeaders")
	delete(out, "env_http_headers")
	delete(out, "bearer_token_env_var")

	// 环境变量合并：env_vars 中未在 env 显式赋值的键补全为 ${VAR}
	envMap := extractStringMap(raw["env"])
	if envVars, ok := raw["env_vars"].([]any); ok {
		if envMap == nil {
			envMap = make(map[string]string)
		}
		for _, item := range envVars {
			if varName, ok := item.(string); ok {
				trimmed := strings.TrimSpace(varName)
				if trimmed != "" {
					if _, exists := envMap[trimmed]; !exists {
						envMap[trimmed] = "${" + trimmed + "}"
					}
				}
			}
		}
	}
	if len(envMap) > 0 {
		plainEnv := make(map[string]any, len(envMap))
		for k, v := range envMap {
			plainEnv[k] = v
		}
		out["env"] = plainEnv
	}

	if v, ok := extractUint64(raw["startup_timeout_sec"]); ok {
		out["startupTimeoutSec"] = v
	}
	return out
}

// convertJSONEntry 从单条 JSON MCP 服务配置解析规范化的 MCPUpstreamTemplate。
func convertJSONEntry(rawName string, obj map[string]any, scopeKind string) (apitypes.MCPUpstreamTemplate, []string, bool) {
	if obj == nil {
		return apitypes.MCPUpstreamTemplate{}, nil, false
	}
	var warnings []string

	slug, title := SanitizeUpstreamID(rawName)

	// 提取传输类型提示：type -> transport (string) -> transport.type
	var typeStr string
	if s, ok := obj["type"].(string); ok && strings.TrimSpace(s) != "" {
		typeStr = strings.ToLower(strings.TrimSpace(s))
	} else if s, ok := obj["transport"].(string); ok && strings.TrimSpace(s) != "" {
		typeStr = strings.ToLower(strings.TrimSpace(s))
	} else if tObj, ok := obj["transport"].(map[string]any); ok {
		if s, ok := tObj["type"].(string); ok && strings.TrimSpace(s) != "" {
			typeStr = strings.ToLower(strings.TrimSpace(s))
		}
	}

	// 提取 command（兼容字符串与 OpenCode 数组格式）
	var command string
	var cmdInlineArgs []string
	switch c := obj["command"].(type) {
	case string:
		command = normalizeVarSyntax(strings.TrimSpace(c))
	case []any:
		for _, item := range c {
			s, ok := item.(string)
			if !ok {
				continue
			}
			trimmed := strings.TrimSpace(s)
			if command == "" {
				if trimmed != "" {
					command = normalizeVarSyntax(trimmed)
				}
			} else {
				cmdInlineArgs = append(cmdInlineArgs, normalizeVarSyntax(s))
			}
		}
	}

	// 提取 URL：url -> httpUrl -> serverUrl -> transport.url
	rawURL := normalizeVarSyntax(extractMapURL(obj))

	// 传输类型判定矩阵
	var transport string
	switch {
	case typeStr == "sse" && rawURL != "":
		transport = apitypes.MCPTransportSSE
	case (typeStr == "http" || typeStr == "streamable-http" || typeStr == "streamablehttp" || typeStr == "streamable_http") && rawURL != "":
		transport = apitypes.MCPTransportStreamableHTTP
	case typeStr == "remote" && rawURL != "":
		if isSSEURL(rawURL) {
			transport = apitypes.MCPTransportSSE
		} else {
			transport = apitypes.MCPTransportStreamableHTTP
		}
	case command != "":
		transport = apitypes.MCPTransportStdio
	case rawURL != "":
		if isSSEURL(rawURL) {
			transport = apitypes.MCPTransportSSE
			warnings = append(warnings, fmt.Sprintf("%s: inferred SSE transport from URL path", rawName))
		} else {
			transport = apitypes.MCPTransportStreamableHTTP
		}
	default:
		return apitypes.MCPUpstreamTemplate{}, nil, false
	}

	if _, hasOAuth := obj["oauth"]; hasOAuth {
		warnings = append(warnings, fmt.Sprintf("%s: Contains OAuth fields; OAuth upstreams are not yet supported", rawName))
	}

	// 提取 args
	args := append([]string(nil), cmdInlineArgs...)
	if rawArgs, ok := obj["args"].([]any); ok {
		for _, item := range rawArgs {
			if s, ok := item.(string); ok {
				args = append(args, normalizeVarSyntax(s))
			}
		}
	}

	// 提取 env（environment 被 env 覆盖）
	envMap := make(map[string]string)
	for k, v := range extractStringMap(obj["environment"]) {
		envMap[k] = normalizeVarSyntax(v)
	}
	for k, v := range extractStringMap(obj["env"]) {
		envMap[k] = normalizeVarSyntax(v)
	}

	// 提取 headers（transport.headers < headers < httpHeaders < http_headers）
	headers := make(map[string]string)
	if tObj, ok := obj["transport"].(map[string]any); ok {
		for k, v := range extractStringMap(tObj["headers"]) {
			headers[k] = normalizeVarSyntax(v)
		}
	}
	for _, hKey := range []string{"headers", "httpHeaders", "http_headers"} {
		for k, v := range extractStringMap(obj[hKey]) {
			headers[k] = normalizeVarSyntax(v)
		}
	}

	var cwd string
	if s, ok := obj["cwd"].(string); ok && strings.TrimSpace(s) != "" {
		cwd = normalizeVarSyntax(strings.TrimSpace(s))
	}

	enabled := true
	if b, ok := obj["disabled"].(bool); ok && b {
		enabled = false
	}
	if b, ok := obj["enabled"].(bool); ok && !b {
		enabled = false
	}
	if b, ok := obj["enable"].(bool); ok && !b {
		enabled = false
	}

	var startupTimeoutSec int
	if v, ok := firstUint64(obj, "startupTimeoutSec", "startup_timeout_sec"); ok && v > 0 {
		startupTimeoutSec = int(v)
	} else if ms, ok := firstUint64(obj, "timeout"); ok && ms > 0 {
		sec := ms / 1000
		if sec < 1 {
			sec = 1
		}
		startupTimeoutSec = int(sec)
	}

	shareScope := apitypes.MCPShareScopeGlobal
	if transport == apitypes.MCPTransportStdio {
		shareScope = apitypes.MCPShareScopeSession
	} else if scopeKind == "project" {
		shareScope = apitypes.MCPShareScopeProject
	}

	def := apitypes.MCPUpstreamTemplate{
		ID:                slug,
		Scope:             apitypes.MCPScopeGlobal,
		Title:             title,
		Transport:         transport,
		ShareScope:        shareScope,
		StartupTimeoutSec: startupTimeoutSec,
		Enabled:           enabled,
	}

	// 按传输类型裁剪无关字段
	if transport == apitypes.MCPTransportStdio {
		def.Command = command
		if len(args) > 0 {
			def.Args = args
		}
		if len(envMap) > 0 {
			def.Env = envMap
		}
		def.Cwd = cwd
	} else {
		def.URL = rawURL
		if len(headers) > 0 {
			def.Headers = headers
		}
	}
	return def, warnings, true
}

func isSSEURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	var p string
	if err == nil && u != nil && u.Host != "" {
		p = u.Path
	} else {
		s := raw
		if idx := strings.IndexAny(s, "?#"); idx >= 0 {
			s = s[:idx]
		}
		p = s
	}
	p = strings.ToLower(strings.TrimRight(p, "/"))
	return p == "/sse" || strings.HasSuffix(p, "/sse")
}

func normalizeVarSyntax(s string) string {
	if s == "" {
		return ""
	}
	s = strings.ReplaceAll(s, "${workspaceFolder}", "${PROJECT_ROOT}")
	s = strings.ReplaceAll(s, "${workspaceRoot}", "${PROJECT_ROOT}")
	return s
}

// SanitizeUpstreamID 将原始 MCP 服务名称清洗为合法短 slug（^[a-z0-9-]{1,16}$ 且避开保留词 global）。
// 若原始名称与清洗结果不一致或超长，则在第二返回值中保留原始标题。
func SanitizeUpstreamID(raw string) (slug string, title string) {
	trimmed := strings.TrimSpace(raw)
	var b strings.Builder
	lastDash := true
	for _, r := range trimmed {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			lastDash = false
		} else if r >= 'A' && r <= 'Z' {
			b.WriteRune(r - 'A' + 'a')
			lastDash = false
		} else if !lastDash {
			b.WriteByte('-')
			lastDash = true
		}
	}
	s := strings.Trim(b.String(), "-")
	if s == "" {
		s = "mcp"
	}
	truncated := len(s) > 16
	if truncated {
		s = strings.TrimRight(s[:16], "-")
		if s == "" {
			s = "mcp"
		}
	}
	if s == apitypes.MCPScopeGlobal {
		s = "global-mcp"
	}
	if trimmed != "" && (trimmed != s || truncated) {
		title = trimmed
	}
	return s, title
}

// SuggestProjectID 根据项目目录基名生成合法的逻辑项目标识（避开 global 保留词）。
func SuggestProjectID(root string) string {
	base := osPathBase(root)
	slug, _ := SanitizeUpstreamID(base)
	if strings.EqualFold(slug, "global") || strings.EqualFold(slug, "global-mcp") {
		return "global-proj"
	}
	return slug
}

// ComputeCandidateFingerprint 计算上游定义的规范内容指纹（SHA-256 前 8 字节，16 位小写十六进制）。
func ComputeCandidateFingerprint(def apitypes.MCPUpstreamTemplate) string {
	type fpPayload struct {
		Transport string            `json:"transport"`
		Command   string            `json:"command"`
		Args      []string          `json:"args"`
		Env       map[string]string `json:"env"`
		Cwd       string            `json:"cwd"`
		URL       string            `json:"url"`
		Headers   map[string]string `json:"headers"`
	}
	payload := fpPayload{
		Transport: apitypes.NormalizeMCPTransport(def.Transport),
		Command:   def.Command,
		Args:      def.Args,
		Env:       def.Env,
		Cwd:       def.Cwd,
		URL:       def.URL,
		Headers:   def.Headers,
	}
	if payload.Args == nil {
		payload.Args = []string{}
	}
	if payload.Env == nil {
		payload.Env = map[string]string{}
	}
	if payload.Headers == nil {
		payload.Headers = map[string]string{}
	}
	// Go encoding/json 对 map 键严格按字典序输出，保证跨平台/跨进程确定性指纹。
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:8])
}

func buildConflictGroups(all []ScannedCandidate) []ConflictGroup {
	type groupKey struct {
		scope string
		id    string
	}
	var order []groupKey
	grouped := make(map[groupKey][]ScannedCandidate)

	for _, sc := range all {
		scope := sc.Candidate.DefaultTarget
		if sc.ScopeKind == "project" && sc.SuggestedProjectID != "" {
			scope = sc.SuggestedProjectID
		}
		k := groupKey{scope: scope, id: sc.Candidate.SuggestedID}
		if _, exists := grouped[k]; !exists {
			order = append(order, k)
		}
		grouped[k] = append(grouped[k], sc)
	}

	var groups []ConflictGroup
	for _, k := range order {
		items := grouped[k]
		if len(items) < 2 {
			continue
		}
		firstFP := items[0].Fingerprint
		hasDiff := false
		sources := make([]ConflictSource, 0, len(items))
		for _, it := range items {
			if it.Fingerprint != firstFP {
				hasDiff = true
			}
			sources = append(sources, ConflictSource{
				CandidateID:      it.Candidate.ID,
				SourceLabel:      it.SourceLabel,
				ClientName:       it.Candidate.SourceClient,
				ScopeKind:        it.ScopeKind,
				SourcePath:       it.Candidate.SourcePath,
				SourceModifiedAt: it.SourceModifiedAt,
				Fingerprint:      it.Fingerprint,
				EndpointSummary:  endpointSummaryRedacted(it.RawDefinition),
			})
		}
		groups = append(groups, ConflictGroup{
			SuggestedScope: k.scope,
			SuggestedID:    k.id,
			HasDifference:  hasDiff,
			Sources:        sources,
		})
	}
	return groups
}

func lookupOrderedContainer(root *OrderedObject, pathSegs []string) *OrderedObject {
	cur := root
	for _, seg := range pathSegs {
		v, exists := cur.Get(seg)
		if !exists {
			return nil
		}
		child, ok := v.(*OrderedObject)
		if !ok {
			return nil
		}
		cur = child
	}
	return cur
}

func extractStringMap(v any) map[string]string {
	m, ok := v.(map[string]any)
	if !ok || len(m) == 0 {
		return nil
	}
	out := make(map[string]string, len(m))
	for k, rawVal := range m {
		switch x := rawVal.(type) {
		case string:
			out[k] = x
		case json.Number:
			out[k] = x.String()
		case bool:
			out[k] = strconv.FormatBool(x)
		case int:
			out[k] = strconv.Itoa(x)
		case int64:
			out[k] = strconv.FormatInt(x, 10)
		case uint64:
			out[k] = strconv.FormatUint(x, 10)
		case float64:
			out[k] = strconv.FormatFloat(x, 'f', -1, 64)
		}
	}
	return out
}

func firstUint64(obj map[string]any, keys ...string) (uint64, bool) {
	for _, k := range keys {
		if v, ok := extractUint64(obj[k]); ok {
			return v, true
		}
	}
	return 0, false
}

func extractUint64(v any) (uint64, bool) {
	switch x := v.(type) {
	case json.Number:
		if n, err := x.Int64(); err == nil && n >= 0 {
			return uint64(n), true
		}
	case int:
		if x >= 0 {
			return uint64(x), true
		}
	case int64:
		if x >= 0 {
			return uint64(x), true
		}
	case uint64:
		return x, true
	case float64:
		if x >= 0 {
			return uint64(x), true
		}
	}
	return 0, false
}

func sortedMapKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func fileModTime(p string) *time.Time {
	st, err := os.Stat(p)
	if err != nil {
		return nil
	}
	t := st.ModTime().UTC()
	return &t
}
