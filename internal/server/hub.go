package server

import (
	"encoding/json"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// wsPeerSendBuffer 单条 WebSocket 连接的异步发送缓冲区上限；满队说明对端僵死或长期未消费。
	wsPeerSendBuffer = 256
	// wsWriteTimeout 单帧写超时，防止慢连接或半开 TCP 长期阻塞广播协程。
	wsWriteTimeout = 5 * time.Second
	// wsPingInterval 服务端向前端 WebSocket 发送心跳探测的周期。
	wsPingInterval = 30 * time.Second
	// wsReadTimeout 前端 WebSocket 读超时，超时无任何帧或 Pong 即判定断线清理。
	wsReadTimeout = 90 * time.Second
	// mcpLiveAllKey 表示订阅所有在线设备的实时路由流（对应 /api/v1/mcp/live/ws?machine_id=* 或缺省）。
	mcpLiveAllKey = "*"
)

// configureClientWSKeepalive 为前端 WebSocket 连接设置读超时与心跳续期，自动淘汰僵死半开连接。
func configureClientWSKeepalive(c *websocket.Conn) {
	if c == nil {
		return
	}
	_ = c.SetReadDeadline(time.Now().Add(wsReadTimeout))
	c.SetPongHandler(func(string) error {
		_ = c.SetReadDeadline(time.Now().Add(wsReadTimeout))
		return nil
	})
	c.SetPingHandler(func(appData string) error {
		_ = c.SetReadDeadline(time.Now().Add(wsReadTimeout))
		return c.WriteControl(websocket.PongMessage, []byte(appData), time.Now().Add(wsWriteTimeout))
	})
}

// wsPeer 封装单条 WebSocket 连接的异步单写协程，保证并发写入安全且广播不阻塞 HTTP 主链路。
type wsPeer struct {
	conn      *websocket.Conn
	send      chan []byte
	done      chan struct{}
	closeOnce sync.Once
	withPing  bool
	onDrop    func(*websocket.Conn)
}

func newWSPeer(conn *websocket.Conn, withPing bool, onDrop func(*websocket.Conn)) *wsPeer {
	p := &wsPeer{
		conn:     conn,
		send:     make(chan []byte, wsPeerSendBuffer),
		done:     make(chan struct{}),
		withPing: withPing,
		onDrop:   onDrop,
	}
	go p.writeLoop()
	return p
}

func (p *wsPeer) enqueue(data []byte) bool {
	if p == nil {
		return false
	}
	select {
	case <-p.done:
		return false
	default:
	}
	select {
	case p.send <- data:
		return true
	case <-p.done:
		return false
	default:
		// 队列打满说明对端已无消费能力，立即关闭释放，避免拖累健康连接。
		p.close()
		return false
	}
}

func (p *wsPeer) close() {
	if p == nil {
		return
	}
	p.closeOnce.Do(func() {
		close(p.done)
		if p.conn != nil {
			_ = p.conn.Close()
		}
	})
}

func (p *wsPeer) writeLoop() {
	var pingTicker *time.Ticker
	var pingC <-chan time.Time
	if p.withPing {
		pingTicker = time.NewTicker(wsPingInterval)
		pingC = pingTicker.C
		defer pingTicker.Stop()
	}
	for {
		select {
		case <-p.done:
			return
		case msg := <-p.send:
			_ = p.conn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
			if err := p.conn.WriteMessage(websocket.TextMessage, msg); err != nil {
				p.close()
				if p.onDrop != nil {
					p.onDrop(p.conn)
				}
				return
			}
		case <-pingC:
			_ = p.conn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
			if err := p.conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				p.close()
				if p.onDrop != nil {
					p.onDrop(p.conn)
				}
				return
			}
		}
	}
}

// Hub broadcasts WS events to app clients, pushes commands to monitors,
// and relays page-scoped MCP live routing events only to active viewers.
type Hub struct {
	mu       sync.Mutex
	clients  map[*websocket.Conn]*wsPeer
	monitors map[string]*wsPeer // machine_id -> peer
	// reverse index for cleanup
	monitorOwner map[*websocket.Conn]string

	// 按需实时路由订阅：仅当页面打开 /api/v1/mcp/live/ws?machine_id=... 时存在记录。
	mcpLiveWatchers map[string]map[*websocket.Conn]*wsPeer
	mcpLiveOwner    map[*websocket.Conn]string
	mcpLiveInFlight map[string]map[string]apitypes.MCPLiveCallEvent
}

