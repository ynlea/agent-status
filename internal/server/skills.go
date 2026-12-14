package server

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/skills"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	skillMaxConfigBodyBytes = 2 << 20 // 2 MiB
	skillMaxImportBodyBytes = 8 << 20 // 8 MiB
	skillMaxReportBodyBytes = 8 << 20 // 8 MiB
	skillGitFetchTimeout    = 60 * time.Second
	skillGitCheckTimeout    = 15 * time.Second
	skillHTTPArchiveTimeout = 30 * time.Second
)

func (s *Server) writeSkillError(w http.ResponseWriter, err error, logMsg string) {
	switch {
	case errors.Is(err, store.ErrSkillInvalidInput):
		writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
	case errors.Is(err, store.ErrSkillNotFound):
		writeErr(w, http.StatusNotFound, "not_found", err.Error())
	case errors.Is(err, store.ErrSkillConflict):
		writeErr(w, http.StatusConflict, "conflict", err.Error())
	case errors.Is(err, store.ErrMCPSecretKeyNotSet):
		s.log().Error("技能私有源加密主密钥未配置", "操作", logMsg, "错误", err)
		writeErr(w, http.StatusInternalServerError, "secret_key_missing", err.Error())
	default:
		s.log().Error(logMsg, "错误", err)
		writeErr(w, http.StatusInternalServerError, "internal_error", "internal store error")
	}
}

func (s *Server) notifySkillConfigUpdated(version int64, machineID, reason string) {
	if s.Hub == nil {
		return
	}
	s.Hub.BroadcastSkillConfigUpdated(version, machineID, reason)
	s.Hub.NotifyMonitorSkillConfigUpdated(version, machineID, reason)
}

func (s *Server) broadcastSkillStatusUpdated(machineID string, status apitypes.SkillMachineStatus) {
	if s.Hub == nil || strings.TrimSpace(machineID) == "" {
		return
	}
	s.Hub.BroadcastSkillStatusUpdated(machineID, status)
}

// handleSkills 统一路由 /api/v1/skills 及 /api/v1/skills/* 全部控制面、归档、同步、上报与发现接口。
func (s *Server) handleSkills(w http.ResponseWriter, r *http.Request) {
	s.ensureMCPSecretKey()

	rawPath := r.URL.Path
	if rawPath == "/api/v1/skills" || rawPath == "/api/v1/skills/" {
		s.handleSkillRecords(w, r)
		return
	}

	sub := strings.Trim(strings.TrimPrefix(rawPath, "/api/v1/skills/"), "/")
	if sub == "" {
		s.handleSkillRecords(w, r)
		return
	}
	parts := strings.Split(sub, "/")

	switch parts[0] {
	case "config":
		if len(parts) == 1 {
			s.handleSkillConfig(w, r)
			return
		}
	case "settings":
		if len(parts) == 1 {
			s.handleSkillSettings(w, r)
			return
		}
	case "records":
		if len(parts) == 1 {
			s.handleSkillRecords(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleSkillRecordItem(w, r, parts[1])
			return
		}
	case "assignments":
		if len(parts) == 1 {
			s.handleSkillAssignments(w, r)
			return
		}
		if len(parts) == 2 && parts[1] == "batch" {
			s.handleSkillAssignmentsBatch(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleSkillAssignmentItem(w, r, parts[1])
			return
		}
	case "sources":
		if len(parts) == 1 {
			s.handleSkillSources(w, r)
			return
		}
		if len(parts) == 2 {
			s.handleSkillSourceItem(w, r, parts[1])
			return
		}
	case "bundles":
		if len(parts) == 1 {
			s.handleSkillBundleUpload(w, r, "")
			return
		}
		if len(parts) == 2 {
			if r.Method == http.MethodPost {
				s.handleSkillBundleUpload(w, r, parts[1])
				return
			}
			s.handleSkillBundleDownload(w, r, parts[1])
			return
		}
	case "sync":
		if len(parts) == 1 {
			s.handleSkillSync(w, r)
			return
		}
		if len(parts) == 2 && parts[1] == "trigger" {
			s.handleSkillSyncTrigger(w, r)
			return
		}
	case "report":
		if len(parts) == 1 {
			s.handleSkillReport(w, r)
			return
		}
	case "overview":
		if len(parts) == 1 {
			s.handleSkillMachinesOverview(w, r)
			return
		}
	case "machines", "devices":
		if len(parts) == 1 {
			s.handleSkillMachinesOverview(w, r)
			return
		}
		machineID := parts[1]
		if len(parts) == 2 || (len(parts) == 3 && parts[2] == "status") {
			s.handleSkillMachineDetail(w, r, machineID)
			return
		}
		if len(parts) == 3 && parts[2] == "sync" {
			s.handleSkillMachineSyncTrigger(w, r, machineID)
			return
		}
	case "discover":
		if len(parts) == 1 {
			s.handleSkillDiscover(w, r)
			return
		}
	case "fetch", "preview":
		if len(parts) == 1 {
			s.handleSkillFetchPreview(w, r)
			return
		}
	case "install":
		if len(parts) == 1 {
			s.handleSkillInstall(w, r)
			return
		}
	case "import":
		if len(parts) == 2 && parts[1] == "commit" {
			s.handleSkillImportCommit(w, r)
			return
		}
	case "check-updates":
		if len(parts) == 1 {
			s.handleSkillCheckUpdates(w, r)
			return
		}
	default:
		if len(parts) == 1 {
			s.handleSkillRecordItem(w, r, parts[0])
			return
		}
	}

	writeErr(w, http.StatusNotFound, "not_found", "unknown skills endpoint")
}

func (s *Server) handleSkillConfig(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	snap, err := s.Store.GetSkillConfigSnapshot()
	if err != nil {
		s.writeSkillError(w, err, "获取技能配置快照失败")
		return
	}
	writeJSON(w, http.StatusOK, snap)
}

func (s *Server) handleSkillSettings(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		settings, err := s.Store.GetSkillSettings()
		if err != nil {
			s.writeSkillError(w, err, "获取技能全局设置失败")
			return
		}
		writeJSON(w, http.StatusOK, settings)
	case http.MethodPut, http.MethodPatch:
		req := apitypes.DefaultSkillSettings()
		if r.Method == http.MethodPatch {
			if cur, err := s.Store.GetSkillSettings(); err == nil {
				req = cur
			}
		}
		rawBody, err := io.ReadAll(io.LimitReader(r.Body, skillMaxConfigBodyBytes+1))
		if err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "failed to read request body")
			return
		}
		if int64(len(rawBody)) > skillMaxConfigBodyBytes {
			writeErr(w, http.StatusRequestEntityTooLarge, "body_too_large", "request body too large")
			return
		}
		var topKeys map[string]json.RawMessage
		if err := json.Unmarshal(rawBody, &topKeys); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		// PATCH 模式下若显式携带 managed_clients、agent_deploy_modes 或 custom_clients，先清空旧值以支持重置为空对象/空数组。
		if r.Method == http.MethodPatch {
			if _, ok := topKeys["managed_clients"]; ok {
				req.ManagedClients = nil
			}
			if _, ok := topKeys["agent_deploy_modes"]; ok {
				req.AgentDeployModes = nil
			}
			if _, ok := topKeys["custom_clients"]; ok {
				req.CustomClients = nil
			}
		}
		if err := json.Unmarshal(rawBody, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpdateSkillSettings(req)
		if err != nil {
			s.writeSkillError(w, err, "更新技能全局设置失败")
			return
		}
		s.notifySkillConfigUpdated(ver, "", "settings_updated")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:       true,
			Version:  ver,
			Settings: &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET, PUT or PATCH required")
	}
}

