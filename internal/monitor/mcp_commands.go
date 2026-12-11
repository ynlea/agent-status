package monitor

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/internal/mcpclients"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// mcpCommandMaxTextBytes 遵循架构契约 4：result_json 中的大文本字段严格裁剪至 48 KiB 以内。
	mcpCommandMaxTextBytes       = 48 * 1024
	mcpCommandMaxStructuredBytes = 32 * 1024
	defaultMCPCmdTimeout         = 30 * time.Second
	maxMCPCmdTimeout             = 120 * time.Second
)

// isMCPCommand 判断命令类型是否属于 20 条原生 MCP 网关远程控制命令。
func isMCPCommand(cmdType string) bool {
	switch cmdType {
	case apitypes.CommandTypeMCPSyncConfig,
		apitypes.CommandTypeMCPGetStatus,
		apitypes.CommandTypeMCPScanClients,
		apitypes.CommandTypeMCPPreviewClient,
		apitypes.CommandTypeMCPApplyClient,
		apitypes.CommandTypeMCPUnapplyClient,
		apitypes.CommandTypeMCPListSnapshots,
		apitypes.CommandTypeMCPGetSnapshot,
		apitypes.CommandTypeMCPRestoreSnapshot,
		apitypes.CommandTypeMCPDeleteSnapshots,
		apitypes.CommandTypeMCPImportClients,
		apitypes.CommandTypeMCPTestUpstream,
		apitypes.CommandTypeMCPTestTool,
		apitypes.CommandTypeMCPReplayCall,
		apitypes.CommandTypeMCPGetCallDetail,
		apitypes.CommandTypeMCPGetServiceLogs,
		apitypes.CommandTypeMCPClearServiceLogs,
		apitypes.CommandTypeMCPWakeService,
		apitypes.CommandTypeMCPSleepService,
		apitypes.CommandTypeMCPSleepAllServices,
		apitypes.CommandTypeMCPFlushPrefixCache,
		apitypes.CommandTypeMCPDetectProxy,
		apitypes.CommandTypeMCPTestProxy:
		return true
	default:
		return false
	}
}

func (p *CommandController) runMCPCommand(cmd apitypes.MachineCommand) (string, error) {
	if p.MCP == nil {
		return "", fmt.Errorf("mcp gateway controller is not enabled on this monitor")
	}
	resJSON, err := p.MCP.HandleCommand(context.Background(), cmd)
	if err != nil {
		return resJSON, fmt.Errorf("%s", p.MCP.redactError(err.Error()))
	}
	return resJSON, nil
}