func NewHub() *Hub {
	return &Hub{
		clients:         make(map[*websocket.Conn]*wsPeer),
		monitors:        make(map[string]*wsPeer),
		monitorOwner:    make(map[*websocket.Conn]string),
		mcpLiveWatchers: make(map[string]map[*websocket.Conn]*wsPeer),
		mcpLiveOwner:    make(map[*websocket.Conn]string),
		mcpLiveInFlight: make(map[string]map[string]apitypes.MCPLiveCallEvent),
	}
}

func (h *Hub) Add(c *websocket.Conn) {
	if c == nil {
		return
	}
	peer := newWSPeer(c, true, h.Remove)
	h.mu.Lock()
	h.clients[c] = peer
	h.mu.Unlock()
}

func (h *Hub) Remove(c *websocket.Conn) {
	if c == nil {
		return
	}
	var clearedMachine string
	var toClose []*wsPeer
	h.mu.Lock()
	if peer, ok := h.clients[c]; ok {
		delete(h.clients, c)
		toClose = append(toClose, peer)
	}
	if mid, ok := h.monitorOwner[c]; ok {
		if peer, exists := h.monitors[mid]; exists && peer.conn == c {
			delete(h.monitors, mid)
			toClose = append(toClose, peer)
			if len(h.mcpLiveInFlight[mid]) > 0 {
				delete(h.mcpLiveInFlight, mid)
				clearedMachine = mid
			}
		}
		delete(h.monitorOwner, c)
	}
	h.mu.Unlock()
	if len(toClose) == 0 {
		_ = c.Close()
	} else {
		for _, peer := range toClose {
			peer.close()
		}
	}
	if clearedMachine != "" {
		h.BroadcastMCPLiveSnapshot(clearedMachine, nil)
	}
}

// CloseAll 优雅关闭当前所有前端、监控端与 MCP 实时路由 WebSocket 连接（用于内嵌服务退出清理）。
func (h *Hub) CloseAll() {
	if h == nil {
		return
	}
	var toClose []*wsPeer
	seen := make(map[*wsPeer]struct{})
	addPeer := func(p *wsPeer) {
		if p == nil {
			return
		}
		if _, dup := seen[p]; dup {
			return
		}
		seen[p] = struct{}{}
		toClose = append(toClose, p)
	}

	h.mu.Lock()
	for c, peer := range h.clients {
		delete(h.clients, c)
		addPeer(peer)
	}
	for mid, peer := range h.monitors {
		delete(h.monitors, mid)
		addPeer(peer)
	}
	for c := range h.monitorOwner {
		delete(h.monitorOwner, c)
	}
	for key, set := range h.mcpLiveWatchers {
		for c, peer := range set {
			delete(set, c)
			addPeer(peer)
		}
		delete(h.mcpLiveWatchers, key)
	}
	for c := range h.mcpLiveOwner {
		delete(h.mcpLiveOwner, c)
	}
	for mid := range h.mcpLiveInFlight {
		delete(h.mcpLiveInFlight, mid)
	}
	h.mu.Unlock()

	for _, peer := range toClose {
		peer.close()
	}
}

// SetMonitor registers a monitor websocket for machineID (replaces previous).
func (h *Hub) SetMonitor(machineID string, c *websocket.Conn) {
	if machineID == "" || c == nil {
		return
	}
	peer := newWSPeer(c, false, h.Remove)
	var replaced *wsPeer
	h.mu.Lock()
	if old, ok := h.monitors[machineID]; ok && old.conn != c {
		delete(h.monitorOwner, old.conn)
		replaced = old
	}
	h.monitors[machineID] = peer
	h.monitorOwner[c] = machineID
	h.mu.Unlock()
	if replaced != nil {
		replaced.close()
	}
}

// DisconnectMonitor closes and removes any live monitor websocket for machineID.
func (h *Hub) DisconnectMonitor(machineID string) {
	if machineID == "" {
		return
	}
	cleared := false
	h.mu.Lock()
	peer, ok := h.monitors[machineID]
	if ok {
		delete(h.monitors, machineID)
		delete(h.monitorOwner, peer.conn)
		if len(h.mcpLiveInFlight[machineID]) > 0 {
			delete(h.mcpLiveInFlight, machineID)
			cleared = true
		}
	}
	h.mu.Unlock()
	if ok && peer != nil {
		peer.close()
	}
	if cleared {
		h.BroadcastMCPLiveSnapshot(machineID, nil)
	}
}

func (h *Hub) removeMonitorLocked(c *websocket.Conn) {
	if mid, ok := h.monitorOwner[c]; ok {
		if peer, exists := h.monitors[mid]; exists && peer.conn == c {
			delete(h.monitors, mid)
		}
		delete(h.monitorOwner, c)
	}
}