func (s *Server) handleSkillRecords(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		items, err := s.Store.ListSkillRecords()
		if err != nil {
			s.writeSkillError(w, err, "获取技能记录列表失败")
			return
		}
		qv := r.URL.Query()
		scopeFilter := strings.ToLower(strings.TrimSpace(qv.Get("scope")))
		machineFilter := strings.TrimSpace(qv.Get("machine_id"))
		projectFilter := strings.TrimSpace(qv.Get("project_id"))
		keyword := strings.ToLower(strings.TrimSpace(qv.Get("q")))

		if scopeFilter != "" || machineFilter != "" || projectFilter != "" || keyword != "" {
			filtered := make([]apitypes.SkillRecord, 0, len(items))
			for _, rec := range items {
				if scopeFilter != "" && rec.Scope != scopeFilter {
					continue
				}
				if machineFilter != "" && rec.MachineID != machineFilter {
					continue
				}
				if projectFilter != "" && rec.ProjectID != projectFilter {
					continue
				}
				if keyword != "" {
					hay := strings.ToLower(rec.Slug + " " + rec.Name + " " + rec.Description + " " + strings.Join(rec.Tags, " "))
					if !strings.Contains(hay, keyword) {
						continue
					}
				}
				filtered = append(filtered, rec)
			}
			items = filtered
		}
		writeJSON(w, http.StatusOK, apitypes.SkillRecordsListResponse{
			Version: s.Store.GetSkillConfigVersion(),
			Items:   items,
		})
	case http.MethodPost:
		var req apitypes.SkillRecord
		if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpsertSkillRecord(req)
		if err != nil {
			s.writeSkillError(w, err, "创建技能记录失败")
			return
		}
		targetMachine := ""
		if saved.Scope == apitypes.SkillScopeDeviceLocal {
			targetMachine = saved.MachineID
		}
		s.notifySkillConfigUpdated(ver, targetMachine, "skill_upserted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
			Skill:   &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or POST required")
	}
}

func (s *Server) handleSkillRecordItem(w http.ResponseWriter, r *http.Request, id string) {
	switch r.Method {
	case http.MethodGet:
		rec, err := s.Store.GetSkillRecord(id)
		if err != nil {
			s.writeSkillError(w, err, "获取技能详情失败")
			return
		}
		writeJSON(w, http.StatusOK, rec)
	case http.MethodPut, http.MethodPatch:
		var req apitypes.SkillRecord
		if r.Method == http.MethodPatch {
			if existing, err := s.Store.GetSkillRecord(id); err == nil {
				req = existing
			}
		}
		if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.ID = id
		saved, ver, err := s.Store.UpsertSkillRecord(req)
		if err != nil {
			s.writeSkillError(w, err, "更新技能记录失败")
			return
		}
		targetMachine := ""
		if saved.Scope == apitypes.SkillScopeDeviceLocal {
			targetMachine = saved.MachineID
		}
		s.notifySkillConfigUpdated(ver, targetMachine, "skill_upserted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
			Skill:   &saved,
		})
	case http.MethodDelete:
		targetMachine := ""
		if existing, err := s.Store.GetSkillRecord(id); err == nil && existing.Scope == apitypes.SkillScopeDeviceLocal {
			targetMachine = existing.MachineID
		}
		ver, err := s.Store.DeleteSkillRecord(id)
		if err != nil {
			s.writeSkillError(w, err, "删除技能记录失败")
			return
		}
		s.notifySkillConfigUpdated(ver, targetMachine, "skill_deleted")
		s.maybeRunSkillBundleGC()
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET, PUT, PATCH or DELETE required")
	}
}

func (s *Server) handleSkillAssignments(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		items, err := s.Store.ListSkillAssignments()
		if err != nil {
			s.writeSkillError(w, err, "获取技能分配矩阵失败")
			return
		}
		qv := r.URL.Query()
		skillID := strings.TrimSpace(qv.Get("skill_id"))
		machineID := strings.TrimSpace(qv.Get("machine_id"))
		clientID := strings.ToLower(strings.TrimSpace(qv.Get("client_id")))
		scope := strings.ToLower(strings.TrimSpace(qv.Get("scope")))
		projectID := strings.TrimSpace(qv.Get("project_id"))

		if skillID != "" || machineID != "" || clientID != "" || scope != "" || projectID != "" {
			filtered := make([]apitypes.SkillAssignment, 0, len(items))
			for _, a := range items {
				if skillID != "" && a.SkillID != skillID {
					continue
				}
				if machineID != "" && a.MachineID != machineID {
					continue
				}
				if clientID != "" && a.ClientID != clientID {
					continue
				}
				if scope != "" && a.Scope != scope {
					continue
				}
				if projectID != "" && a.ProjectID != projectID {
					continue
				}
				filtered = append(filtered, a)
			}
			items = filtered
		}
		writeJSON(w, http.StatusOK, apitypes.SkillAssignmentsListResponse{
			Version: s.Store.GetSkillConfigVersion(),
			Items:   items,
		})
	case http.MethodPut:
		var req apitypes.SkillAssignment
		if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpsertSkillAssignment(req)
		if err != nil {
			s.writeSkillError(w, err, "保存技能分配失败")
			return
		}
		s.notifySkillConfigUpdated(ver, saved.MachineID, "assignment_upserted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:               true,
			Version:          ver,
			Assignment:       &saved,
			OverridesCleared: req.ClearMachineOverrides && saved.MachineID == "",
		})
	case http.MethodDelete:
		qv := r.URL.Query()
		if id := strings.TrimSpace(qv.Get("id")); id != "" {
			ver, err := s.Store.DeleteSkillAssignment(id)
			if err != nil {
				s.writeSkillError(w, err, "删除技能分配失败")
				return
			}
			s.notifySkillConfigUpdated(ver, "", "assignment_deleted")
			writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
				OK:      true,
				Version: ver,
			})
			return
		}
		skillID := strings.TrimSpace(qv.Get("skill_id"))
		machineID := strings.TrimSpace(qv.Get("machine_id"))
		clientID := strings.TrimSpace(qv.Get("client_id"))
		targetKey := strings.TrimSpace(qv.Get("target_key"))
		scope := strings.TrimSpace(qv.Get("scope"))
		projectID := strings.TrimSpace(qv.Get("project_id"))
		if skillID == "" && clientID == "" && r.Body != nil {
			var body apitypes.SkillAssignment
			if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &body); err == nil {
				if body.ID != "" {
					ver, derr := s.Store.DeleteSkillAssignment(body.ID)
					if derr != nil {
						s.writeSkillError(w, derr, "删除技能分配失败")
						return
					}
					s.notifySkillConfigUpdated(ver, body.MachineID, "assignment_deleted")
					writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
						OK:      true,
						Version: ver,
					})
					return
				}
				skillID = body.SkillID
				machineID = body.MachineID
				clientID = body.ClientID
				targetKey = body.TargetKey
				scope = body.Scope
				projectID = body.ProjectID
			}
		}
		ver, err := s.Store.DeleteSkillAssignmentByKey(skillID, machineID, clientID, targetKey, scope, projectID)
		if err != nil {
			s.writeSkillError(w, err, "删除技能分配失败")
			return
		}
		targetMachine := machineID
		if targetMachine == "*" {
			targetMachine = ""
		}
		s.notifySkillConfigUpdated(ver, targetMachine, "assignment_deleted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET, PUT or DELETE required")
	}
}

func (s *Server) handleSkillAssignmentItem(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodDelete {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "DELETE required")
		return
	}
	ver, err := s.Store.DeleteSkillAssignment(id)
	if err != nil {
		s.writeSkillError(w, err, "删除技能分配失败")
		return
	}
	s.notifySkillConfigUpdated(ver, "", "assignment_deleted")
	writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
		OK:      true,
		Version: ver,
	})
}

func (s *Server) handleSkillAssignmentsBatch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.SkillBatchAssignmentsRequest
	if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	overridesCleared := false
	for i := range req.Items {
		mid := strings.TrimSpace(req.Items[i].MachineID)
		isWildcard := mid == "" || mid == "*"
		if req.ClearMachineOverrides && isWildcard {
			req.Items[i].ClearMachineOverrides = true
		}
		if req.Items[i].ClearMachineOverrides && isWildcard {
			overridesCleared = true
		}
	}
	ver, err := s.Store.BatchUpsertSkillAssignments(req.Items)
	if err != nil {
		s.writeSkillError(w, err, "批量保存技能分配失败")
		return
	}
	targetMachine := ""
	if len(req.Items) > 0 {
		firstMid := strings.TrimSpace(req.Items[0].MachineID)
		if firstMid != "" && firstMid != "*" {
			allSame := true
			for _, it := range req.Items[1:] {
				if strings.TrimSpace(it.MachineID) != firstMid {
					allSame = false
					break
				}
			}
			if allSame {
				targetMachine = firstMid
			}
		}
	}
	s.notifySkillConfigUpdated(ver, targetMachine, "assignments_batch_updated")
	writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
		OK:               true,
		Version:          ver,
		OverridesCleared: overridesCleared,
	})
}

