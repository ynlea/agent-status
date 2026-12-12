package server

import (
	"compress/gzip"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/internal/auth"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

type Server struct {
	Key             string
	SecretKey       string
	Store           store.Store
	Hub             *Hub
	Logger          *slog.Logger
	PublicURL       string
	ReleaseRepo     string
	ReleaseCacheDir string
	ReleaseBaseURL  string

	releaseOnce sync.Once
	releases    *releaseProxy
	mcpKeyOnce  sync.Once
}

var upgrader = websocket.Upgrader{
	CheckOrigin: func(r *http.Request) bool { return true },
}

func (s *Server) log() *slog.Logger {
	if s.Logger != nil {
		return s.Logger
	}
	return slog.Default()
}

func (s *Server) Routes() http.Handler {
	s.ensureMCPSecretKey()
	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/report", s.requireAuth(s.handleReport))
	mux.HandleFunc("/api/v1/usage/report", s.requireAuth(s.handleUsageReport))
	mux.HandleFunc("/api/v1/usage/summary", s.requireAuth(s.handleUsageSummary))
	mux.HandleFunc("/api/v1/usage/breakdown", s.requireAuth(s.handleUsageBreakdown))
	mux.HandleFunc("/api/v1/usage/insight", s.requireAuth(s.handleUsageInsight))
	mux.HandleFunc("/api/v1/usage/pricing", s.requireAuth(s.handleUsagePricing))
	mux.HandleFunc("/api/v1/usage/session", s.requireAuth(s.handleUsageSession))
	mux.HandleFunc("/api/v1/usage/events", s.requireAuth(s.handleUsageEvents))
	mux.HandleFunc("/api/v1/quotas/report", s.requireAuth(s.handleQuotaReport))
	mux.HandleFunc("/api/v1/quotas/window-usage", s.requireAuth(s.handleQuotaWindowUsage))
	mux.HandleFunc("/api/v1/quotas", s.requireAuth(s.handleQuotas))
	mux.HandleFunc("/api/v1/sessions/history", s.requireAuth(s.handleSessionHistory))
	mux.HandleFunc("/api/v1/commands", s.requireAuth(s.handleCommandsList))
	mux.HandleFunc("/api/v1/commands/pull", s.requireAuth(s.handleCommandsPull))
	mux.HandleFunc("/api/v1/commands/", s.requireAuth(s.handleCommandSub))
	mux.HandleFunc("/api/v1/upgrades/batch", s.requireAuth(s.handleBatchUpgrade))
	mux.HandleFunc("/api/v1/pairing-tokens", s.requireAuth(s.handleCreatePairingToken))
	mux.HandleFunc("/api/v1/pairing/exchange", s.handleExchangePairingToken)
	mux.HandleFunc("/api/v1/install.sh", s.handleInstallSH)
	mux.HandleFunc("/api/v1/install.ps1", s.handleInstallPS1)
	mux.HandleFunc("/api/v1/releases/latest", s.requireAuth(s.handleReleaseLatest))
	mux.HandleFunc("/api/v1/releases/download", s.requireAuth(s.handleReleaseDownload))
	mux.HandleFunc("/api/v1/machines", s.requireAuth(s.handleMachines))
	mux.HandleFunc("/api/v1/machines/", s.requireAuth(s.handleMachineSub))
	mux.HandleFunc("/api/v1/history", s.requireAuth(s.handleHistory))
	mux.HandleFunc("/api/v1/sprout/garden", s.requireAuth(s.handleSproutGarden))
	mux.HandleFunc("/api/v1/sprout/draw", s.requireAuth(s.handleSproutDraw))
	mux.HandleFunc("/api/v1/sprout/quests/claim", s.requireAuth(s.handleSproutQuestClaim))
	mux.HandleFunc("/api/v1/sprout/reset", s.requireAuth(s.handleSproutReset))
	mux.HandleFunc("/api/v1/sprout/profile", s.requireAuth(s.handleSproutProfile))
	mux.HandleFunc("/api/v1/sprout/notes/", s.requireAuth(s.handleSproutDayNote))
	mux.HandleFunc("/api/v1/mcp/live/ws", s.handleMCPLiveWS)
	mux.HandleFunc("/api/v1/mcp/", s.requireAuth(s.handleMCP))
	mux.HandleFunc("/api/v1/skills", s.requireAuth(s.handleSkills))
	mux.HandleFunc("/api/v1/skills/", s.requireAuth(s.handleSkills))
	mux.HandleFunc("/api/v1/ws", s.handleWS)
	mux.HandleFunc("/api/v1/monitor/ws", s.handleMonitorWS)
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
	return withCORS(withGzip(mux))
}

var gzipWriterPool = sync.Pool{
	New: func() interface{} {
		w, _ := gzip.NewWriterLevel(io.Discard, gzip.BestSpeed)
		return w
	},
}

type gzipResponseWriter struct {
	http.ResponseWriter
	gz          *gzip.Writer
	wroteHeader bool
}

func (g *gzipResponseWriter) WriteHeader(code int) {
	if g.wroteHeader {
		return
	}
	g.wroteHeader = true
	g.Header().Del("Content-Length")
	g.Header().Set("Content-Encoding", "gzip")
	g.Header().Add("Vary", "Accept-Encoding")
	g.ResponseWriter.WriteHeader(code)
}

func (g *gzipResponseWriter) Write(p []byte) (int, error) {
	if !g.wroteHeader {
		g.WriteHeader(http.StatusOK)
	}
	return g.gz.Write(p)
}

func (g *gzipResponseWriter) Flush() {
	if g.gz != nil {
		_ = g.gz.Flush()
	}
	if f, ok := g.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

// withGzip 对 JSON 接口自动开启低开销 gzip 压缩，跳过 WebSocket 与二进制安装包下载。
func withGzip(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodOptions || r.Method == http.MethodHead ||
			strings.EqualFold(r.Header.Get("Upgrade"), "websocket") ||
			strings.HasPrefix(r.URL.Path, "/api/v1/releases/download") ||
			strings.HasPrefix(r.URL.Path, "/api/v1/skills/bundles/") ||
			!strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
			next.ServeHTTP(w, r)
			return
		}
		gz := gzipWriterPool.Get().(*gzip.Writer)
		gz.Reset(w)
		grw := &gzipResponseWriter{ResponseWriter: w, gz: gz}
		defer func() {
			if grw.wroteHeader {
				_ = gz.Close()
			}
			gz.Reset(io.Discard)
			gzipWriterPool.Put(gz)
		}()
		next.ServeHTTP(grw, r)
	})
}