// PushToMonitor sends an event asynchronously to the monitor for machineID.
// Returns false if no live monitor connection.
func (h *Hub) PushToMonitor(machineID string, ev apitypes.WSEvent) bool {
	data, err := json.Marshal(ev)
	if err != nil {
		return false
	}
	h.mu.Lock()
	peer, ok := h.monitors[machineID]
	if !ok || peer == nil {
		h.mu.Unlock()
		return false
	}
	queued := peer.enqueue(data)
	if !queued {
		h.removeMonitorLocked(peer.conn)
	}
	h.mu.Unlock()
	if !queued {
		peer.close()
		return false
	}
	return true
}

// BroadcastMonitors 向所有当前在线的监测端 WebSocket 异步推送事件（如全局 MCP 配置版本变更）。
func (h *Hub) BroadcastMonitors(ev apitypes.WSEvent) int {
	data, err := json.Marshal(ev)
	if err != nil {
		return 0
	}
	var failed []*wsPeer
	sent := 0
	h.mu.Lock()
	for _, peer := range h.monitors {
		if peer == nil {
			continue
		}
		if !peer.enqueue(data) {
			h.removeMonitorLocked(peer.conn)
			failed = append(failed, peer)
			continue
		}
		sent++
	}
	h.mu.Unlock()
	for _, peer := range failed {
		peer.close()
	}
	return sent
}

func (h *Hub) Broadcast(ev apitypes.WSEvent) {
	data, err := json.Marshal(ev)
	if err != nil {
		return
	}
	var failed []*wsPeer
	h.mu.Lock()
	for c, peer := range h.clients {
		if !peer.enqueue(data) {
			delete(h.clients, c)
			failed = append(failed, peer)
		}
	}
	h.mu.Unlock()
	for _, peer := range failed {
		peer.close()
	}
}

// AddMCPLiveWatcher 注册实时路由页面的按需订阅连接（支持单设备 ID 或通配符 "*" 订阅全部在线设备），
// 返回此次从 0 -> 1 新激活推流的设备 ID 列表以及当前在途调用快照。
func (h *Hub) AddMCPLiveWatcher(machineID string, c *websocket.Conn) ([]string, []apitypes.MCPLiveCallEvent) {
	if machineID == "" || c == nil {
		return nil, nil
	}
	peer := newWSPeer(c, true, nil)
	h.mu.Lock()
	defer h.mu.Unlock()

	hadAll := len(h.mcpLiveWatchers[mcpLiveAllKey]) > 0
	set := h.mcpLiveWatchers[machineID]
	if set == nil {
		set = make(map[*websocket.Conn]*wsPeer)
		h.mcpLiveWatchers[machineID] = set
	}
	wasBucketEmpty := len(set) == 0
	set[c] = peer
	h.mcpLiveOwner[c] = machineID

	var activated []string
	if machineID == mcpLiveAllKey {
		if wasBucketEmpty {
			for mid := range h.monitors {
				if len(h.mcpLiveWatchers[mid]) == 0 {
					activated = append(activated, mid)
				}
			}
			sort.Strings(activated)
		}
		return activated, h.snapshotAllMCPLiveInFlightLocked()
	}
	if wasBucketEmpty && !hadAll {
		activated = []string{machineID}
	}
	return activated, h.snapshotMCPLiveInFlightLocked(machineID)
}

// RemoveMCPLiveWatcher 移除实时路由订阅连接，返回订阅者降为 0、需要通知监测端停推的设备 ID 列表。
func (h *Hub) RemoveMCPLiveWatcher(c *websocket.Conn) []string {
	if c == nil {
		return nil
	}
	var peer *wsPeer
	var deactivated []string
	h.mu.Lock()
	mid, ok := h.mcpLiveOwner[c]
	if ok {
		delete(h.mcpLiveOwner, c)
		if set := h.mcpLiveWatchers[mid]; set != nil {
			peer = set[c]
			delete(set, c)
			if len(set) == 0 {
				delete(h.mcpLiveWatchers, mid)
				if mid == mcpLiveAllKey {
					seen := make(map[string]struct{}, len(h.monitors)+len(h.mcpLiveInFlight))
					for monID := range h.monitors {
						if len(h.mcpLiveWatchers[monID]) == 0 {
							seen[monID] = struct{}{}
							deactivated = append(deactivated, monID)
						}
					}
					for flightMid := range h.mcpLiveInFlight {
						if len(h.mcpLiveWatchers[flightMid]) == 0 {
							delete(h.mcpLiveInFlight, flightMid)
							if _, dup := seen[flightMid]; !dup {
								deactivated = append(deactivated, flightMid)
							}
						}
					}
					sort.Strings(deactivated)
				} else if len(h.mcpLiveWatchers[mcpLiveAllKey]) == 0 {
					delete(h.mcpLiveInFlight, mid)
					deactivated = []string{mid}
				}
			}
		}
	}
	h.mu.Unlock()
	if peer != nil {
		peer.close()
	} else {
		_ = c.Close()
	}
	return deactivated
}

