package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ThinkInAIXYZ/go-mcp/pkg"
	"github.com/ThinkInAIXYZ/go-mcp/protocol"
	"github.com/ThinkInAIXYZ/go-mcp/transport"
	"github.com/google/uuid"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

type requestMetaKey struct{}

// mcpRequestMeta 由 HTTP 安全中间件注入请求上下文，供 JSON-RPC 分发层使用。
type mcpRequestMeta struct {
	Token                  CompiledEntryToken
	ProjectID              string // 来自 ?project=<id>；空表示自动路由模式
	AutoMode               bool
	ExplicitAgentSessionID string // 可选：来自 X-Agent-Session-ID 请求头或 ?agent_session_id= 参数
	RemoteAddr             string
	LocalAddr              string
}

// syncFlusherResponseWriter 对底层 ResponseWriter 加互斥锁，消除 go-mcp 心跳协程与数据写入并发竞态。
type syncFlusherResponseWriter struct {
	mu sync.Mutex
	w  http.ResponseWriter
}

func (s *syncFlusherResponseWriter) Header() http.Header {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.w.Header()
}

func (s *syncFlusherResponseWriter) WriteHeader(statusCode int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.w.WriteHeader(statusCode)
}

func (s *syncFlusherResponseWriter) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.w.Write(p)
}

func (s *syncFlusherResponseWriter) Flush() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if f, ok := s.w.(http.Flusher); ok {
		f.Flush()
	}
}

// newHTTPHandler 构造包含安全守卫、/mcp Streamable HTTP 端点与 /health 就绪端点的路由处理器。
func (g *Gateway) newHTTPHandler() (http.Handler, transport.ServerTransport, error) {
	srvTransport, streamHandler, err := transport.NewStreamableHTTPServerTransportAndHandler(
		transport.WithStreamableHTTPServerTransportAndHandlerOptionStateMode(transport.Stateful),
		transport.WithStreamableHTTPServerTransportAndHandlerOptionDisableLocalhostProtection(true), // 由外层更严格的 Host/Origin/RemoteAddr 中间件统一校验
	)
	if err != nil {
		return nil, nil, err
	}
	srvTransport.SetSessionManager(g.sessions)
	srvTransport.SetReceiver(transport.ServerReceiverF(g.handleJSONRPCMessage))

	mcpHandler := g.wrapMCPSecurity(streamHandler.HandleMCP())

	mux := http.NewServeMux()
	mux.Handle("/mcp", mcpHandler)
	mux.Handle("/mcp/", mcpHandler)
	mux.HandleFunc("/health", g.handleHealth)
	return mux, srvTransport, nil
}

func (g *Gateway) handleHealth(w http.ResponseWriter, r *http.Request) {
	if !isLoopbackRemoteAddr(r.RemoteAddr) || !isLoopbackHostHeader(r.Host) {
		http.Error(w, "forbidden: loopback only", http.StatusForbidden)
		return
	}
	summary := g.MachineSummary()
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"ok":                    summary.State == apitypes.MCPGatewayStateRunning,
		"state":                 summary.State,
		"listen_addr":           summary.ListenAddr,
		"config_version":        summary.ConfigVersion,
		"active_sessions":       summary.ActiveSessions,
		"in_flight_calls":       summary.InFlightCalls,
		"pending_sync_sessions": summary.PendingSyncSessions,
	})
}

func (g *Gateway) wrapMCPSecurity(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// 1. 升级/退出排空守卫：拒绝新请求并返回 503 + Retry-After: 2
		if g.draining.Load() {
			w.Header().Set("Retry-After", "2")
			http.Error(w, "gateway is draining", http.StatusServiceUnavailable)
			return
		}

		// 2. 严格回环来源、Host 与 Origin 校验（防 DNS 重绑定与跨站 CSRF）
		if !isLoopbackRemoteAddr(r.RemoteAddr) {
			http.Error(w, "forbidden: non-loopback remote address", http.StatusForbidden)
			return
		}
		if !isLoopbackHostHeader(r.Host) {
			http.Error(w, "forbidden: invalid Host header", http.StatusForbidden)
			return
		}
		if origin := strings.TrimSpace(r.Header.Get("Origin")); origin != "" {
			if !isAllowedLoopbackOrigin(origin) {
				http.Error(w, "forbidden: invalid Origin header", http.StatusForbidden)
				return
			}
		}

		// 3. 多命名入口令牌常量时间校验（Bearer > X-MCP-Token > ?token=）
		cfg := g.EffectiveConfig()
		bearer := extractEntryToken(r)
		matchedTok, ok := MatchEntryToken(cfg.EntryTokens, bearer)
		if !ok {
			w.Header().Set("WWW-Authenticate", `Bearer realm="qingya-mcp-gateway"`)
			http.Error(w, "unauthorized: invalid or missing entry token", http.StatusUnauthorized)
			return
		}

		// 4. 提取 ?project=<id> 并校验项目隔离模式是否合法
		projectID := strings.TrimSpace(r.URL.Query().Get("project"))
		autoMode := projectID == ""
		if !autoMode && !cfg.HasProject(projectID) {
			g.handleUnregisteredProjectRejection(w, r, cfg, *matchedTok, projectID)
			return
		}

		// 补全缺失 Accept 头以兼容简易 HTTP 客户端
		if r.Method == http.MethodPost && strings.TrimSpace(r.Header.Get("Accept")) == "" {
			r.Header.Set("Accept", "application/json, text/event-stream")
		}

		explicitAgentSess := strings.TrimSpace(r.Header.Get("X-Agent-Session-ID"))
		if explicitAgentSess == "" {
			explicitAgentSess = strings.TrimSpace(r.URL.Query().Get("agent_session_id"))
		}
		localAddr := ""
		if la, ok := r.Context().Value(http.LocalAddrContextKey).(net.Addr); ok && la != nil {
			localAddr = la.String()
		}

		ctx := context.WithValue(r.Context(), requestMetaKey{}, mcpRequestMeta{
			Token:                  *matchedTok,
			ProjectID:              projectID,
			AutoMode:               autoMode,
			ExplicitAgentSessionID: explicitAgentSess,
			RemoteAddr:             r.RemoteAddr,
			LocalAddr:              localAddr,
		})
		sw := &syncFlusherResponseWriter{w: w}
		next.ServeHTTP(sw, r.WithContext(ctx))
	})
}

