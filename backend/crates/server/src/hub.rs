use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use core_types::common::now_timestamp_ms;
use core_types::mcp::McpLiveCallEvent;
use core_types::ws::{
    WsConfigUpdatedPayload, WsEnvelope, WsEvent, WsMcpLiveSnapshotPayload, WsMcpLiveWatchPayload,
};
use foldhash::{HashMap, HashMapExt};
use tokio::sync::mpsc;

use crate::RealtimeHub;

/// 单条 WebSocket 连接有界发送缓冲区容量；满队表明对端长期未消费，直接淘汰以防慢客户端拖垮服务端内存。
pub const WS_PEER_CHANNEL_CAPACITY: usize = 256;
pub const MCP_LIVE_ALL_KEY: &str = "*";

#[derive(Debug, Clone)]
struct PeerEntry {
    id: u64,
    tx: mpsc::Sender<Arc<str>>,
}

#[derive(Debug, Default)]
struct HubInner {
    clients: HashMap<u64, mpsc::Sender<Arc<str>>>,
    monitors: HashMap<String, PeerEntry>,
    monitor_owner: HashMap<u64, String>,
    mcp_live_watchers: HashMap<String, HashMap<u64, mpsc::Sender<Arc<str>>>>,
    mcp_live_owner: HashMap<u64, String>,
    mcp_live_in_flight: HashMap<String, HashMap<String, McpLiveCallEvent>>,
}

/// 基于有界通道（`mpsc::channel`）的统一双向 `WebSocket` 实时广播与路由中心。
#[derive(Debug)]
pub struct WsHub {
    next_peer_id: AtomicU64,
    next_seq: AtomicU64,
    inner: Mutex<HubInner>,
}

impl Default for WsHub {
    fn default() -> Self {
        Self::new()
    }
}

impl WsHub {
    pub fn new() -> Self {
        Self {
            next_peer_id: AtomicU64::new(1),
            next_seq: AtomicU64::new(1),
            inner: Mutex::new(HubInner::default()),
        }
    }

    fn alloc_peer_id(&self) -> u64 {
        self.next_peer_id.fetch_add(1, Ordering::Relaxed)
    }

    fn next_sequence(&self) -> u64 {
        self.next_seq.fetch_add(1, Ordering::Relaxed)
    }

    pub fn wrap_event(&self, event: WsEvent) -> WsEnvelope {
        WsEnvelope {
            seq: Some(self.next_sequence()),
            at_ms: now_timestamp_ms(),
            event,
        }
    }

    fn encode_envelope(&self, mut env: WsEnvelope) -> Option<Arc<str>> {
        if env.seq.is_none() {
            env.seq = Some(self.next_sequence());
        }
        serde_json::to_string(&env).ok().map(Arc::<str>::from)
    }

    /// 注册前端客户端 WebSocket 连接，返回 `(peer_id, bounded_rx)`。
    pub fn register_client(&self) -> (u64, mpsc::Receiver<Arc<str>>) {
        let id = self.alloc_peer_id();
        let (tx, rx) = mpsc::channel(WS_PEER_CHANNEL_CAPACITY);
        if let Ok(mut guard) = self.inner.lock() {
            guard.clients.insert(id, tx);
        }
        (id, rx)
    }

    /// 将指定连接升级或注册为设备采集端双向通道（同设备旧连接自动淘汰关闭）。
    pub fn register_monitor(&self, machine_id: &str) -> (u64, mpsc::Receiver<Arc<str>>) {
        let id = self.alloc_peer_id();
        let (tx, rx) = mpsc::channel(WS_PEER_CHANNEL_CAPACITY);
        self.attach_monitor_sender(id, machine_id, tx);
        (id, rx)
    }