type skillSourceUpsertRequest struct {
	apitypes.SkillSource
	Token       *string `json:"token,omitempty"`
	SecretValue *string `json:"secret_value,omitempty"`
}

func (r skillSourceUpsertRequest) secretTokenPtr() *string {
	if r.Token != nil {
		return r.Token
	}
	return r.SecretValue
}

func (s *Server) handleSkillSources(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		items, err := s.Store.ListSkillSources()
		if err != nil {
			s.writeSkillError(w, err, "获取私有技能源列表失败")
			return
		}
		writeJSON(w, http.StatusOK, apitypes.SkillSourcesListResponse{
			Version: s.Store.GetSkillConfigVersion(),
			Items:   items,
		})
	case http.MethodPost:
		var req skillSourceUpsertRequest
		if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		saved, ver, err := s.Store.UpsertSkillSource(req.SkillSource, req.secretTokenPtr())
		if err != nil {
			s.writeSkillError(w, err, "创建私有技能源失败")
			return
		}
		s.notifySkillConfigUpdated(ver, "", "source_upserted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
			Source:  &saved,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or POST required")
	}
}

func (s *Server) handleSkillSourceItem(w http.ResponseWriter, r *http.Request, id string) {
	switch r.Method {
	case http.MethodGet:
		src, err := s.Store.GetSkillSource(id)
		if err != nil {
			s.writeSkillError(w, err, "获取私有技能源详情失败")
			return
		}
		writeJSON(w, http.StatusOK, src)
	case http.MethodPut, http.MethodPatch:
		var req skillSourceUpsertRequest
		if r.Method == http.MethodPatch {
			if existing, err := s.Store.GetSkillSource(id); err == nil {
				req.SkillSource = existing
			}
		}
		if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		req.ID = id
		saved, ver, err := s.Store.UpsertSkillSource(req.SkillSource, req.secretTokenPtr())
		if err != nil {
			s.writeSkillError(w, err, "更新私有技能源失败")
			return
		}
		s.notifySkillConfigUpdated(ver, "", "source_upserted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
			Source:  &saved,
		})
	case http.MethodDelete:
		ver, err := s.Store.DeleteSkillSource(id)
		if err != nil {
			s.writeSkillError(w, err, "删除私有技能源失败")
			return
		}
		s.notifySkillConfigUpdated(ver, "", "source_deleted")
		writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
			OK:      true,
			Version: ver,
		})
	default:
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET, PUT, PATCH or DELETE required")
	}
}

func (s *Server) handleSkillSync(w http.ResponseWriter, r *http.Request) {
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

	curVersion := s.Store.GetSkillConfigVersion()
	if hasSince && sinceVersion >= curVersion {
		w.WriteHeader(http.StatusNotModified)
		return
	}

	env, err := s.Store.BuildSkillSyncEnvelope(machineID)
	if err != nil {
		s.writeSkillError(w, err, "构建技能同步信封失败")
		return
	}
	writeJSON(w, http.StatusOK, env)
}

func (s *Server) handleSkillReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.SkillReportRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, skillMaxReportBodyBytes)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	mid := strings.TrimSpace(req.MachineID)
	if mid == "" {
		mid = strings.TrimSpace(req.Status.MachineID)
	}
	if mid == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	req.MachineID = mid

	ver, err := s.Store.ApplySkillReport(req)
	if err != nil {
		s.writeSkillError(w, err, "持久化设备技能状态上报失败")
		return
	}
	status := req.Status
	if latest, gerr := s.Store.GetSkillMachineStatus(mid); gerr == nil {
		status = latest
	}
	s.broadcastSkillStatusUpdated(mid, status)
	writeJSON(w, http.StatusOK, apitypes.SkillReportResponse{
		OK:            true,
		ConfigVersion: ver,
	})
}

func (s *Server) handleSkillMachinesOverview(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	resp, err := s.Store.ListSkillMachines()
	if err != nil {
		s.writeSkillError(w, err, "获取多设备技能总览失败")
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleSkillMachineDetail(w http.ResponseWriter, r *http.Request, machineID string) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	st, err := s.Store.GetSkillMachineStatus(machineID)
	if err != nil {
		s.writeSkillError(w, err, "获取单设备技能状态详情失败")
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleSkillMachineSyncTrigger(w http.ResponseWriter, r *http.Request, machineID string) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	ver := s.Store.GetSkillConfigVersion()
	pushed := 0
	if s.Hub != nil {
		s.Hub.BroadcastSkillConfigUpdated(ver, mid, "manual_sync")
		pushed = s.Hub.NotifyMonitorSkillConfigUpdated(ver, mid, "manual_sync")
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"ok":      true,
		"version": ver,
		"pushed":  pushed > 0,
	})
}

func (s *Server) handleSkillSyncTrigger(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.SkillSyncTriggerRequest
	if r.Body != nil {
		_ = decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req)
	}
	mid := strings.TrimSpace(req.MachineID)
	reason := strings.TrimSpace(req.Reason)
	if reason == "" {
		reason = "manual_sync"
	}
	ver := s.Store.GetSkillConfigVersion()
	s.notifySkillConfigUpdated(ver, mid, reason)
	writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
		OK:      true,
		Version: ver,
	})
}

func (s *Server) handleSkillImportCommit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.SkillImportCommitRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, skillMaxImportBodyBytes)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	res, err := s.Store.CommitSkillImport(req)
	if err != nil {
		s.writeSkillError(w, err, "提交本机扫描技能导入失败")
		return
	}
	if res.Created > 0 || res.Updated > 0 {
		targetMachine := strings.TrimSpace(req.MachineID)
		for _, item := range req.Items {
			sc := strings.ToLower(strings.TrimSpace(item.Record.Scope))
			if sc == "" || sc == apitypes.SkillScopeGlobal || sc == apitypes.SkillScopeProject {
				targetMachine = ""
				break
			}
		}
		s.notifySkillConfigUpdated(res.ConfigVersion, targetMachine, "import_committed")
	}
	writeJSON(w, http.StatusOK, res)
}

// ---- 双路远端来源拉取预览、安全安装与上游更新检测 ----