func (g *Gateway) handleUnregisteredProjectRejection(w http.ResponseWriter, r *http.Request, cfg *EffectiveConfig, tok CompiledEntryToken, projectID string) {
	var rpcID any
	if r.Method == http.MethodPost && r.Body != nil {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 256*1024))
		var req struct {
			ID     any    `json:"id"`
			Method string `json:"method"`
			Params struct {
				Name string `json:"name"`
			} `json:"params"`
		}
		if json.Unmarshal(body, &req) == nil {
			rpcID = req.ID
			if req.Method == string(protocol.ToolsCall) {
				explicitSess := strings.TrimSpace(r.Header.Get("X-Agent-Session-ID"))
				if explicitSess == "" {
					explicitSess = strings.TrimSpace(r.URL.Query().Get("agent_session_id"))
				}
				g.recordBlockedCall(cfg, "", explicitSess, tok, "", projectID, req.Params.Name, fmt.Sprintf("unregistered project: %s", projectID))
			}
		}
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusNotFound)
	resp := protocol.NewJSONRPCErrorResponse(rpcID, protocol.InvalidParams, fmt.Sprintf("unregistered project: %s", projectID))
	_ = json.NewEncoder(w).Encode(resp)
}

func extractEntryToken(r *http.Request) string {
	if auth := strings.TrimSpace(r.Header.Get("Authorization")); auth != "" {
		if len(auth) > 7 && strings.EqualFold(auth[:7], "bearer ") {
			return strings.TrimSpace(auth[7:])
		}
	}
	if tok := strings.TrimSpace(r.Header.Get("X-MCP-Token")); tok != "" {
		return tok
	}
	if tok := strings.TrimSpace(r.URL.Query().Get("token")); tok != "" {
		return tok
	}
	return ""
}

func isLoopbackRemoteAddr(remoteAddr string) bool {
	if strings.TrimSpace(remoteAddr) == "" {
		return true // httptest.NewRecorder 场景可能为空
	}
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = strings.Trim(remoteAddr, "[]")
	}
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.IsLoopback()
}

func isLoopbackHostHeader(hostHeader string) bool {
	h := strings.TrimSpace(hostHeader)
	if h == "" {
		return false
	}
	host, _, err := net.SplitHostPort(h)
	if err != nil {
		host = strings.Trim(h, "[]")
	}
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.IsLoopback()
}

func isAllowedLoopbackOrigin(origin string) bool {
	o := strings.TrimSpace(origin)
	if o == "" || strings.EqualFold(o, "null") {
		return false
	}
	u, err := url.Parse(o)
	if err != nil || u.Host == "" {
		return false
	}
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	if (scheme == "http" || scheme == "https") && host == "tauri.localhost" {
		return true
	}
	if scheme != "http" && scheme != "https" {
		return false
	}
	if host == "localhost" {
		return true
	}
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.IsLoopback()
}

// ---- JSON-RPC 2.0 分发引擎（go-mcp transport.ServerReceiverF） ----

func (g *Gateway) handleJSONRPCMessage(ctx context.Context, sessionID string, raw []byte) (<-chan []byte, error) {
	meta, _ := ctx.Value(requestMetaKey{}).(mcpRequestMeta)

	var probe struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id,omitempty"`
		Method  string          `json:"method,omitempty"`
	}
	if err := json.Unmarshal(raw, &probe); err != nil {
		return singleJSONRPCChannel(protocol.NewJSONRPCErrorResponse(nil, protocol.ParseError, "invalid json")), nil
	}

	// 1. 通知类消息（无 id）
	if len(bytes.TrimSpace(probe.ID)) == 0 {
		switch protocol.Method(probe.Method) {
		case protocol.NotificationInitialized:
			if sess, ok := g.sessions.Get(sessionID); ok {
				sess.touch()
			}
			return nil, nil
		case protocol.NotificationCancelled:
			var notif protocol.JSONRPCNotification
			if json.Unmarshal(raw, &notif) == nil && len(notif.RawParams) > 0 {
				var cn protocol.CancelledNotification
				if json.Unmarshal(notif.RawParams, &cn) == nil {
					if sess, ok := g.sessions.Get(sessionID); ok {
						sess.cancelRequest(normalizeJSONRPCID(cn.RequestID))
					}
				}
			}
			return nil, nil
		default:
			return nil, nil
		}
	}

	var req protocol.JSONRPCRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		return singleJSONRPCChannel(protocol.NewJSONRPCErrorResponse(nil, protocol.ParseError, err.Error())), nil
	}
	if !req.IsValid() {
		return singleJSONRPCChannel(protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidRequest, "invalid json-rpc request")), nil
	}

	// 2. initialize 请求：创建新会话并写入 Mcp-Session-Id
	if req.Method == protocol.Initialize {
		return g.handleInitialize(ctx, meta, &req), nil
	}

	// 3. 其余方法需要有效会话（若已显式关闭返回 ErrSessionClosed -> HTTP 404）
	sess, ok := g.sessions.Get(sessionID)
	if !ok {
		if sessionID != "" && g.sessions.IsClosed(sessionID) {
			return nil, pkg.ErrSessionClosed
		}
		return singleJSONRPCChannel(protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidRequest, "missing or unknown Mcp-Session-Id")), nil
	}
	sess.touch()

	// 若隔离模式会话对应的项目已被移除，立即拒绝
	cfg := g.EffectiveConfig()
	sess.mu.Lock()
	isAuto := sess.AutoMode
	sessProj := sess.ProjectID
	sess.mu.Unlock()
	if !isAuto && !cfg.HasProject(sessProj) {
		return singleJSONRPCChannel(protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, fmt.Sprintf("unregistered project: %s", sessProj))), nil
	}

	switch req.Method {
	case protocol.Ping:
		return singleJSONRPCChannel(protocol.NewJSONRPCSuccessResponse(req.ID, protocol.NewPingResult())), nil

	case protocol.ToolsList:
		sess.mu.Lock()
		view := sess.View
		sess.mu.Unlock()
		var tools []*protocol.Tool
		if view != nil {
			tools = view.Tools
		}
		if tools == nil {
			tools = []*protocol.Tool{}
		}
		return singleJSONRPCChannel(protocol.NewJSONRPCSuccessResponse(req.ID, map[string]any{"tools": tools})), nil

	case protocol.ToolsCall:
		outCh := make(chan []byte, 1)
		go func() {
			defer close(outCh)
			resp := g.handleToolsCall(ctx, sess, meta, &req)
			if b, err := json.Marshal(resp); err == nil {
				outCh <- b
			}
		}()
		return outCh, nil

	case protocol.ResourcesList:
		return singleJSONRPCChannel(g.handleResourcesList(ctx, sess, &req)), nil

	case protocol.ResourcesRead:
		return singleJSONRPCChannel(g.handleResourcesRead(ctx, sess, &req)), nil

	case protocol.PromptsList:
		return singleJSONRPCChannel(g.handlePromptsList(ctx, sess, &req)), nil

	case protocol.PromptsGet:
		return singleJSONRPCChannel(g.handlePromptsGet(ctx, sess, &req)), nil

	default:
		return singleJSONRPCChannel(protocol.NewJSONRPCErrorResponse(req.ID, protocol.MethodNotFound, fmt.Sprintf("method not supported: %s", req.Method))), nil
	}
}