// HandleCommand 执行全部 20 条 mcp_* 远程命令并返回符合架构契约第 4 节格式的 result_json。
func (c *MCPController) HandleCommand(ctx context.Context, cmd apitypes.MachineCommand) (string, error) {
	if c == nil || c.gw == nil {
		return "", fmt.Errorf("mcp gateway is not initialized")
	}
	if ctx == nil {
		ctx = context.Background()
	}

	var mp apitypes.MCPCommandPayload
	if cmd.Payload.MCP != nil {
		mp = *cmd.Payload.MCP
	}

	switch cmd.Type {
	case apitypes.CommandTypeMCPSyncConfig:
		syncCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
		defer cancel()
		summary, _, err := c.SyncNow(syncCtx)
		if err != nil {
			return "", fmt.Errorf("sync mcp config: %w", err)
		}
		repCtx, repCancel := context.WithTimeout(ctx, 10*time.Second)
		_, _ = c.ReportNow(repCtx)
		repCancel()
		if summary == nil {
			summary = c.MachineSummary()
		}
		return marshalCompactJSON(summary)

	case apitypes.CommandTypeMCPGetStatus:
		c.RefreshClientStatuses()
		rep := c.BuildFullReport()
		return marshalCompactJSON(rep)

	case apitypes.CommandTypeMCPScanClients:
		includeCandidates := true
		if cmd.Payload.MCP != nil {
			includeCandidates = cmd.Payload.MCP.IncludeCandidates
		}
		res, err := c.ScanClients(includeCandidates, nil)
		if err != nil {
			return "", fmt.Errorf("scan mcp clients: %w", err)
		}
		c.setCachedClientStatuses(res.Clients)
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPPreviewClient:
		if strings.TrimSpace(mp.Client) == "" {
			return "", fmt.Errorf("client is required")
		}
		setupReq, err := c.buildClientSetupRequest(mp, true)
		if err != nil {
			return "", err
		}
		res, err := mcpclients.PreviewClient(c.clientsEnv(), setupReq)
		if err != nil {
			return "", err
		}
		red := c.redactor()
		res.CurrentContent = red.RedactConfigText(res.CurrentContent)
		res.ProposedContent = red.RedactConfigText(res.ProposedContent)
		res.DiffText = red.RedactConfigText(res.DiffText)
		var t1, t2, t3 bool
		res.CurrentContent, t1 = boundUTF8Text(res.CurrentContent, mcpCommandMaxTextBytes)
		res.ProposedContent, t2 = boundUTF8Text(res.ProposedContent, mcpCommandMaxTextBytes)
		res.DiffText, t3 = boundUTF8Text(res.DiffText, mcpCommandMaxTextBytes)
		if t1 || t2 || t3 {
			res.Truncated = true
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPApplyClient:
		if strings.TrimSpace(mp.Client) == "" {
			return "", fmt.Errorf("client is required")
		}
		setupReq, err := c.buildClientSetupRequest(mp, false)
		if err != nil {
			return "", err
		}
		res, err := mcpclients.ApplyClient(c.clientsEnv(), c.snapshotDir, setupReq)
		if err != nil {
			return "", err
		}
		c.patchCachedClientStatus(res.Client, res.Configured, res.ServerKey, res.TargetPath)
		c.signalReport()
		c.triggerClientStatusesRefreshAsync()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPUnapplyClient:
		if strings.TrimSpace(mp.Client) == "" {
			return "", fmt.Errorf("client is required")
		}
		unapplyReq := c.buildClientUnapplyRequest(mp)
		res, err := mcpclients.UnapplyClient(c.clientsEnv(), c.snapshotDir, unapplyReq)
		if err != nil {
			return "", err
		}
		c.patchCachedClientStatus(res.Client, res.Configured, res.ServerKey, res.TargetPath)
		c.signalReport()
		c.triggerClientStatusesRefreshAsync()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPListSnapshots:
		items, err := mcpclients.ListSnapshots(c.clientsEnv(), c.snapshotDir, mp.Client)
		if err != nil {
			return "", err
		}
		if items == nil {
			items = []apitypes.MCPClientSnapshot{}
		}
		return marshalCompactJSON(apitypes.MCPClientSnapshotsResult{Items: items})

	case apitypes.CommandTypeMCPGetSnapshot:
		if strings.TrimSpace(mp.SnapshotID) == "" {
			return "", fmt.Errorf("snapshot_id is required")
		}
		res, err := mcpclients.GetSnapshotContent(c.clientsEnv(), c.snapshotDir, mp.SnapshotID, false)
		if err != nil {
			return "", err
		}
		red := c.redactor()
		if !res.Binary {
			res.SnapshotContent = red.RedactConfigText(res.SnapshotContent)
			res.CurrentContent = red.RedactConfigText(res.CurrentContent)
			res.RestoredPreviewContent = red.RedactConfigText(res.RestoredPreviewContent)
		}
		var t1, t2, t3 bool
		res.SnapshotContent, t1 = boundUTF8Text(res.SnapshotContent, mcpCommandMaxTextBytes)
		res.CurrentContent, t2 = boundUTF8Text(res.CurrentContent, mcpCommandMaxTextBytes)
		res.RestoredPreviewContent, t3 = boundUTF8Text(res.RestoredPreviewContent, mcpCommandMaxTextBytes)
		if t1 || t2 || t3 {
			res.Truncated = true
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPRestoreSnapshot:
		if strings.TrimSpace(mp.SnapshotID) == "" {
			return "", fmt.Errorf("snapshot_id is required")
		}
		res, err := mcpclients.RestoreSnapshot(c.clientsEnv(), c.snapshotDir, mp.SnapshotID, mp.ExpectedSHA256)
		if err != nil {
			return "", err
		}
		c.RefreshClientStatuses()
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPDeleteSnapshots:
		var (
			res apitypes.MCPClientDeleteSnapshotsResult
			err error
		)
		if strings.TrimSpace(mp.SnapshotID) != "" {
			res, err = mcpclients.DeleteSnapshots(c.snapshotDir, []string{mp.SnapshotID})
		} else {
			res, err = mcpclients.PruneSnapshots(c.snapshotDir, mp.Client, mp.KeepLatest)
		}
		if err != nil {
			return "", err
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPImportClients:
		if len(mp.Imports) == 0 {
			return "", fmt.Errorf("imports selection is required")
		}
		if c.rep == nil {
			return "", fmt.Errorf("reporter not configured")
		}
		commitReq, buildWarnings, err := mcpclients.BuildImportCommit(c.clientsEnv(), c.buildScanOptions(true, nil), mp.Imports)
		if err != nil {
			return "", fmt.Errorf("build import commit: %w", err)
		}
		commitCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
		defer cancel()
		res, err := c.rep.CommitMCPImport(commitCtx, commitReq)
		if err != nil {
			return "", fmt.Errorf("commit mcp import: %w", err)
		}
		if len(buildWarnings) > 0 {
			res.Warnings = append(res.Warnings, buildWarnings...)
		}
		// 导入入库成功后立即同步新配置并触发后台自动探测，不再阻塞命令等待探测结束；
		// 探测与客户端状态刷新完成后会通过异步运行态上报与实时推送刷新界面。
		syncCtx, syncCancel := context.WithTimeout(ctx, 20*time.Second)
		if _, _, syncErr := c.SyncNow(syncCtx); syncErr != nil {
			res.Warnings = append(res.Warnings, "post-import sync warning: "+c.redactError(syncErr.Error()))
		}
		syncCancel()

		go func() {
			if c.isDraining() {
				return
			}
			c.RefreshClientStatuses()
			c.signalImmediateReport()
		}()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPTestUpstream:
		serviceID := resolveCommandServiceID(mp)
		if serviceID == "" {
			return "", fmt.Errorf("service_id or upstream_id is required")
		}
		timeout := clampCommandTimeout(mp.TimeoutSec)
		res := c.gw.TestUpstream(ctx, serviceID, timeout)
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPTestTool:
		if strings.TrimSpace(mp.ToolName) == "" {
			return "", fmt.Errorf("tool_name is required")
		}
		timeout := clampCommandTimeout(mp.TimeoutSec)
		res := c.gw.TestTool(ctx, mcp.ToolTestRequest{
			ServiceID:  mp.ServiceID,
			Scope:      mp.Scope,
			UpstreamID: mp.UpstreamID,
			ToolName:   mp.ToolName,
			Arguments:  mp.Arguments,
			ProjectID:  mp.ProjectID,
			ClientKind: mp.ClientKind,
			DryRun:     mp.DryRun,
			Timeout:    timeout,
		})
		boundToolTestResult(&res)
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPReplayCall:
		if strings.TrimSpace(mp.CallID) == "" {
			return "", fmt.Errorf("call_id is required")
		}
		timeout := clampCommandTimeout(mp.TimeoutSec)
		res := c.gw.ReplayCall(ctx, mp.CallID, mp.Arguments, timeout)
		boundToolTestResult(&res)
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPGetCallDetail:
		if strings.TrimSpace(mp.CallID) == "" {
			return "", fmt.Errorf("call_id is required")
		}
		detail, ok := c.gw.GetCallDetail(mp.CallID)
		if !ok || detail == nil {
			return "", fmt.Errorf("call detail %q not found", mp.CallID)
		}
		cp := *detail
		var tReq, tResp bool
		cp.RequestJSON, tReq = boundUTF8Text(cp.RequestJSON, mcpCommandMaxTextBytes)
		cp.ResponseJSON, tResp = boundUTF8Text(cp.ResponseJSON, mcpCommandMaxTextBytes)
		if tReq {
			cp.RequestTruncated = true
		}
		if tResp {
			cp.ResponseTruncated = true
		}
		return marshalCompactJSON(cp)

	case apitypes.CommandTypeMCPGetServiceLogs:
		serviceID := resolveCommandServiceID(mp)
		if serviceID == "" {
			return "", fmt.Errorf("service_id is required")
		}
		lines := mp.LogLines
		if lines <= 0 {
			lines = 200
		}
		if lines > 1000 {
			lines = 1000
		}
		res := c.gw.GetServiceLogs(serviceID, lines)
		if res.Entries == nil {
			res.Entries = []apitypes.MCPServiceLogEntry{}
		}
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPClearServiceLogs:
		serviceID := resolveCommandServiceID(mp)
		if serviceID == "" {
			return "", fmt.Errorf("service_id is required")
		}
		c.gw.ClearServiceLogs(serviceID)
		return marshalCompactJSON(map[string]interface{}{
			"ok":         true,
			"service_id": serviceID,
		})

	case apitypes.CommandTypeMCPWakeService:
		serviceID := resolveCommandServiceID(mp)
		if serviceID == "" {
			return "", fmt.Errorf("service_id is required")
		}
		res := c.gw.WakeService(ctx, serviceID)
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPSleepService:
		serviceID := resolveCommandServiceID(mp)
		if serviceID == "" {
			return "", fmt.Errorf("service_id is required")
		}
		res := c.gw.SleepService(ctx, serviceID)
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPSleepAllServices:
		res := c.gw.SleepAll(ctx, mp.IncludeAlwaysOn)
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPFlushPrefixCache:
		res := c.gw.FlushPrefixCache(mp.SessionIDs...)
		c.signalReport()
		return marshalCompactJSON(res)

	case apitypes.CommandTypeMCPDetectProxy:
		info := mcp.DetectSystemProxy()
		return marshalCompactJSON(info)

	case apitypes.CommandTypeMCPTestProxy:
		proxyCfg := mp.Proxy
		if proxyCfg == nil {
			if eff := c.gw.EffectiveConfig(); eff != nil {
				proxyCfg = eff.Proxy
			}
		}
		res := mcp.TestProxyConnectivity(ctx, proxyCfg, mp.TestURL)
		return marshalCompactJSON(res)

	default:
		return "", fmt.Errorf("unsupported mcp command: %s", cmd.Type)
	}
}

// ScanClients 探测全部 16 个预设客户端并按需扫描本机可导入 MCP 服务（供远程命令与 CLI 复用）。
func (c *MCPController) ScanClients(includeCandidates bool, extraProjectRoots []string) (apitypes.MCPClientScanResult, error) {
	opts := c.buildScanOptions(includeCandidates, extraProjectRoots)
	return mcpclients.ScanClients(c.clientsEnv(), opts)
}

// ResolveSetupRequest 构造客户端预览/写入请求（供远程命令与 CLI 复用）。
func (c *MCPController) ResolveSetupRequest(mp apitypes.MCPCommandPayload, redactPreview bool) (mcpclients.SetupRequest, error) {
	return c.buildClientSetupRequest(mp, redactPreview)
}

func (c *MCPController) buildScanOptions(includeCandidates bool, extraProjectRoots []string) mcpclients.ScanOptions {
	eff := c.gw.EffectiveConfig()
	serverKey := c.cfg.EffectiveMCPServerKey()
	existingGlobal := make(map[string]bool)
	existingDevice := make(map[string]bool)
	rootSet := make(map[string]struct{})
	var roots []string

	addRoot := func(r string) {
		r = strings.TrimSpace(r)
		if r == "" {
			return
		}
		if _, dup := rootSet[r]; dup {
			return
		}
		rootSet[r] = struct{}{}
		roots = append(roots, r)
	}

	if eff != nil {
		if strings.TrimSpace(eff.ServerKey) != "" {
			serverKey = eff.ServerKey
		}
		for _, r := range eff.ProjectRoots {
			addRoot(r)
		}
		for _, ru := range eff.Upstreams {
			if ru.LocalOnly {
				existingDevice[ru.Def.ID] = true
			} else if ru.Scope == apitypes.MCPScopeGlobal {
				existingGlobal[ru.Def.ID] = true
			}
		}
		for _, lu := range eff.DeviceOverride.LocalUpstreams {
			if strings.TrimSpace(lu.ID) != "" {
				existingDevice[strings.TrimSpace(lu.ID)] = true
			}
		}
	}
	for _, r := range extraProjectRoots {
		addRoot(r)
	}
	sort.Strings(roots)

	inc := includeCandidates
	return mcpclients.ScanOptions{
		MachineID:         c.cfg.MachineID,
		GatewayURL:        c.gw.EndpointURL(),
		ServerKey:         serverKey,
		IncludeCandidates: &inc,
		ProjectRoots:      roots,
		EnabledUpstreams:  c.enabledUpstreamKeys(),
		ExistingGlobalIDs: existingGlobal,
		ExistingDeviceIDs: existingDevice,
	}
}

func (c *MCPController) buildClientSetupRequest(mp apitypes.MCPCommandPayload, redactPreview bool) (mcpclients.SetupRequest, error) {
	eff := c.gw.EffectiveConfig()
	serverKey := strings.TrimSpace(mp.ServerKey)
	if serverKey == "" && eff != nil {
		serverKey = strings.TrimSpace(eff.ServerKey)
	}
	if serverKey == "" {
		serverKey = c.cfg.EffectiveMCPServerKey()
	}

	tok, err := c.resolveEntryToken(mp.TokenID)
	if err != nil {
		return mcpclients.SetupRequest{}, err
	}

	gwURL := c.gw.EndpointURL()
	if projID := strings.TrimSpace(mp.ProjectID); projID != "" {
		if u, err := url.Parse(gwURL); err == nil {
			q := u.Query()
			q.Set("project", projID)
			u.RawQuery = q.Encode()
			gwURL = u.String()
		}
	}

	return mcpclients.SetupRequest{
		Client:           strings.TrimSpace(mp.Client),
		TargetPath:       strings.TrimSpace(mp.TargetPath),
		GatewayURL:       gwURL,
		Token:            tok,
		ServerKey:        serverKey,
		ArchiveOldMCPs:   mp.ArchiveOldMCPs,
		ArchiveKeys:      append([]string(nil), mp.ArchiveKeys...),
		EnabledUpstreams: c.enabledUpstreamKeys(),
		ExpectedSHA256:   strings.TrimSpace(mp.ExpectedSHA256),
		RedactPreview:    redactPreview,
		MaxContentBytes:  mcpCommandMaxTextBytes,
	}, nil
}

func (c *MCPController) buildClientUnapplyRequest(mp apitypes.MCPCommandPayload) mcpclients.SetupRequest {
	eff := c.gw.EffectiveConfig()
	serverKey := strings.TrimSpace(mp.ServerKey)
	if serverKey == "" && eff != nil {
		serverKey = strings.TrimSpace(eff.ServerKey)
	}
	if serverKey == "" {
		serverKey = c.cfg.EffectiveMCPServerKey()
	}
	gwURL := c.gw.EndpointURL()
	if projID := strings.TrimSpace(mp.ProjectID); projID != "" {
		if u, err := url.Parse(gwURL); err == nil {
			q := u.Query()
			q.Set("project", projID)
			u.RawQuery = q.Encode()
			gwURL = u.String()
		}
	}
	return mcpclients.SetupRequest{
		Client:         strings.TrimSpace(mp.Client),
		TargetPath:     strings.TrimSpace(mp.TargetPath),
		GatewayURL:     gwURL,
		ServerKey:      serverKey,
		ExpectedSHA256: strings.TrimSpace(mp.ExpectedSHA256),
	}
}

func (c *MCPController) resolveEntryToken(tokenID string) (string, error) {
	want := strings.TrimSpace(tokenID)
	if want != "" {
		for _, t := range c.gw.EntryTokens() {
			if t.ID == want || strings.EqualFold(t.Name, want) {
				if strings.TrimSpace(t.Token) == "" {
					return "", fmt.Errorf("entry token %q has empty secret value", want)
				}
				return t.Token, nil
			}
		}
		return "", fmt.Errorf("entry token %q not found on this device", want)
	}
	if defTok, ok := c.gw.DefaultEntryToken(); ok && strings.TrimSpace(defTok.Token) != "" {
		return defTok.Token, nil
	}
	return "", fmt.Errorf("no entry token available on this device")
}

func resolveCommandServiceID(mp apitypes.MCPCommandPayload) string {
	if sid := strings.TrimSpace(mp.ServiceID); sid != "" {
		return sid
	}
	if uid := strings.TrimSpace(mp.UpstreamID); uid != "" {
		return apitypes.MCPServiceID(mp.Scope, uid)
	}
	return ""
}

func clampCommandTimeout(sec int) time.Duration {
	if sec <= 0 {
		return defaultMCPCmdTimeout
	}
	d := time.Duration(sec) * time.Second
	if d > maxMCPCmdTimeout {
		return maxMCPCmdTimeout
	}
	return d
}

func boundToolTestResult(res *apitypes.MCPToolTestResult) {
	if res == nil {
		return
	}
	var t1, t2, tErr bool
	res.RedactedRequest, t1 = boundUTF8Text(res.RedactedRequest, mcpCommandMaxTextBytes)
	res.RedactedResponse, t2 = boundUTF8Text(res.RedactedResponse, mcpCommandMaxTextBytes)
	res.Error, tErr = boundUTF8Text(res.Error, 4*1024)
	if t1 || t2 || tErr {
		res.Truncated = true
	}

	// 限制 StructuredContent 字节上限，避免超大载荷触发服务端 256 KiB 半截 JSON 截断。
	if len(res.StructuredContent) > mcpCommandMaxStructuredBytes {
		res.StructuredContent = nil
		res.Truncated = true
	}

	// 限制 Content 内容块总字节预算（<= 48 KiB），按 UTF-8 边界截断并丢弃超出预算的后续块。
	if len(res.Content) > 0 {
		remaining := mcpCommandMaxTextBytes
		bounded := make([]apitypes.MCPToolContentBlock, 0, len(res.Content))
		for _, blk := range res.Content {
			if remaining <= 0 {
				res.Truncated = true
				break
			}
			var trunc bool
			if len(blk.Text) > 0 {
				blk.Text, trunc = boundUTF8Text(blk.Text, remaining)
				if trunc {
					res.Truncated = true
				}
				remaining -= len(blk.Text)
			}
			if len(blk.Data) > 0 {
				if remaining <= 0 {
					blk.Data = ""
					res.Truncated = true
				} else {
					blk.Data, trunc = boundUTF8Text(blk.Data, remaining)
					if trunc {
						res.Truncated = true
					}
					remaining -= len(blk.Data)
				}
			}
			if len(blk.Description) > 0 {
				if remaining <= 0 {
					blk.Description = ""
					res.Truncated = true
				} else {
					blk.Description, trunc = boundUTF8Text(blk.Description, remaining)
					if trunc {
						res.Truncated = true
					}
					remaining -= len(blk.Description)
				}
			}
			bounded = append(bounded, blk)
		}
		res.Content = bounded
	}
}

func boundUTF8Text(s string, maxBytes int) (string, bool) {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s, false
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut], true
}

func marshalCompactJSON(v interface{}) (string, error) {
	raw, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}