func (s *Server) handleSkillFetchPreview(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.SkillFetchRequest
	if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	settings, err := s.Store.GetSkillSettings()
	if err != nil {
		s.writeSkillError(w, err, "读取技能配置失败")
		return
	}

	preview, statusCode, errCode, err := s.fetchRemoteSkillPreview(r.Context(), req, settings)
	if err != nil {
		if statusCode == 0 {
			statusCode = http.StatusBadRequest
		}
		if errCode == "" {
			errCode = "fetch_failed"
		}
		writeErr(w, statusCode, errCode, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, preview)
}

type skillInstallHTTPRequest struct {
	apitypes.SkillInstallRequest
	ConfirmHighRisk bool   `json:"confirm_high_risk,omitempty"`
	SourceInput     string `json:"source_input,omitempty"`
	SourceID        string `json:"source_id,omitempty"`
	Ref             string `json:"ref,omitempty"`
	Subpath         string `json:"subpath,omitempty"`
}

func (s *Server) handleSkillInstall(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req skillInstallHTTPRequest
	if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	settings, err := s.Store.GetSkillSettings()
	if err != nil {
		s.writeSkillError(w, err, "读取技能配置失败")
		return
	}

	var inspected *inspectedSkillBundle
	origin := req.Origin
	bundleSHA := strings.ToLower(strings.TrimSpace(req.BundleSHA256))

	// 路径 1：直接一步安装（未预传 bundle_sha256，而是传入 source_input / source_id / origin.repo_url）。
	if bundleSHA == "" && (strings.TrimSpace(req.SourceInput) != "" || strings.TrimSpace(req.SourceID) != "" || strings.TrimSpace(origin.RepoURL) != "" || strings.TrimSpace(origin.RawInput) != "") {
		fetchReq := apitypes.SkillFetchRequest{
			SourceInput:      firstNonEmptyServerStr(req.SourceInput, origin.RawInput, origin.RepoURL),
			SourceID:         firstNonEmptyServerStr(req.SourceID, origin.SourceID),
			Ref:              firstNonEmptyServerStr(req.Ref, origin.Ref),
			Subpath:          firstNonEmptyServerStr(req.Subpath, origin.Subpath),
			FetcherMachineID: origin.FetcherMachineID,
		}
		preview, statusCode, errCode, ferr := s.fetchRemoteSkillPreview(r.Context(), fetchReq, settings)
		if ferr != nil {
			if statusCode == 0 {
				statusCode = http.StatusBadRequest
			}
			if errCode == "" {
				errCode = "fetch_failed"
			}
			writeErr(w, statusCode, errCode, ferr.Error())
			return
		}
		if len(preview.AvailablePaths) > 0 && preview.Bundle.SHA256 == "" {
			writeJSON(w, http.StatusBadRequest, map[string]interface{}{
				"error": apitypes.ErrorDetail{
					Code:    "multiple_skills_found",
					Message: "repository contains multiple skills; specify subpath",
				},
				"available_paths": preview.AvailablePaths,
			})
			return
		}
		bundleSHA = preview.Bundle.SHA256
		origin = preview.Origin
		if strings.TrimSpace(req.Slug) == "" {
			req.Slug = preview.SuggestedSlug
		}
	}

	// 路径 2：基于服务端内容寻址归档重验并执行权威静态安全审计。
	if bundleSHA != "" {
		if !isValidHexSHA256(bundleSHA) {
			writeErr(w, http.StatusBadRequest, "invalid_sha256", "invalid bundle_sha256")
			return
		}
		var ierr error
		inspected, ierr = s.inspectStoredSkillBundle(bundleSHA, settings)
		if ierr != nil {
			writeSkillArchiveError(w, ierr)
			return
		}
	} else if strings.ToLower(strings.TrimSpace(req.Scope)) != apitypes.SkillScopeDeviceLocal {
		writeErr(w, http.StatusBadRequest, "invalid_request", "bundle_sha256 or source_input is required")
		return
	}

	audit := req.Audit
	if inspected != nil {
		// 始终以服务端对内容寻址归档的权威静态审计结论为准，防止客户端绕过高危拦截。
		audit = inspected.Audit
	}
	if audit.RiskLevel == "" {
		audit.RiskLevel = apitypes.SkillAuditSeverityNone
	}
	allowHighRisk := req.AllowHighRisk || req.ConfirmHighRisk
	if settings.BlockHighRiskByDefault && strings.EqualFold(audit.RiskLevel, apitypes.SkillAuditSeverityHigh) && !allowHighRisk {
		writeJSON(w, http.StatusUnprocessableEntity, map[string]interface{}{
			"error": apitypes.ErrorDetail{
				Code:    "high_risk_blocked",
				Message: "skill contains high-risk audit findings; confirm with allow_high_risk=true to proceed",
			},
			"audit": audit,
		})
		return
	}
	if strings.EqualFold(audit.RiskLevel, apitypes.SkillAuditSeverityHigh) && allowHighRisk {
		now := time.Now().UTC()
		audit.Acknowledged = true
		audit.AcknowledgedAt = &now
	}

	slug := strings.ToLower(strings.TrimSpace(req.Slug))
	if slug == "" && inspected != nil {
		slug = inspected.SuggestedSlug
	}
	scope := strings.ToLower(strings.TrimSpace(req.Scope))
	if scope == "" {
		scope = apitypes.SkillScopeGlobal
	}

	rec := apitypes.SkillRecord{
		Slug:         slug,
		Name:         strings.TrimSpace(req.Name),
		Description:  strings.TrimSpace(req.Description),
		Scope:        scope,
		MachineID:    strings.TrimSpace(req.MachineID),
		ProjectID:    strings.TrimSpace(req.ProjectID),
		Tags:         req.Tags,
		DeployMode:   req.DeployMode,
		Enabled:      true,
		BundleSHA256: bundleSHA,
		TreeSHA256:   strings.ToLower(strings.TrimSpace(req.TreeSHA256)),
		Origin:       origin,
		Audit:        audit,
	}
	if inspected != nil {
		fm := inspected.Parsed.Frontmatter
		if rec.Name == "" {
			rec.Name = fm.Name
		}
		if rec.Description == "" {
			rec.Description = fm.Description
		}
		rec.License = fm.License
		rec.Compatibility = fm.Compatibility
		rec.AllowedTools = fm.AllowedTools
		rec.Metadata = fm.Metadata
		rec.Extensions = fm.Extensions
		rec.TreeSHA256 = inspected.Bundle.TreeSHA256
		rec.FileCount = inspected.Bundle.FileCount
		rec.TotalBytes = inspected.Bundle.UncompressedBytes
		rec.Files = inspected.Bundle.Files
	}

	normRec, err := store.ValidateAndNormalizeSkillRecord(rec)
	if err != nil {
		s.writeSkillError(w, err, "校验安装技能元数据失败")
		return
	}

	if !req.Overwrite {
		existingList, lerr := s.Store.ListSkillRecords()
		if lerr != nil {
			s.writeSkillError(w, lerr, "检查同名技能失败")
			return
		}
		for _, ex := range existingList {
			if ex.Scope == normRec.Scope && ex.MachineID == normRec.MachineID && ex.ProjectID == normRec.ProjectID && ex.Slug == normRec.Slug {
				writeErr(w, http.StatusConflict, "conflict", fmt.Sprintf("skill %q already exists in scope %q; set overwrite=true to replace", normRec.Slug, normRec.Scope))
				return
			}
		}
	} else {
		existingList, lerr := s.Store.ListSkillRecords()
		if lerr == nil {
			for _, ex := range existingList {
				if ex.Scope == normRec.Scope && ex.MachineID == normRec.MachineID && ex.ProjectID == normRec.ProjectID && ex.Slug == normRec.Slug {
					normRec.ID = ex.ID
					break
				}
			}
		}
	}

	// 落库前先全量校验所有初始分配项，防止技能已入库但分配校验失败造成部分写入。
	var normAsgs []apitypes.SkillAssignment
	if len(req.Assignments) > 0 {
		normAsgs = make([]apitypes.SkillAssignment, 0, len(req.Assignments))
		for _, a := range req.Assignments {
			if strings.TrimSpace(a.SkillID) == "" {
				a.SkillID = normRec.ID
			}
			na, aerr := store.ValidateAndNormalizeSkillAssignment(a)
			if aerr != nil {
				s.writeSkillError(w, aerr, "校验技能初始代理分配失败")
				return
			}
			normAsgs = append(normAsgs, na)
		}
	}

	saved, ver, err := s.Store.UpsertSkillRecord(normRec)
	if err != nil {
		s.writeSkillError(w, err, "落库安装技能失败")
		return
	}

	if len(normAsgs) > 0 {
		for i := range normAsgs {
			normAsgs[i].SkillID = saved.ID
		}
		asgVer, aerr := s.Store.BatchUpsertSkillAssignments(normAsgs)
		if aerr != nil {
			s.writeSkillError(w, aerr, "写入技能初始代理分配失败")
			return
		}
		ver = asgVer
	}

	targetMachine := ""
	if saved.Scope == apitypes.SkillScopeDeviceLocal {
		targetMachine = saved.MachineID
	}
	s.notifySkillConfigUpdated(ver, targetMachine, "skill_installed")
	s.maybeRunSkillBundleGC()

	writeJSON(w, http.StatusOK, apitypes.SkillMutationResponse{
		OK:      true,
		Version: ver,
		Skill:   &saved,
	})
}

func (s *Server) fetchRemoteSkillPreview(ctx context.Context, req apitypes.SkillFetchRequest, settings apitypes.SkillSettings) (apitypes.SkillFetchPreviewResponse, int, string, error) {
	sourceInput := strings.TrimSpace(req.SourceInput)
	refOverride := strings.TrimSpace(req.Ref)
	subpathOverride := strings.TrimSpace(req.Subpath)
	fetcherMachineID := strings.TrimSpace(req.FetcherMachineID)
	allowPrivateNet := false
	authType := apitypes.SkillSourceAuthNone
	authToken := ""
	sourceID := strings.TrimSpace(req.SourceID)

	if sourceID != "" {
		src, err := s.Store.GetSkillSource(sourceID)
		if err != nil {
			if errors.Is(err, store.ErrSkillNotFound) {
				return apitypes.SkillFetchPreviewResponse{}, http.StatusNotFound, "source_not_found", err
			}
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "invalid_source", err
		}
		if sourceInput == "" {
			sourceInput = src.RepoURL
		}
		if refOverride == "" {
			refOverride = src.DefaultBranch
		}
		if subpathOverride == "" {
			subpathOverride = src.Subpath
		}
		if fetcherMachineID == "" {
			fetcherMachineID = src.FetcherMachineID
		}
		allowPrivateNet = src.AllowPrivateNet
		authType = src.AuthType
		if tok, terr := s.Store.ResolveSkillSourceToken(src.ID, ""); terr == nil {
			authToken = tok
		}
	}

	if fetcherMachineID != "" {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "monitor_fetch_required",
			fmt.Errorf("source requires monitor %q to fetch via remote command skill_fetch_source", fetcherMachineID)
	}
	if sourceInput == "" {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "invalid_source", skills.ErrEmptySource
	}

	if refOverride != "" {
		if strings.HasPrefix(refOverride, "-") || strings.Contains(refOverride, "..") || strings.ContainsAny(refOverride, " \t\r\n\\~^:?*[") {
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "unsafe_argument", fmt.Errorf("unsafe ref %q", refOverride)
		}
	}
	if subpathOverride != "" {
		if strings.HasPrefix(subpathOverride, "-") || strings.Contains(subpathOverride, "..") || strings.ContainsAny(subpathOverride, "\x00\r\n\\") {
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "unsafe_argument", fmt.Errorf("unsafe subpath %q", subpathOverride)
		}
	}

	parsed, err := skills.ParseSourceInput(sourceInput)
	if err != nil {
		code := "invalid_source"
		if errors.Is(err, skills.ErrUnsafeScheme) {
			code = "unsafe_scheme"
		} else if errors.Is(err, skills.ErrUnsafeArgument) {
			code = "unsafe_argument"
		}
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, code, err
	}
	if parsed.IsLocal {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "local_source_not_allowed",
			errors.New("local paths cannot be fetched by server; upload archive to /api/v1/skills/bundles or import via monitor")
	}
	if refOverride != "" {
		parsed.Ref = refOverride
	}
	if subpathOverride != "" {
		parsed.Subpath = strings.Trim(subpathOverride, "/")
	}

	if err := skills.ValidateRemoteSource(parsed, allowPrivateNet); err != nil {
		if errors.Is(err, skills.ErrSSRFBlocked) {
			return apitypes.SkillFetchPreviewResponse{}, http.StatusForbidden, "ssrf_blocked", err
		}
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "unsafe_source", err
	}

	opts := bundleOptionsFromSettings(settings)
	origin := parsed.ToSkillOrigin()
	if sourceID != "" {
		origin.SourceID = sourceID
		if origin.Kind == "" || origin.Kind == apitypes.SkillSourceKindGit {
			origin.Kind = apitypes.SkillSourceKindPrivateGit
		}
	}

	// 场景 A：直接拉取远端 HTTP(S) .tar.gz / .zip 归档链接或 ClawHub 市场 zip 包。
	if parsed.IsArchive || looksLikeHTTPArchiveURL(parsed.RepoURL) {
		targetURL := parsed.RepoURL
		archiveAllowPrivate := allowPrivateNet
		if parsed.MarketName == apitypes.SkillMarketClawHub {
			if overrideURL, overridden := resolveClawHubDownloadURL(parsed.RepoURL); overridden {
				targetURL = overrideURL
				archiveAllowPrivate = true
			}
		} else {
			origin.Kind = apitypes.SkillSourceKindArchive
		}
		if err := skills.ValidateRemoteFetchURL(targetURL, archiveAllowPrivate); err != nil {
			if errors.Is(err, skills.ErrSSRFBlocked) {
				return apitypes.SkillFetchPreviewResponse{}, http.StatusForbidden, "ssrf_blocked", err
			}
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "unsafe_source", err
		}
		rawArchive, derr := downloadRemoteArchiveWithSSRFGuard(ctx, targetURL, archiveAllowPrivate, authType, authToken, opts.MaxCompressedBytes)
		if derr != nil {
			// 若用户直接粘贴了 ClawHub 上联合索引的外部技能页链接（如 /<owner>/<slug>），zip 接口返回 404 时尝试回退解析其真实上游仓。
			if parsed.MarketName == apitypes.SkillMarketClawHub && errors.Is(derr, errUpstreamArchiveNotFound) &&
				settings.EnablePublicMarkets && settings.EnableClawHub && parsed.Owner != "" && parsed.SkillSelector != "" {
				if fallbackSpec := resolveClawHubFederatedSpec(ctx, parsed.Owner, parsed.SkillSelector); fallbackSpec != "" {
					fbReq := req
					fbReq.SourceInput = fallbackSpec
					fbReq.SourceID = ""
					return s.fetchRemoteSkillPreview(ctx, fbReq, settings)
				}
			}
			if errors.Is(derr, skills.ErrSSRFBlocked) {
				return apitypes.SkillFetchPreviewResponse{}, http.StatusForbidden, "ssrf_blocked", derr
			}
			if errors.Is(derr, skills.ErrArchiveTooLarge) {
				return apitypes.SkillFetchPreviewResponse{}, http.StatusRequestEntityTooLarge, "archive_too_large", derr
			}
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadGateway, "upstream_fetch_failed", derr
		}
		baseHint := parsed.SkillSelector
		if baseHint == "" {
			if u, uerr := url.Parse(targetURL); uerr == nil {
				b := strings.TrimSuffix(strings.TrimSuffix(strings.TrimSuffix(filepath.Base(u.Path), ".tar.gz"), ".tgz"), ".zip")
				if !strings.EqualFold(b, "download") {
					baseHint = b
				}
			}
		}
		inspected, ierr := s.ingestSkillArchiveBytes(rawArchive, "", opts, baseHint)
		if ierr != nil {
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "invalid_skill_bundle", ierr
		}
		return buildFetchPreviewResponse(inspected, origin), http.StatusOK, "", nil
	}

	// 场景 B：安全浅克隆远端 Git 仓库（禁用 hooks 与 symlinks，禁止 file:// 与 ext:: 协议）。
	repoURL := strings.TrimSpace(parsed.RepoURL)
	if repoURL == "" {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "invalid_source", errors.New("resolved repository URL is empty")
	}
	if !parsed.IsSSH {
		if err := validateRemoteFetchURLWithDNS(ctx, repoURL, allowPrivateNet); err != nil {
			if errors.Is(err, skills.ErrSSRFBlocked) {
				return apitypes.SkillFetchPreviewResponse{}, http.StatusForbidden, "ssrf_blocked", err
			}
			return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "unsafe_source", err
		}
	}

	tmpRepoDir, err := os.MkdirTemp("", "agent-status-skill-git-*")
	if err != nil {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusInternalServerError, "internal_error", err
	}
	defer os.RemoveAll(tmpRepoDir)

	commitSHA, resolvedRef, err := safeGitShallowClone(ctx, repoURL, parsed.Ref, tmpRepoDir, authType, authToken)
	if err != nil {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadGateway, "git_clone_failed", err
	}
	origin.CommitSHA = commitSHA
	if origin.Ref == "" && resolvedRef != "" && resolvedRef != "HEAD" {
		origin.Ref = resolvedRef
	}

	wantSubpath := strings.Trim(firstNonEmptyServerStr(parsed.Subpath, parsed.SkillSelector), "/")
	skillDir, resolvedSubpath, availPaths, err := locateSkillDirInRepo(tmpRepoDir, wantSubpath)
	if err != nil {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "skill_md_not_found", err
	}
	if len(availPaths) > 1 && skillDir == "" {
		return apitypes.SkillFetchPreviewResponse{
			OK:             true,
			Origin:         origin,
			AvailablePaths: availPaths,
			Warnings:       []string{"multiple skills found in repository; specify subpath to select one"},
		}, http.StatusOK, "", nil
	}
	origin.Subpath = resolvedSubpath

	slugHint := parsed.Repo
	if resolvedSubpath != "" {
		slugHint = filepath.Base(resolvedSubpath)
	}
	inspected, err := s.ingestSkillDir(skillDir, opts, slugHint, parsed.Repo)
	if err != nil {
		return apitypes.SkillFetchPreviewResponse{}, http.StatusBadRequest, "invalid_skill_bundle", err
	}
	return buildFetchPreviewResponse(inspected, origin), http.StatusOK, "", nil
}

func buildFetchPreviewResponse(inspected *inspectedSkillBundle, origin apitypes.SkillOrigin) apitypes.SkillFetchPreviewResponse {
	fm := inspected.Parsed.Frontmatter
	name := strings.TrimSpace(fm.Name)
	if name == "" {
		name = inspected.SuggestedSlug
	}
	return apitypes.SkillFetchPreviewResponse{
		OK:            true,
		SuggestedSlug: inspected.SuggestedSlug,
		Name:          name,
		Description:   fm.Description,
		License:       fm.License,
		Compatibility: fm.Compatibility,
		AllowedTools:  fm.AllowedTools,
		Metadata:      fm.Metadata,
		Extensions:    fm.Extensions,
		MarkdownBody:  inspected.MarkdownBody,
		Truncated:     inspected.Truncated,
		Origin:        origin,
		Bundle:        inspected.Bundle,
		Audit:         inspected.Audit,
		Warnings:      inspected.Warnings,
	}
}

// skillDNSLookupIPAddr 允许测试注入可控 DNS 解析器，验证域名解析至内网/元数据地址时的 SSRF 阻断逻辑。
var skillDNSLookupIPAddr = func(ctx context.Context, host string) ([]net.IPAddr, error) {
	return net.DefaultResolver.LookupIPAddr(ctx, host)
}

// validateRemoteFetchURLWithDNS 先做字面 URL/IP 检查，再解析域名并对每个目标 IP 复核 SSRF 策略，
// 防止域名指向 127.0.0.1、RFC1918 或云元数据（169.254.169.254 / 100.100.100.200）绕过 git clone / ls-remote 检查。
func validateRemoteFetchURLWithDNS(ctx context.Context, rawURL string, allowPrivateNet bool) error {
	if err := skills.ValidateRemoteFetchURL(rawURL, allowPrivateNet); err != nil {
		return err
	}
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return err
	}
	host := strings.TrimSpace(u.Hostname())
	if host == "" {
		return fmt.Errorf("%w: empty hostname", skills.ErrSSRFBlocked)
	}
	if net.ParseIP(host) != nil {
		return nil
	}
	lookupCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	ips, err := skillDNSLookupIPAddr(lookupCtx, host)
	if err != nil || len(ips) == 0 {
		return fmt.Errorf("%w: DNS resolution failed for %s", skills.ErrSSRFBlocked, host)
	}
	for _, ipAddr := range ips {
		probeURL := "https://" + net.JoinHostPort(ipAddr.IP.String(), "443")
		if verr := skills.ValidateRemoteFetchURL(probeURL, allowPrivateNet); verr != nil {
			return verr
		}
	}
	return nil
}

