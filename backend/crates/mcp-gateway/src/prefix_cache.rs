use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use bytes::Bytes;
use core_types::mcp::{McpActiveSession, McpLinkConfidence, MCP_DEFAULT_SESSION_IDLE_MINUTES};
use foldhash::{HashMap, HashMapExt, HashSet, HashSetExt};
use rand::rngs::OsRng;
use rand::RngCore;
use tokio::sync::mpsc;

use crate::effective::EffectiveConfig;
use crate::routing::{build_session_view, SessionView, UpstreamCatalog};
use crate::session_linker::SessionLinkResult;
use crate::tokens::{now_epoch_ms, resolve_client_identity, resolve_client_visibility_id};

pub const STREAM_DISCONNECT_GRACE: Duration = Duration::from_secs(15);
pub const SAME_PID_RECONNECT_GRACE: Duration = Duration::from_secs(10);
pub const SESSION_NOTIFY_QUEUE_CAPACITY: usize = 64;

#[derive(Debug, Clone, Default)]
pub struct SessionInitParams {
    pub client_name: String,
    pub client_kind: Option<String>,
    pub bound_agent: Option<String>,
    pub token_name: Option<String>,
    pub token_suffix: Option<String>,
    pub color: Option<String>,
    pub auto_mode: bool,
    pub project_id: String,
    pub peer_pid: u32,
    pub peer_ancestors: Vec<u32>,
    pub initial_link: SessionLinkResult,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RecomputeResult {
    pub synced_sessions: usize,
    pub active_sessions: usize,
    pub pending_sync_sessions: usize,
    pub config_version: i64,
}

#[derive(Debug)]
struct GatewaySessionInner {
    client_name: String,
    client_kind: Option<String>,
    bound_agent: Option<String>,
    token_name: Option<String>,
    token_suffix: Option<String>,
    color: Option<String>,
    auto_mode: bool,
    project_id: String,
    peer_pid: u32,
    peer_ancestors: Vec<u32>,
    agent_session_id: Option<String>,
    agent_session_name: Option<String>,
    agent_session_state: Option<String>,
    agent_slug: Option<String>,
    agent_session_cwd: Option<String>,
    link_confidence: Option<McpLinkConfidence>,
    view: Arc<SessionView>,
    view_epoch: u64,
    has_pending_tool_update: bool,
    config_version: i64,
    connected_at_ms: i64,
    last_active_at_ms: i64,
    last_active_instant: Instant,
    has_opened_stream: bool,
    active_streams: usize,
    stream_disconnected_at: Option<Instant>,
    closed: bool,
    /// 有界 SSE 推送通道（满时非阻塞丢弃，避免慢客户端阻塞工具调用主路径）。
    notify_senders: Vec<mpsc::Sender<Bytes>>,
}

/// 单个已连接的下游 MCP 会话运行态及其冻结/热同步前缀缓存视图。
#[derive(Debug)]
pub struct GatewaySession {
    pub id: String,
    in_flight_calls: AtomicUsize,
    inner: Mutex<GatewaySessionInner>,
}

impl GatewaySession {
    pub fn visibility_id(&self) -> String {
        let Ok(g) = self.inner.lock() else {
            return String::from("unknown");
        };
        resolve_client_visibility_id(
            g.client_kind.as_deref(),
            g.bound_agent.as_deref(),
            g.token_name.as_deref(),
            Some(g.client_name.as_str()),
        )
    }

    pub fn display_identity(&self) -> String {
        let Ok(g) = self.inner.lock() else {
            return String::from("default");
        };
        resolve_client_identity(
            g.bound_agent.as_deref(),
            g.token_name.as_deref(),
            Some(g.client_name.as_str()),
        )
    }

    pub fn touch(&self) {
        if let Ok(mut g) = self.inner.lock() {
            g.last_active_at_ms = now_epoch_ms();
            g.last_active_instant = Instant::now();
        }
    }

    pub fn snapshot_view(&self) -> Option<(Arc<SessionView>, bool, String, String, String)> {
        let g = self.inner.lock().ok()?;
        let vis = resolve_client_visibility_id(
            g.client_kind.as_deref(),
            g.bound_agent.as_deref(),
            g.token_name.as_deref(),
            Some(g.client_name.as_str()),
        );
        let disp = resolve_client_identity(
            g.bound_agent.as_deref(),
            g.token_name.as_deref(),
            Some(g.client_name.as_str()),
        );
        Some((
            Arc::clone(&g.view),
            g.auto_mode,
            g.project_id.clone(),
            vis,
            disp,
        ))
    }