// HasMCPLiveWatchers 判断当前是否至少有一个客户端正在浏览指定设备（或全设备）的实时路由页。
func (h *Hub) HasMCPLiveWatchers(machineID string) bool {
	if machineID == "" {
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.mcpLiveWatchers[machineID]) > 0 || len(h.mcpLiveWatchers[mcpLiveAllKey]) > 0
}

// SendMCPLiveSnapshotToConn 向单个刚建连的实时路由页面异步发送初始在途快照。
func (h *Hub) SendMCPLiveSnapshotToConn(c *websocket.Conn, machineID string, inFlight []apitypes.MCPLiveCallEvent) {
	if c == nil || machineID == "" {
		return
	}
	if inFlight == nil {
		inFlight = []apitypes.MCPLiveCallEvent{}
	}
	data, err := json.Marshal(apitypes.WSEvent{
		Type: apitypes.WSMCPLiveSnapshot,
		Payload: apitypes.WSMCPLiveSnapshotPayload{
			MachineID: machineID,
			InFlight:  inFlight,
			At:        time.Now().UTC(),
		},
	})
	if err != nil {
		return
	}
	h.mu.Lock()
	mid, alive := h.mcpLiveOwner[c]
	var peer *wsPeer
	if alive {
		peer = h.mcpLiveWatchers[mid][c]
	}
	if peer != nil {
		peer.enqueue(data)
	}
	h.mu.Unlock()
}

// BroadcastMCPLiveCall 将单条实时工具调用事件异步转发给正在浏览该设备或全设备实时路由页的连接。
// 返回值表示是否在清理死连接后，该设备已无任何活跃订阅者。
func (h *Hub) BroadcastMCPLiveCall(machineID string, ev apitypes.MCPLiveCallEvent) bool {
	if machineID == "" {
		return false
	}
	ev.MachineID = machineID
	data, err := json.Marshal(apitypes.WSEvent{
		Type:    apitypes.WSMCPLiveCall,
		Payload: ev,
	})
	if err != nil {
		return false
	}
	h.mu.Lock()
	directSet := h.mcpLiveWatchers[machineID]
	allSet := h.mcpLiveWatchers[mcpLiveAllKey]
	if len(directSet) == 0 && len(allSet) == 0 {
		delete(h.mcpLiveInFlight, machineID)
		h.mu.Unlock()
		return true
	}
	if ev.CallID != "" {
		if ev.Phase == apitypes.MCPLiveCallPhaseStarted {
			if h.mcpLiveInFlight[machineID] == nil {
				h.mcpLiveInFlight[machineID] = make(map[string]apitypes.MCPLiveCallEvent)
			}
			h.mcpLiveInFlight[machineID][ev.CallID] = ev
		} else {
			delete(h.mcpLiveInFlight[machineID], ev.CallID)
		}
	}
	var failed []*wsPeer
	for _, key := range []string{machineID, mcpLiveAllKey} {
		set := h.mcpLiveWatchers[key]
		for c, peer := range set {
			if !peer.enqueue(data) {
				delete(set, c)
				delete(h.mcpLiveOwner, c)
				failed = append(failed, peer)
			}
		}
		if set != nil && len(set) == 0 {
			delete(h.mcpLiveWatchers, key)
		}
	}
	becameInactive := len(h.mcpLiveWatchers[machineID]) == 0 && len(h.mcpLiveWatchers[mcpLiveAllKey]) == 0
	if becameInactive {
		delete(h.mcpLiveInFlight, machineID)
	}
	h.mu.Unlock()
	for _, peer := range failed {
		peer.close()
	}
	return becameInactive
}