// withCORS 允许 Web 预览端或独立前端跨域携带令牌访问 REST 接口，WebSocket 升级请求透传不改写。
func withCORS(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			w.Header().Set("Access-Control-Allow-Origin", "*")
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, Accept, X-Agent-Status-Key")
			w.Header().Set("Access-Control-Max-Age", "86400")
			if r.Method == http.MethodOptions {
				w.WriteHeader(http.StatusNoContent)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !auth.Check(r, s.Key) {
			s.log().Warn("鉴权失败", "请求路径", r.URL.Path)
			writeErr(w, http.StatusUnauthorized, "unauthorized", "invalid or missing key")
			return
		}
		next(w, r)
	}
}

func (s *Server) handleReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.ReportRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	if req.MachineID == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	for _, sess := range req.Sessions {
		if sess.State != "" && !sess.State.Valid() {
			writeErr(w, http.StatusBadRequest, "invalid_state", "state must be confirm|working|done|idle")
			return
		}
	}

	var prevVersion, prevBinarySHA string
	var prevMCPGateway *apitypes.MCPMachineSummary
	for _, mac := range s.Store.ListMachines() {
		if mac.MachineID == req.MachineID {
			prevVersion = mac.Version
			prevBinarySHA = mac.BinarySHA256
			prevMCPGateway = mac.MCPGateway
			break
		}
	}

	changed, wasOnline := s.Store.ApplyReport(req)
	// Prefer locked/custom machine name after store merge (not raw monitor hostname).
	machineName := req.MachineName
	platform := req.Platform
	arch := req.Arch
	version := req.Version
	binarySHA := req.BinarySHA256
	var curMCPGateway *apitypes.MCPMachineSummary
	for _, mac := range s.Store.ListMachines() {
		if mac.MachineID == req.MachineID {
			if mac.MachineName != "" {
				machineName = mac.MachineName
			}
			if mac.Platform != "" {
				platform = mac.Platform
			}
			if mac.Arch != "" {
				arch = mac.Arch
			}
			if mac.Version != "" {
				version = mac.Version
			}
			if mac.BinarySHA256 != "" {
				binarySHA = mac.BinarySHA256
			}
			curMCPGateway = mac.MCPGateway
			break
		}
	}

	// 新版本重启后首次心跳上报时，核对并自动推进处于 awaiting_online 的升级任务为完成。
	// 仅使用本次心跳显式携带的版本/SHA256，避免从 machines 表回填旧值导致误判或覆盖新版本校验。
	upgradeConfirmed := false
	if strings.TrimSpace(req.Version) != "" || strings.TrimSpace(req.BinarySHA256) != "" {
		if confirmedCmd, ok := s.Store.ConfirmSelfUpdateOnline(req.MachineID, req.Version, req.BinarySHA256, time.Now().UTC()); ok && confirmedCmd != nil {
			upgradeConfirmed = true
			s.log().Info("远程升级新版本已上线确认",
				"设备标识", req.MachineID,
				"命令标识", confirmedCmd.ID,
				"版本", req.Version,
			)
			s.broadcastCommand(*confirmedCmd)
			s.notifyMonitorCommands(req.MachineID)
		}
	}

	versionChanged := (version != "" && version != prevVersion) || (binarySHA != "" && binarySHA != prevBinarySHA)
	if !wasOnline || versionChanged || upgradeConfirmed {
		if !wasOnline {
			s.log().Info("设备上线",
				"设备标识", req.MachineID,
				"设备名称", machineName,
				"平台", platform,
				"会话数", len(req.Sessions),
			)
		}
		s.Hub.Broadcast(apitypes.WSEvent{
			Type: apitypes.WSMachineOnline,
			Payload: apitypes.Machine{
				MachineID:    req.MachineID,
				MachineName:  machineName,
				Platform:     platform,
				Arch:         arch,
				Version:      version,
				BinarySHA256: binarySHA,
				Online:       true,
				LastSeenAt:   time.Now().UTC(),
				MCPGateway:   curMCPGateway,
			},
		})
	}
	if req.MCPGateway != nil && curMCPGateway != nil && mcpGatewaySummaryChanged(prevMCPGateway, curMCPGateway) {
		s.broadcastMCPStatusUpdated(req.MachineID, *curMCPGateway)
	}
	for _, sess := range changed {
		// Only log real session changes (new or state transition); quiet heartbeats stay silent.
		s.log().Info("会话状态已更新",
			"设备标识", req.MachineID,
			"设备名称", sess.MachineName,
			"来源", sess.Source,
			"代理", sess.Agent,
			"会话标识", sess.SessionID,
			"显示名称", sess.DisplayName,
			"状态", sess.State,
			"颜色", sess.State.Color(),
			"说明", sess.Message,
		)
		s.Hub.Broadcast(apitypes.WSEvent{Type: apitypes.WSSessionUpsert, Payload: sess})
		// 子代理只同步 session_upsert（供详情页子任务树展示），绝不单独推送通知；
		// 子代理的状态已由监控端折叠到主会话，统一由主会话触发通知。
		if sess.ParentSessionID != "" {
			continue
		}
		s.Hub.Broadcast(apitypes.WSEvent{
			Type: apitypes.WSNotification,
			Payload: apitypes.NotificationPayload{
				MachineID:       sess.MachineID,
				MachineName:     sess.MachineName,
				Agent:           sess.Agent,
				SessionID:       sess.SessionID,
				DisplayName:     sess.DisplayName,
				ParentSessionID: sess.ParentSessionID,
				State:           sess.State,
				Confidence:      sess.Confidence,
				AttentionReason: sess.AttentionReason,
				Color:           sess.State.Color(),
				Message:         sess.Message,
				At:              sess.UpdatedAt,
			},
		})
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"ok":      true,
		"changed": len(changed),
	})
}