func (g *Gateway) handleInitialize(ctx context.Context, meta mcpRequestMeta, req *protocol.JSONRPCRequest) <-chan []byte {
	var initReq protocol.InitializeRequest
	if len(req.RawParams) > 0 {
		_ = json.Unmarshal(req.RawParams, &initReq)
	}
	clientName := ""
	if initReq.ClientInfo != nil {
		clientName = strings.TrimSpace(initReq.ClientInfo.Name)
	}

	cfg := g.EffectiveConfig()
	visID := ResolveClientVisibilityID(meta.Token.Meta.ClientKind, meta.Token.Meta.Agent, meta.Token.Meta.Name, clientName)
	dispClient := ResolveClientIdentity(meta.Token.Meta.Agent, meta.Token.Meta.Name, clientName)
	var peerPID int
	var peerAnc []int
	if meta.RemoteAddr != "" && (g.opts.AgentSessionProvider != nil || (meta.AutoMode && cfg != nil && len(cfg.ProjectRoots) > 0)) {
		peerPID, peerAnc = g.peerPIDs.Lookup(meta.RemoteAddr, meta.LocalAddr)
	}
	projRoot := ""
	if cfg != nil && meta.ProjectID != "" {
		projRoot = cfg.ProjectRootFor(meta.ProjectID)
	}
	initLink := g.resolveAgentSessionLink(SessionLinkRequest{
		ExplicitSessionID: meta.ExplicitAgentSessionID,
		ClientKind:        visID,
		ClientName:        dispClient,
		ProjectRoot:       projRoot,
		PeerPID:           peerPID,
		PeerAncestors:     peerAnc,
	})

	initialProjectID := meta.ProjectID
	if meta.AutoMode && initialProjectID == "" {
		if matchedProj := g.resolveAutoInitialProject(cfg, visID, initLink, peerPID, peerAnc); matchedProj != "" {
			initialProjectID = matchedProj
			if initLink.SessionID == "" && cfg != nil {
				if autoRoot := cfg.ProjectRootFor(matchedProj); autoRoot != "" {
					initLink = g.resolveAgentSessionLink(SessionLinkRequest{
						ExplicitSessionID: meta.ExplicitAgentSessionID,
						ClientKind:        visID,
						ClientName:        dispClient,
						ProjectRoot:       autoRoot,
						PeerPID:           peerPID,
						PeerAncestors:     peerAnc,
					})
				}
			}
		}
	}

	sess := g.sessions.RegisterInitializedSession(sessionInitParams{
		ClientName:    clientName,
		ClientKind:    meta.Token.Meta.ClientKind,
		BoundAgent:    meta.Token.Meta.Agent,
		TokenName:     meta.Token.Meta.Name,
		TokenSuffix:   meta.Token.Meta.TokenSuffix,
		Color:         meta.Token.Meta.Color,
		AutoMode:      meta.AutoMode,
		ProjectID:     initialProjectID,
		PeerPID:       peerPID,
		PeerAncestors: peerAnc,
		InitialLink:   initLink,
	})

	if ret, ok := ctx.Value(transport.SessionIDForReturnKey{}).(*transport.SessionIDForReturn); ok && ret != nil {
		ret.SessionID = sess.ID
	}

	sess.mu.Lock()
	instructions := ""
	if sess.View != nil {
		instructions = sess.View.Instructions
	}
	sess.mu.Unlock()

	res := protocol.NewInitializeResult(
		&protocol.Implementation{
			Name:    "qingya-mcp-gateway",
			Version: "1.0.0",
		},
		&protocol.ServerCapabilities{
			Tools:     &protocol.ToolsCapability{ListChanged: true},
			Resources: &protocol.ResourcesCapability{},
			Prompts:   &protocol.PromptsCapability{},
		},
		protocol.Version,
		instructions,
	)
	return singleJSONRPCChannel(protocol.NewJSONRPCSuccessResponse(req.ID, res))
}

func (g *Gateway) handleToolsCall(ctx context.Context, sess *GatewaySession, meta mcpRequestMeta, req *protocol.JSONRPCRequest) *protocol.JSONRPCResponse {
	var callReq struct {
		Name      string          `json:"name"`
		Arguments json.RawMessage `json:"arguments,omitempty"`
		Meta      map[string]any  `json:"_meta,omitempty"`
	}
	if err := json.Unmarshal(req.RawParams, &callReq); err != nil || strings.TrimSpace(callReq.Name) == "" {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, "invalid tools/call parameters")
	}

	argsMap := map[string]any{}
	if len(bytes.TrimSpace(callReq.Arguments)) > 0 && string(bytes.TrimSpace(callReq.Arguments)) != "null" {
		if err := json.Unmarshal(callReq.Arguments, &argsMap); err != nil {
			return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, "arguments must be a JSON object")
		}
	}

	var downstreamProgToken any
	if callReq.Meta != nil {
		downstreamProgToken = callReq.Meta[protocol.ProgressTokenKey]
	}

	if !g.beginInFlightCall() {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InternalError, "gateway is draining")
	}
	sess.InFlightCalls.Add(1)
	defer func() {
		sess.InFlightCalls.Add(-1)
		g.endInFlightCall()
	}()

	callCtx, cancel := context.WithCancel(ctx)
	reqIDStr := normalizeJSONRPCID(req.ID)
	sess.registerCancel(reqIDStr, cancel)
	defer func() {
		sess.clearCancel(reqIDStr)
		cancel()
	}()

	sess.mu.Lock()
	autoMode := sess.AutoMode
	activeProject := sess.ProjectID
	view := sess.View
	visID := sess.visibilityID()
	displayClient := sess.displayIdentity()
	sess.mu.Unlock()

	toolName := strings.TrimSpace(callReq.Name)

	// 自动路由内置元工具分派
	if autoMode && toolName == apitypes.MCPMetaToolUseProject {
		res := g.handleAutoUseProject(sess, argsMap)
		return protocol.NewJSONRPCSuccessResponse(req.ID, res)
	}
	if autoMode && toolName == apitypes.MCPMetaToolCallTool {
		res := g.handleAutoCallTool(callCtx, sess, meta, argsMap, downstreamProgToken)
		return protocol.NewJSONRPCSuccessResponse(req.ID, res)
	}

	// 普通工具调用
	cfg := g.EffectiveConfig()
	if view == nil {
		return protocol.NewJSONRPCSuccessResponse(req.ID, errorToolResult("session view not initialized"))
	}
	agentSessID := g.resolveAndUpdateCallSessionLink(cfg, sess, meta, activeProject, visID, displayClient, argsMap)
	target, ok := view.Mapping[toolName]
	if !ok {
		if autoMode {
			if _, isRenamed := findRenamedToolInView(view, toolName); !isRenamed {
				if newProj, resolved, diagMsg, mounted := g.tryAutoMountForToolCall(cfg, sess, activeProject, visID, toolName, argsMap, false); mounted && resolved != nil {
					activeProject = newProj
					target = *resolved
					ok = true
					if agentSessID == "" {
						agentSessID = g.resolveAndUpdateCallSessionLink(cfg, sess, meta, activeProject, visID, displayClient, argsMap)
					}
				} else if diagMsg != "" {
					g.recordBlockedCall(cfg, sess.ID, agentSessID, meta.Token, displayClient, activeProject, toolName, diagMsg)
					return protocol.NewJSONRPCSuccessResponse(req.ID, errorToolResult(diagMsg))
				}
			}
		}
	}
	if !ok {
		diag := DiagnoseBlockedTool(view, toolName)
		g.recordBlockedCall(cfg, sess.ID, agentSessID, meta.Token, displayClient, activeProject, toolName, diag)
		return protocol.NewJSONRPCSuccessResponse(req.ID, errorToolResult(diag))
	}

	res := g.executeUpstreamToolCall(callCtx, cfg, sess.ID, agentSessID, meta.Token, displayClient, visID, activeProject, autoMode, target, argsMap, downstreamProgToken)
	return protocol.NewJSONRPCSuccessResponse(req.ID, res)
}