    /// 将已连接的统一 `/api/v2/ws` 对端绑定为指定设备的采集端（收到 `MonitorHello` 后调用）。
    pub fn promote_client_to_monitor(&self, peer_id: u64, machine_id: &str) {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return;
        }
        let sender = {
            let Ok(guard) = self.inner.lock() else {
                return;
            };
            guard.clients.get(&peer_id).cloned()
        };
        if let Some(tx) = sender {
            self.attach_monitor_sender(peer_id, mid, tx);
        }
    }

    fn attach_monitor_sender(&self, peer_id: u64, machine_id: &str, tx: mpsc::Sender<Arc<str>>) {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return;
        }
        let Ok(mut guard) = self.inner.lock() else {
            return;
        };
        if let Some(old) = guard.monitors.insert(
            mid.to_owned(),
            PeerEntry {
                id: peer_id,
                tx,
            },
        ) {
            if old.id != peer_id {
                guard.monitor_owner.remove(&old.id);
            }
        }
        guard.monitor_owner.insert(peer_id, mid.to_owned());
    }

    /// 移除已断开的客户端或采集端连接，并清理该设备残留的在途实时调用快照。
    pub fn unregister_peer(&self, peer_id: u64) {
        let cleared_machine = {
            let Ok(mut guard) = self.inner.lock() else {
                return;
            };
            guard.clients.remove(&peer_id);
            let mut cleared: Option<String> = None;
            if let Some(mid) = guard.monitor_owner.remove(&peer_id) {
                if guard.monitors.get(&mid).is_some_and(|e| e.id == peer_id) {
                    guard.monitors.remove(&mid);
                    if guard
                        .mcp_live_in_flight
                        .remove(&mid)
                        .is_some_and(|m| !m.is_empty())
                    {
                        cleared = Some(mid);
                    }
                }
            }
            cleared
        };
        if let Some(mid) = cleared_machine {
            let _ = self.broadcast_mcp_live_snapshot(&mid, Vec::new());
        }
    }

    pub fn client_count(&self) -> usize {
        self.inner
            .lock()
            .map_or(0, |guard| guard.clients.len())
    }

    pub fn monitor_count(&self) -> usize {
        self.inner
            .lock()
            .map_or(0, |guard| guard.monitors.len())
    }

    /// 向全部当前在线的采集端广播配置变更事件（如全局 MCP / Skill 配置版本递增）。
    pub fn broadcast_monitors(&self, event: WsEnvelope) -> usize {
        let Some(payload) = self.encode_envelope(event) else {
            return 0;
        };
        let Ok(mut guard) = self.inner.lock() else {
            return 0;
        };
        let mut stale = Vec::new();
        let mut sent = 0_usize;
        for (mid, entry) in &guard.monitors {
            match entry.tx.try_send(Arc::clone(&payload)) {
                Ok(()) => sent += 1,
                Err(_) => stale.push((mid.clone(), entry.id)),
            }
        }
        for (mid, pid) in stale {
            guard.monitors.remove(&mid);
            guard.monitor_owner.remove(&pid);
        }
        sent
    }

    /// 向前端与受影响采集端同步 MCP 配置版本变更。
    pub fn notify_mcp_config_updated(
        &self,
        version: i64,
        machine_id: Option<&str>,
        reason: Option<&str>,
    ) {
        let ev = self.wrap_event(WsEvent::McpConfigUpdated(WsConfigUpdatedPayload {
            version,
            machine_id: machine_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
            reason: reason.map(str::to_owned),
            at_ms: now_timestamp_ms(),
        }));
        self.broadcast(ev.clone());
        if let Some(mid) = machine_id.map(str::trim).filter(|s| !s.is_empty()) {
            self.push_to_monitor(mid, ev);
        } else {
            let _ = self.broadcast_monitors(ev);
        }
    }

    /// 向前端与受影响采集端同步技能配置版本变更。
    pub fn notify_skill_config_updated(
        &self,
        version: i64,
        machine_id: Option<&str>,
        reason: Option<&str>,
    ) {
        let ev = self.wrap_event(WsEvent::SkillConfigUpdated(WsConfigUpdatedPayload {
            version,
            machine_id: machine_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
            reason: reason.map(str::to_owned),
            at_ms: now_timestamp_ms(),
        }));
        self.broadcast(ev.clone());
        if let Some(mid) = machine_id.map(str::trim).filter(|s| !s.is_empty()) {
            self.push_to_monitor(mid, ev);
        } else {
            let _ = self.broadcast_monitors(ev);
        }
    }

    /// 按需向目标采集端开启或关闭实时 MCP 路由事件流。
    pub fn notify_monitor_mcp_live_watch(&self, machine_id: &str, active: bool) {
        let mid = machine_id.trim();
        if mid.is_empty() {
            return;
        }
        let ev = self.wrap_event(WsEvent::McpLiveWatch(WsMcpLiveWatchPayload {
            machine_id: mid.to_owned(),
            active,
            at_ms: now_timestamp_ms(),
        }));
        self.push_to_monitor(mid, ev);
    }

    /// 注册实时路由页面按需订阅者，返回 `(watcher_id, rx, newly_activated_machines, current_in_flight)`。
    pub fn add_mcp_live_watcher(
        &self,
        machine_id: &str,
    ) -> (u64, mpsc::Receiver<Arc<str>>, Vec<String>, Vec<McpLiveCallEvent>) {
        let key = {
            let trimmed = machine_id.trim();
            if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("all") {
                String::from(MCP_LIVE_ALL_KEY)
            } else {
                trimmed.to_owned()
            }
        };
        let id = self.alloc_peer_id();
        let (tx, rx) = mpsc::channel(WS_PEER_CHANNEL_CAPACITY);

        let Ok(mut guard) = self.inner.lock() else {
            return (id, rx, Vec::new(), Vec::new());
        };

        let had_all = guard
            .mcp_live_watchers
            .get(MCP_LIVE_ALL_KEY)
            .is_some_and(|s| !s.is_empty());
        let had_specific = guard
            .mcp_live_watchers
            .get(&key)
            .is_some_and(|s| !s.is_empty());

        guard
            .mcp_live_watchers
            .entry(key.clone())
            .or_default()
            .insert(id, tx);
        guard.mcp_live_owner.insert(id, key.clone());

        let mut activated = Vec::new();
        if key == MCP_LIVE_ALL_KEY {
            if !had_all {
                for mid in guard.monitors.keys() {
                    let already = guard
                        .mcp_live_watchers
                        .get(mid)
                        .is_some_and(|s| !s.is_empty());
                    if !already {
                        activated.push(mid.clone());
                    }
                }
            }
        } else if !had_specific && !had_all {
            activated.push(key.clone());
        }

        let mut snapshot = Vec::new();
        if key == MCP_LIVE_ALL_KEY {
            for map in guard.mcp_live_in_flight.values() {
                snapshot.extend(map.values().cloned());
            }
        } else if let Some(map) = guard.mcp_live_in_flight.get(&key) {
            snapshot.extend(map.values().cloned());
        }
        snapshot.sort_by_key(|e| e.started_at_ms);

        (id, rx, activated, snapshot)
    }

    /// 移除实时路由页面订阅者，返回从活跃转为零订阅（应通知采集端停推）的设备列表。
    pub fn remove_mcp_live_watcher(&self, watcher_id: u64) -> Vec<String> {
        let Ok(mut guard) = self.inner.lock() else {
            return Vec::new();
        };
        let Some(key) = guard.mcp_live_owner.remove(&watcher_id) else {
            return Vec::new();
        };
        let mut bucket_empty = false;
        if let Some(set) = guard.mcp_live_watchers.get_mut(&key) {
            set.remove(&watcher_id);
            if set.is_empty() {
                bucket_empty = true;
                guard.mcp_live_watchers.remove(&key);
            }
        }
        if !bucket_empty {
            return Vec::new();
        }

        let mut deactivated = Vec::new();
        if key == MCP_LIVE_ALL_KEY {
            for mid in guard.monitors.keys() {
                if !guard
                    .mcp_live_watchers
                    .get(mid)
                    .is_some_and(|s| !s.is_empty())
                {
                    deactivated.push(mid.clone());
                }
            }
        } else {
            let has_all = guard
                .mcp_live_watchers
                .get(MCP_LIVE_ALL_KEY)
                .is_some_and(|s| !s.is_empty());
            if !has_all {
                deactivated.push(key);
            }
        }
        deactivated
    }

    pub fn has_mcp_live_watchers(&self, machine_id: &str) -> bool {
        let Ok(guard) = self.inner.lock() else {
            return false;
        };
        guard
            .mcp_live_watchers
            .get(MCP_LIVE_ALL_KEY)
            .is_some_and(|s| !s.is_empty())
            || guard
                .mcp_live_watchers
                .get(machine_id)
                .is_some_and(|s| !s.is_empty())
    }

    /// 广播实时工具调用事件；若目标设备已无任何活跃订阅者则返回 `true` 提示停止推流。
    pub fn broadcast_mcp_live_call(&self, machine_id: &str, event: McpLiveCallEvent) -> bool {
        let call_id = event.call_id.clone();
        let is_finished = event.phase == core_types::mcp::McpLiveCallPhase::Finished;
        let envelope = self.wrap_event(WsEvent::McpLiveCall(event.clone()));
        let Some(encoded) = self.encode_envelope(envelope) else {
            return false;
        };

        let Ok(mut guard) = self.inner.lock() else {
            return false;
        };
        if is_finished {
            if let Some(map) = guard.mcp_live_in_flight.get_mut(machine_id) {
                map.remove(&call_id);
                if map.is_empty() {
                    guard.mcp_live_in_flight.remove(machine_id);
                }
            }
        } else {
            guard
                .mcp_live_in_flight
                .entry(machine_id.to_owned())
                .or_default()
                .insert(call_id, event);
        }

        let delivered = Self::fanout_mcp_live_locked(&mut guard, machine_id, &encoded);
        delivered == 0
    }

    pub fn broadcast_mcp_live_snapshot(
        &self,
        machine_id: &str,
        in_flight: Vec<McpLiveCallEvent>,
    ) -> bool {
        let envelope = self.wrap_event(WsEvent::McpLiveSnapshot(WsMcpLiveSnapshotPayload {
            machine_id: machine_id.to_owned(),
            in_flight: in_flight.clone(),
            at_ms: now_timestamp_ms(),
        }));
        let Some(encoded) = self.encode_envelope(envelope) else {
            return false;
        };

        let Ok(mut guard) = self.inner.lock() else {
            return false;
        };
        if in_flight.is_empty() {
            guard.mcp_live_in_flight.remove(machine_id);
        } else {
            let mut by_id = HashMap::with_capacity(in_flight.len());
            for ev in in_flight {
                by_id.insert(ev.call_id.clone(), ev);
            }
            guard.mcp_live_in_flight.insert(machine_id.to_owned(), by_id);
        }
        let delivered = Self::fanout_mcp_live_locked(&mut guard, machine_id, &encoded);
        delivered == 0
    }

    fn fanout_mcp_live_locked(
        guard: &mut HubInner,
        machine_id: &str,
        encoded: &Arc<str>,
    ) -> usize {
        let mut delivered = 0_usize;
        let keys = [machine_id.to_owned(), String::from(MCP_LIVE_ALL_KEY)];
        let mut stale_ids = Vec::new();
        for key in &keys {
            if let Some(set) = guard.mcp_live_watchers.get_mut(key) {
                let mut dead = Vec::new();
                for (&wid, tx) in set.iter() {
                    match tx.try_send(Arc::clone(encoded)) {
                        Ok(()) => delivered += 1,
                        Err(_) => dead.push(wid),
                    }
                }
                for wid in dead {
                    set.remove(&wid);
                    stale_ids.push(wid);
                }
                if set.is_empty() {
                    guard.mcp_live_watchers.remove(key);
                }
            }
        }
        for wid in stale_ids {
            guard.mcp_live_owner.remove(&wid);
        }
        delivered
    }
}