func ssrfGuardedHTTPClient(allowPrivateNet bool, timeout time.Duration) *http.Client {
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			// 拨号阶段二次校验解析出的全部真实 IP，防止 DNS 重绑定绕过；随后按 IPv4 优先逐个尝试建连，避免单栈环境被 IPv6 卡死。
			ips, err := skillDNSLookupIPAddr(ctx, host)
			if err != nil {
				return nil, err
			}
			v4IPs := make([]net.IP, 0, len(ips))
			v6IPs := make([]net.IP, 0, len(ips))
			for _, ipAddr := range ips {
				probeURL := "https://" + net.JoinHostPort(ipAddr.IP.String(), port)
				if verr := skills.ValidateRemoteFetchURL(probeURL, allowPrivateNet); verr != nil {
					return nil, verr
				}
				if ipAddr.IP.To4() != nil {
					v4IPs = append(v4IPs, ipAddr.IP)
				} else {
					v6IPs = append(v6IPs, ipAddr.IP)
				}
			}
			candidates := append(v4IPs, v6IPs...)
			if len(candidates) == 0 {
				return nil, fmt.Errorf("%w: no valid IP resolved for %s", skills.ErrSSRFBlocked, host)
			}
			var lastErr error
			for _, ip := range candidates {
				conn, derr := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
				if derr == nil {
					return conn, nil
				}
				lastErr = derr
			}
			return nil, lastErr
		},
	}
	return &http.Client{
		Timeout:   timeout,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 5 {
				return errors.New("too many redirects")
			}
			return skills.ValidateRemoteFetchURL(req.URL.String(), allowPrivateNet)
		},
	}
}

