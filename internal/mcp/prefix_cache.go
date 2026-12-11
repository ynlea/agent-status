package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ThinkInAIXYZ/go-mcp/pkg"
	"github.com/ThinkInAIXYZ/go-mcp/protocol"
	"github.com/google/uuid"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultReconcileDebounce = 3 * time.Second
	streamDisconnectGrace    = 15 * time.Second
	samePIDReconnectGrace    = 10 * time.Second
	sessionNotifyQueueSize   = 64
)

// GatewaySession 保存单个已连接的 MCP 客户端会话运行态与前缀缓存视图。
type GatewaySession struct {
	mu sync.Mutex

	ID          string
	ClientName  string
	ClientKind  string
	BoundAgent  string
	TokenName   string
	TokenSuffix string
	Color       string

	AutoMode  bool
	ProjectID string

	PeerPID           int
	PeerAncestors     []int
	AgentSessionID    string
	AgentSessionName  string
	AgentSessionState string
	AgentSlug         string
	AgentSessionCwd   string
	LinkConfidence    string

	View                 *SessionView
	ViewEpoch            uint64
	HasPendingToolUpdate bool
	ConfigVersion        int64

	InFlightCalls atomic.Int32
	ConnectedAt   time.Time
	LastActiveAt  time.Time

	HasOpenedStream      bool
	ActiveStreams        int
	StreamDisconnectedAt time.Time

	sendCh        chan []byte
	closed        bool
	cancelByReqID map[string]context.CancelFunc
}

func (s *GatewaySession) visibilityID() string {
	return ResolveClientVisibilityID(s.ClientKind, s.BoundAgent, s.TokenName, s.ClientName)
}

func (s *GatewaySession) displayIdentity() string {
	return ResolveClientIdentity(s.BoundAgent, s.TokenName, s.ClientName)
}

func (s *GatewaySession) touch() {
	s.mu.Lock()
	s.LastActiveAt = time.Now().UTC()
	s.mu.Unlock()
}

func (s *GatewaySession) setPeerPID(pid int, ancestors []int) {
	if pid <= 1 && len(ancestors) == 0 {
		return
	}
	s.mu.Lock()
	if pid > 1 {
		s.PeerPID = pid
	}
	if len(ancestors) > 0 {
		s.PeerAncestors = append([]int(nil), ancestors...)
	}
	s.mu.Unlock()
}

func (s *GatewaySession) peerPIDInfo() (int, []int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.PeerPID, append([]int(nil), s.PeerAncestors...)
}

func (s *GatewaySession) setAgentSessionLink(link SessionLinkResult) bool {
	if strings.TrimSpace(link.SessionID) == "" {
		return false
	}
	s.mu.Lock()
	changed := s.AgentSessionID != link.SessionID ||
		s.AgentSessionName != link.Name ||
		s.AgentSessionState != link.State ||
		s.AgentSlug != link.Agent ||
		s.AgentSessionCwd != link.Cwd ||
		s.LinkConfidence != link.Confidence
	s.AgentSessionID = link.SessionID
	s.AgentSessionName = link.Name
	s.AgentSessionState = link.State
	s.AgentSlug = link.Agent
	s.AgentSessionCwd = link.Cwd
	s.LinkConfidence = link.Confidence
	s.mu.Unlock()
	return changed
}

func (s *GatewaySession) clearAgentSessionLink() bool {
	s.mu.Lock()
	changed := s.AgentSessionID != ""
	s.AgentSessionID = ""
	s.AgentSessionName = ""
	s.AgentSessionState = ""
	s.AgentSlug = ""
	s.AgentSessionCwd = ""
	s.LinkConfidence = ""
	s.mu.Unlock()
	return changed
}

func (s *GatewaySession) registerCancel(reqID string, cancel context.CancelFunc) {
	if reqID == "" || cancel == nil {
		return
	}
	s.mu.Lock()
	if s.cancelByReqID == nil {
		s.cancelByReqID = make(map[string]context.CancelFunc)
	}
	s.cancelByReqID[reqID] = cancel
	s.mu.Unlock()
}

func (s *GatewaySession) clearCancel(reqID string) {
	if reqID == "" {
		return
	}
	s.mu.Lock()
	delete(s.cancelByReqID, reqID)
	s.mu.Unlock()
}

