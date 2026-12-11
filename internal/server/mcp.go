package server

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/auth"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	mcpMaxConfigBodyBytes = 1 << 20 // 1 MiB
	mcpMaxImportBodyBytes = 4 << 20 // 4 MiB
	mcpMaxReportBodyBytes = 8 << 20 // 8 MiB
)

type mcpSecretKeyChecker interface {
	HasMCPSecretKey() bool
}

// ensureMCPSecretKey 初始化 MCP 密钥库主密钥：优先 Server.SecretKey -> AGENT_STATUS_SECRET_KEY -> Server.Key。
func (s *Server) ensureMCPSecretKey() {
	if s.Store == nil {
		return
	}
	s.mcpKeyOnce.Do(func() {
		if k := strings.TrimSpace(s.SecretKey); k != "" {
			s.Store.SetMCPSecretKey(k)
			return
		}
		if k := strings.TrimSpace(os.Getenv("AGENT_STATUS_SECRET_KEY")); k != "" {
			s.Store.SetMCPSecretKey(k)
			return
		}
		if checker, ok := s.Store.(mcpSecretKeyChecker); ok && checker.HasMCPSecretKey() {
			return
		}
		if k := strings.TrimSpace(s.Key); k != "" {
			s.Store.SetMCPSecretKey(k)
		}
	})
}

func (s *Server) writeMCPError(w http.ResponseWriter, err error, logMsg string) {
	switch {
	case errors.Is(err, store.ErrMCPInvalidInput):
		writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
	case errors.Is(err, store.ErrMCPNotFound):
		writeErr(w, http.StatusNotFound, "not_found", err.Error())
	case errors.Is(err, store.ErrMCPConflict):
		writeErr(w, http.StatusConflict, "conflict", err.Error())
	case errors.Is(err, store.ErrMCPSecretKeyNotSet):
		s.log().Error("MCP 加密主密钥未配置", "操作", logMsg, "错误", err)
		writeErr(w, http.StatusInternalServerError, "secret_key_missing", err.Error())
	default:
		s.log().Error(logMsg, "错误", err)
		writeErr(w, http.StatusInternalServerError, "internal_error", "internal store error")
	}
}

// notifyMCPConfigUpdated 在任意配置变更后向前端广播，并唤醒目标或全部在线监测端拉取最新配置。
func (s *Server) notifyMCPConfigUpdated(version int64, machineID, reason string) {
	if s.Hub == nil {
		return
	}
	ev := apitypes.WSEvent{
		Type: apitypes.WSMCPConfigUpdated,
		Payload: apitypes.WSMCPConfigUpdatedPayload{
			Version:   version,
			MachineID: strings.TrimSpace(machineID),
			Reason:    reason,
			At:        time.Now().UTC(),
		},
	}
	s.Hub.Broadcast(ev)
	if mid := strings.TrimSpace(machineID); mid != "" {
		s.Hub.PushToMonitor(mid, ev)
		return
	}
	s.Hub.BroadcastMonitors(ev)
}

func (s *Server) broadcastMCPStatusUpdated(machineID string, summary apitypes.MCPMachineSummary) {
	if s.Hub == nil || strings.TrimSpace(machineID) == "" {
		return
	}
	s.Hub.Broadcast(apitypes.WSEvent{
		Type: apitypes.WSMCPStatusUpdated,
		Payload: apitypes.WSMCPStatusUpdatedPayload{
			MachineID: machineID,
			Summary:   summary,
			At:        time.Now().UTC(),
		},
	})
}

func (s *Server) broadcastMCPCallsUpdated(machineID string, accepted int) {
	if s.Hub == nil || accepted <= 0 || strings.TrimSpace(machineID) == "" {
		return
	}
	s.Hub.Broadcast(apitypes.WSEvent{
		Type: apitypes.WSMCPCallsUpdated,
		Payload: apitypes.WSMCPCallsUpdatedPayload{
			MachineID: machineID,
			Accepted:  accepted,
			At:        time.Now().UTC(),
		},
	})
}