    pub fn inc_in_flight(&self) {
        self.in_flight_calls.fetch_add(1, Ordering::AcqRel);
    }

    pub fn dec_in_flight(&self) {
        self.in_flight_calls.fetch_sub(1, Ordering::AcqRel);
    }

    pub fn in_flight(&self) -> usize {
        self.in_flight_calls.load(Ordering::Acquire)
    }

    pub fn set_peer_pid(&self, pid: u32, ancestors: &[u32]) {
        if pid <= 1 && ancestors.is_empty() {
            return;
        }
        if let Ok(mut g) = self.inner.lock() {
            if pid > 1 {
                g.peer_pid = pid;
            }
            if !ancestors.is_empty() {
                g.peer_ancestors = ancestors.to_vec();
            }
        }
    }

    pub fn peer_pid_info(&self) -> (u32, Vec<u32>) {
        let Ok(g) = self.inner.lock() else {
            return (0, Vec::new());
        };
        (g.peer_pid, g.peer_ancestors.clone())
    }

    pub fn agent_session_cwd(&self) -> String {
        let Ok(g) = self.inner.lock() else {
            return String::new();
        };
        g.agent_session_cwd.clone().unwrap_or_default()
    }

    pub fn set_agent_session_link(&self, link: &SessionLinkResult) -> bool {
        if !link.is_linked() {
            return false;
        }
        let Ok(mut g) = self.inner.lock() else {
            return false;
        };
        let next_id = Some(link.session_id.clone());
        let next_name = (!link.name.is_empty()).then(|| link.name.clone());
        let next_state = (!link.state.is_empty()).then(|| link.state.clone());
        let next_agent = (!link.agent.is_empty()).then(|| link.agent.clone());
        let next_cwd = (!link.cwd.is_empty()).then(|| link.cwd.clone());
        let changed = g.agent_session_id != next_id
            || g.agent_session_name != next_name
            || g.agent_session_state != next_state
            || g.agent_slug != next_agent
            || g.agent_session_cwd != next_cwd
            || g.link_confidence != link.confidence;
        g.agent_session_id = next_id;
        g.agent_session_name = next_name;
        g.agent_session_state = next_state;
        g.agent_slug = next_agent;
        g.agent_session_cwd = next_cwd;
        g.link_confidence = link.confidence;
        changed
    }

    pub fn open_sse_stream(&self) -> Option<mpsc::Receiver<Bytes>> {
        let mut g = self.inner.lock().ok()?;
        if g.closed {
            return None;
        }
        let (tx, rx) = mpsc::channel(SESSION_NOTIFY_QUEUE_CAPACITY);
        g.notify_senders.push(tx);
        g.has_opened_stream = true;
        g.active_streams += 1;
        g.stream_disconnected_at = None;
        g.last_active_at_ms = now_epoch_ms();
        g.last_active_instant = Instant::now();
        Some(rx)
    }

    pub fn close_sse_stream(&self) {
        if let Ok(mut g) = self.inner.lock() {
            g.notify_senders.retain(|tx| !tx.is_closed());
            if g.active_streams > 0 {
                g.active_streams -= 1;
                if g.active_streams == 0 {
                    g.stream_disconnected_at = Some(Instant::now());
                }
            }
        }
    }

    pub fn enqueue_notification(&self, payload: Bytes) {
        if let Ok(mut g) = self.inner.lock() {
            if g.closed {
                return;
            }
            g.notify_senders.retain(|tx| !tx.is_closed());
            for tx in &g.notify_senders {
                if let Err(_full_or_closed) = tx.try_send(payload.clone()) {
                    // 慢消费端通道满时不阻塞调用主路径
                }
            }
        }
    }

    pub fn close(&self) {
        if let Ok(mut g) = self.inner.lock() {
            g.closed = true;
            g.notify_senders.clear();
        }
    }