// resolveAutoInitialProject 在自动路由握手阶段根据客户端工作目录与监控会话自动识别并挂载当前项目。
func (g *Gateway) resolveAutoInitialProject(
	cfg *EffectiveConfig,
	visID string,
	initLink SessionLinkResult,
	peerPID int,
	peerAnc []int,
) string {
	if cfg == nil || len(cfg.ProjectRoots) == 0 {
		return ""
	}
	// 1. 显式指定的监控会话优先使用其工作目录
	if initLink.Reason == "explicit" && initLink.Cwd != "" {
		if pid, ok := cfg.MatchProjectByPath(initLink.Cwd, visID, true); ok {
			return pid
		}
	}
	// 2. 回环连接发起进程自身 cwd（对 CLI 与适配器重连尤其可靠）
	peerCwd := ""
	if peerPID > 1 {
		peerCwd = g.resolvePeerCwd(peerPID)
		if peerCwd != "" {
			if pid, ok := cfg.MatchProjectByPath(peerCwd, visID, true); ok {
				return pid
			}
		}
	}
	// 3. 精确 PID 关联到的监控会话工作目录（兼容 Windows 及主进程 cwd 为通用目录的 IDE 客户端）
	if initLink.Confidence == apitypes.MCPLinkConfidenceExact && initLink.Cwd != "" {
		if pid, ok := cfg.MatchProjectByPath(initLink.Cwd, visID, true); ok {
			return pid
		}
	}
	// 4. 沿父进程链回溯工作目录（兼容子进程适配器未继承工作目录的场景）
	for _, ancPID := range peerAnc {
		if ancPID <= 1 || ancPID == peerPID {
			continue
		}
		if ancCwd := g.resolvePeerCwd(ancPID); ancCwd != "" {
			if pid, ok := cfg.MatchProjectByPath(ancCwd, visID, true); ok {
				return pid
			}
		}
	}
	// 5. 同客户端唯一运行中/活跃监控会话（仅在连接进程无独立工作目录时采用 unique_active 兜底）
	if initLink.Cwd != "" {
		if initLink.Reason == "working" || (initLink.Reason == "unique_active" && isGenericProcessCwd(peerCwd)) {
			if pid, ok := cfg.MatchProjectByPath(initLink.Cwd, visID, true); ok {
				return pid
			}
		}
	}
	return ""
}

func isGenericProcessCwd(rawCwd string) bool {
	norm := normalizeFSPathForMatch(rawCwd)
	if norm == "" || norm == "/" {
		return true
	}
	if home, err := os.UserHomeDir(); err == nil {
		if normHome := normalizeFSPathForMatch(home); normHome != "" && norm == normHome {
			return true
		}
	}
	return false
}