// notifyMonitorMCPLiveWatch 按需向指定设备的监测端开启或关闭实时路由事件推流。
func (s *Server) notifyMonitorMCPLiveWatch(machineID string, active bool) {
	if s.Hub == nil || strings.TrimSpace(machineID) == "" {
		return
	}
	s.Hub.PushToMonitor(machineID, apitypes.WSEvent{
		Type: apitypes.WSMCPLiveWatch,
		Payload: apitypes.WSMCPLiveWatchPayload{
			MachineID: machineID,
			Active:    active,
			At:        time.Now().UTC(),
		},
	})
}

// handleMonitorWSMessage 消费监测端上行推送的实时路由事件（仅当页面订阅开启时产生）。
func (s *Server) handleMonitorWSMessage(machineID string, data []byte) {
	if s.Hub == nil || len(data) == 0 || strings.TrimSpace(machineID) == "" {
		return
	}
	var env struct {
		Type    string          `json:"type"`
		Payload json.RawMessage `json:"payload"`
	}
	if err := json.Unmarshal(data, &env); err != nil {
		return
	}
	switch env.Type {
	case apitypes.WSMCPLiveCall:
		var ev apitypes.MCPLiveCallEvent
		if err := json.Unmarshal(env.Payload, &ev); err != nil {
			return
		}
		ev.MachineID = machineID
		if s.Hub.BroadcastMCPLiveCall(machineID, ev) {
			s.notifyMonitorMCPLiveWatch(machineID, false)
		}
	case apitypes.WSMCPLiveSnapshot:
		var snap apitypes.WSMCPLiveSnapshotPayload
		if err := json.Unmarshal(env.Payload, &snap); err != nil {
			return
		}
		if s.Hub.BroadcastMCPLiveSnapshot(machineID, snap.InFlight) {
			s.notifyMonitorMCPLiveWatch(machineID, false)
		}
	}
}

// handleMCPLiveWS 为网关「实时路由」页面提供页面级按需实时推流连接：
// 仅当客户端打开此页面并连接到 /api/v1/mcp/live/ws?machine_id=... 时激活监测端推流，断连即停。
func (s *Server) handleMCPLiveWS(w http.ResponseWriter, r *http.Request) {
	if !auth.Check(r, s.Key) {
		writeErr(w, http.StatusUnauthorized, "unauthorized", "invalid or missing key")
		return
	}
	machineID := strings.TrimSpace(r.URL.Query().Get("machine_id"))
	if machineID == "" || strings.EqualFold(machineID, "all") {
		machineID = mcpLiveAllKey
	}
	c, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	activatedMachines, snapshot := s.Hub.AddMCPLiveWatcher(machineID, c)
	defer func() {
		for _, mid := range s.Hub.RemoveMCPLiveWatcher(c) {
			s.notifyMonitorMCPLiveWatch(mid, false)
		}
	}()

	configureClientWSKeepalive(c)

	s.Hub.SendMCPLiveSnapshotToConn(c, machineID, snapshot)
	for _, mid := range activatedMachines {
		s.notifyMonitorMCPLiveWatch(mid, true)
	}

	for {
		if _, _, err := c.ReadMessage(); err != nil {
			return
		}
		_ = c.SetReadDeadline(time.Now().Add(wsReadTimeout))
	}
}

func mcpGatewaySummaryChanged(prev, cur *apitypes.MCPMachineSummary) bool {
	if prev == nil && cur == nil {
		return false
	}
	if prev == nil || cur == nil {
		return true
	}
	a, b := *prev, *cur
	a.UpdatedAt = time.Time{}
	b.UpdatedAt = time.Time{}
	return a != b
}

func decodeLimitedJSON(w http.ResponseWriter, r *http.Request, limit int64, dst interface{}) error {
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
	if err := dec.Decode(dst); err != nil {
		return err
	}
	return nil
}