    pub fn to_active_session_dto(&self) -> Option<McpActiveSession> {
        let g = self.inner.lock().ok()?;
        if g.closed {
            return None;
        }
        Some(McpActiveSession {
            session_id: self.id.clone(),
            client_name: resolve_client_identity(
                g.bound_agent.as_deref(),
                g.token_name.as_deref(),
                Some(g.client_name.as_str()),
            ),
            client_kind: g.client_kind.clone(),
            token_name: g.token_name.clone(),
            token_suffix: g.token_suffix.clone(),
            color: g.color.clone(),
            project_id: (!g.project_id.is_empty()).then(|| g.project_id.clone()),
            auto_mode: g.auto_mode,
            pending_sync: g.has_pending_tool_update,
            config_version: g.config_version,
            in_flight_calls: self.in_flight(),
            tool_count: g.view.tools.len(),
            connected_at_ms: g.connected_at_ms,
            last_active_at_ms: g.last_active_at_ms,
            agent_session_id: g.agent_session_id.clone(),
            agent_session_name: g.agent_session_name.clone(),
            agent_session_state: g.agent_session_state.clone(),
            agent_slug: g.agent_slug.clone(),
            agent_session_cwd: g.agent_session_cwd.clone(),
            link_confidence: g.link_confidence,
        })
    }

    pub fn has_pending_tool_update(&self) -> bool {
        self.inner
            .lock()
            .map(|g| g.has_pending_tool_update)
            .unwrap_or(false)
    }
}

/// 管理所有活跃 MCP 客户端会话，实现 3 阶段无锁 epoch 前缀缓存保护状态机。
#[derive(Debug, Default)]
pub struct SessionStore {
    sessions: RwLock<HashMap<String, Arc<GatewaySession>>>,
    closed_ids: RwLock<HashSet<String>>,
    view_epoch: AtomicU64,
}

impl SessionStore {
    pub fn new() -> Self {
        Self {
            sessions: RwLock::new(HashMap::with_capacity(16)),
            closed_ids: RwLock::new(HashSet::with_capacity(32)),
            view_epoch: AtomicU64::new(0),
        }
    }

    fn next_epoch(&self) -> u64 {
        self.view_epoch.fetch_add(1, Ordering::AcqRel) + 1
    }

    fn generate_session_id() -> String {
        let mut raw = [0_u8; 16];
        OsRng.fill_bytes(&mut raw);
        format!("sess_{}", hex::encode(raw))
    }

    pub fn register_initialized_session(
        &self,
        cfg: &EffectiveConfig,
        catalogs: &BTreeMap<String, UpstreamCatalog>,
        call_counts: &HashMap<String, usize>,
        params: SessionInitParams,
    ) -> Arc<GatewaySession> {
        let vis = resolve_client_visibility_id(
            params.client_kind.as_deref(),
            params.bound_agent.as_deref(),
            params.token_name.as_deref(),
            Some(params.client_name.as_str()),
        );
        let epoch = self.next_epoch();
        let view = Arc::new(build_session_view(
            cfg,
            catalogs,
            call_counts,
            params.auto_mode,
            &params.project_id,
            &vis,
            None,
        ));
        let now_ms = now_epoch_ms();
        let now_inst = Instant::now();
        let id = Self::generate_session_id();

        let sess = Arc::new(GatewaySession {
            id: id.clone(),
            in_flight_calls: AtomicUsize::new(0),
            inner: Mutex::new(GatewaySessionInner {
                client_name: params.client_name.clone(),
                client_kind: params.client_kind.clone(),
                bound_agent: params.bound_agent.clone(),
                token_name: params.token_name.clone(),
                token_suffix: params.token_suffix.clone(),
                color: params.color.clone(),
                auto_mode: params.auto_mode,
                project_id: params.project_id.clone(),
                peer_pid: params.peer_pid,
                peer_ancestors: params.peer_ancestors.clone(),
                agent_session_id: params
                    .initial_link
                    .is_linked()
                    .then(|| params.initial_link.session_id.clone()),
                agent_session_name: (!params.initial_link.name.is_empty())
                    .then(|| params.initial_link.name.clone()),
                agent_session_state: (!params.initial_link.state.is_empty())
                    .then(|| params.initial_link.state.clone()),
                agent_slug: (!params.initial_link.agent.is_empty())
                    .then(|| params.initial_link.agent.clone()),
                agent_session_cwd: (!params.initial_link.cwd.is_empty())
                    .then(|| params.initial_link.cwd.clone()),
                link_confidence: params.initial_link.confidence,
                config_version: view.config_version,
                view,
                view_epoch: epoch,
                has_pending_tool_update: false,
                connected_at_ms: now_ms,
                last_active_at_ms: now_ms,
                last_active_instant: now_inst,
                has_opened_stream: false,
                active_streams: 0,
                stream_disconnected_at: None,
                closed: false,
                notify_senders: Vec::new(),
            }),
        });

        let mut superseded = Vec::new();
        if let Ok(mut guard) = self.sessions.write() {
            if params.peer_pid > 1 {
                for (old_id, old_sess) in guard.iter() {
                    if old_sess.in_flight() > 0 {
                        continue;
                    }
                    if let Ok(og) = old_sess.inner.lock() {
                        let is_stale_dup = !og.closed
                            && og.peer_pid == params.peer_pid
                            && og.active_streams == 0
                            && og.client_name == params.client_name
                            && og.client_kind == params.client_kind
                            && og.token_name == params.token_name
                            && og.project_id == params.project_id
                            && og.auto_mode == params.auto_mode
                            && now_inst.saturating_duration_since(og.last_active_instant)
                                >= SAME_PID_RECONNECT_GRACE;
                        if is_stale_dup {
                            superseded.push(old_id.clone());
                        }
                    }
                }
            }
            guard.insert(id, Arc::clone(&sess));
        }

        for old_id in superseded {
            self.close_session(&old_id);
        }
        sess
    }