func formatGitHTTPAuthHeader(authType, token string) string {
	tok := strings.TrimSpace(token)
	if tok == "" {
		return ""
	}
	switch strings.ToLower(strings.TrimSpace(authType)) {
	case apitypes.SkillSourceAuthBasic:
		cred := tok
		if !strings.Contains(cred, ":") {
			cred = "x-access-token:" + cred
		}
		return "Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte(cred))
	default:
		if strings.Contains(tok, ":") {
			return "Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte(tok))
		}
		return "Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte("x-access-token:"+tok))
	}
}

var errUpstreamArchiveNotFound = errors.New("upstream archive not found")

func resolveClawHubDownloadURL(rawURL string) (string, bool) {
	base := strings.TrimSpace(os.Getenv("AGENT_STATUS_CLAWHUB_DOWNLOAD_URL"))
	if base == "" {
		return rawURL, false
	}
	parsedRaw, err := url.Parse(rawURL)
	if err != nil {
		return rawURL, false
	}
	parsedBase, err := url.Parse(base)
	if err != nil {
		return rawURL, false
	}
	parsedBase.RawQuery = parsedRaw.RawQuery
	return parsedBase.String(), true
}

func resolveClawHubFederatedSpec(ctx context.Context, owner, slug string) string {
	hits, err := queryClawHubMarket(ctx, strings.TrimSpace(owner+" "+slug), 8)
	if err != nil {
		return ""
	}
	wantOwner := strings.ToLower(strings.TrimSpace(owner))
	wantSlug := strings.ToLower(strings.TrimSpace(slug))
	for _, h := range hits {
		if strings.ToLower(strings.TrimSpace(h.Slug)) != wantSlug {
			continue
		}
		if wantOwner != "" && strings.ToLower(strings.TrimSpace(h.Author)) != wantOwner {
			continue
		}
		spec := strings.TrimSpace(h.InstallSpec)
		if spec == "" {
			continue
		}
		if p, perr := skills.ParseSourceInput(spec); perr == nil && p.MarketName != apitypes.SkillMarketClawHub {
			return spec
		}
	}
	return ""
}

func downloadRemoteArchiveWithSSRFGuard(ctx context.Context, rawURL string, allowPrivateNet bool, authType, authToken string, maxBytes int64) ([]byte, error) {
	client := ssrfGuardedHTTPClient(allowPrivateNet, skillHTTPArchiveTimeout)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "agent-status-server/1.0")
	if authToken != "" {
		hdr := formatGitHTTPAuthHeader(authType, authToken)
		if idx := strings.IndexByte(hdr, ':'); idx > 0 {
			req.Header.Set(strings.TrimSpace(hdr[:idx]), strings.TrimSpace(hdr[idx+1:]))
		}
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return nil, fmt.Errorf("%w: upstream archive returned HTTP 404", errUpstreamArchiveNotFound)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("upstream archive returned HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("%w: exceeds %d bytes", skills.ErrArchiveTooLarge, maxBytes)
	}
	return data, nil
}