func (s *GatewaySession) cancelRequest(reqID string) {
	s.mu.Lock()
	fn := s.cancelByReqID[reqID]
	delete(s.cancelByReqID, reqID)
	s.mu.Unlock()
	if fn != nil {
		fn()
	}
}

func (s *GatewaySession) enqueue(msg []byte) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.sendCh == nil {
		return false
	}
	select {
	case s.sendCh <- msg:
		return true
	default:
		// 队列已满时不阻塞调用主路径
		return false
	}
}

func (s *GatewaySession) closeSession() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	s.closed = true
	for _, fn := range s.cancelByReqID {
		fn()
	}
	s.cancelByReqID = nil
	if s.sendCh != nil {
		close(s.sendCh)
	}
}

// SessionStore 管理所有活跃 MCP 会话并实现三阶段无锁前缀缓存保护状态机与 go-mcp sessionManager 接口。
type SessionStore struct {
	mu       sync.RWMutex
	sessions map[string]*GatewaySession
	closed   map[string]struct{}

	viewEpoch atomic.Uint64

	debounceMu    sync.Mutex
	debounceTimer *time.Timer
	debounceDelay time.Duration

	getConfig       func() *EffectiveConfig
	getCatalogs     func() map[string]*UpstreamCatalog
	getCallCounts   func() map[string]int
	onSessionClosed func(sessionID string)
	onStateEvent    func()
}

// NewSessionStore 创建会话与前缀缓存管理器。
func NewSessionStore(
	debounceDelay time.Duration,
	getConfig func() *EffectiveConfig,
	getCatalogs func() map[string]*UpstreamCatalog,
	getCallCounts func() map[string]int,
	onSessionClosed func(sessionID string),
	onStateEvent func(),
) *SessionStore {
	if debounceDelay <= 0 {
		debounceDelay = defaultReconcileDebounce
	}
	return &SessionStore{
		sessions:        make(map[string]*GatewaySession),
		closed:          make(map[string]struct{}),
		debounceDelay:   debounceDelay,
		getConfig:       getConfig,
		getCatalogs:     getCatalogs,
		getCallCounts:   getCallCounts,
		onSessionClosed: onSessionClosed,
		onStateEvent:    onStateEvent,
	}
}

func (m *SessionStore) nextViewEpoch() uint64 {
	return m.viewEpoch.Add(1)
}

// ---- 实现 go-mcp transport.sessionManager 六个方法 ----

func (m *SessionStore) CreateSession(_ context.Context) string {
	id := uuid.NewString()
	now := time.Now().UTC()
	sess := &GatewaySession{
		ID:           id,
		AutoMode:     true,
		ConnectedAt:  now,
		LastActiveAt: now,
		sendCh:       make(chan []byte, sessionNotifyQueueSize),
	}
	m.mu.Lock()
	m.sessions[id] = sess
	m.mu.Unlock()
	return id
}

func (m *SessionStore) OpenMessageQueueForSend(sessionID string) error {
	m.mu.RLock()
	sess := m.sessions[sessionID]
	m.mu.RUnlock()
	if sess == nil {
		return pkg.ErrLackSession
	}
	sess.mu.Lock()
	if sess.closed {
		sess.mu.Unlock()
		return pkg.ErrSessionClosed
	}
	if sess.sendCh == nil {
		sess.sendCh = make(chan []byte, sessionNotifyQueueSize)
	}
	sess.HasOpenedStream = true
	sess.ActiveStreams++
	sess.StreamDisconnectedAt = time.Time{}
	sess.LastActiveAt = time.Now().UTC()
	sess.mu.Unlock()
	return nil
}