    pub fn get(&self, session_id: &str) -> Option<Arc<GatewaySession>> {
        if session_id.is_empty() {
            return None;
        }
        self.sessions
            .read()
            .ok()
            .and_then(|g| g.get(session_id).cloned())
    }

    pub fn is_closed(&self, session_id: &str) -> bool {
        if session_id.is_empty() {
            return false;
        }
        self.closed_ids
            .read()
            .ok()
            .is_some_and(|g| g.contains(session_id))
    }

    pub fn close_session(&self, session_id: &str) -> bool {
        let removed = self
            .sessions
            .write()
            .ok()
            .and_then(|mut g| g.remove(session_id));
        let Some(sess) = removed else {
            return false;
        };
        if let Ok(mut cg) = self.closed_ids.write() {
            if cg.len() >= 1024 {
                cg.clear();
            }
            cg.insert(session_id.to_owned());
        }
        sess.close();
        true
    }

    pub fn close_all(&self) {
        let ids: Vec<String> = self
            .sessions
            .read()
            .map(|g| g.keys().cloned().collect())
            .unwrap_or_default();
        for id in ids {
            self.close_session(&id);
        }
    }

    /// 自动路由模式下立即切换或卸载活跃项目，绕过冻结并推送 `notifications/tools/list_changed`。
    pub fn switch_auto_session_project(
        &self,
        cfg: &EffectiveConfig,
        catalogs: &BTreeMap<String, UpstreamCatalog>,
        call_counts: &HashMap<String, usize>,
        session_id: &str,
        target_project: &str,
    ) -> Option<Arc<SessionView>> {
        let sess = self.get(session_id)?;
        let epoch = self.next_epoch();
        let (vis, prev_frozen) = {
            let g = sess.inner.lock().ok()?;
            if !g.auto_mode || g.closed {
                return None;
            }
            let vis = resolve_client_visibility_id(
                g.client_kind.as_deref(),
                g.bound_agent.as_deref(),
                g.token_name.as_deref(),
                Some(g.client_name.as_str()),
            );
            (vis, g.view.frozen_index.clone())
        };

        let new_view = Arc::new(build_session_view(
            cfg,
            catalogs,
            call_counts,
            true,
            target_project,
            &vis,
            Some(&prev_frozen),
        ));

        {
            let mut g = sess.inner.lock().ok()?;
            if g.closed {
                return None;
            }
            g.project_id = target_project.to_owned();
            g.view = Arc::clone(&new_view);
            g.view_epoch = epoch;
            g.config_version = new_view.config_version;
            g.has_pending_tool_update = false;
            g.last_active_at_ms = now_epoch_ms();
            g.last_active_instant = Instant::now();
        }

        send_tools_list_changed(&sess);
        Some(new_view)
    }