func buildHardenedGitEnv(authType, authToken string) []string {
	env := make([]string, 0, len(os.Environ())+8)
	for _, kv := range os.Environ() {
		upper := strings.ToUpper(kv)
		if strings.HasPrefix(upper, "GIT_CONFIG_") || strings.HasPrefix(upper, "GIT_ALLOW_PROTOCOL=") {
			continue
		}
		env = append(env, kv)
	}
	env = append(env,
		"GIT_TERMINAL_PROMPT=0",
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL="+os.DevNull,
		"GIT_ALLOW_PROTOCOL=http:https:ssh",
		"GIT_LFS_SKIP_SMUDGE=1",
	)
	if hdr := formatGitHTTPAuthHeader(authType, authToken); hdr != "" {
		env = append(env,
			"GIT_CONFIG_COUNT=1",
			"GIT_CONFIG_KEY_0=http.extraHeader",
			"GIT_CONFIG_VALUE_0="+hdr,
		)
	}
	return env
}

func safeGitShallowClone(ctx context.Context, repoURL, ref, dstDir, authType, authToken string) (commitSHA, resolvedRef string, err error) {
	cloneCtx, cancel := context.WithTimeout(ctx, skillGitFetchTimeout)
	defer cancel()

	runClone := func(shallow bool) ([]byte, error) {
		args := []string{
			"-c", "core.hooksPath=" + os.DevNull,
			"-c", "core.symlinks=false",
			"-c", "protocol.file.allow=never",
			"-c", "protocol.ext.allow=never",
			"clone",
		}
		if shallow {
			args = append(args, "--depth", "1")
		}
		args = append(args, "--single-branch")
		if ref != "" {
			args = append(args, "--branch", ref)
		}
		args = append(args, "--", repoURL, dstDir)

		cmd := exec.CommandContext(cloneCtx, "git", args...)
		cmd.Env = buildHardenedGitEnv(authType, authToken)
		return cmd.CombinedOutput()
	}

	out, runErr := runClone(true)
	if runErr != nil && strings.Contains(strings.ToLower(string(out)), "shallow") {
		// 兼容不支持浅克隆（如 dumb HTTP）的私服 Git 仓库，清空临时目录后回退完整单分支克隆。
		_ = os.RemoveAll(dstDir)
		out, runErr = runClone(false)
	}
	if runErr != nil {
		msg := strings.TrimSpace(string(out))
		if len(msg) > 400 {
			msg = msg[:400]
		}
		if msg != "" {
			return "", "", fmt.Errorf("git clone failed: %s", msg)
		}
		return "", "", fmt.Errorf("git clone failed: %w", runErr)
	}

	headCmd := exec.CommandContext(cloneCtx, "git", "-C", dstDir, "rev-parse", "HEAD")
	if headOut, herr := headCmd.Output(); herr == nil {
		commitSHA = strings.TrimSpace(string(headOut))
	}
	refCmd := exec.CommandContext(cloneCtx, "git", "-C", dstDir, "rev-parse", "--abbrev-ref", "HEAD")
	if refOut, rerr := refCmd.Output(); rerr == nil {
		resolvedRef = strings.TrimSpace(string(refOut))
	}
	return commitSHA, resolvedRef, nil
}

// locateSkillDirInRepo 在克隆后的仓库中安全定位指定子路径或自动发现 SKILL.md 候选路径。
func locateSkillDirInRepo(repoRoot, subpath string) (skillDir, resolvedSubpath string, availablePaths []string, err error) {
	realRoot, err := filepath.EvalSymlinks(repoRoot)
	if err != nil {
		return "", "", nil, err
	}
	ensureInside := func(candidate string) (string, bool) {
		absCand, aerr := filepath.Abs(candidate)
		if aerr != nil {
			return "", false
		}
		realCand, eerr := filepath.EvalSymlinks(absCand)
		if eerr != nil {
			return "", false
		}
		rel, rerr := filepath.Rel(realRoot, realCand)
		if rerr != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
			return "", false
		}
		info, serr := os.Stat(realCand)
		if serr != nil || !info.IsDir() {
			return "", false
		}
		if _, found := findSkillMDInDir(realCand); !found {
			return "", false
		}
		if rel == "." {
			return realCand, true
		}
		return realCand, true
	}

	discoverSkillDirs := func() []string {
		// 递归扫描至多 5 层目录（跳过 .git、node_modules 与符号链接），收集全部含 SKILL.md 的候选技能目录。
		var foundRel []string
		var walk func(curDir, relSlash string, depth int)
		walk = func(curDir, relSlash string, depth int) {
			if depth > 5 {
				return
			}
			entries, rerr := os.ReadDir(curDir)
			if rerr != nil {
				return
			}
			for _, ent := range entries {
				name := ent.Name()
				if name == ".git" || name == "node_modules" || name == "__pycache__" {
					continue
				}
				full := filepath.Join(curDir, name)
				linfo, lerr := os.Lstat(full)
				if lerr != nil || linfo.Mode()&os.ModeSymlink != 0 || !linfo.IsDir() {
					continue
				}
				nextRel := name
				if relSlash != "" {
					nextRel = relSlash + "/" + name
				}
				if _, hasMD := findSkillMDInDir(full); hasMD {
					foundRel = append(foundRel, nextRel)
					continue
				}
				walk(full, nextRel, depth+1)
			}
		}
		walk(realRoot, "", 1)
		sort.Strings(foundRel)
		return foundRel
	}

	if subpath != "" {
		trimmedSub := strings.Trim(filepath.ToSlash(strings.TrimSpace(subpath)), "/")
		cleanSub := filepath.Clean(filepath.FromSlash(trimmedSub))
		candidates := []string{
			filepath.Join(realRoot, cleanSub),
			filepath.Join(realRoot, "skills", cleanSub),
			filepath.Join(realRoot, ".agents", "skills", cleanSub),
			filepath.Join(realRoot, ".claude", "skills", cleanSub),
		}
		for _, cand := range candidates {
			if dir, ok := ensureInside(cand); ok {
				rel, _ := filepath.Rel(realRoot, dir)
				if rel == "." {
					rel = ""
				}
				return dir, filepath.ToSlash(rel), nil, nil
			}
		}

		// 回退：支持分类嵌套目录（如 skills/engineering/code-review/SKILL.md、plugins/*/skills/*/SKILL.md）
		// 以及按 SKILL.md frontmatter name 匹配的仓库结构。
		foundRel := discoverSkillDirs()
		wantLower := strings.ToLower(trimmedSub)
		var suffixMatches []string
		for _, rel := range foundRel {
			relLower := strings.ToLower(rel)
			if relLower == wantLower || strings.HasSuffix(relLower, "/"+wantLower) {
				suffixMatches = append(suffixMatches, rel)
			}
		}
		if len(suffixMatches) == 1 {
			if dir, ok := ensureInside(filepath.Join(realRoot, filepath.FromSlash(suffixMatches[0]))); ok {
				return dir, suffixMatches[0], suffixMatches, nil
			}
		}
		if len(suffixMatches) > 1 {
			return "", "", suffixMatches, nil
		}

		if !strings.Contains(wantLower, "/") {
			wantSlug := slugifySkillName(trimmedSub)
			var fmMatches []string
			for _, rel := range foundRel {
				dir := filepath.Join(realRoot, filepath.FromSlash(rel))
				mdPath, hasMD := findSkillMDInDir(dir)
				if !hasMD {
					continue
				}
				parsedMD, perr := skills.ParseSkillFile(mdPath)
				if perr != nil || parsedMD == nil {
					continue
				}
				fmName := strings.TrimSpace(parsedMD.Frontmatter.Name)
				if fmName != "" && (strings.EqualFold(fmName, trimmedSub) || (wantSlug != "" && slugifySkillName(fmName) == wantSlug)) {
					fmMatches = append(fmMatches, rel)
				}
			}
			if len(fmMatches) == 1 {
				if dir, ok := ensureInside(filepath.Join(realRoot, filepath.FromSlash(fmMatches[0]))); ok {
					return dir, fmMatches[0], fmMatches, nil
				}
			}
			if len(fmMatches) > 1 {
				return "", "", fmMatches, nil
			}

			// 回退：单技能仓库将 SKILL.md 放在根目录（例如 skills.sh 传入 owner/repo@skill），
			// 若根目录存在 SKILL.md 且 frontmatter name 匹配，或整个仓库仅有根目录这一个技能，则回落根目录。
			if mdPath, hasRootMD := findSkillMDInDir(realRoot); hasRootMD {
				rootMatched := len(foundRel) == 0
				if !rootMatched {
					if parsedMD, perr := skills.ParseSkillFile(mdPath); perr == nil && parsedMD != nil {
						fmName := strings.TrimSpace(parsedMD.Frontmatter.Name)
						if fmName != "" && (strings.EqualFold(fmName, trimmedSub) || (wantSlug != "" && slugifySkillName(fmName) == wantSlug)) {
							rootMatched = true
						}
					}
				}
				if rootMatched {
					return realRoot, "", nil, nil
				}
			}
		}

		return "", "", nil, fmt.Errorf("%w: subpath %q does not contain SKILL.md", errSkillMDNotFound, subpath)
	}

	if _, found := findSkillMDInDir(realRoot); found {
		return realRoot, "", nil, nil
	}

	foundRel := discoverSkillDirs()

	if len(foundRel) == 0 {
		return "", "", nil, errSkillMDNotFound
	}
	if len(foundRel) == 1 {
		return filepath.Join(realRoot, filepath.FromSlash(foundRel[0])), foundRel[0], foundRel, nil
	}
	return "", "", foundRel, nil
}

