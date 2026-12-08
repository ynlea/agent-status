package server

import (
	"encoding/json"
	"sync"

	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// Hub broadcasts WS events to app clients and pushes commands to monitors.
type Hub struct {
	mu       sync.Mutex
	clients  map[*websocket.Conn]struct{}
	monitors map[string]*websocket.Conn // machine_id -> conn
	// reverse index for cleanup
	monitorOwner map[*websocket.Conn]string
}

func NewHub() *Hub {
	return &Hub{
		clients:      make(map[*websocket.Conn]struct{}),
		monitors:     make(map[string]*websocket.Conn),
		monitorOwner: make(map[*websocket.Conn]string),
	}
}

func (h *Hub) Add(c *websocket.Conn) {
	h.mu.Lock()
	h.clients[c] = struct{}{}
	h.mu.Unlock()
}

func (h *Hub) Remove(c *websocket.Conn) {
	h.mu.Lock()
	delete(h.clients, c)
	if mid, ok := h.monitorOwner[c]; ok {
		if h.monitors[mid] == c {
			delete(h.monitors, mid)
		}
		delete(h.monitorOwner, c)
	}
	h.mu.Unlock()
	_ = c.Close()
}

// SetMonitor registers a monitor websocket for machineID (replaces previous).
func (h *Hub) SetMonitor(machineID string, c *websocket.Conn) {
	if machineID == "" || c == nil {
		return
	}
	h.mu.Lock()
	if old, ok := h.monitors[machineID]; ok && old != c {
		delete(h.monitorOwner, old)
		_ = old.Close()
	}
	h.monitors[machineID] = c
	h.monitorOwner[c] = machineID
	h.mu.Unlock()
}

// DisconnectMonitor closes and removes any live monitor websocket for machineID.
func (h *Hub) DisconnectMonitor(machineID string) {
	if machineID == "" {
		return
	}
	h.mu.Lock()
	c, ok := h.monitors[machineID]
	if ok {
		delete(h.monitors, machineID)
		delete(h.monitorOwner, c)
	}
	h.mu.Unlock()
	if ok && c != nil {
		_ = c.Close()
	}
}

func (h *Hub) removeMonitorLocked(c *websocket.Conn) {
	if mid, ok := h.monitorOwner[c]; ok {
		if h.monitors[mid] == c {
			delete(h.monitors, mid)
		}
		delete(h.monitorOwner, c)
	}
}

// PushToMonitor sends an event to the monitor for machineID.
// Returns false if no live monitor connection.
func (h *Hub) PushToMonitor(machineID string, ev apitypes.WSEvent) bool {
	data, err := json.Marshal(ev)
	if err != nil {
		return false
	}
	h.mu.Lock()
	c, ok := h.monitors[machineID]
	if !ok || c == nil {
		h.mu.Unlock()
		return false
	}
	writeErr := c.WriteMessage(websocket.TextMessage, data)
	if writeErr != nil {
		h.removeMonitorLocked(c)
	}
	h.mu.Unlock()
	if writeErr != nil {
		_ = c.Close()
		return false
	}
	return true
}

// BroadcastMonitors 向所有当前在线的监测端 WebSocket 推送事件（如全局 MCP 配置版本变更）。
func (h *Hub) BroadcastMonitors(ev apitypes.WSEvent) int {
	data, err := json.Marshal(ev)
	if err != nil {
		return 0
	}
	var failed []*websocket.Conn
	sent := 0
	h.mu.Lock()
	for _, c := range h.monitors {
		if c == nil {
			continue
		}
		if err := c.WriteMessage(websocket.TextMessage, data); err != nil {
			h.removeMonitorLocked(c)
			failed = append(failed, c)
			continue
		}
		sent++
	}
	h.mu.Unlock()
	for _, c := range failed {
		_ = c.Close()
	}
	return sent
}

func (h *Hub) Broadcast(ev apitypes.WSEvent) {
	data, err := json.Marshal(ev)
	if err != nil {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	for c := range h.clients {
		if err := c.WriteMessage(websocket.TextMessage, data); err != nil {
			_ = c.Close()
			delete(h.clients, c)
		}
	}
}