    /// 3 阶段无锁 epoch 重算：
    /// 阶段 1 短读锁采集会话参数；阶段 2 无锁按参数去重构建新视图；阶段 3 短锁写回并在冻结模式下保留旧视图且标记 `has_pending_tool_update`。
    pub fn recompute_views(
        &self,
        cfg: &EffectiveConfig,
        catalogs: &BTreeMap<String, UpstreamCatalog>,
        call_counts: &HashMap<String, usize>,
        force_sync: bool,
        target_session_ids: Option<&[String]>,
    ) -> RecomputeResult {
        struct Input {
            session_id: String,
            auto_mode: bool,
            orig_project: String,
            eff_project: String,
            project_fell_back: bool,
            client_name: String,
            client_kind: Option<String>,
            bound_agent: Option<String>,
            token_name: Option<String>,
            visibility_id: String,
            prev_view: Arc<SessionView>,
        }

        #[derive(Hash, PartialEq, Eq)]
        struct ViewCacheKey {
            auto_mode: bool,
            project: String,
            visibility_id: String,
            frozen_fp: String,
        }

        let recompute_epoch = self.next_epoch();
        let target_filter: Option<HashSet<&str>> = target_session_ids.map(|ids| {
            ids.iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .collect()
        });

        // 阶段 1：短读锁收集所有目标会话参数
        let mut inputs = Vec::new();
        if let Ok(guard) = self.sessions.read() {
            for (id, sess) in guard.iter() {
                if let Some(ref filter) = target_filter {
                    if !filter.contains(id.as_str()) {
                        continue;
                    }
                }
                if let Ok(sg) = sess.inner.lock() {
                    if sg.closed {
                        continue;
                    }
                    let orig_proj = sg.project_id.clone();
                    let (eff_proj, fell_back) =
                        if sg.auto_mode && !orig_proj.is_empty() && !cfg.has_project(&orig_proj) {
                            (String::new(), true)
                        } else {
                            (orig_proj.clone(), false)
                        };
                    let vis = resolve_client_visibility_id(
                        sg.client_kind.as_deref(),
                        sg.bound_agent.as_deref(),
                        sg.token_name.as_deref(),
                        Some(sg.client_name.as_str()),
                    );
                    inputs.push(Input {
                        session_id: id.clone(),
                        auto_mode: sg.auto_mode,
                        orig_project: orig_proj,
                        eff_project: eff_proj,
                        project_fell_back: fell_back,
                        client_name: sg.client_name.clone(),
                        client_kind: sg.client_kind.clone(),
                        bound_agent: sg.bound_agent.clone(),
                        token_name: sg.token_name.clone(),
                        visibility_id: vis,
                        prev_view: Arc::clone(&sg.view),
                    });
                }
            }
        }

        // 阶段 2：无锁去重构建新视图
        let mut built_cache: HashMap<ViewCacheKey, Arc<SessionView>> =
            HashMap::with_capacity(inputs.len());
        let mut updates: Vec<(Input, Arc<SessionView>, bool)> = Vec::with_capacity(inputs.len());
        for inp in inputs {
            let ck = ViewCacheKey {
                auto_mode: inp.auto_mode,
                project: inp.eff_project.clone(),
                visibility_id: inp.visibility_id.clone(),
                frozen_fp: inp.prev_view.frozen_index.structure_fp.clone(),
            };
            let new_view = if let Some(cached) = built_cache.get(&ck) {
                Arc::clone(cached)
            } else {
                let built = Arc::new(build_session_view(
                    cfg,
                    catalogs,
                    call_counts,
                    inp.auto_mode,
                    &inp.eff_project,
                    &inp.visibility_id,
                    Some(&inp.prev_view.frozen_index),
                ));
                built_cache.insert(ck, Arc::clone(&built));
                built
            };
            let changed = inp.prev_view.raw_tools_json != new_view.raw_tools_json;
            updates.push((inp, new_view, changed));
        }

        // 阶段 3：短锁写回（校验 epoch 与参数漂移）
        let freeze_tools = !force_sync && cfg.settings.freeze_session_tools;
        let mut synced_count = 0_usize;
        let mut notify_sessions: Vec<Arc<GatewaySession>> = Vec::new();
        let mut active_sessions = 0_usize;
        let mut pending_sync_sessions = 0_usize;

        if let Ok(guard) = self.sessions.read() {
            for (inp, new_view, changed) in updates {
                let Some(sess) = guard.get(&inp.session_id) else {
                    continue;
                };
                if let Ok(mut sg) = sess.inner.lock() {
                    if sg.closed || sg.view_epoch > recompute_epoch {
                        continue;
                    }
                    if sg.auto_mode != inp.auto_mode
                        || sg.project_id != inp.orig_project
                        || sg.client_name != inp.client_name
                        || sg.client_kind != inp.client_kind
                        || sg.bound_agent != inp.bound_agent
                        || sg.token_name != inp.token_name
                    {
                        continue;
                    }
                    if inp.project_fell_back {
                        sg.project_id.clear();
                    }
                    if freeze_tools {
                        sg.view_epoch = recompute_epoch;
                        sg.has_pending_tool_update = changed || inp.project_fell_back;
                    } else {
                        let was_pending = sg.has_pending_tool_update;
                        sg.view = new_view;
                        sg.view_epoch = recompute_epoch;
                        sg.config_version = sg.view.config_version;
                        sg.has_pending_tool_update = false;
                        if changed || (force_sync && was_pending) {
                            synced_count += 1;
                            notify_sessions.push(Arc::clone(sess));
                        }
                    }
                }
            }
            active_sessions = guard.len();
            for sess in guard.values() {
                if sess.has_pending_tool_update() {
                    pending_sync_sessions += 1;
                }
            }
        }

        for sess in notify_sessions {
            send_tools_list_changed(&sess);
        }

        RecomputeResult {
            synced_sessions: synced_count,
            active_sessions,
            pending_sync_sessions,
            config_version: cfg.version,
        }
    }