impl RealtimeHub for WsHub {
    fn broadcast(&self, event: WsEnvelope) {
        let Some(encoded) = self.encode_envelope(event) else {
            return;
        };
        let Ok(mut guard) = self.inner.lock() else {
            return;
        };
        let mut stale = Vec::new();
        for (&peer_id, tx) in &guard.clients {
            if tx.try_send(Arc::clone(&encoded)).is_err() {
                stale.push(peer_id);
            }
        }
        for peer_id in stale {
            guard.clients.remove(&peer_id);
            if let Some(mid) = guard.monitor_owner.remove(&peer_id) {
                if guard.monitors.get(&mid).is_some_and(|e| e.id == peer_id) {
                    guard.monitors.remove(&mid);
                }
            }
        }
    }

    fn push_to_monitor(&self, machine_id: &str, event: WsEnvelope) {
        let Some(encoded) = self.encode_envelope(event) else {
            return;
        };
        let Ok(mut guard) = self.inner.lock() else {
            return;
        };
        let drop_id = match guard.monitors.get(machine_id) {
            Some(entry) if entry.tx.try_send(encoded).is_err() => Some(entry.id),
            _ => None,
        };
        if let Some(pid) = drop_id {
            guard.monitors.remove(machine_id);
            guard.monitor_owner.remove(&pid);
        }
    }