// handleMCP 统一路由 /api/v1/mcp/* 下的配置控制面、监测端同步上报与可观测性接口。
func (s *Server) handleMCP(w http.ResponseWriter, r *http.Request) {
	s.ensureMCPSecretKey()
	sub := strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/mcp/"), "/")
	if sub == "" {
		writeErr(w, http.StatusNotFound, "not_found", "mcp route required")
		return
	}
	parts := strings.Split(sub, "/")

	switch parts[0] {
	case "config":
		if len(parts) == 1 {
			s.handleMCPConfig(w, r)
			return
		}
	case "settings":
		if len(parts) == 1 {
			s.handleMCPSettings(w, r)
			return
		}
	case "upstreams":
		if len(parts) == 1 {
			s.handleMCPUpstreams(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleMCPUpstreamItem(w, r, parts[1])
			return
		}
	case "agents":
		if len(parts) == 3 && parts[1] == "visibility" && parts[2] == "batch" {
			s.handleMCPAgentsVisibilityBatch(w, r)
			return
		}
	case "projects":
		if len(parts) == 1 {
			s.handleMCPProjects(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleMCPProjectItem(w, r, parts[1])
			return
		}
		if len(parts) == 4 && parts[2] == "upstreams" {
			s.handleMCPProjectUpstreamItem(w, r, parts[1], parts[3])
			return
		}
	case "overview":
		if len(parts) == 1 {
			s.handleMCPMachinesOverview(w, r)
			return
		}
	case "machines", "devices":
		if len(parts) == 1 {
			s.handleMCPMachinesOverview(w, r)
			return
		}
		machineID := parts[1]
		if len(parts) == 2 || (len(parts) == 3 && parts[2] == "status") {
			s.handleMCPMachineDetail(w, r, machineID)
			return
		}
		if len(parts) == 3 && parts[2] == "override" {
			s.handleMCPDeviceOverride(w, r, machineID)
			return
		}
		if len(parts) == 3 && parts[2] == "sync" {
			s.handleMCPMachineSyncTrigger(w, r, machineID)
			return
		}
	case "secrets":
		if len(parts) == 1 {
			s.handleMCPSecretsList(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleMCPSecretItem(w, r, parts[1])
			return
		}
	case "tokens":
		if len(parts) == 1 {
			s.handleMCPTokens(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleMCPTokenItem(w, r, parts[1])
			return
		}
		if len(parts) == 3 && parts[2] == "rotate" {
			s.handleMCPTokenRotate(w, r, parts[1])
			return
		}
		if len(parts) == 3 && parts[2] == "reveal" {
			s.handleMCPTokenReveal(w, r, parts[1])
			return
		}
	case "tool-overrides":
		if len(parts) == 1 {
			s.handleMCPToolOverrides(w, r)
			return
		}
	case "sync":
		if len(parts) == 1 {
			s.handleMCPSync(w, r)
			return
		}
	case "report":
		if len(parts) == 1 {
			s.handleMCPReport(w, r)
			return
		}
	case "import":
		if len(parts) == 2 && parts[1] == "commit" {
			s.handleMCPImportCommit(w, r)
			return
		}
	case "calls":
		if len(parts) == 1 {
			s.handleMCPCalls(w, r)
			return
		}
	case "analytics":
		if len(parts) == 1 {
			s.handleMCPAnalytics(w, r)
			return
		}
	}
	writeErr(w, http.StatusNotFound, "not_found", "unknown mcp endpoint")
}

func (s *Server) handleMCPConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	snap, err := s.Store.GetMCPConfigSnapshot()
	if err != nil {
		s.writeMCPError(w, err, "获取 MCP 配置快照失败")
		return
	}
	writeJSON(w, http.StatusOK, snap)
}

func (s *Server) handleMCPSettings(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		snap, err := s.Store.GetMCPConfigSnapshot()
		if err != nil {
			s.writeMCPError(w, err, "获取 MCP 全局设置失败")
			return
		}
		writeJSON(w, http.StatusOK, snap.Settings)
	case http.MethodPut, http.MethodPatch:
		// 预加载当前生效设置，兼容部分字段更新的同时仍严格校验显式传入的越界数值。
		req := apitypes.DefaultMCPGatewaySettings()
		if snap, err := s.Store.GetMCPConfigSnapshot(); err == nil {
			req = snap.Settings
		}
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpdateMCPSettings(req)
		if err != nil {
			s.writeMCPError(w, err, "更新 MCP 全局设置失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "settings_updated")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:       true,
			Version:  ver,
			Settings: &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or PUT required")
	}
}

func (s *Server) handleMCPUpstreams(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		snap, err := s.Store.GetMCPConfigSnapshot()
		if err != nil {
			s.writeMCPError(w, err, "获取 MCP 全局上游列表失败")
			return
		}
		writeJSON(w, http.StatusOK, apitypes.MCPUpstreamsListResponse{
			Version: snap.Version,
			Items:   snap.Upstreams,
		})
	case http.MethodPost:
		var req apitypes.MCPUpstreamTemplate
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.Scope = apitypes.MCPScopeGlobal
		saved, ver, err := s.Store.UpsertMCPUpstream(req)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 全局上游模板失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "upstream_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:       true,
			Version:  ver,
			Upstream: &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or POST required")
	}
}

func (s *Server) handleMCPUpstreamItem(w http.ResponseWriter, r *http.Request, id string) {
	switch r.Method {
	case http.MethodPut:
		var req apitypes.MCPUpstreamTemplate
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.ID = id
		req.Scope = apitypes.MCPScopeGlobal
		saved, ver, err := s.Store.UpsertMCPUpstream(req)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 全局上游模板失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "upstream_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:       true,
			Version:  ver,
			Upstream: &saved,
		})
	case http.MethodDelete:
		ver, err := s.Store.DeleteMCPUpstream(apitypes.MCPScopeGlobal, id)
		if err != nil {
			s.writeMCPError(w, err, "删除 MCP 全局上游模板失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "upstream_deleted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT or DELETE required")
	}
}

// handleMCPAgentsVisibilityBatch 原子批量更新多个全局或本机上游服务对单个代理的可见性规则。
func (s *Server) handleMCPAgentsVisibilityBatch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.MCPAgentVisibilityBatchRequest
	if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	resp, err := s.Store.BatchUpdateMCPAgentVisibility(req)
	if err != nil {
		s.writeMCPError(w, err, "批量更新 MCP 代理可见性失败")
		return
	}
	if len(resp.UpdatedUpstreams) > 0 || len(resp.UpdatedOverrides) > 0 {
		targetMachine := ""
		if len(resp.UpdatedUpstreams) == 0 && len(resp.UpdatedOverrides) == 1 {
			targetMachine = resp.UpdatedOverrides[0].MachineID
		}
		s.notifyMCPConfigUpdated(resp.Version, targetMachine, "agent_visibility_batch_updated")
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMCPProjects(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		snap, err := s.Store.GetMCPConfigSnapshot()
		if err != nil {
			s.writeMCPError(w, err, "获取 MCP 项目列表失败")
			return
		}
		writeJSON(w, http.StatusOK, apitypes.MCPProjectsListResponse{
			Version: snap.Version,
			Items:   snap.Projects,
		})
	case http.MethodPost:
		var req apitypes.MCPProject
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpsertMCPProject(req)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 项目失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "project_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
			Project: &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or POST required")
	}
}

func (s *Server) handleMCPProjectItem(w http.ResponseWriter, r *http.Request, id string) {
	switch r.Method {
	case http.MethodPut:
		var req apitypes.MCPProject
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.ID = id
		saved, ver, err := s.Store.UpsertMCPProject(req)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 项目失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "project_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
			Project: &saved,
		})
	case http.MethodDelete:
		ver, err := s.Store.DeleteMCPProject(id)
		if err != nil {
			s.writeMCPError(w, err, "删除 MCP 项目失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "project_deleted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT or DELETE required")
	}
}

func (s *Server) handleMCPProjectUpstreamItem(w http.ResponseWriter, r *http.Request, projectID, upstreamID string) {
	switch r.Method {
	case http.MethodPut:
		var req apitypes.MCPUpstreamTemplate
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.ID = upstreamID
		req.Scope = projectID
		saved, ver, err := s.Store.UpsertMCPUpstream(req)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 项目级上游失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "project_upstream_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:       true,
			Version:  ver,
			Upstream: &saved,
		})
	case http.MethodDelete:
		ver, err := s.Store.DeleteMCPUpstream(projectID, upstreamID)
		if err != nil {
			s.writeMCPError(w, err, "删除 MCP 项目级上游失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "project_upstream_deleted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT or DELETE required")
	}
}

func (s *Server) handleMCPMachinesOverview(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	resp, err := s.Store.ListMCPMachines()
	if err != nil {
		s.writeMCPError(w, err, "获取多设备 MCP 总览失败")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMCPMachineDetail(w http.ResponseWriter, r *http.Request, machineID string) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	resp, err := s.Store.GetMCPMachineDetail(machineID)
	if err != nil {
		s.writeMCPError(w, err, "获取单机 MCP 详情失败")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMCPDeviceOverride(w http.ResponseWriter, r *http.Request, machineID string) {
	switch r.Method {
	case http.MethodGet:
		ov, err := s.Store.GetMCPDeviceOverride(machineID)
		if err != nil {
			s.writeMCPError(w, err, "获取单机 MCP 覆写失败")
			return
		}
		writeJSON(w, http.StatusOK, ov)
	case http.MethodPut, http.MethodPatch:
		var req apitypes.MCPDeviceOverride
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.MachineID = machineID
		saved, ver, err := s.Store.UpsertMCPDeviceOverride(req)
		if err != nil {
			s.writeMCPError(w, err, "保存单机 MCP 覆写失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, saved.MachineID, "device_override_updated")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:       true,
			Version:  ver,
			Override: &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or PUT required")
	}
}

// handleMCPMachineSyncTrigger 显式触发单台设备的配置同步：同时入队 mcp_sync_config 命令并即时 WS 推送。
func (s *Server) handleMCPMachineSyncTrigger(w http.ResponseWriter, r *http.Request, machineID string) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	ver := s.Store.GetMCPConfigVersion()
	cmd, err := s.Store.EnqueueCommand(mid, apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeMCPSyncConfig,
		Payload: apitypes.CommandPayload{
			MCP: &apitypes.MCPCommandPayload{
				TargetVersion: ver,
			},
		},
	})
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	s.broadcastCommand(cmd)
	s.notifyMonitorCommands(mid)
	pushed := false
	if s.Hub != nil {
		pushed = s.Hub.PushToMonitor(mid, apitypes.WSEvent{
			Type: apitypes.WSMCPConfigUpdated,
			Payload: apitypes.WSMCPConfigUpdatedPayload{
				Version:   ver,
				MachineID: mid,
				Reason:    "manual_sync",
				At:        time.Now().UTC(),
			},
		})
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"ok":         true,
		"version":    ver,
		"command_id": cmd.ID,
		"status":     cmd.Status,
		"command":    cmd,
		"pushed":     pushed,
	})
}

func (s *Server) handleMCPSecretsList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	scope := strings.TrimSpace(r.URL.Query().Get("scope"))
	items, err := s.Store.ListMCPSecrets(scope)
	if err != nil {
		s.writeMCPError(w, err, "获取 MCP 密钥列表失败")
		return
	}
	writeJSON(w, http.StatusOK, apitypes.MCPSecretsListResponse{
		Version: s.Store.GetMCPConfigVersion(),
		Items:   items,
	})
}

func (s *Server) handleMCPSecretItem(w http.ResponseWriter, r *http.Request, name string) {
	switch r.Method {
	case http.MethodPut:
		var req apitypes.MCPSecretUpsertRequest
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		scope := strings.TrimSpace(req.Scope)
		if scope == "" {
			scope = strings.TrimSpace(r.URL.Query().Get("scope"))
		}
		meta, ver, err := s.Store.UpsertMCPSecret(scope, name, req.Description, req.Value)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 加密密钥失败")
			return
		}
		targetMachine := ""
		if strings.HasPrefix(meta.Scope, "machine:") {
			targetMachine = strings.TrimPrefix(meta.Scope, "machine:")
		}
		s.notifyMCPConfigUpdated(ver, targetMachine, "secret_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
			Secret:  &meta,
		})
	case http.MethodDelete:
		scope := strings.TrimSpace(r.URL.Query().Get("scope"))
		normScope, err := store.ValidateMCPSecretScope(scope)
		if err != nil {
			s.writeMCPError(w, err, "校验 MCP 密钥作用域失败")
			return
		}
		ver, err := s.Store.DeleteMCPSecret(normScope, name)
		if err != nil {
			s.writeMCPError(w, err, "删除 MCP 加密密钥失败")
			return
		}
		targetMachine := ""
		if strings.HasPrefix(normScope, "machine:") {
			targetMachine = strings.TrimPrefix(normScope, "machine:")
		}
		s.notifyMCPConfigUpdated(ver, targetMachine, "secret_deleted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT or DELETE required")
	}
}

func (s *Server) handleMCPTokens(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		items, err := s.Store.ListMCPEntryTokens()
		if err != nil {
			s.writeMCPError(w, err, "获取 MCP 入口令牌列表失败")
			return
		}
		writeJSON(w, http.StatusOK, apitypes.MCPEntryTokensListResponse{
			Version: s.Store.GetMCPConfigVersion(),
			Items:   items,
		})
	case http.MethodPost:
		var req apitypes.MCPEntryTokenUpsertRequest
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		tok, ver, err := s.Store.CreateMCPEntryToken(req, false)
		if err != nil {
			s.writeMCPError(w, err, "创建 MCP 入口令牌失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, tok.MachineID, "token_created")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
			Token:   &tok,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or POST required")
	}
}

func (s *Server) handleMCPTokenItem(w http.ResponseWriter, r *http.Request, id string) {
	switch r.Method {
	case http.MethodPatch, http.MethodPut:
		var req apitypes.MCPEntryTokenUpsertRequest
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		tok, ver, err := s.Store.UpdateMCPEntryToken(id, req)
		if err != nil {
			s.writeMCPError(w, err, "更新 MCP 入口令牌失败")
			return
		}
		// 令牌作用域可能发生切换，通知全体在线监测端重新同步以防旧设备仍缓存失效令牌。
		s.notifyMCPConfigUpdated(ver, "", "token_updated")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
			Token:   &tok,
		})
	case http.MethodDelete:
		ver, err := s.Store.DeleteMCPEntryToken(id)
		if err != nil {
			s.writeMCPError(w, err, "删除 MCP 入口令牌失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "token_deleted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PATCH or DELETE required")
	}
}

func (s *Server) handleMCPTokenRotate(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	tok, ver, err := s.Store.RotateMCPEntryToken(id)
	if err != nil {
		s.writeMCPError(w, err, "轮换 MCP 入口令牌失败")
		return
	}
	s.notifyMCPConfigUpdated(ver, tok.MachineID, "token_rotated")
	writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
		OK:      true,
		Version: ver,
		Token:   &tok,
	})
}

func (s *Server) handleMCPTokenReveal(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	tok, err := s.Store.RevealMCPEntryToken(id)
	if err != nil {
		s.writeMCPError(w, err, "查看 MCP 入口令牌明文失败")
		return
	}
	writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
		OK:      true,
		Version: s.Store.GetMCPConfigVersion(),
		Token:   &tok,
	})
}