    pub fn reap_expired(
        &self,
        session_idle_minutes: u32,
        is_pid_alive_fn: impl Fn(u32) -> bool,
    ) -> Vec<String> {
        let idle_mins = if session_idle_minutes > 0 {
            session_idle_minutes
        } else {
            MCP_DEFAULT_SESSION_IDLE_MINUTES
        };
        let idle_limit = Duration::from_secs(u64::from(idle_mins) * 60);
        let now = Instant::now();
        let mut expired = Vec::new();

        if let Ok(guard) = self.sessions.read() {
            for (id, sess) in guard.iter() {
                if sess.in_flight() > 0 {
                    continue;
                }
                if let Ok(sg) = sess.inner.lock() {
                    let is_exp = if sg.peer_pid > 1 && !is_pid_alive_fn(sg.peer_pid) {
                        true
                    } else if sg.has_opened_stream {
                        sg.active_streams == 0
                            && sg.stream_disconnected_at.is_some_and(|at| {
                                now.saturating_duration_since(at) >= STREAM_DISCONNECT_GRACE
                            })
                    } else {
                        now.saturating_duration_since(sg.last_active_instant) >= idle_limit
                    };
                    if is_exp {
                        expired.push(id.clone());
                    }
                }
            }
        }

        for id in &expired {
            self.close_session(id);
        }
        expired
    }

    pub fn active_sessions_dto(&self) -> Vec<McpActiveSession> {
        let mut out = Vec::new();
        if let Ok(guard) = self.sessions.read() {
            for sess in guard.values() {
                if let Some(dto) = sess.to_active_session_dto() {
                    out.push(dto);
                }
            }
        }
        out.sort_unstable_by(|a, b| a.session_id.cmp(&b.session_id));
        out
    }

    pub fn counts(&self) -> (usize, usize) {
        let Ok(guard) = self.sessions.read() else {
            return (0, 0);
        };
        let active = guard.len();
        let pending = guard
            .values()
            .filter(|s| s.has_pending_tool_update())
            .count();
        (active, pending)
    }
}

pub fn send_tools_list_changed(sess: &GatewaySession) {
    let notif = serde_json::json!({
        "jsonrpc": "2.0",
        "method": "notifications/tools/list_changed",
        "params": {}
    });
    if let Ok(encoded) = serde_json::to_vec(&notif) {
        sess.enqueue_notification(Bytes::from(encoded));
    }
}

pub fn send_progress_notification(
    sess: &GatewaySession,
    progress_token: serde_json::Value,
    progress: f64,
    total: Option<f64>,
    message: Option<&str>,
) {
    let mut params = serde_json::Map::new();
    params.insert(String::from("progressToken"), progress_token);
    params.insert(String::from("progress"), serde_json::json!(progress));
    if let Some(t) = total {
        params.insert(String::from("total"), serde_json::json!(t));
    }
    if let Some(m) = message {
        params.insert(String::from("message"), serde_json::Value::String(m.to_owned()));
    }
    let notif = serde_json::json!({
        "jsonrpc": "2.0",
        "method": "notifications/progress",
        "params": serde_json::Value::Object(params),
    });
    if let Ok(encoded) = serde_json::to_vec(&notif) {
        sess.enqueue_notification(Bytes::from(encoded));
    }
}