    fn disconnect_monitor(&self, machine_id: &str) {
        let cleared = {
            let Ok(mut guard) = self.inner.lock() else {
                return;
            };
            if let Some(entry) = guard.monitors.remove(machine_id) {
                guard.monitor_owner.remove(&entry.id);
                guard.clients.remove(&entry.id);
            }
            guard
                .mcp_live_in_flight
                .remove(machine_id)
                .is_some_and(|m| !m.is_empty())
        };
        if cleared {
            let _ = self.broadcast_mcp_live_snapshot(machine_id, Vec::new());
        }
    }

    fn close_all(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.clients.clear();
            guard.monitors.clear();
            guard.monitor_owner.clear();
            guard.mcp_live_watchers.clear();
            guard.mcp_live_owner.clear();
            guard.mcp_live_in_flight.clear();
        }
    }
}

#[cfg(test)]
mod tests {
    use core_types::ws::{MachineDeletedPayload, WsEvent};

    use super::{WsHub, WS_PEER_CHANNEL_CAPACITY};
    use crate::RealtimeHub;

    #[test]
    fn slow_client_is_evicted_when_bounded_queue_fills() {
        let hub = WsHub::new();
        let (_slow_id, _slow_rx) = hub.register_client();
        let (_fast_id, mut fast_rx) = hub.register_client();
        assert_eq!(hub.client_count(), 2);

        for i in 0..=WS_PEER_CHANNEL_CAPACITY {
            let ev = hub.wrap_event(WsEvent::MachineDeleted(MachineDeletedPayload {
                machine_id: format!("m-{i}"),
                at_ms: 1_765_719_590_000,
            }));
            hub.broadcast(ev);
            assert!(fast_rx.try_recv().is_ok());
        }
        // 未消费的慢客户端在队列满后被驱逐，健康客户端不受影响
        assert_eq!(hub.client_count(), 1);
    }
}