// tryAutoMountForToolCall 在自动路由模式下调用未命中当前视图的工具时，
// 按参数路径、会话目录和唯一归属项目依次尝试自动挂载目标项目并解析路由目标。
func (g *Gateway) tryAutoMountForToolCall(
	cfg *EffectiveConfig,
	sess *GatewaySession,
	activeProject string,
	visID string,
	rawTool string,
	args map[string]any,
	allowSuffixMatch bool,
) (string, *ToolRouteTarget, string, bool) {
	if cfg == nil || sess == nil || len(cfg.ProjectIDs) == 0 {
		return "", nil, "", false
	}
	catalogs := g.pool.CatalogSnapshot()
	counts := g.calls.RecentToolCallCounts()

	resolveInProject := func(pid string) (*ToolRouteTarget, string, bool) {
		candView := BuildSessionView(cfg, catalogs, counts, false, pid, visID, nil)
		if !allowSuffixMatch {
			if tgt, ok := candView.Mapping[rawTool]; ok {
				cp := tgt
				return &cp, "", true
			}
			return nil, "", false
		}
		if tgt, errMsg, ok := ResolveToolInMapping(candView, nil, rawTool); ok || errMsg != "" {
			return tgt, errMsg, ok
		}
		if stripped, ok := stripServerKeyPrefix(rawTool, cfg.ServerKey); ok {
			return ResolveToolInMapping(candView, nil, stripped)
		}
		return nil, "", false
	}

	mountAndReturn := func(pid string, tgt *ToolRouteTarget) (string, *ToolRouteTarget, string, bool) {
		if _, switched := g.sessions.SwitchAutoSessionProject(sess.ID, pid); !switched {
			return "", nil, "", false
		}
		return pid, tgt, "", true
	}

	// 1. 工具参数携带绝对路径且唯一命中某已注册项目
	if pathProj, ok := cfg.MatchProjectByPaths(ExtractPathsFromToolArgs(args), visID, true); ok && pathProj != activeProject {
		if tgt, errMsg, found := resolveInProject(pathProj); found {
			return mountAndReturn(pathProj, tgt)
		} else if errMsg != "" {
			return "", nil, errMsg, false
		}
	}

	// 2. 当前未挂载项目时，尝试按已关联监控会话的工作目录挂载
	if activeProject == "" {
		sess.mu.Lock()
		sessCwd := sess.AgentSessionCwd
		sess.mu.Unlock()
		if cwdProj, ok := cfg.MatchProjectByPath(sessCwd, visID, true); ok {
			if tgt, errMsg, found := resolveInProject(cwdProj); found {
				return mountAndReturn(cwdProj, tgt)
			} else if errMsg != "" {
				return "", nil, errMsg, false
			}
		}
	}

	// 3. 扫描所有已注册项目，检查该工具是否唯一归属某个项目
	type projHit struct {
		projectID string
		target    *ToolRouteTarget
	}
	var hits []projHit
	for _, pid := range cfg.ProjectIDs {
		if pid == activeProject {
			continue
		}
		if len(ResolveVisibleUpstreams(cfg, false, pid, visID)) == 0 {
			continue
		}
		if tgt, _, found := resolveInProject(pid); found {
			hits = append(hits, projHit{projectID: pid, target: tgt})
		}
	}
	if len(hits) == 0 {
		return "", nil, "", false
	}
	if activeProject == "" {
		if len(hits) == 1 {
			return mountAndReturn(hits[0].projectID, hits[0].target)
		}
		ids := make([]string, 0, len(hits))
		for _, h := range hits {
			ids = append(ids, h.projectID)
		}
		sort.Strings(ids)
		return "", nil, fmt.Sprintf(
			"Tool `%s` is available in multiple projects (%s). Call `qingya__use_project` with a target project ID or pass `project` to `qingya__call_tool`.",
			rawTool, strings.Join(ids, ", "),
		), false
	}

	if len(hits) == 1 {
		return "", nil, fmt.Sprintf(
			"Tool `%s` belongs to project `%s` (current active project: `%s`). Call `qingya__use_project({\"project\": %q})` or pass `project: %q` to `qingya__call_tool`.",
			rawTool, hits[0].projectID, activeProject, hits[0].projectID, hits[0].projectID,
		), false
	}
	ids := make([]string, 0, len(hits))
	for _, h := range hits {
		ids = append(ids, h.projectID)
	}
	sort.Strings(ids)
	return "", nil, fmt.Sprintf(
		"Tool `%s` is available in other projects (%s; current active project: `%s`). Call `qingya__use_project` or pass `project` to `qingya__call_tool`.",
		rawTool, strings.Join(ids, ", "), activeProject,
	), false
}

// resolveAndUpdateCallSessionLink 在每次工具调用时实时判定归属监控会话，并同步更新当前 MCP 连接的关联指向。
func (g *Gateway) resolveAndUpdateCallSessionLink(
	cfg *EffectiveConfig,
	sess *GatewaySession,
	meta mcpRequestMeta,
	activeProject string,
	visID string,
	displayClient string,
	args map[string]any,
) string {
	var peerPID int
	var peerAnc []int
	if g.opts.AgentSessionProvider != nil && meta.RemoteAddr != "" {
		peerPID, peerAnc = g.peerPIDs.Lookup(meta.RemoteAddr, meta.LocalAddr)
		if peerPID > 1 && sess != nil {
			sess.setPeerPID(peerPID, peerAnc)
		}
	}
	if peerPID <= 1 && sess != nil {
		peerPID, peerAnc = sess.peerPIDInfo()
	}
	projRoot := ""
	if cfg != nil && activeProject != "" {
		projRoot = cfg.ProjectRootFor(activeProject)
	}
	link := g.resolveAgentSessionLink(SessionLinkRequest{
		ExplicitSessionID: meta.ExplicitAgentSessionID,
		ClientKind:        visID,
		ClientName:        displayClient,
		ProjectRoot:       projRoot,
		ToolArgPaths:      ExtractPathsFromToolArgs(args),
		PeerPID:           peerPID,
		PeerAncestors:     peerAnc,
	})
	if link.SessionID != "" && sess != nil {
		if sess.setAgentSessionLink(link) {
			g.emitStateChange()
		}
	}
	return link.SessionID
}

func (g *Gateway) handleAutoUseProject(sess *GatewaySession, args map[string]any) map[string]any {
	cfg := g.EffectiveConfig()
	rawVal, exists := args["project"]
	targetProject := ""
	if exists && rawVal != nil {
		str, ok := rawVal.(string)
		if !ok {
			return errorToolResult("Parameter `project` must be a project ID string, null, or empty string.")
		}
		trimmed := strings.TrimSpace(str)
		if trimmed != "" {
			proj, found := cfg.FindProjectCaseInsensitive(trimmed)
			if !found {
				if len(cfg.ProjectIDs) == 0 {
					return errorToolResult(fmt.Sprintf("Project `%s` not found. No registered projects.", trimmed))
				}
				return errorToolResult(fmt.Sprintf("Project `%s` not found. Available projects: %s", trimmed, strings.Join(cfg.ProjectIDs, ", ")))
			}
			targetProject = proj.ID
		}
	}

	newView, ok := g.sessions.SwitchAutoSessionProject(sess.ID, targetProject)
	if !ok {
		return errorToolResult("Session is not in auto-routing mode.")
	}
	return textToolResult(FormatUseProjectResponse(cfg, newView, targetProject), false)
}