func (s *Server) handleMCPToolOverrides(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		serviceID := strings.TrimSpace(r.URL.Query().Get("service_id"))
		items, err := s.Store.ListMCPToolOverrides(serviceID)
		if err != nil {
			s.writeMCPError(w, err, "获取 MCP 工具覆写列表失败")
			return
		}
		writeJSON(w, http.StatusOK, apitypes.MCPToolOverridesListResponse{
			Version: s.Store.GetMCPConfigVersion(),
			Items:   items,
		})
	case http.MethodPut:
		var req apitypes.MCPToolOverride
		if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpsertMCPToolOverride(req)
		if err != nil {
			s.writeMCPError(w, err, "保存 MCP 工具覆写失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "tool_override_upserted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:           true,
			Version:      ver,
			ToolOverride: &saved,
		})
	case http.MethodDelete:
		qv := r.URL.Query()
		serviceID := strings.TrimSpace(qv.Get("service_id"))
		origName := strings.TrimSpace(qv.Get("original_tool_name"))
		scopeType := strings.TrimSpace(qv.Get("scope_type"))
		scopeID := strings.TrimSpace(qv.Get("scope_id"))
		if serviceID == "" && origName == "" && r.Body != nil {
			var body apitypes.MCPToolOverride
			if err := decodeLimitedJSON(w, r, mcpMaxConfigBodyBytes, &body); err == nil {
				serviceID = body.ServiceID
				origName = body.OriginalToolName
				scopeType = body.ScopeType
				scopeID = body.ScopeID
			}
		}
		ver, err := s.Store.DeleteMCPToolOverride(serviceID, origName, scopeType, scopeID)
		if err != nil {
			s.writeMCPError(w, err, "删除 MCP 工具覆写失败")
			return
		}
		s.notifyMCPConfigUpdated(ver, "", "tool_override_deleted")
		writeJSON(w, http.StatusOK, apitypes.MCPMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET, PUT or DELETE required")
	}
}