func (m *SessionStore) EnqueueMessageForSend(ctx context.Context, sessionID string, message []byte) error {
	m.mu.RLock()
	sess := m.sessions[sessionID]
	m.mu.RUnlock()
	if sess == nil {
		return pkg.ErrLackSession
	}
	sess.mu.Lock()
	if sess.closed {
		sess.mu.Unlock()
		return pkg.ErrSessionClosed
	}
	ch := sess.sendCh
	sess.mu.Unlock()
	if ch == nil {
		return errors.New("session queue not initialized")
	}
	select {
	case ch <- message:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (m *SessionStore) DequeueMessageForSend(ctx context.Context, sessionID string) ([]byte, error) {
	m.mu.RLock()
	sess := m.sessions[sessionID]
	m.mu.RUnlock()
	if sess == nil {
		return nil, pkg.ErrLackSession
	}
	sess.mu.Lock()
	ch := sess.sendCh
	closed := sess.closed
	sess.mu.Unlock()
	if closed || ch == nil {
		return nil, pkg.ErrSendEOF
	}
	select {
	case msg, ok := <-ch:
		if !ok {
			return nil, pkg.ErrSendEOF
		}
		return msg, nil
	case <-ctx.Done():
		// 客户端断开 GET SSE 流时记录断流时间，供 15s 宽限期清理使用
		sess.mu.Lock()
		if sess.ActiveStreams > 0 {
			sess.ActiveStreams--
			if sess.ActiveStreams == 0 {
				sess.StreamDisconnectedAt = time.Now().UTC()
			}
		}
		sess.mu.Unlock()
		return nil, ctx.Err()
	}
}

func (m *SessionStore) CloseSession(sessionID string) {
	m.mu.Lock()
	sess, ok := m.sessions[sessionID]
	if ok {
		delete(m.sessions, sessionID)
		m.closed[sessionID] = struct{}{}
	}
	m.mu.Unlock()
	if !ok {
		return
	}
	sess.closeSession()
	if m.onSessionClosed != nil {
		m.onSessionClosed(sessionID)
	}
	m.notifyState()
}

func (m *SessionStore) CloseAllSessions() {
	m.mu.Lock()
	ids := make([]string, 0, len(m.sessions))
	for id := range m.sessions {
		ids = append(ids, id)
	}
	m.mu.Unlock()
	for _, id := range ids {
		m.CloseSession(id)
	}
	m.cancelDebounce()
}

// ---- 会话注册、查询与前缀缓存三阶段重算 ----

type sessionInitParams struct {
	ClientName    string
	ClientKind    string
	BoundAgent    string
	TokenName     string
	TokenSuffix   string
	Color         string
	AutoMode      bool
	ProjectID     string
	PeerPID       int
	PeerAncestors []int
	InitialLink   SessionLinkResult
}

// RegisterInitializedSession 创建并初始化一个新会话，立即使用最新配置快照生成视图（不处于 pending）。
func (m *SessionStore) RegisterInitializedSession(p sessionInitParams) *GatewaySession {
	cfg := m.getConfig()
	catalogs := m.getCatalogs()
	counts := m.getCallCounts()

	vis := ResolveClientVisibilityID(p.ClientKind, p.BoundAgent, p.TokenName, p.ClientName)
	epoch := m.nextViewEpoch()
	view := BuildSessionView(cfg, catalogs, counts, p.AutoMode, p.ProjectID, vis, nil)

	now := time.Now().UTC()
	sess := &GatewaySession{
		ID:                   uuid.NewString(),
		ClientName:           p.ClientName,
		ClientKind:           p.ClientKind,
		BoundAgent:           p.BoundAgent,
		TokenName:            p.TokenName,
		TokenSuffix:          p.TokenSuffix,
		Color:                p.Color,
		AutoMode:             p.AutoMode,
		ProjectID:            p.ProjectID,
		PeerPID:              p.PeerPID,
		PeerAncestors:        append([]int(nil), p.PeerAncestors...),
		AgentSessionID:       p.InitialLink.SessionID,
		AgentSessionName:     p.InitialLink.Name,
		AgentSessionState:    p.InitialLink.State,
		AgentSlug:            p.InitialLink.Agent,
		AgentSessionCwd:      p.InitialLink.Cwd,
		LinkConfidence:       p.InitialLink.Confidence,
		View:                 view,
		ViewEpoch:            epoch,
		HasPendingToolUpdate: false,
		ConfigVersion:        view.ConfigVersion,
		ConnectedAt:          now,
		LastActiveAt:         now,
		sendCh:               make(chan []byte, sessionNotifyQueueSize),
	}

	var superseded []string
	m.mu.Lock()
	if p.PeerPID > 1 {
		// 同进程、同客户端配置重新握手时，自动回收该进程下已空闲超过宽限期的无长流旧连接，
		// 既清理重连遗留的僵尸连接，也保留同一进程并发初始化多入口（如双配置键）时的正常连接。
		for oldID, old := range m.sessions {
			if old.InFlightCalls.Load() > 0 {
				continue
			}
			old.mu.Lock()
			isStaleDup := !old.closed &&
				old.PeerPID == p.PeerPID &&
				old.ActiveStreams == 0 &&
				old.ClientName == p.ClientName &&
				old.ClientKind == p.ClientKind &&
				old.TokenName == p.TokenName &&
				old.ProjectID == p.ProjectID &&
				old.AutoMode == p.AutoMode &&
				now.Sub(old.LastActiveAt) >= samePIDReconnectGrace
			old.mu.Unlock()
			if isStaleDup {
				superseded = append(superseded, oldID)
			}
		}
	}
	m.sessions[sess.ID] = sess
	m.mu.Unlock()
	for _, oldID := range superseded {
		m.CloseSession(oldID)
	}
	m.notifyState()
	return sess
}

func (m *SessionStore) Get(sessionID string) (*GatewaySession, bool) {
	if sessionID == "" {
		return nil, false
	}
	m.mu.RLock()
	sess, ok := m.sessions[sessionID]
	m.mu.RUnlock()
	return sess, ok
}

func (m *SessionStore) IsClosed(sessionID string) bool {
	if sessionID == "" {
		return false
	}
	m.mu.RLock()
	_, ok := m.closed[sessionID]
	m.mu.RUnlock()
	return ok
}

// SwitchAutoSessionProject 在自动路由模式下立即切换/卸载当前活跃项目（绕过防抖与冻结，立刻推送 list_changed）。
func (m *SessionStore) SwitchAutoSessionProject(sessionID, targetProject string) (*SessionView, bool) {
	sess, ok := m.Get(sessionID)
	if !ok {
		return nil, false
	}

	cfg := m.getConfig()
	catalogs := m.getCatalogs()
	counts := m.getCallCounts()
	epoch := m.nextViewEpoch()

	sess.mu.Lock()
	if !sess.AutoMode {
		sess.mu.Unlock()
		return nil, false
	}
	vis := sess.visibilityID()
	var prevFrozen *FrozenProjectIndex
	if sess.View != nil {
		fp := sess.View.FrozenIndex
		prevFrozen = &fp
	}
	sess.mu.Unlock()

	newView := BuildSessionView(cfg, catalogs, counts, true, targetProject, vis, prevFrozen)

	sess.mu.Lock()
	sess.ProjectID = targetProject
	sess.View = newView
	sess.ViewEpoch = epoch
	sess.ConfigVersion = newView.ConfigVersion
	sess.HasPendingToolUpdate = false
	sess.LastActiveAt = time.Now().UTC()
	sess.mu.Unlock()

	m.sendToolsListChanged(sess)
	m.notifyState()
	return newView, true
}

// ScheduleReconcile 安排一次尾部防抖的会话视图重算（合并高频配置/目录变更）。
func (m *SessionStore) ScheduleReconcile() {
	m.debounceMu.Lock()
	if m.debounceTimer != nil {
		m.debounceTimer.Stop()
	}
	delay := m.debounceDelay
	m.debounceTimer = time.AfterFunc(delay, func() {
		m.RecomputeViews(false, nil)
	})
	m.debounceMu.Unlock()
}

func (m *SessionStore) cancelDebounce() {
	m.debounceMu.Lock()
	if m.debounceTimer != nil {
		m.debounceTimer.Stop()
		m.debounceTimer = nil
	}
	m.debounceMu.Unlock()
}

// FlushPrefixCache 取消防抖并立即将最新工具列表同步至指定（或全部待同步）会话，同时下发 notifications/tools/list_changed。
func (m *SessionStore) FlushPrefixCache(sessionIDs ...string) apitypes.MCPFlushPrefixCacheResult {
	m.cancelDebounce()
	return m.RecomputeViews(true, sessionIDs)
}

// OnFreezeModeDisabled 当 freeze_session_tools 从 true 切换为 false 时立即取消防抖并重算所有会话视图。
func (m *SessionStore) OnFreezeModeDisabled() apitypes.MCPFlushPrefixCacheResult {
	m.cancelDebounce()
	return m.RecomputeViews(false, nil)
}

type recomputeInput struct {
	sessionID       string
	autoMode        bool
	origProject     string
	effProject      string
	projectFellBack bool
	clientName      string
	clientKind      string
	boundAgent      string
	tokenName       string
	visibilityID    string
	prevView        *SessionView
}

type recomputeUpdate struct {
	input   recomputeInput
	newView *SessionView
	changed bool
}

// RecomputeViews 执行三阶段无锁会话视图重算（完全遵循 Zevan 2.8 epoch 状态机）：
// 1. 先分配递增 recomputeEpoch 再读取配置快照；
// 2. 阶段 1 短读锁采集输入；阶段 2 无锁按参数去重构建新视图；阶段 3 短写锁应用冻结/热同步并推送通知。
func (m *SessionStore) RecomputeViews(forceSync bool, targetSessionIDs []string) apitypes.MCPFlushPrefixCacheResult {
	recomputeEpoch := m.nextViewEpoch()
	cfg := m.getConfig()
	catalogs := m.getCatalogs()
	counts := m.getCallCounts()

	var targetFilter map[string]struct{}
	if len(targetSessionIDs) > 0 {
		targetFilter = make(map[string]struct{}, len(targetSessionIDs))
		for _, id := range targetSessionIDs {
			if s := strings.TrimSpace(id); s != "" {
				targetFilter[s] = struct{}{}
			}
		}
	}

	// 阶段 1：短读锁收集所有目标会话参数
	m.mu.RLock()
	inputs := make([]recomputeInput, 0, len(m.sessions))
	totalActive := len(m.sessions)
	for id, sess := range m.sessions {
		if targetFilter != nil {
			if _, ok := targetFilter[id]; !ok {
				continue
			}
		}
		sess.mu.Lock()
		if sess.closed {
			sess.mu.Unlock()
			continue
		}
		origProj := sess.ProjectID
		effProj := origProj
		fellBack := false
		if sess.AutoMode && origProj != "" && !cfg.HasProject(origProj) {
			effProj = ""
			fellBack = true
		}
		inputs = append(inputs, recomputeInput{
			sessionID:       id,
			autoMode:        sess.AutoMode,
			origProject:     origProj,
			effProject:      effProj,
			projectFellBack: fellBack,
			clientName:      sess.ClientName,
			clientKind:      sess.ClientKind,
			boundAgent:      sess.BoundAgent,
			tokenName:       sess.TokenName,
			visibilityID:    sess.visibilityID(),
			prevView:        sess.View,
		})
		sess.mu.Unlock()
	}
	m.mu.RUnlock()

	// 阶段 2：无锁去重构建新视图
	type viewCacheKey struct {
		autoMode     bool
		project      string
		visibilityID string
		frozenFP     string
	}
	builtCache := make(map[viewCacheKey]*SessionView, len(inputs))
	updates := make([]recomputeUpdate, 0, len(inputs))
	for _, inp := range inputs {
		var prevFrozen *FrozenProjectIndex
		frozenFP := ""
		if inp.prevView != nil {
			fp := inp.prevView.FrozenIndex
			prevFrozen = &fp
			frozenFP = fp.StructureFP
		}
		ck := viewCacheKey{
			autoMode:     inp.autoMode,
			project:      inp.effProject,
			visibilityID: inp.visibilityID,
			frozenFP:     frozenFP,
		}
		newView, cached := builtCache[ck]
		if !cached {
			newView = BuildSessionView(cfg, catalogs, counts, inp.autoMode, inp.effProject, inp.visibilityID, prevFrozen)
			builtCache[ck] = newView
		}
		var prevBytes []byte
		if inp.prevView != nil {
			prevBytes = inp.prevView.RawToolsJSON
		}
		changed := !bytes.Equal(prevBytes, newView.RawToolsJSON)
		updates = append(updates, recomputeUpdate{
			input:   inp,
			newView: newView,
			changed: changed,
		})
	}

	freezeTools := !forceSync && cfg != nil && cfg.Settings.FreezeSessionTools
	syncedCount := 0
	var notifySessions []*GatewaySession

	// 阶段 3：短锁写回结果，校验 epoch 与参数是否漂移
	m.mu.RLock()
	for _, upd := range updates {
		sess := m.sessions[upd.input.sessionID]
		if sess == nil {
			continue
		}
		sess.mu.Lock()
		if sess.closed || sess.ViewEpoch > recomputeEpoch {
			sess.mu.Unlock()
			continue
		}
		if sess.AutoMode != upd.input.autoMode ||
			sess.ProjectID != upd.input.origProject ||
			sess.ClientName != upd.input.clientName ||
			sess.ClientKind != upd.input.clientKind ||
			sess.BoundAgent != upd.input.boundAgent ||
			sess.TokenName != upd.input.tokenName {
			sess.mu.Unlock()
			continue
		}

		if upd.input.projectFellBack {
			sess.ProjectID = ""
		}

		if freezeTools {
			// 冻结模式：保持 sess.View 不变、不发送 list_changed；若配置回退至与冻结视图一致，pending 自动清零
			sess.ViewEpoch = recomputeEpoch
			sess.HasPendingToolUpdate = upd.changed || upd.input.projectFellBack
		} else {
			wasPending := sess.HasPendingToolUpdate
			sess.View = upd.newView
			sess.ViewEpoch = recomputeEpoch
			sess.ConfigVersion = upd.newView.ConfigVersion
			sess.HasPendingToolUpdate = false
			if upd.changed || (forceSync && wasPending) {
				syncedCount++
				notifySessions = append(notifySessions, sess)
			}
		}
		sess.mu.Unlock()
	}
	totalActive = len(m.sessions)
	m.mu.RUnlock()

	for _, sess := range notifySessions {
		m.sendToolsListChanged(sess)
	}
	m.notifyState()

	var cfgVer int64
	if cfg != nil {
		cfgVer = cfg.Version
	}
	return apitypes.MCPFlushPrefixCacheResult{
		OK:             true,
		SyncedSessions: syncedCount,
		ActiveSessions: totalActive,
		ConfigVersion:  cfgVer,
	}
}

func (m *SessionStore) sendToolsListChanged(sess *GatewaySession) {
	notif := protocol.NewJSONRPCNotification(protocol.NotificationToolsListChanged, protocol.NewToolListChangedNotification())
	b, err := json.Marshal(notif)
	if err != nil {
		return
	}
	sess.enqueue(b)
}

// SendProgress 向指定会话的 SSE 通道推送上游工具进度通知。
func (m *SessionStore) SendProgress(sessionID string, progressToken any, progress, total float64, message string) {
	sess, ok := m.Get(sessionID)
	if !ok {
		return
	}
	pn := &protocol.ProgressNotification{
		ProgressToken: progressToken,
		Progress:      progress,
		Total:         total,
		Message:       message,
	}
	notif := protocol.NewJSONRPCNotification(protocol.NotificationProgress, pn)
	b, err := json.Marshal(notif)
	if err != nil {
		return
	}
	sess.enqueue(b)
}

// ReapExpired 按对端进程退出、流断连 15s 宽限期与普通会话空闲上限清理过期会话。
func (m *SessionStore) ReapExpired(cfg *EffectiveConfig, isPIDAlive ...func(int) bool) []string {
	var checkAlive func(int) bool
	if len(isPIDAlive) > 0 {
		checkAlive = isPIDAlive[0]
	}
	idleMinutes := apitypes.MCPDefaultSessionIdleMinutes
	if cfg != nil && cfg.Settings.SessionIdleMinutes > 0 {
		idleMinutes = cfg.Settings.SessionIdleMinutes
	}
	persistentLimit := time.Duration(idleMinutes) * time.Minute
	now := time.Now().UTC()

	m.mu.RLock()
	var expired []string
	for id, sess := range m.sessions {
		if sess.InFlightCalls.Load() > 0 {
			continue
		}
		sess.mu.Lock()
		idleElapsed := now.Sub(sess.LastActiveAt)
		peerPID := sess.PeerPID
		isExp := false
		if checkAlive != nil && peerPID > 1 && !checkAlive(peerPID) {
			isExp = true
		} else if sess.HasOpenedStream {
			if sess.ActiveStreams == 0 && !sess.StreamDisconnectedAt.IsZero() &&
				now.Sub(sess.StreamDisconnectedAt) >= streamDisconnectGrace &&
				idleElapsed >= streamDisconnectGrace {
				isExp = true
			}
		} else {
			if idleElapsed >= persistentLimit {
				isExp = true
			}
		}
		sess.mu.Unlock()
		if isExp {
			expired = append(expired, id)
		}
	}
	m.mu.RUnlock()

	for _, id := range expired {
		m.CloseSession(id)
	}
	return expired
}

// SnapshotActiveSessions 返回排序后的活跃会话快照与待同步会话计数。
func (m *SessionStore) SnapshotActiveSessions() ([]apitypes.MCPActiveSession, int, map[string]int) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	out := make([]apitypes.MCPActiveSession, 0, len(m.sessions))
	pendingCount := 0
	byProject := make(map[string]int)

	for _, sess := range m.sessions {
		sess.mu.Lock()
		if sess.closed {
			sess.mu.Unlock()
			continue
		}
		toolCount := 0
		if sess.View != nil {
			toolCount = len(sess.View.Tools)
		}
		if sess.HasPendingToolUpdate {
			pendingCount++
		}
		if sess.ProjectID != "" {
			byProject[sess.ProjectID]++
		}
		out = append(out, apitypes.MCPActiveSession{
			SessionID:         sess.ID,
			ClientName:        sess.displayIdentity(),
			ClientKind:        sess.visibilityID(),
			TokenName:         sess.TokenName,
			TokenSuffix:       sess.TokenSuffix,
			Color:             sess.Color,
			ProjectID:         sess.ProjectID,
			AutoMode:          sess.AutoMode,
			PendingSync:       sess.HasPendingToolUpdate,
			ConfigVersion:     sess.ConfigVersion,
			InFlightCalls:     int(sess.InFlightCalls.Load()),
			ToolCount:         toolCount,
			ConnectedAt:       sess.ConnectedAt,
			LastActiveAt:      sess.LastActiveAt,
			AgentSessionID:    sess.AgentSessionID,
			AgentSessionName:  sess.AgentSessionName,
			AgentSessionState: sess.AgentSessionState,
			AgentSlug:         sess.AgentSlug,
			AgentSessionCwd:   sess.AgentSessionCwd,
			LinkConfidence:    sess.LinkConfidence,
		})
		sess.mu.Unlock()
	}

	sort.Slice(out, func(i, j int) bool {
		return out[i].ConnectedAt.After(out[j].ConnectedAt)
	})
	return out, pendingCount, byProject
}

func (m *SessionStore) ActiveCount() int {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return len(m.sessions)
}

// RefreshSessionLinks 用最新监控会话快照刷新所有活跃 MCP 连接的关联标题、状态与自动补齐。
func (m *SessionStore) RefreshSessionLinks(cfg *EffectiveConfig, candidates []AgentSessionCandidate) bool {
	byID := make(map[string]AgentSessionCandidate, len(candidates))
	for _, c := range candidates {
		if id := strings.TrimSpace(c.SessionID); id != "" {
			byID[id] = c
		}
	}

	m.mu.RLock()
	list := make([]*GatewaySession, 0, len(m.sessions))
	for _, sess := range m.sessions {
		list = append(list, sess)
	}
	m.mu.RUnlock()

	anyChanged := false
	for _, sess := range list {
		sess.mu.Lock()
		if sess.closed {
			sess.mu.Unlock()
			continue
		}
		curID := sess.AgentSessionID
		curConf := sess.LinkConfidence
		visID := sess.visibilityID()
		disp := sess.displayIdentity()
		projID := sess.ProjectID
		peerPID := sess.PeerPID
		peerAnc := append([]int(nil), sess.PeerAncestors...)
		sess.mu.Unlock()

		// 1. 已关联的监控会话仍在活跃快照中：刷新实时标题、状态与目录
		if curID != "" {
			if cand, alive := byID[curID]; alive {
				refreshed := resultFromCandidate(cand, curConf, "refresh")
				if refreshed.Confidence == "" {
					refreshed.Confidence = apitypes.MCPLinkConfidenceInferred
				}
				if sess.setAgentSessionLink(refreshed) {
					anyChanged = true
				}
				continue
			}
		}

		// 2. 尚未关联或原关联监控会话已结束：尝试用最新快照保守重新匹配
		projRoot := ""
		if cfg != nil && projID != "" {
			projRoot = cfg.ProjectRootFor(projID)
		}
		matched := MatchAgentSession(SessionLinkRequest{
			ClientKind:    visID,
			ClientName:    disp,
			ProjectRoot:   projRoot,
			PeerPID:       peerPID,
			PeerAncestors: peerAnc,
		}, candidates)
		if matched.SessionID != "" {
			if sess.setAgentSessionLink(matched) {
				anyChanged = true
			}
		} else if curID != "" {
			if sess.clearAgentSessionLink() {
				anyChanged = true
			}
		}
	}
	return anyChanged
}

func (m *SessionStore) notifyState() {
	if m.onStateEvent != nil {
		m.onStateEvent()
	}
}