func (g *Gateway) handleAutoCallTool(
	ctx context.Context,
	sess *GatewaySession,
	meta mcpRequestMeta,
	args map[string]any,
	downstreamProgToken any,
) map[string]any {
	cfg := g.EffectiveConfig()
	sess.mu.Lock()
	activeProject := sess.ProjectID
	view := sess.View
	visID := sess.visibilityID()
	displayClient := sess.displayIdentity()
	sess.mu.Unlock()

	rawToolVal, ok := args["tool"]
	rawTool, isStr := rawToolVal.(string)
	rawTool = strings.TrimSpace(rawTool)
	if !ok || !isStr || rawTool == "" {
		return errorToolResult("Parameter `tool` must be a non-empty string.")
	}
	if rawTool == apitypes.MCPMetaToolUseProject || rawTool == apitypes.MCPMetaToolCallTool {
		msg := fmt.Sprintf("Recursive call to built-in meta-tool `%s` is not allowed.", rawTool)
		agentSessID := g.resolveAndUpdateCallSessionLink(cfg, sess, meta, activeProject, visID, displayClient, nil)
		g.recordBlockedCall(cfg, sess.ID, agentSessID, meta.Token, displayClient, activeProject, rawTool, msg)
		return errorToolResult(msg)
	}

	callArgs := map[string]any{}
	if rawArgs, exists := args["arguments"]; exists && rawArgs != nil {
		m, isObj := rawArgs.(map[string]any)
		if !isObj {
			return errorToolResult("Parameter `arguments` must be a JSON object.")
		}
		callArgs = m
	}

	// 可选一步式项目绑定/切换/卸载
	explicitProject := false
	if rawProj, exists := args["project"]; exists && rawProj != nil {
		explicitProject = true
		projStr, isStr := rawProj.(string)
		if !isStr {
			return errorToolResult("Parameter `project` must be a project ID string, null, or empty string.")
		}
		trimmed := strings.TrimSpace(projStr)
		if trimmed == "" {
			if activeProject != "" {
				if nv, switched := g.sessions.SwitchAutoSessionProject(sess.ID, ""); switched {
					view = nv
					activeProject = ""
				}
			}
		} else {
			proj, found := cfg.FindProjectCaseInsensitive(trimmed)
			if !found {
				msg := fmt.Sprintf("Project `%s` not found.", trimmed)
				if len(cfg.ProjectIDs) > 0 {
					msg = fmt.Sprintf("Project `%s` not found. Available projects: %s", trimmed, strings.Join(cfg.ProjectIDs, ", "))
				} else {
					msg = fmt.Sprintf("Project `%s` not found. No registered projects.", trimmed)
				}
				agentSessID := g.resolveAndUpdateCallSessionLink(cfg, sess, meta, activeProject, visID, displayClient, callArgs)
				g.recordBlockedCall(cfg, sess.ID, agentSessID, meta.Token, displayClient, activeProject, rawTool, msg)
				return errorToolResult(msg)
			}
			if activeProject != proj.ID {
				if nv, switched := g.sessions.SwitchAutoSessionProject(sess.ID, proj.ID); switched {
					view = nv
					activeProject = proj.ID
				}
			}
		}
	}

	agentSessID := g.resolveAndUpdateCallSessionLink(cfg, sess, meta, activeProject, visID, displayClient, callArgs)
	// 即使会话视图被前缀缓存冻结，也允许 qingya__call_tool 回退到最新快照查找新启用工具
	freshView := BuildSessionView(cfg, g.pool.CatalogSnapshot(), g.calls.RecentToolCallCounts(), true, activeProject, visID, nil)
	target, errMsg, found := ResolveToolInMapping(view, freshView, rawTool)
	if !found && errMsg == "" && cfg != nil {
		if stripped, ok := stripServerKeyPrefix(rawTool, cfg.ServerKey); ok {
			target, errMsg, found = ResolveToolInMapping(view, freshView, stripped)
		}
	}
	if !found && errMsg == "" && !explicitProject {
		if _, isRenamed := findRenamedToolInView(freshView, rawTool); !isRenamed {
			if newProj, resolved, diagMsg, mounted := g.tryAutoMountForToolCall(cfg, sess, activeProject, visID, rawTool, callArgs, true); mounted && resolved != nil {
				activeProject = newProj
				target = resolved
				found = true
				if agentSessID == "" {
					agentSessID = g.resolveAndUpdateCallSessionLink(cfg, sess, meta, activeProject, visID, displayClient, callArgs)
				}
			} else if diagMsg != "" {
				errMsg = diagMsg
			}
		}
	}
	if !found {
		if errMsg == "" {
			errMsg = DiagnoseBlockedTool(freshView, rawTool)
		}
		g.recordBlockedCall(cfg, sess.ID, agentSessID, meta.Token, displayClient, activeProject, rawTool, errMsg)
		return errorToolResult(errMsg)
	}

	return g.executeUpstreamToolCall(ctx, cfg, sess.ID, agentSessID, meta.Token, displayClient, visID, activeProject, true, *target, callArgs, downstreamProgToken)
}