// handleMCPSync 面向已鉴权监测端下发版本化配置同步包，支持 since_version 304 协商并自动确保默认入口令牌存在。
func (s *Server) handleMCPSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	qv := r.URL.Query()
	machineID := strings.TrimSpace(qv.Get("machine_id"))
	if machineID == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id query required")
		return
	}

	var sinceVersion int64
	hasSince := false
	if raw := strings.TrimSpace(qv.Get("since_version")); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || n < 0 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid since_version")
			return
		}
		sinceVersion = n
		hasSince = true
	}

	// 若网关处于启用状态，先确保默认全局入口令牌已落库，再判定 since_version 是否已最新。
	snap, err := s.Store.GetMCPConfigSnapshot()
	if err != nil {
		s.writeMCPError(w, err, "读取 MCP 配置版本失败")
		return
	}
	curVersion := snap.Version
	if snap.Settings.DefaultEnabled {
		_, ver, created, err := s.Store.EnsureDefaultMCPEntryToken()
		if err != nil {
			s.writeMCPError(w, err, "确保默认 MCP 入口令牌失败")
			return
		}
		curVersion = ver
		if created {
			s.notifyMCPConfigUpdated(ver, "", "default_token_created")
		}
	}
	if hasSince && sinceVersion >= curVersion {
		w.WriteHeader(http.StatusNotModified)
		return
	}

	env, err := s.Store.BuildMCPSyncEnvelope(machineID)
	if err != nil {
		s.writeMCPError(w, err, "构建 MCP 配置同步包失败")
		return
	}
	writeJSON(w, http.StatusOK, env)
}