func (s *Server) handleMachines(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"machines": s.Store.ListMachines(),
	})
}

func (s *Server) handleMachineSub(w http.ResponseWriter, r *http.Request) {
	path := strings.TrimPrefix(r.URL.Path, "/api/v1/machines/")
	parts := strings.Split(strings.Trim(path, "/"), "/")
	if len(parts) == 0 || parts[0] == "" {
		writeErr(w, http.StatusNotFound, "not_found", "machine id required")
		return
	}
	machineID := parts[0]

	// PATCH /api/v1/machines/{id}  body: {"machine_name":"..."}
	if len(parts) == 1 && r.Method == http.MethodPatch {
		var body struct {
			MachineName string `json:"machine_name"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		m, err := s.Store.RenameMachine(machineID, body.MachineName)
		if err != nil {
			if strings.Contains(err.Error(), "not found") {
				writeErr(w, http.StatusNotFound, "not_found", err.Error())
				return
			}
			writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]interface{}{"machine": m})
		return
	}

	// DELETE /api/v1/machines/{id}
	if len(parts) == 1 && r.Method == http.MethodDelete {
		if err := s.Store.DeleteMachine(machineID); err != nil {
			if errors.Is(err, store.ErrMachineNotFound) || strings.Contains(err.Error(), "not found") {
				writeErr(w, http.StatusNotFound, "not_found", err.Error())
				return
			}
			s.log().Error("删除设备失败", "设备标识", machineID, "error", err)
			writeErr(w, http.StatusInternalServerError, "internal_error", "failed to delete machine")
			return
		}
		if s.Hub != nil {
			s.Hub.DisconnectMonitor(machineID)
			s.Hub.Broadcast(apitypes.WSEvent{
				Type: apitypes.WSMachineDeleted,
				Payload: apitypes.MachineDeletedPayload{
					MachineID: machineID,
					At:        time.Now().UTC(),
				},
			})
		}
		s.log().Info("设备已删除", "设备标识", machineID)
		writeJSON(w, http.StatusOK, map[string]interface{}{
			"ok":         true,
			"machine_id": machineID,
		})
		return
	}

	// POST /api/v1/machines/{id}/commands
	if len(parts) == 2 && parts[1] == "commands" {
		if r.Method != http.MethodPost {
			writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
			return
		}
		var req apitypes.EnqueueCommandRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		cmd, err := s.Store.EnqueueCommand(machineID, req)
		if err != nil {
			if errors.Is(err, store.ErrUpgradeInProgress) && cmd.ID != "" {
				s.broadcastCommand(cmd)
				writeJSON(w, http.StatusOK, apitypes.EnqueueCommandResponse{
					CommandID: cmd.ID,
					Status:    cmd.Status,
					Command:   &cmd,
				})
				return
			}
			writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
		s.log().Info("命令已入队",
			"设备标识", machineID,
			"命令标识", cmd.ID,
			"应用", cmd.App,
			"类型", cmd.Type,
		)
		s.broadcastCommand(cmd)
		// Try immediate push to connected monitor (lease via PullCommands).
		s.notifyMonitorCommands(machineID)
		writeJSON(w, http.StatusOK, apitypes.EnqueueCommandResponse{
			CommandID: cmd.ID,
			Status:    cmd.Status,
			Command:   &cmd,
		})
		return
	}

	// GET /api/v1/machines/{id}/sessions
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET, PATCH or DELETE required")
		return
	}
	if len(parts) != 2 || parts[1] != "sessions" {
		writeErr(w, http.StatusNotFound, "not_found", "use /api/v1/machines/{id}/sessions|commands or PATCH/DELETE /api/v1/machines/{id}")
		return
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"machine_id": machineID,
		"sessions":   s.Store.ListSessions(machineID),
	})
}

func (s *Server) broadcastCommand(cmd apitypes.MachineCommand) {
	if s.Hub == nil || cmd.ID == "" {
		return
	}
	s.Hub.Broadcast(apitypes.WSEvent{
		Type:    apitypes.WSCommandUpdated,
		Payload: cmd,
	})
}

func (s *Server) handleCommandsList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	q := apitypes.CommandListQuery{
		MachineID: strings.TrimSpace(r.URL.Query().Get("machine_id")),
		Type:      strings.TrimSpace(r.URL.Query().Get("type")),
	}
	if raw := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("active_only"))); raw == "1" || raw == "true" {
		q.ActiveOnly = true
	}
	if raw := strings.TrimSpace(r.URL.Query().Get("recent_sec")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			q.RecentSec = store.ClampCommandRecentSec(n)
		}
	}
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			q.Limit = n
		}
	}
	cmds := s.Store.ListCommands(q)
	if cmds == nil {
		cmds = []apitypes.MachineCommand{}
	}
	writeJSON(w, http.StatusOK, apitypes.CommandListResponse{Commands: cmds})
}

func (s *Server) handleBatchUpgrade(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.BatchUpgradeRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	if len(req.Targets) == 0 {
		writeErr(w, http.StatusBadRequest, "invalid_request", "targets required")
		return
	}
	if len(req.Targets) > 100 {
		writeErr(w, http.StatusBadRequest, "invalid_request", "too many targets (max 100)")
		return
	}
	// 先校验所有目标的 download_url 白名单，任一非法即整体返回 400，避免部分入队或静默跳过。
	for _, t := range req.Targets {
		if err := store.ValidateReleaseDownloadURL(t.DownloadURL); err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
	}

	seen := make(map[string]struct{}, len(req.Targets))
	commands := make([]apitypes.MachineCommand, 0, len(req.Targets))
	var skipped []string

	for _, t := range req.Targets {
		mid := strings.TrimSpace(t.MachineID)
		if mid == "" {
			continue
		}
		if _, dup := seen[mid]; dup {
			continue
		}
		seen[mid] = struct{}{}

		ver := strings.TrimSpace(t.TargetVersion)
		if ver == "" {
			ver = strings.TrimSpace(req.TargetVersion)
		}
		enqReq := apitypes.EnqueueCommandRequest{
			App:  apitypes.CommandAppMonitor,
			Type: apitypes.CommandTypeSelfUpdate,
			Payload: apitypes.CommandPayload{
				TargetVersion: ver,
				DownloadURL:   t.DownloadURL,
				SHA256:        strings.TrimSpace(t.SHA256),
			},
		}
		cmd, err := s.Store.EnqueueCommand(mid, enqReq)
		if err != nil {
			if errors.Is(err, store.ErrUpgradeInProgress) && cmd.ID != "" {
				skipped = append(skipped, mid)
				commands = append(commands, cmd)
				s.broadcastCommand(cmd)
				continue
			}
			skipped = append(skipped, mid)
			continue
		}
		s.log().Info("批量升级命令已入队",
			"设备标识", mid,
			"命令标识", cmd.ID,
			"目标版本", ver,
		)
		commands = append(commands, cmd)
		s.broadcastCommand(cmd)
		s.notifyMonitorCommands(mid)
	}
	writeJSON(w, http.StatusOK, apitypes.BatchUpgradeResponse{
		Commands: commands,
		Skipped:  skipped,
	})
}

func (s *Server) handleCommandsPull(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.CommandsPullRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	cmds, err := s.Store.PullCommands(req.MachineID, req.Limit)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	if cmds == nil {
		cmds = []apitypes.MachineCommand{}
	}
	for _, cmd := range cmds {
		s.broadcastCommand(cmd)
	}
	writeJSON(w, http.StatusOK, apitypes.CommandsPullResponse{Commands: cmds})
}

func (s *Server) handleCommandSub(w http.ResponseWriter, r *http.Request) {
	path := strings.TrimPrefix(r.URL.Path, "/api/v1/commands/")
	parts := strings.Split(strings.Trim(path, "/"), "/")
	if len(parts) == 0 || parts[0] == "" {
		writeErr(w, http.StatusNotFound, "not_found", "command id required")
		return
	}
	id := parts[0]

	// POST /api/v1/commands/{id}/progress
	if len(parts) == 2 && parts[1] == "progress" {
		if r.Method != http.MethodPost {
			writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
			return
		}
		var req apitypes.CommandProgressRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		cmd, err := s.Store.UpdateCommandProgress(id, req)
		if err != nil {
			if strings.Contains(err.Error(), "not found") {
				writeErr(w, http.StatusNotFound, "not_found", err.Error())
				return
			}
			writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
		s.broadcastCommand(cmd)
		writeJSON(w, http.StatusOK, map[string]interface{}{"ok": true, "command": cmd})
		return
	}

	// POST /api/v1/commands/{id}/result
	if len(parts) == 2 && parts[1] == "result" {
		if r.Method != http.MethodPost {
			writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
			return
		}
		var req apitypes.CommandResultRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
			return
		}
		cmd, err := s.Store.CompleteCommand(id, req)
		if err != nil {
			if strings.Contains(err.Error(), "not found") {
				writeErr(w, http.StatusNotFound, "not_found", err.Error())
				return
			}
			writeErr(w, http.StatusBadRequest, "invalid_request", err.Error())
			return
		}
		s.log().Info("命令状态更新",
			"命令标识", cmd.ID,
			"设备标识", cmd.MachineID,
			"状态", cmd.Status,
			"阶段", cmd.Stage,
			"错误摘要", cmd.ErrorMessage,
		)
		s.broadcastCommand(cmd)
		// If more commands are queued and this command is terminal, wake monitor immediately.
		if apitypes.CommandTerminal(cmd.Status) {
			s.notifyMonitorCommands(cmd.MachineID)
		}
		writeJSON(w, http.StatusOK, map[string]interface{}{"ok": true, "command": cmd})
		return
	}

	// GET /api/v1/commands/{id}
	if len(parts) == 1 {
		if r.Method != http.MethodGet {
			writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
			return
		}
		cmd, err := s.Store.GetCommand(id)
		if err != nil {
			writeErr(w, http.StatusNotFound, "not_found", err.Error())
			return
		}
		writeJSON(w, http.StatusOK, cmd)
		return
	}

	writeErr(w, http.StatusNotFound, "not_found", "use GET /api/v1/commands/{id} or POST .../progress|result")
}

func (s *Server) handleUsageReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.UsageReportRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	if req.MachineID == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	if len(req.Events) > 2000 || len(req.TimingPatches) > 2000 || len(req.ContextSnapshots) > 2000 {
		writeErr(w, http.StatusBadRequest, "invalid_request", "events batch too large (max 2000)")
		return
	}
	accepted, duplicates := s.Store.ApplyUsageReport(req)
	s.log().Info("用量上报",
		"设备标识", req.MachineID,
		"接收", accepted,
		"重复", duplicates,
		"批次", len(req.Events),
		"计时补丁", len(req.TimingPatches),
		"上下文快照", len(req.ContextSnapshots),
	)
	if accepted > 0 && s.Hub != nil {
		seen := make(map[string]struct{}, 4)
		agents := make([]string, 0, 4)
		for _, ev := range req.Events {
			ag := strings.ToLower(strings.TrimSpace(ev.Agent))
			if ag == "" {
				continue
			}
			if _, ok := seen[ag]; !ok {
				seen[ag] = struct{}{}
				agents = append(agents, ag)
			}
		}
		for _, p := range req.TimingPatches {
			ag := strings.ToLower(strings.TrimSpace(p.Agent))
			if ag == "" {
				continue
			}
			if _, ok := seen[ag]; !ok {
				seen[ag] = struct{}{}
				agents = append(agents, ag)
			}
		}
		for _, cs := range req.ContextSnapshots {
			ag := strings.ToLower(strings.TrimSpace(cs.Agent))
			if ag == "" {
				continue
			}
			if _, ok := seen[ag]; !ok {
				seen[ag] = struct{}{}
				agents = append(agents, ag)
			}
		}
		s.Hub.Broadcast(apitypes.WSEvent{
			Type: apitypes.WSUsageUpdated,
			Payload: apitypes.UsageUpdatedPayload{
				MachineID: req.MachineID,
				Agents:    agents,
				Accepted:  accepted,
				At:        time.Now().UTC(),
			},
		})
	}
	writeJSON(w, http.StatusOK, apitypes.UsageReportResponse{
		OK:         true,
		Accepted:   accepted,
		Duplicates: duplicates,
	})
}

func (s *Server) parseUsageQuery(r *http.Request) (apitypes.UsageQuery, string) {
	q := apitypes.UsageQuery{
		MachineID: r.URL.Query().Get("machine_id"),
		Agent:     r.URL.Query().Get("agent"),
		Model:     r.URL.Query().Get("model"),
		GroupBy:   r.URL.Query().Get("group_by"),
	}
	if from := r.URL.Query().Get("from"); from != "" {
		t, err := time.Parse(time.RFC3339, from)
		if err != nil {
			t, err = time.Parse(time.RFC3339Nano, from)
		}
		if err != nil {
			return q, "invalid from (use RFC3339)"
		}
		q.From = t.UTC()
	}
	if to := r.URL.Query().Get("to"); to != "" {
		t, err := time.Parse(time.RFC3339, to)
		if err != nil {
			t, err = time.Parse(time.RFC3339Nano, to)
		}
		if err != nil {
			return q, "invalid to (use RFC3339)"
		}
		q.To = t.UTC()
	}
	if tz := strings.TrimSpace(r.URL.Query().Get("tz_offset_min")); tz != "" {
		n, err := strconv.Atoi(tz)
		if err != nil {
			return q, "invalid tz_offset_min (integer minutes)"
		}
		q.TZOffsetMin = n
	}
	if q.From.IsZero() && q.To.IsZero() {
		// default: last 24h
		now := time.Now().UTC()
		q.To = now
		q.From = now.Add(-24 * time.Hour)
	}
	return q, ""
}

func (s *Server) handleUsageSummary(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	q, errMsg := s.parseUsageQuery(r)
	if errMsg != "" {
		writeErr(w, http.StatusBadRequest, "invalid_query", errMsg)
		return
	}
	writeJSON(w, http.StatusOK, s.Store.UsageSummary(q))
}

func (s *Server) handleUsageBreakdown(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	q, errMsg := s.parseUsageQuery(r)
	if errMsg != "" {
		writeErr(w, http.StatusBadRequest, "invalid_query", errMsg)
		return
	}
	writeJSON(w, http.StatusOK, s.Store.UsageBreakdown(q))
}

func (s *Server) handleUsagePricing(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	target := strings.TrimSpace(r.URL.Query().Get("model"))
	if target != "" {
		if p, ok := s.Store.LookupModelPrice(target); ok {
			writeJSON(w, http.StatusOK, apitypes.ModelPricingResponse{
				Models: []apitypes.ModelPriceInfo{p.ToAPI()},
			})
			return
		}
		writeJSON(w, http.StatusOK, apitypes.ModelPricingResponse{Models: []apitypes.ModelPriceInfo{}})
		return
	}
	all := s.Store.ListModelPrices()
	out := make([]apitypes.ModelPriceInfo, 0, len(all))
	for _, p := range all {
		out = append(out, p.ToAPI())
	}
	writeJSON(w, http.StatusOK, apitypes.ModelPricingResponse{Models: out})
}

func parseRFC3339Flexible(raw string) (time.Time, error) {
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		t, err = time.Parse(time.RFC3339Nano, raw)
	}
	return t.UTC(), err
}

func (s *Server) handleUsageInsight(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	const maxInsightSpan = 366 * 24 * time.Hour

	qv := r.URL.Query()
	kind := strings.ToLower(strings.TrimSpace(qv.Get("kind")))
	switch kind {
	case "model", "agent", "project", "machine", "day", "rhythm", "mover":
	case "":
		writeErr(w, http.StatusBadRequest, "invalid_query", "kind required")
		return
	default:
		writeErr(w, http.StatusBadRequest, "invalid_query", "invalid kind (use model|agent|project|machine|day|rhythm|mover)")
		return
	}
	q := apitypes.UsageInsightQuery{
		Kind:      kind,
		Key:       strings.TrimSpace(qv.Get("key")),
		MoverDim:  strings.ToLower(strings.TrimSpace(qv.Get("mover_dim"))),
		Weekday:   -1,
		Hour:      -1,
		MachineID: strings.TrimSpace(qv.Get("machine_id")),
		Agent:     strings.TrimSpace(qv.Get("agent")),
	}
	if kind != "rhythm" && q.Key == "" {
		writeErr(w, http.StatusBadRequest, "invalid_query", "key required")
		return
	}
	if kind == "day" {
		d, err := time.Parse("2006-01-02", q.Key)
		if err != nil || d.Format("2006-01-02") != q.Key {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid day key (use YYYY-MM-DD)")
			return
		}
	}
	if kind == "mover" && q.MoverDim != "" {
		switch q.MoverDim {
		case "model", "agent", "project", "machine":
		default:
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid mover_dim (use model|agent|project|machine)")
			return
		}
	}
	if raw := strings.TrimSpace(qv.Get("weekday")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < -1 || n > 6 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid weekday (0..6)")
			return
		}
		q.Weekday = n
	}
	if raw := strings.TrimSpace(qv.Get("hour")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < -1 || n > 23 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid hour (0..23)")
			return
		}
		q.Hour = n
	}
	if raw := strings.TrimSpace(qv.Get("from")); raw != "" {
		t, err := parseRFC3339Flexible(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid from (use RFC3339)")
			return
		}
		q.From = t
	}
	if raw := strings.TrimSpace(qv.Get("to")); raw != "" {
		t, err := parseRFC3339Flexible(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid to (use RFC3339)")
			return
		}
		q.To = t
	}
	if raw := strings.TrimSpace(qv.Get("prev_from")); raw != "" {
		t, err := parseRFC3339Flexible(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid prev_from (use RFC3339)")
			return
		}
		q.PrevFrom = t
	}
	if raw := strings.TrimSpace(qv.Get("prev_to")); raw != "" {
		t, err := parseRFC3339Flexible(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid prev_to (use RFC3339)")
			return
		}
		q.PrevTo = t
	}
	if !q.From.IsZero() && !q.To.IsZero() {
		if q.To.Before(q.From) {
			writeErr(w, http.StatusBadRequest, "invalid_query", "to must be >= from")
			return
		}
		if q.To.Sub(q.From) > maxInsightSpan {
			writeErr(w, http.StatusBadRequest, "invalid_query", "time range too large (max 366 days)")
			return
		}
	}
	if q.PrevFrom.IsZero() != q.PrevTo.IsZero() {
		writeErr(w, http.StatusBadRequest, "invalid_query", "prev_from and prev_to must both be specified")
		return
	}
	if !q.PrevFrom.IsZero() && !q.PrevTo.IsZero() {
		if q.PrevTo.Before(q.PrevFrom) {
			writeErr(w, http.StatusBadRequest, "invalid_query", "prev_to must be >= prev_from")
			return
		}
		if q.PrevTo.Sub(q.PrevFrom) > maxInsightSpan {
			writeErr(w, http.StatusBadRequest, "invalid_query", "previous time range too large (max 366 days)")
			return
		}
	}
	if raw := strings.TrimSpace(qv.Get("tz_offset_min")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		q.TZOffsetMin = n
	}
	writeJSON(w, http.StatusOK, s.Store.UsageInsight(q))
}

func (s *Server) handleUsageSession(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	machineID := strings.TrimSpace(r.URL.Query().Get("machine_id"))
	sessionID := strings.TrimSpace(r.URL.Query().Get("session_id"))
	if machineID == "" || sessionID == "" {
		writeErr(w, http.StatusBadRequest, "invalid_query", "machine_id and session_id required")
		return
	}
	q := apitypes.SessionUsageQuery{
		MachineID: machineID,
		Agent:     strings.TrimSpace(r.URL.Query().Get("agent")),
		SessionID: sessionID,
	}
	if tz := strings.TrimSpace(r.URL.Query().Get("tz_offset_min")); tz != "" {
		n, err := strconv.Atoi(tz)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		q.TZOffsetMin = n
	}
	writeJSON(w, http.StatusOK, s.Store.SessionUsage(q))
}

func (s *Server) handleUsageEvents(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	qv := r.URL.Query()
	q := apitypes.UsageEventsQuery{
		MachineID: strings.TrimSpace(qv.Get("machine_id")),
		Agent:     strings.TrimSpace(qv.Get("agent")),
		Model:     strings.TrimSpace(qv.Get("model")),
		SessionID: strings.TrimSpace(qv.Get("session_id")),
		Query:     strings.TrimSpace(qv.Get("q")),
		Cursor:    strings.TrimSpace(qv.Get("cursor")),
		Limit:     50,
	}
	if raw := strings.TrimSpace(qv.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid limit")
			return
		}
		q.Limit = n
	}
	if from := strings.TrimSpace(qv.Get("from")); from != "" {
		t, err := time.Parse(time.RFC3339, from)
		if err != nil {
			t, err = time.Parse(time.RFC3339Nano, from)
		}
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid from (use RFC3339)")
			return
		}
		q.From = t.UTC()
	}
	if to := strings.TrimSpace(qv.Get("to")); to != "" {
		t, err := time.Parse(time.RFC3339, to)
		if err != nil {
			t, err = time.Parse(time.RFC3339Nano, to)
		}
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid to (use RFC3339)")
			return
		}
		q.To = t.UTC()
	}
	resp, err := s.Store.ListUsageEvents(q)
	if err != nil {
		if errors.Is(err, store.ErrInvalidUsageCursor) {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid cursor")
			return
		}
		writeErr(w, http.StatusInternalServerError, "internal_error", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleSessionHistory(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	qv := r.URL.Query()
	q := apitypes.SessionHistoryQuery{
		Query:           strings.TrimSpace(qv.Get("q")),
		MachineID:       strings.TrimSpace(qv.Get("machine_id")),
		Agent:           strings.TrimSpace(qv.Get("agent")),
		Sort:            strings.TrimSpace(qv.Get("sort")),
		RollupSubagents: true,
		Limit:           30,
	}
	if raw := strings.TrimSpace(qv.Get("rollup_subagents")); raw != "" {
		b, err := strconv.ParseBool(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid rollup_subagents")
			return
		}
		q.RollupSubagents = b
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
	if from := strings.TrimSpace(qv.Get("from")); from != "" {
		t, err := time.Parse(time.RFC3339, from)
		if err != nil {
			t, err = time.Parse(time.RFC3339Nano, from)
		}
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid from (use RFC3339)")
			return
		}
		q.From = t.UTC()
	}
	if to := strings.TrimSpace(qv.Get("to")); to != "" {
		t, err := time.Parse(time.RFC3339, to)
		if err != nil {
			t, err = time.Parse(time.RFC3339Nano, to)
		}
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid to (use RFC3339)")
			return
		}
		q.To = t.UTC()
	}
	writeJSON(w, http.StatusOK, s.Store.ListSessionHistory(q))
}

func (s *Server) handleHistory(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	limit := 50
	if q := r.URL.Query().Get("limit"); q != "" {
		if n, err := strconv.Atoi(q); err == nil && n > 0 {
			if n > 500 {
				n = 500
			}
			limit = n
		}
	}
	hq := apitypes.HistoryQuery{
		Limit:     limit,
		MachineID: strings.TrimSpace(r.URL.Query().Get("machine_id")),
		Agent:     strings.TrimSpace(r.URL.Query().Get("agent")),
		SessionID: strings.TrimSpace(r.URL.Query().Get("session_id")),
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"history": s.Store.ListHistoryFiltered(hq),
	})
}

func (s *Server) handleQuotaReport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.QuotaReportRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<20)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	if strings.TrimSpace(req.MachineID) == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id required")
		return
	}
	updated := s.Store.ApplyQuotaReport(req)
	if s.Hub != nil {
		agentSet := map[string]struct{}{}
		agents := make([]string, 0, len(req.Snapshots))
		for _, snap := range req.Snapshots {
			a := strings.ToLower(strings.TrimSpace(snap.Agent))
			if a == "" {
				continue
			}
			if _, ok := agentSet[a]; !ok {
				agentSet[a] = struct{}{}
				agents = append(agents, a)
			}
		}
		s.Hub.Broadcast(apitypes.WSEvent{
			Type: apitypes.WSQuotaUpdated,
			Payload: apitypes.QuotaUpdatedPayload{
				MachineID: req.MachineID,
				Agents:    agents,
				Count:     updated,
				At:        time.Now().UTC(),
			},
		})
	}
	s.log().Info("订阅额度上报已入库",
		"设备标识", req.MachineID,
		"快照数", updated,
		"诊断数", len(req.Diagnostics),
	)
	writeJSON(w, http.StatusOK, apitypes.QuotaReportResponse{
		OK:      true,
		Updated: updated,
	})
}

func (s *Server) handleQuotas(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	q := apitypes.QuotaQuery{
		MachineID: strings.TrimSpace(r.URL.Query().Get("machine_id")),
		Agent:     strings.TrimSpace(r.URL.Query().Get("agent")),
	}
	writeJSON(w, http.StatusOK, s.Store.ListQuotas(q))
}

func (s *Server) handleQuotaWindowUsage(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.QuotaWindowUsageRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	if strings.TrimSpace(req.Agent) == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "agent required")
		return
	}
	writeJSON(w, http.StatusOK, s.Store.QuotaWindowUsage(req))
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	if !auth.Check(r, s.Key) {
		writeErr(w, http.StatusUnauthorized, "unauthorized", "invalid or missing key")
		return
	}
	c, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	configureClientWSKeepalive(c)
	s.Hub.Add(c)
	defer s.Hub.Remove(c)
	for {
		if _, _, err := c.ReadMessage(); err != nil {
			return
		}
		_ = c.SetReadDeadline(time.Now().Add(wsReadTimeout))
	}
}

// notifyMonitorCommands tells a connected monitor to pull/execute queued work.
func (s *Server) notifyMonitorCommands(machineID string) {
	if s.Hub == nil || strings.TrimSpace(machineID) == "" {
		return
	}
	ok := s.Hub.PushToMonitor(machineID, apitypes.WSEvent{
		Type: apitypes.WSCommandAvailable,
		Payload: map[string]string{
			"machine_id": machineID,
		},
	})
	if ok {
		s.log().Info("已通知监控端拉取命令", "设备标识", machineID)
	}
}

func (s *Server) handleMonitorWS(w http.ResponseWriter, r *http.Request) {
	if !auth.Check(r, s.Key) {
		writeErr(w, http.StatusUnauthorized, "unauthorized", "invalid or missing key")
		return
	}
	machineID := strings.TrimSpace(r.URL.Query().Get("machine_id"))
	if machineID == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "machine_id query required")
		return
	}
	c, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	s.Hub.SetMonitor(machineID, c)
	defer s.Hub.Remove(c)
	s.log().Info("监控端已连接命令通道", "设备标识", machineID)

	// Deliver any queued work immediately on connect.
	s.notifyMonitorCommands(machineID)
	if s.Hub.HasMCPLiveWatchers(machineID) {
		s.notifyMonitorMCPLiveWatch(machineID, true)
	}

	// Keepalive: monitor sends WebSocket pings; reset deadline on any frame.
	_ = c.SetReadDeadline(time.Now().Add(90 * time.Second))
	c.SetPingHandler(func(appData string) error {
		_ = c.SetReadDeadline(time.Now().Add(90 * time.Second))
		// default pong reply
		return c.WriteControl(websocket.PongMessage, []byte(appData), time.Now().Add(5*time.Second))
	})
	c.SetPongHandler(func(string) error {
		_ = c.SetReadDeadline(time.Now().Add(90 * time.Second))
		return nil
	})
	for {
		_, data, err := c.ReadMessage()
		if err != nil {
			s.log().Info("监控端命令通道断开", "设备标识", machineID)
			return
		}
		_ = c.SetReadDeadline(time.Now().Add(90 * time.Second))
		s.handleMonitorWSMessage(machineID, data)
	}
}

func (s *Server) expireAndBroadcastCommands(now time.Time) int {
	expired := s.Store.ExpireCommandsReturning(now)
	for _, cmd := range expired {
		s.broadcastCommand(cmd)
	}
	return len(expired)
}

func (s *Server) runCleanupOnce(historyTTLSec int64, historyMax int, machineOfflineSec int64) store.CleanupResult {
	res := s.Store.CleanupReturning(historyTTLSec, historyMax, machineOfflineSec)
	if s.Hub != nil {
		for _, mac := range res.OfflineMachines {
			s.Hub.Broadcast(apitypes.WSEvent{
				Type:    apitypes.WSMachineOffline,
				Payload: mac,
			})
		}
		for _, sess := range res.ResetSessions {
			s.Hub.Broadcast(apitypes.WSEvent{
				Type:    apitypes.WSSessionUpsert,
				Payload: sess,
			})
		}
	}
	if res.HistoryDeleted > 0 || len(res.OfflineMachines) > 0 || len(res.ResetSessions) > 0 {
		s.log().Info(
			"历史记录清理完成",
			"删除记录数", res.HistoryDeleted,
			"离线设备数", len(res.OfflineMachines),
			"重置会话数", len(res.ResetSessions),
		)
	}
	return res
}

// RunCleanupLoop periodically cleans history, marks stale machines offline, resets their active sessions, and expires stale commands.
func (s *Server) RunCleanupLoop(stop <-chan struct{}, every time.Duration, historyTTLSec int64, historyMax int, machineOfflineSec int64) {
	if every <= 0 {
		every = time.Minute
	}
	// 启动时先巡检一次，立刻清理重启前已离线设备上残留的运行中会话。
	s.runCleanupOnce(historyTTLSec, historyMax, machineOfflineSec)
	t := time.NewTicker(every)
	defer t.Stop()
	cmdTick := time.NewTicker(5 * time.Second)
	defer cmdTick.Stop()
	for {
		select {
		case <-stop:
			return
		case <-cmdTick.C:
			s.expireAndBroadcastCommands(time.Now().UTC())
		case <-t.C:
			s.runCleanupOnce(historyTTLSec, historyMax, machineOfflineSec)
		}
	}
}

func writeJSON(w http.ResponseWriter, status int, v interface{}) {
	data, err := json.Marshal(v)
	if err != nil {
		slog.Default().Error("JSON 响应序列化失败", "status", status, "error", err)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"error":{"code":"internal_error","message":"failed to encode JSON response"}}` + "\n"))
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(append(data, '\n'))
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, apitypes.ErrorBody{
		Error: apitypes.ErrorDetail{Code: code, Message: msg},
	})
}