func (g *Gateway) executeUpstreamToolCall(
	ctx context.Context,
	cfg *EffectiveConfig,
	sessionID string,
	agentSessionID string,
	tok CompiledEntryToken,
	displayClient string,
	visID string,
	activeProject string,
	autoMode bool,
	target ToolRouteTarget,
	args map[string]any,
	downstreamProgToken any,
) map[string]any {
	start := time.Now()
	callID := uuid.NewString()
	effectiveProj := effectiveProjectID(target.Scope, activeProject)

	// 实时安全边界校验（即使会话工具列表被冻结也立即拦截禁用/撤销权限的工具）
	if err := ValidateToolTargetLive(cfg, target, visID, activeProject, autoMode); err != nil {
		msg := g.redactor().TruncateError1KB(err.Error())
		durMs := time.Since(start).Milliseconds()
		g.trackLiveCallFinish(apitypes.MCPLiveCallEvent{
			CallID:           callID,
			MachineID:        g.opts.MachineID,
			MachineName:      g.opts.MachineName,
			SessionID:        sessionID,
			AgentSessionID:   agentSessionID,
			ClientName:       displayClient,
			ClientKind:       visID,
			TokenName:        tok.Meta.Name,
			ProjectID:        effectiveProj,
			UpstreamID:       target.UpstreamID,
			ServiceID:        target.ServiceID,
			ToolName:         target.ExposedName,
			OriginalToolName: target.OriginalName,
			Status:           apitypes.MCPCallStatusBlocked,
			DurationMs:       durMs,
			ErrorSummary:     msg,
			StartedAt:        start.UTC(),
			At:               time.Now().UTC(),
		})
		g.recordCallDetail(cfg, apitypes.MCPCallDetail{
			MCPCallSummary: apitypes.MCPCallSummary{
				CallID:           callID,
				MachineID:        g.opts.MachineID,
				MachineName:      g.opts.MachineName,
				SessionID:        sessionID,
				AgentSessionID:   agentSessionID,
				ClientName:       displayClient,
				ClientKind:       visID,
				TokenName:        tok.Meta.Name,
				ProjectID:        effectiveProj,
				UpstreamID:       target.UpstreamID,
				ServiceID:        target.ServiceID,
				ToolName:         target.ExposedName,
				OriginalToolName: target.OriginalName,
				Status:           apitypes.MCPCallStatusBlocked,
				DurationMs:       durMs,
				ErrorSummary:     msg,
				OccurredAt:       start.UTC(),
			},
		}, args, nil)
		return errorToolResult(msg)
	}

	// 通知实时路由通道：该会话已开始调用指定上游工具
	liveBase := apitypes.MCPLiveCallEvent{
		CallID:           callID,
		MachineID:        g.opts.MachineID,
		MachineName:      g.opts.MachineName,
		SessionID:        sessionID,
		AgentSessionID:   agentSessionID,
		ClientName:       displayClient,
		ClientKind:       visID,
		TokenName:        tok.Meta.Name,
		ProjectID:        effectiveProj,
		UpstreamID:       target.UpstreamID,
		ServiceID:        target.ServiceID,
		ToolName:         target.ExposedName,
		OriginalToolName: target.OriginalName,
		StartedAt:        start.UTC(),
		At:               start.UTC(),
	}
	g.trackLiveCallStart(liveBase)

	ru := cfg.Upstreams[target.ServiceID]
	runtimeProject := activeProject
	if target.Scope != apitypes.MCPScopeGlobal {
		runtimeProject = target.Scope
	}

	var onProgress func(*protocol.ProgressNotification)
	if downstreamProgToken != nil && sessionID != "" {
		onProgress = func(n *protocol.ProgressNotification) {
			g.sessions.SendProgress(sessionID, downstreamProgToken, n.Progress, n.Total, n.Message)
		}
	}

	idleTimeout := time.Duration(cfg.Settings.CallIdleTimeoutSec) * time.Second
	rawRes, rawRespBytes, err := g.pool.CallTool(
		ctx, cfg, ru,
		runtimeProject, sessionID, visID,
		target.OriginalName, args,
		idleTimeout, onProgress,
	)
	durMs := time.Since(start).Milliseconds()

	status := apitypes.MCPCallStatusOK
	errSummary := ""
	var outResult map[string]any

	if err != nil {
		if errors.Is(err, context.Canceled) {
			status = apitypes.MCPCallStatusCancelled
		} else {
			status = apitypes.MCPCallStatusFailed
		}
		errSummary = g.redactor().TruncateError1KB(err.Error())
		outResult = errorToolResult(errSummary)
	} else {
		if rawRes.IsError {
			status = apitypes.MCPCallStatusToolError
			errSummary = g.redactor().TruncateError1KB(extractFirstTextContent(rawRes.Content))
		}
		outResult = rawCallResultToMap(rawRes)
	}

	liveDone := liveBase
	liveDone.Status = status
	liveDone.DurationMs = durMs
	liveDone.ErrorSummary = errSummary
	liveDone.At = time.Now().UTC()
	g.trackLiveCallFinish(liveDone)

	g.recordCallDetail(cfg, apitypes.MCPCallDetail{
		MCPCallSummary: apitypes.MCPCallSummary{
			CallID:           callID,
			MachineID:        g.opts.MachineID,
			MachineName:      g.opts.MachineName,
			SessionID:        sessionID,
			AgentSessionID:   agentSessionID,
			ClientName:       displayClient,
			ClientKind:       visID,
			TokenName:        tok.Meta.Name,
			ProjectID:        effectiveProj,
			UpstreamID:       target.UpstreamID,
			ServiceID:        target.ServiceID,
			ToolName:         target.ExposedName,
			OriginalToolName: target.OriginalName,
			Status:           status,
			DurationMs:       durMs,
			ErrorSummary:     errSummary,
			OccurredAt:       start.UTC(),
		},
	}, args, rawRespBytes)

	return outResult
}

func (g *Gateway) recordBlockedCall(cfg *EffectiveConfig, sessionID string, agentSessionID string, tok CompiledEntryToken, clientName, projectID, toolName, reason string) {
	now := time.Now().UTC()
	callID := uuid.NewString()
	visID := ResolveClientVisibilityID(tok.Meta.ClientKind, tok.Meta.Agent, tok.Meta.Name, clientName)
	dispName := nonEmpty(clientName, ResolveClientIdentity(tok.Meta.Agent, tok.Meta.Name, ""))
	errMsg := g.redactor().TruncateError1KB(reason)
	g.trackLiveCallFinish(apitypes.MCPLiveCallEvent{
		CallID:         callID,
		MachineID:      g.opts.MachineID,
		MachineName:    g.opts.MachineName,
		SessionID:      sessionID,
		AgentSessionID: agentSessionID,
		ClientName:     dispName,
		ClientKind:     visID,
		TokenName:      tok.Meta.Name,
		ProjectID:      projectID,
		UpstreamID:     "gateway",
		ServiceID:      "global/gateway",
		ToolName:       toolName,
		Status:         apitypes.MCPCallStatusBlocked,
		ErrorSummary:   errMsg,
		StartedAt:      now,
		At:             now,
	})
	g.recordCallDetail(cfg, apitypes.MCPCallDetail{
		MCPCallSummary: apitypes.MCPCallSummary{
			CallID:         callID,
			MachineID:      g.opts.MachineID,
			MachineName:    g.opts.MachineName,
			SessionID:      sessionID,
			AgentSessionID: agentSessionID,
			ClientName:     dispName,
			ClientKind:     visID,
			TokenName:      tok.Meta.Name,
			ProjectID:      projectID,
			UpstreamID:     "gateway",
			ServiceID:      "global/gateway",
			ToolName:       toolName,
			Status:         apitypes.MCPCallStatusBlocked,
			ErrorSummary:   errMsg,
			OccurredAt:     now,
		},
	}, nil, nil)
}

func (g *Gateway) recordCallDetail(cfg *EffectiveConfig, detail apitypes.MCPCallDetail, reqPayload any, respPayload any) {
	if g.calls == nil {
		return
	}
	red := g.redactor()
	recordPayloads := cfg == nil || cfg.Settings.RecordCallPayloads
	if recordPayloads {
		if reqPayload != nil {
			rj, orig, trunc := red.PreparePayloadForStorage(reqPayload)
			detail.RequestJSON = rj
			detail.RequestBytes = orig
			detail.RequestTruncated = trunc
		}
		if respPayload != nil {
			rj, orig, trunc := red.PreparePayloadForStorage(respPayload)
			detail.ResponseJSON = rj
			detail.ResponseBytes = orig
			detail.ResponseTruncated = trunc
		}
	}
	g.calls.Record(detail)
}

// ---- Resources 与 Prompts 前缀路由转发 ----

func (g *Gateway) handleResourcesList(ctx context.Context, sess *GatewaySession, req *protocol.JSONRPCRequest) *protocol.JSONRPCResponse {
	cfg := g.EffectiveConfig()
	sess.mu.Lock()
	autoMode, proj, vis := sess.AutoMode, sess.ProjectID, sess.visibilityID()
	sess.mu.Unlock()

	upstreams := ResolveVisibleUpstreams(cfg, autoMode, proj, vis)
	var allResources []map[string]any
	for _, ru := range upstreams {
		inst, err := g.pool.GetOrConnect(ctx, cfg, ru, proj, sess.ID, vis)
		if err != nil {
			continue
		}
		raw, err := inst.client.ListResources(ctx)
		if err != nil {
			continue
		}
		var res struct {
			Resources []map[string]any `json:"resources"`
		}
		if json.Unmarshal(raw, &res) == nil {
			for _, item := range res.Resources {
				if u, ok := item["uri"].(string); ok {
					item["uri"] = ru.Def.ID + "::" + u
				}
				allResources = append(allResources, item)
			}
		}
	}
	if allResources == nil {
		allResources = []map[string]any{}
	}
	return protocol.NewJSONRPCSuccessResponse(req.ID, map[string]any{"resources": allResources})
}