// BroadcastMCPLiveSnapshot 刷新指定设备的在途调用缓存并异步广播给实时路由页订阅连接。
// 返回值表示是否在清理死连接后已无任何活跃订阅者。
func (h *Hub) BroadcastMCPLiveSnapshot(machineID string, inFlight []apitypes.MCPLiveCallEvent) bool {
	if machineID == "" {
		return false
	}
	if inFlight == nil {
		inFlight = []apitypes.MCPLiveCallEvent{}
	}
	data, err := json.Marshal(apitypes.WSEvent{
		Type: apitypes.WSMCPLiveSnapshot,
		Payload: apitypes.WSMCPLiveSnapshotPayload{
			MachineID: machineID,
			InFlight:  inFlight,
			At:        time.Now().UTC(),
		},
	})
	if err != nil {
		return false
	}
	h.mu.Lock()
	directSet := h.mcpLiveWatchers[machineID]
	allSet := h.mcpLiveWatchers[mcpLiveAllKey]
	if len(directSet) == 0 && len(allSet) == 0 {
		delete(h.mcpLiveInFlight, machineID)
		h.mu.Unlock()
		return true
	}
	nextMap := make(map[string]apitypes.MCPLiveCallEvent, len(inFlight))
	for _, ev := range inFlight {
		if ev.CallID != "" {
			ev.MachineID = machineID
			nextMap[ev.CallID] = ev
		}
	}
	h.mcpLiveInFlight[machineID] = nextMap
	var failed []*wsPeer
	for _, key := range []string{machineID, mcpLiveAllKey} {
		set := h.mcpLiveWatchers[key]
		for c, peer := range set {
			if !peer.enqueue(data) {
				delete(set, c)
				delete(h.mcpLiveOwner, c)
				failed = append(failed, peer)
			}
		}
		if set != nil && len(set) == 0 {
			delete(h.mcpLiveWatchers, key)
		}
	}
	becameInactive := len(h.mcpLiveWatchers[machineID]) == 0 && len(h.mcpLiveWatchers[mcpLiveAllKey]) == 0
	if becameInactive {
		delete(h.mcpLiveInFlight, machineID)
	}
	h.mu.Unlock()
	for _, peer := range failed {
		peer.close()
	}
	return becameInactive
}

func (h *Hub) snapshotMCPLiveInFlightLocked(machineID string) []apitypes.MCPLiveCallEvent {
	m := h.mcpLiveInFlight[machineID]
	if len(m) == 0 {
		return []apitypes.MCPLiveCallEvent{}
	}
	out := make([]apitypes.MCPLiveCallEvent, 0, len(m))
	for _, ev := range m {
		out = append(out, ev)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].StartedAt.After(out[j].StartedAt)
	})
	return out
}

func (h *Hub) snapshotAllMCPLiveInFlightLocked() []apitypes.MCPLiveCallEvent {
	total := 0
	for _, m := range h.mcpLiveInFlight {
		total += len(m)
	}
	if total == 0 {
		return []apitypes.MCPLiveCallEvent{}
	}
	out := make([]apitypes.MCPLiveCallEvent, 0, total)
	for _, m := range h.mcpLiveInFlight {
		for _, ev := range m {
			out = append(out, ev)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].StartedAt.After(out[j].StartedAt)
	})
	return out
}

// BroadcastSkillConfigUpdated 向全部在线 App 客户端广播技能配置版本变更事件。
func (h *Hub) BroadcastSkillConfigUpdated(version int64, machineID, reason string) {
	if h == nil {
		return
	}
	h.Broadcast(apitypes.WSEvent{
		Type: apitypes.WSSkillConfigUpdated,
		Payload: apitypes.WSSkillConfigUpdatedPayload{
			Version:   version,
			MachineID: strings.TrimSpace(machineID),
			Reason:    reason,
			At:        time.Now().UTC(),
		},
	})
}

// BroadcastSkillStatusUpdated 向全部在线 App 客户端广播单台设备的技能同步与扫描状态变更事件。
func (h *Hub) BroadcastSkillStatusUpdated(machineID string, status apitypes.SkillMachineStatus) {
	mid := strings.TrimSpace(machineID)
	if h == nil || mid == "" {
		return
	}
	status.MachineID = mid
	h.Broadcast(apitypes.WSEvent{
		Type: apitypes.WSSkillStatusUpdated,
		Payload: apitypes.WSSkillStatusUpdatedPayload{
			MachineID: mid,
			Status:    status,
			At:        time.Now().UTC(),
		},
	})
}

// NotifyMonitorSkillConfigUpdated 向指定设备（machineID 非空）或全部在线监测端推送技能配置变更唤醒事件。
func (h *Hub) NotifyMonitorSkillConfigUpdated(version int64, machineID, reason string) int {
	if h == nil {
		return 0
	}
	mid := strings.TrimSpace(machineID)
	ev := apitypes.WSEvent{
		Type: apitypes.WSSkillConfigUpdated,
		Payload: apitypes.WSSkillConfigUpdatedPayload{
			Version:   version,
			MachineID: mid,
			Reason:    reason,
			At:        time.Now().UTC(),
		},
	}
	if mid != "" {
		if h.PushToMonitor(mid, ev) {
			return 1
		}
		return 0
	}
	return h.BroadcastMonitors(ev)
}