func (s *Server) handleMCPReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.MCPGatewayReportRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, mcpMaxReportBodyBytes)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	if strings.TrimSpace(req.MachineID) == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	accepted, ver, err := s.Store.ApplyMCPGatewayReport(req)
	if err != nil {
		s.writeMCPError(w, err, "入库 MCP 网关运行态上报失败")
		return
	}
	s.broadcastMCPStatusUpdated(req.MachineID, req.Summary)
	if accepted > 0 {
		s.broadcastMCPCallsUpdated(req.MachineID, accepted)
	}
	writeJSON(w, http.StatusOK, apitypes.MCPGatewayReportResponse{
		OK:            true,
		CallsAccepted: accepted,
		ConfigVersion: ver,
	})
}

func (s *Server) handleMCPImportCommit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.MCPImportCommitRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, mcpMaxImportBodyBytes)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	res, err := s.Store.CommitMCPImport(req)
	if err != nil {
		s.writeMCPError(w, err, "提交 MCP 客户端扫描导入失败")
		return
	}
	if res.Created > 0 || res.Updated > 0 || res.SecretsCreated > 0 {
		// 若包含全局/项目模板或全局密钥则广播全体监测端，否则仅定向通知目标设备。
		targetMachine := strings.TrimSpace(req.MachineID)
		if len(req.GlobalUpstreams) > 0 || len(req.ProjectUpstreams) > 0 {
			targetMachine = ""
		} else {
			for _, sec := range req.Secrets {
				sc := strings.TrimSpace(sec.Scope)
				if sc == "" || sc == apitypes.MCPScopeGlobal {
					targetMachine = ""
					break
				}
			}
		}
		s.notifyMCPConfigUpdated(res.ConfigVersion, targetMachine, "import_committed")
	}
	writeJSON(w, http.StatusOK, res)
}