func (g *Gateway) handleResourcesRead(ctx context.Context, sess *GatewaySession, req *protocol.JSONRPCRequest) *protocol.JSONRPCResponse {
	var p struct {
		URI string `json:"uri"`
	}
	if err := json.Unmarshal(req.RawParams, &p); err != nil {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, "invalid resources/read params")
	}
	upID, rawURI, ok := ParseScopedResourceURI(p.URI)
	if !ok {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, "resource uri must be prefixed as <upstream>::<uri> or qingya://<upstream>/<uri>")
	}
	cfg := g.EffectiveConfig()
	sess.mu.Lock()
	autoMode, proj, vis := sess.AutoMode, sess.ProjectID, sess.visibilityID()
	sess.mu.Unlock()

	ru, found := findVisibleUpstreamByID(cfg, autoMode, proj, vis, upID)
	if !found {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, fmt.Sprintf("upstream %q not available in this session", upID))
	}
	inst, err := g.pool.GetOrConnect(ctx, cfg, ru, proj, sess.ID, vis)
	if err != nil {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InternalError, g.redactor().TruncateError1KB(err.Error()))
	}
	raw, err := inst.client.ReadResource(ctx, rawURI)
	if err != nil {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InternalError, g.redactor().TruncateError1KB(err.Error()))
	}
	return protocol.NewJSONRPCSuccessResponse(req.ID, json.RawMessage(raw))
}

func (g *Gateway) handlePromptsList(ctx context.Context, sess *GatewaySession, req *protocol.JSONRPCRequest) *protocol.JSONRPCResponse {
	cfg := g.EffectiveConfig()
	sess.mu.Lock()
	autoMode, proj, vis := sess.AutoMode, sess.ProjectID, sess.visibilityID()
	sess.mu.Unlock()

	upstreams := ResolveVisibleUpstreams(cfg, autoMode, proj, vis)
	var allPrompts []map[string]any
	for _, ru := range upstreams {
		inst, err := g.pool.GetOrConnect(ctx, cfg, ru, proj, sess.ID, vis)
		if err != nil {
			continue
		}
		raw, err := inst.client.ListPrompts(ctx)
		if err != nil {
			continue
		}
		var res struct {
			Prompts []map[string]any `json:"prompts"`
		}
		if json.Unmarshal(raw, &res) == nil {
			for _, item := range res.Prompts {
				if n, ok := item["name"].(string); ok {
					item["name"] = ru.Def.ID + "__" + n
				}
				allPrompts = append(allPrompts, item)
			}
		}
	}
	if allPrompts == nil {
		allPrompts = []map[string]any{}
	}
	return protocol.NewJSONRPCSuccessResponse(req.ID, map[string]any{"prompts": allPrompts})
}

func (g *Gateway) handlePromptsGet(ctx context.Context, sess *GatewaySession, req *protocol.JSONRPCRequest) *protocol.JSONRPCResponse {
	var p struct {
		Name      string            `json:"name"`
		Arguments map[string]string `json:"arguments,omitempty"`
	}
	if err := json.Unmarshal(req.RawParams, &p); err != nil {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, "invalid prompts/get params")
	}
	upID, rawName, ok := ParseScopedPromptName(p.Name)
	if !ok {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, "prompt name must be prefixed as <upstream>__<prompt> or <upstream>::<prompt>")
	}
	cfg := g.EffectiveConfig()
	sess.mu.Lock()
	autoMode, proj, vis := sess.AutoMode, sess.ProjectID, sess.visibilityID()
	sess.mu.Unlock()

	ru, found := findVisibleUpstreamByID(cfg, autoMode, proj, vis, upID)
	if !found {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InvalidParams, fmt.Sprintf("upstream %q not available in this session", upID))
	}
	inst, err := g.pool.GetOrConnect(ctx, cfg, ru, proj, sess.ID, vis)
	if err != nil {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InternalError, g.redactor().TruncateError1KB(err.Error()))
	}
	raw, err := inst.client.GetPrompt(ctx, rawName, p.Arguments)
	if err != nil {
		return protocol.NewJSONRPCErrorResponse(req.ID, protocol.InternalError, g.redactor().TruncateError1KB(err.Error()))
	}
	return protocol.NewJSONRPCSuccessResponse(req.ID, json.RawMessage(raw))
}

func findVisibleUpstreamByID(cfg *EffectiveConfig, autoMode bool, projectID, visID, upID string) (ResolvedUpstream, bool) {
	for _, ru := range ResolveVisibleUpstreams(cfg, autoMode, projectID, visID) {
		if ru.Def.ID == upID {
			return ru, true
		}
	}
	return ResolvedUpstream{}, false
}

func singleJSONRPCChannel(resp *protocol.JSONRPCResponse) <-chan []byte {
	ch := make(chan []byte, 1)
	if b, err := json.Marshal(resp); err == nil {
		ch <- b
	}
	close(ch)
	return ch
}

func textToolResult(text string, isError bool) map[string]any {
	res := map[string]any{
		"content": []map[string]any{
			{"type": "text", "text": text},
		},
	}
	if isError {
		res["isError"] = true
	}
	return res
}

func errorToolResult(msg string) map[string]any {
	return textToolResult(msg, true)
}

func rawCallResultToMap(res *RawCallToolResult) map[string]any {
	content := res.Content
	if content == nil {
		content = []json.RawMessage{}
	}
	m := map[string]any{
		"content": content,
	}
	if len(bytes.TrimSpace(res.StructuredContent)) > 0 {
		m["structuredContent"] = res.StructuredContent
	}
	if res.IsError {
		m["isError"] = true
	}
	return m
}

func extractFirstTextContent(blocks []json.RawMessage) string {
	for _, b := range blocks {
		var blk struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(b, &blk) == nil && blk.Text != "" {
			return blk.Text
		}
	}
	return ""
}

func effectiveProjectID(targetScope, activeProject string) string {
	if targetScope != "" && targetScope != apitypes.MCPScopeGlobal {
		return targetScope
	}
	return activeProject
}