func (s *Server) handleSkillCheckUpdates(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.SkillCheckUpdatesRequest
	if r.Body != nil {
		if err := decodeLimitedJSON(w, r, skillMaxConfigBodyBytes, &req); err != nil && !errors.Is(err, io.EOF) {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
	}

	allRecords, err := s.Store.ListSkillRecords()
	if err != nil {
		s.writeSkillError(w, err, "读取技能列表失败")
		return
	}
	wantIDs := make(map[string]struct{}, len(req.SkillIDs))
	for _, id := range req.SkillIDs {
		if trimmed := strings.TrimSpace(id); trimmed != "" {
			wantIDs[trimmed] = struct{}{}
		}
	}

	now := time.Now().UTC()
	items := make([]apitypes.SkillUpdateCheckItem, 0)
	updatesFound := 0

	for _, rec := range allRecords {
		if len(wantIDs) > 0 {
			if _, ok := wantIDs[rec.ID]; !ok {
				continue
			}
		}
		repoURL := strings.TrimSpace(rec.Origin.RepoURL)
		if repoURL == "" {
			continue
		}
		item := apitypes.SkillUpdateCheckItem{
			SkillID:         rec.ID,
			SkillSlug:       rec.Slug,
			CurrentCommit:   rec.Origin.CommitSHA,
			CurrentTreeHash: rec.TreeSHA256,
		}

		if rec.Origin.FetcherMachineID != "" {
			item.Error = fmt.Sprintf("managed by monitor %s; run skill_check_updates command on monitor", rec.Origin.FetcherMachineID)
			items = append(items, item)
			continue
		}

		allowPrivateNet := false
		authType := apitypes.SkillSourceAuthNone
		authToken := ""
		if rec.Origin.SourceID != "" {
			if src, serr := s.Store.GetSkillSource(rec.Origin.SourceID); serr == nil {
				allowPrivateNet = src.AllowPrivateNet
				authType = src.AuthType
				if tok, terr := s.Store.ResolveSkillSourceToken(src.ID, ""); terr == nil {
					authToken = tok
				}
			}
		}

		parsedRepo, perr := skills.ParseSourceInput(repoURL)
		if perr != nil {
			item.Error = perr.Error()
			items = append(items, item)
			continue
		}
		if parsedRepo.IsArchive || looksLikeHTTPArchiveURL(parsedRepo.RepoURL) {
			continue
		}
		if verr := skills.ValidateRemoteSource(parsedRepo, allowPrivateNet); verr != nil {
			item.Error = verr.Error()
			items = append(items, item)
			continue
		}
		if !parsedRepo.IsSSH {
			if verr := validateRemoteFetchURLWithDNS(r.Context(), parsedRepo.RepoURL, allowPrivateNet); verr != nil {
				item.Error = verr.Error()
				items = append(items, item)
				continue
			}
		}

		latestCommit, resolvedRef, lerr := safeGitLSRemote(r.Context(), parsedRepo.RepoURL, rec.Origin.Ref, authType, authToken)
		if lerr != nil {
			item.Error = lerr.Error()
			items = append(items, item)
			continue
		}
		item.LatestCommit = latestCommit
		if latestCommit != "" && rec.Origin.CommitSHA != "" && !strings.EqualFold(latestCommit, rec.Origin.CommitSHA) {
			item.UpdateAvailable = true
			updatesFound++
		}
		items = append(items, item)

		// 仅当远端版本状态或最新提交发生变化时写回记录，避免空转抬升配置版本。
		if rec.UpdateAvailable != item.UpdateAvailable || rec.LatestRemoteCommit != latestCommit || rec.LastCheckedAt == nil {
			updated := rec
			updated.UpdateAvailable = item.UpdateAvailable
			updated.LatestRemoteCommit = latestCommit
			if resolvedRef != "" {
				updated.LatestRemoteRef = resolvedRef
			}
			checkedAt := now
			updated.LastCheckedAt = &checkedAt
			if _, _, uerr := s.Store.UpsertSkillRecord(updated); uerr != nil {
				s.log().Warn("更新技能上游检测结果失败", "技能", rec.ID, "错误", uerr)
			}
		}
	}

	writeJSON(w, http.StatusOK, apitypes.SkillCheckUpdatesResponse{
		OK:           true,
		CheckedCount: len(items),
		UpdatesFound: updatesFound,
		Items:        items,
		CheckedAt:    now,
	})
}

func looksLikeHTTPArchiveURL(rawURL string) bool {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return false
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return false
	}
	lowerPath := strings.ToLower(u.Path)
	return strings.HasSuffix(lowerPath, ".tar.gz") || strings.HasSuffix(lowerPath, ".tgz") || strings.HasSuffix(lowerPath, ".zip")
}

func safeGitLSRemote(ctx context.Context, repoURL, ref, authType, authToken string) (commitSHA, resolvedRef string, err error) {
	checkCtx, cancel := context.WithTimeout(ctx, skillGitCheckTimeout)
	defer cancel()

	args := []string{
		"-c", "core.hooksPath=" + os.DevNull,
		"-c", "protocol.file.allow=never",
		"-c", "protocol.ext.allow=never",
		"ls-remote",
		"--",
		repoURL,
	}
	targetRef := strings.TrimSpace(ref)
	if targetRef != "" {
		if strings.HasPrefix(targetRef, "-") || strings.Contains(targetRef, "..") {
			return "", "", fmt.Errorf("unsafe git ref %q", targetRef)
		}
		args = append(args, targetRef)
	} else {
		args = append(args, "HEAD")
	}

	cmd := exec.CommandContext(checkCtx, "git", args...)
	cmd.Env = buildHardenedGitEnv(authType, authToken)
	out, runErr := cmd.CombinedOutput()
	if runErr != nil {
		msg := strings.TrimSpace(string(out))
		if len(msg) > 300 {
			msg = msg[:300]
		}
		if msg != "" {
			return "", "", fmt.Errorf("git ls-remote failed: %s", msg)
		}
		return "", "", fmt.Errorf("git ls-remote failed: %w", runErr)
	}

	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && len(fields[0]) >= 7 {
			return fields[0], fields[1], nil
		}
	}
	return "", "", errors.New("no matching remote ref found")
}