func parseMCPTimeQuery(raw string) (time.Time, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return time.Time{}, nil
	}
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t.UTC(), nil
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t.UTC(), nil
	}
	if n, err := strconv.ParseInt(raw, 10, 64); err == nil {
		if n >= 1_000_000_000_000 {
			return time.UnixMilli(n).UTC(), nil
		}
		return time.Unix(n, 0).UTC(), nil
	}
	return time.Time{}, store.ErrMCPInvalidInput
}

func (s *Server) handleMCPCalls(w http.ResponseWriter, r *http.Request) {
	qv := r.URL.Query()
	switch r.Method {
	case http.MethodGet:
		q := apitypes.MCPCallsQuery{
			MachineID:      strings.TrimSpace(qv.Get("machine_id")),
			SessionID:      strings.TrimSpace(qv.Get("session_id")),
			AgentSessionID: strings.TrimSpace(qv.Get("agent_session_id")),
			Client:         strings.TrimSpace(qv.Get("client")),
			ProjectID:      strings.TrimSpace(qv.Get("project_id")),
			UpstreamID:     strings.TrimSpace(qv.Get("upstream_id")),
			Tool:           strings.TrimSpace(qv.Get("tool")),
			Status:         strings.TrimSpace(qv.Get("status")),
			Keyword:        strings.TrimSpace(qv.Get("q")),
		}
		if q.Keyword == "" {
			q.Keyword = strings.TrimSpace(qv.Get("keyword"))
		}
		if raw := strings.TrimSpace(qv.Get("from")); raw != "" {
			t, err := parseMCPTimeQuery(raw)
			if err != nil {
				writeErr(w, http.StatusBadRequest, "invalid_query", "invalid from (use RFC3339 or Unix seconds)")
				return
			}
			q.From = t
		}
		if raw := strings.TrimSpace(qv.Get("to")); raw != "" {
			t, err := parseMCPTimeQuery(raw)
			if err != nil {
				writeErr(w, http.StatusBadRequest, "invalid_query", "invalid to (use RFC3339 or Unix seconds)")
				return
			}
			q.To = t
		}
		if raw := strings.TrimSpace(qv.Get("limit")); raw != "" {
			n, err := strconv.Atoi(raw)
			if err != nil || n < 0 {
				writeErr(w, http.StatusBadRequest, "invalid_query", "invalid limit")
				return
			}
			q.Limit = n
		}
		if raw := strings.TrimSpace(qv.Get("offset")); raw != "" {
			n, err := strconv.Atoi(raw)
			if err != nil || n < 0 {
				writeErr(w, http.StatusBadRequest, "invalid_query", "invalid offset")
				return
			}
			q.Offset = n
		}
		resp, err := s.Store.ListMCPCalls(q)
		if err != nil {
			s.writeMCPError(w, err, "查询 MCP 调用摘要失败")
			return
		}
		writeJSON(w, http.StatusOK, resp)

	case http.MethodDelete:
		machineID := strings.TrimSpace(qv.Get("machine_id"))
		var beforePtr *time.Time
		if raw := strings.TrimSpace(qv.Get("before")); raw != "" {
			t, err := parseMCPTimeQuery(raw)
			if err != nil {
				writeErr(w, http.StatusBadRequest, "invalid_query", "invalid before (use RFC3339 or Unix seconds)")
				return
			}
			beforePtr = &t
		}
		deleted, err := s.Store.DeleteMCPCalls(machineID, beforePtr)
		if err != nil {
			s.writeMCPError(w, err, "清理 MCP 调用摘要失败")
			return
		}
		writeJSON(w, http.StatusOK, map[string]interface{}{
			"ok":      true,
			"deleted": deleted,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or DELETE required")
	}
}

func (s *Server) handleMCPAnalytics(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	qv := r.URL.Query()
	q := apitypes.MCPAnalyticsQuery{
		MachineID:      strings.TrimSpace(qv.Get("machine_id")),
		SessionID:      strings.TrimSpace(qv.Get("session_id")),
		AgentSessionID: strings.TrimSpace(qv.Get("agent_session_id")),
		Client:         strings.TrimSpace(qv.Get("client")),
		ProjectID:      strings.TrimSpace(qv.Get("project_id")),
		UpstreamID:     strings.TrimSpace(qv.Get("upstream_id")),
		GroupBy:        strings.TrimSpace(qv.Get("group_by")),
	}
	if raw := strings.TrimSpace(qv.Get("from")); raw != "" {
		t, err := parseMCPTimeQuery(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid from (use RFC3339 or Unix seconds)")
			return
		}
		q.From = t
	}
	if raw := strings.TrimSpace(qv.Get("to")); raw != "" {
		t, err := parseMCPTimeQuery(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid to (use RFC3339 or Unix seconds)")
			return
		}
		q.To = t
	}
	if raw := strings.TrimSpace(qv.Get("tz_offset_min")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		q.TZOffsetMin = n
	}
	if raw := strings.TrimSpace(qv.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid limit")
			return
		}
		q.Limit = n
	}
	resp, err := s.Store.MCPAnalytics(q)
	if err != nil {
		s.writeMCPError(w, err, "聚合 MCP 工具调用统计失败")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
