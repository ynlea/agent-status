use std::collections::VecDeque;
use std::convert::Infallible;
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use axum::extract::{ConnectInfo, Query, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use core_types::mcp::{
    McpCallDetail, McpCallStatus, McpCallSummary, McpConfigSyncEnvelope, McpEntryToken,
    McpGatewayReportRequest, McpGatewayState, McpLiveCallEvent, McpLiveCallPhase,
    McpMachineSummary, McpUpstreamStatus, MCP_META_TOOL_CALL_TOOL, MCP_META_TOOL_USE_PROJECT,
    MCP_SCOPE_GLOBAL,
};
use foldhash::{HashMap, HashMapExt};
use futures_util::Stream;
use rand::rngs::OsRng;
use rand::RngCore;
use serde::Deserialize;
use sys::peer_pid::{OsPeerCredResolver, PeerCredResolver};
use tokio::net::TcpListener;
use tokio::sync::{broadcast, oneshot, Mutex as AsyncMutex};
use url::Url;

use crate::clients::presets::ClientEnv;
use crate::clients::scanner::detect_clients;
use crate::effective::{resolve_effective_config, EffectiveConfig};
use crate::memory::ProcessMemoryTracker;
use crate::naming::{
    canonicalize_json_value, format_scoped_prompt_name, format_scoped_resource_uri,
    parse_scoped_prompt_name, parse_scoped_resource_uri,
};
use crate::pool::{DefaultUpstreamClientFactory, ProbeScheduler, UpstreamClientFactory, UpstreamPool};
use crate::prefix_cache::{GatewaySession, RecomputeResult, SessionInitParams, SessionStore};
use crate::redact::Redactor;
use crate::routing::{
    build_session_view, diagnose_blocked_tool, find_renamed_tool_in_view,
    format_use_project_response, resolve_tool_in_mapping, resolve_visible_upstreams,
    validate_tool_target_live, SessionView, ToolRouteTarget,
};
use crate::session_linker::{
    extract_paths_from_tool_args, match_agent_session, normalize_fs_path_for_match,
    read_process_cwd, AgentSessionCandidate, SessionLinkRequest, SessionLinkResult,
};
use crate::tokens::{
    load_or_create_fallback_token, match_entry_token, now_epoch_ms, resolve_client_identity,
    resolve_client_visibility_id, CompiledEntryToken,
};
use crate::transport::{ServiceLogStore, MCP_SESSION_ID_HEADER};
use crate::{BoxFuture, McpGatewayController, McpGatewayError};

const CALL_DETAIL_RING_CAPACITY: usize = 500;
const PENDING_REPORT_CALLS_CAP: usize = 1000;
const LIVE_EVENT_CHANNEL_CAPACITY: usize = 128;
const MCP_PROTOCOL_VERSION: &str = "2025-03-26";

/// 本地活跃编程代理会话提供器接口（用于 5 级 Peer-PID 会话关联）。
pub trait AgentSessionProvider: Send + Sync {
    fn snapshot_candidates(&self) -> Vec<AgentSessionCandidate>;
}

/// 可选本地客户端进程 CWD 解析器（便于单测确定性注入）。
pub trait ProcessCwdResolver: Send + Sync {
    fn resolve_cwd(&self, pid: u32) -> Option<String>;
}

#[derive(Debug, Default)]
pub struct OsProcessCwdResolver;

impl ProcessCwdResolver for OsProcessCwdResolver {
    fn resolve_cwd(&self, pid: u32) -> Option<String> {
        read_process_cwd(pid)
    }
}

/// 网关调用遥测存储：维护有界本地脱敏调用明细环、待上报摘要队列与实时订阅广播。
#[derive(Debug)]
pub struct CallTelemetryStore {
    details: Mutex<VecDeque<McpCallDetail>>,
    pending_report: Mutex<VecDeque<McpCallSummary>>,
    tool_counts: Mutex<HashMap<String, usize>>,
    live_tx: broadcast::Sender<McpLiveCallEvent>,
    live_watch_active: AtomicBool,
}

impl Default for CallTelemetryStore {
    fn default() -> Self {
        Self::new()
    }
}

impl CallTelemetryStore {
    pub fn new() -> Self {
        let (live_tx, _) = broadcast::channel(LIVE_EVENT_CHANNEL_CAPACITY);
        Self {
            details: Mutex::new(VecDeque::with_capacity(64)),
            pending_report: Mutex::new(VecDeque::with_capacity(64)),
            tool_counts: Mutex::new(HashMap::with_capacity(32)),
            live_tx,
            live_watch_active: AtomicBool::new(false),
        }
    }

    pub fn set_live_watch(&self, active: bool) {
        self.live_watch_active.store(active, Ordering::Release);
    }

    pub fn is_live_watch_active(&self) -> bool {
        self.live_watch_active.load(Ordering::Acquire)
    }

    pub fn subscribe_live(&self) -> broadcast::Receiver<McpLiveCallEvent> {
        self.live_tx.subscribe()
    }

    pub fn emit_live_event(&self, event: McpLiveCallEvent) {
        if !self.is_live_watch_active() {
            return;
        }
        if let Err(_no_receivers) = self.live_tx.send(event) {
            // 当前无活跃订阅者时忽略丢弃
        }
    }

    pub fn record_call(&self, detail: McpCallDetail) {
        let summary = detail.summary.clone();
        if let Some(ref orig) = summary.original_tool_name {
            let key = format!("{}\0{orig}", summary.service_id);
            if let Ok(mut cg) = self.tool_counts.lock() {
                *cg.entry(key).or_insert(0) += 1;
            }
        }
        if let Ok(mut pg) = self.pending_report.lock() {
            if pg.len() >= PENDING_REPORT_CALLS_CAP {
                let _ = pg.pop_front();
            }
            pg.push_back(summary);
        }
        if let Ok(mut dg) = self.details.lock() {
            if dg.len() >= CALL_DETAIL_RING_CAPACITY {
                let _ = dg.pop_front();
            }
            dg.push_back(detail);
        }
    }

    pub fn drain_pending_summaries(&self) -> Vec<McpCallSummary> {
        self.pending_report
            .lock()
            .map(|mut g| g.drain(..).collect())
            .unwrap_or_default()
    }

    pub fn recent_details(&self, limit: usize) -> Vec<McpCallDetail> {
        let Ok(g) = self.details.lock() else {
            return Vec::new();
        };
        let cap = if limit == 0 {
            100
        } else {
            limit.min(CALL_DETAIL_RING_CAPACITY)
        };
        let skip = g.len().saturating_sub(cap);
        g.iter().skip(skip).cloned().collect()
    }

    pub fn recent_tool_counts(&self) -> HashMap<String, usize> {
        self.tool_counts
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }
}

// =========================================================================
// Loopback / Host / Origin 安全守卫（防 DNS 重绑定与跨站 CSRF）
// =========================================================================

pub fn is_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => {
            v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
    }
}

/// 严格校验 `Host` 头（去端口与方括号后仅允许 `localhost` 或回环 IP），阻断 DNS 重绑定攻击。
pub fn is_loopback_host_header(host_header: &str) -> bool {
    let h = host_header.trim();
    if h.is_empty() {
        return false;
    }
    let host_only = strip_host_port(h);
    if host_only.eq_ignore_ascii_case("localhost") {
        return true;
    }
    host_only.parse::<IpAddr>().is_ok_and(is_loopback_ip)
}

fn strip_host_port(raw: &str) -> &str {
    if let Some(rest) = raw.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            return rest.get(..end).unwrap_or("");
        }
        return raw.trim_matches(['[', ']']);
    }
    if raw.matches(':').count() == 1 {
        if let Some((host, _port)) = raw.split_once(':') {
            return host;
        }
    }
    raw
}

/// 严格校验 `Origin` 头：拒绝 `"null"` 与一切非 `http(s)` / 非回环来源，仅放行 `localhost`、回环 IP 与 `tauri.localhost`。
pub fn is_allowed_loopback_origin(origin: &str) -> bool {
    let o = origin.trim();
    if o.is_empty() || o.eq_ignore_ascii_case("null") {
        return false;
    }
    let Ok(u) = Url::parse(o) else {
        return false;
    };
    let scheme = u.scheme();
    if scheme != "http" && scheme != "https" {
        return false;
    }
    let Some(host_raw) = u.host_str() else {
        return false;
    };
    let host = host_raw.trim_matches(['[', ']']).to_ascii_lowercase();
    if host == "localhost" || host == "tauri.localhost" {
        return true;
    }
    host.parse::<IpAddr>().is_ok_and(is_loopback_ip)
}

fn extract_entry_token(headers: &HeaderMap, query_token: Option<&str>) -> String {
    if let Some(auth) = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
    {
        if auth.len() > 7
            && auth
                .get(..7)
                .is_some_and(|p| p.eq_ignore_ascii_case("bearer "))
        {
            return auth.get(7..).unwrap_or("").trim().to_owned();
        }
    }
    if let Some(tok) = headers
        .get("x-mcp-token")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return tok.to_owned();
    }
    query_token
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("")
        .to_owned()
}

// =========================================================================
// McpGatewayRuntime（实现 McpGatewayController + Axum 入站服务器）
// =========================================================================

pub struct GatewayRuntimeOptions {
    pub machine_id: String,
    pub machine_name: Option<String>,
    pub platform: Option<String>,
    pub data_dir: PathBuf,
    pub client_env: ClientEnv,
    pub peer_resolver: Arc<dyn PeerCredResolver>,
    pub cwd_resolver: Arc<dyn ProcessCwdResolver>,
    pub session_provider: Option<Arc<dyn AgentSessionProvider>>,
    pub upstream_factory: Arc<dyn UpstreamClientFactory>,
    pub disable_auto_probe: bool,
}

impl GatewayRuntimeOptions {
    pub fn new(machine_id: impl Into<String>, data_dir: PathBuf) -> Self {
        Self {
            machine_id: machine_id.into(),
            machine_name: None,
            platform: Some(std::env::consts::OS.to_owned()),
            data_dir,
            client_env: ClientEnv::detect(),
            peer_resolver: Arc::new(OsPeerCredResolver::new()),
            cwd_resolver: Arc::new(OsProcessCwdResolver),
            session_provider: None,
            upstream_factory: Arc::new(DefaultUpstreamClientFactory),
            disable_auto_probe: false,
        }
    }
}

struct ListenerHandle {
    shutdown_tx: Option<oneshot::Sender<()>>,
    join_handle: Option<tokio::task::JoinHandle<()>>,
}

/// 单机常驻本地 `MCP` 网关运行时（实现 `McpGatewayController`）。
pub struct McpGatewayRuntime {
    opts: GatewayRuntimeOptions,
    fallback_token: McpEntryToken,
    config: RwLock<Arc<EffectiveConfig>>,
    redactor: RwLock<Arc<Redactor>>,
    state: RwLock<McpGatewayState>,
    last_error: RwLock<Option<String>>,
    draining: AtomicBool,
    in_flight_calls: AtomicUsize,
    sessions: Arc<SessionStore>,
    logs: Arc<ServiceLogStore>,
    pool: Arc<UpstreamPool>,
    prober: Arc<ProbeScheduler>,
    memory: Arc<ProcessMemoryTracker>,
    telemetry: Arc<CallTelemetryStore>,
    listener: AsyncMutex<Option<ListenerHandle>>,
    bound_addr: RwLock<Option<SocketAddr>>,
}

impl McpGatewayRuntime {
    pub fn new(opts: GatewayRuntimeOptions) -> Result<Arc<Self>, McpGatewayError> {
        let token_path = opts.data_dir.join("local_entry_token");
        let fallback_token = load_or_create_fallback_token(Some(&token_path))?;
        let initial_cfg = Arc::new(resolve_effective_config(
            None,
            std::slice::from_ref(&fallback_token),
        ));
        let initial_redactor = Arc::new(Redactor::new(initial_cfg.known_secrets.clone()));
        let logs = Arc::new(ServiceLogStore::new((*initial_redactor).clone()));
        let pool = Arc::new(UpstreamPool::new(
            opts.data_dir.clone(),
            Arc::clone(&opts.upstream_factory),
            Arc::clone(&logs),
        ));
        let prober = Arc::new(ProbeScheduler::new(Arc::clone(&pool)));
        let initial_state = if initial_cfg.enabled {
            McpGatewayState::Running
        } else {
            McpGatewayState::Disabled
        };

        Ok(Arc::new(Self {
            opts,
            fallback_token,
            config: RwLock::new(initial_cfg),
            redactor: RwLock::new(initial_redactor),
            state: RwLock::new(initial_state),
            last_error: RwLock::new(None),
            draining: AtomicBool::new(false),
            in_flight_calls: AtomicUsize::new(0),
            sessions: Arc::new(SessionStore::new()),
            logs,
            pool,
            prober,
            memory: Arc::new(ProcessMemoryTracker::new()),
            telemetry: Arc::new(CallTelemetryStore::new()),
            listener: AsyncMutex::new(None),
            bound_addr: RwLock::new(None),
        }))
    }

    pub fn fallback_entry_token(&self) -> &McpEntryToken {
        &self.fallback_token
    }

    pub fn effective_config(&self) -> Arc<EffectiveConfig> {
        self.config
            .read()
            .map(|g| Arc::clone(&g))
            .unwrap_or_else(|_| {
                Arc::new(resolve_effective_config(
                    None,
                    std::slice::from_ref(&self.fallback_token),
                ))
            })
    }

    pub fn redactor(&self) -> Arc<Redactor> {
        self.redactor
            .read()
            .map(|g| Arc::clone(&g))
            .unwrap_or_else(|_| Arc::new(Redactor::default()))
    }

    pub fn pool(&self) -> &Arc<UpstreamPool> {
        &self.pool
    }

    pub fn sessions(&self) -> &Arc<SessionStore> {
        &self.sessions
    }

    pub fn telemetry(&self) -> &Arc<CallTelemetryStore> {
        &self.telemetry
    }

    pub fn logs(&self) -> &Arc<ServiceLogStore> {
        &self.logs
    }

    pub fn flush_prefix_cache(&self, session_ids: Option<&[String]>) -> RecomputeResult {
        let cfg = self.effective_config();
        let catalogs = self.pool.catalog_snapshot();
        let counts = self.telemetry.recent_tool_counts();
        self.sessions
            .recompute_views(&cfg, &catalogs, &counts, true, session_ids)
    }

    pub fn set_draining(&self, draining: bool) {
        self.draining.store(draining, Ordering::Release);
        if draining {
            if let Ok(mut sg) = self.state.write() {
                *sg = McpGatewayState::Draining;
            }
        }
    }

    pub fn router(self: &Arc<Self>) -> Router {
        Router::new()
            .route("/health", get(handle_health))
            .route(
                "/mcp",
                get(handle_mcp_get)
                    .post(handle_mcp_post)
                    .delete(handle_mcp_delete),
            )
            .route(
                "/mcp/",
                get(handle_mcp_get)
                    .post(handle_mcp_post)
                    .delete(handle_mcp_delete),
            )
            .with_state(Arc::clone(self))
    }

    /// 绑定本机回环地址启动本地 MCP 网关 HTTP/SSE 服务（拒绝一切非回环地址）。
    pub async fn start_listener(
        self: &Arc<Self>,
        bind_addr: SocketAddr,
    ) -> Result<SocketAddr, McpGatewayError> {
        if !is_loopback_ip(bind_addr.ip()) {
            return Err(McpGatewayError::NonLoopbackAddress(bind_addr.to_string()));
        }
        let listener = match TcpListener::bind(bind_addr).await {
            Ok(l) => l,
            Err(err) => {
                if err.kind() == std::io::ErrorKind::AddrInUse {
                    if let Ok(mut sg) = self.state.write() {
                        *sg = McpGatewayState::PortConflict;
                    }
                } else if let Ok(mut sg) = self.state.write() {
                    *sg = McpGatewayState::Error;
                }
                if let Ok(mut eg) = self.last_error.write() {
                    *eg = Some(err.to_string());
                }
                return Err(McpGatewayError::Io(err));
            }
        };
        let local_addr = listener.local_addr()?;
        let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
        let app = self
            .router()
            .into_make_service_with_connect_info::<SocketAddr>();

        let join_handle = tokio::spawn(async move {
            let server = axum::serve(listener, app).with_graceful_shutdown(async {
                if let Err(_canceled) = shutdown_rx.await {
                    // 发送端被直接释放时同样退出监听循环
                }
            });
            if let Err(err) = server.await {
                tracing::warn!(error = %err, "mcp gateway http listener exited with error");
            }
        });

        if let Ok(mut bg) = self.bound_addr.write() {
            *bg = Some(local_addr);
        }
        if let Ok(mut sg) = self.state.write() {
            *sg = McpGatewayState::Running;
        }
        if let Ok(mut eg) = self.last_error.write() {
            *eg = None;
        }

        let mut lg = self.listener.lock().await;
        if let Some(mut prev) = lg.take() {
            if let Some(tx) = prev.shutdown_tx.take() {
                if let Err(_dropped) = tx.send(()) {
                    // 旧监听任务已退出
                }
            }
            if let Some(h) = prev.join_handle.take() {
                h.abort();
            }
        }
        *lg = Some(ListenerHandle {
            shutdown_tx: Some(shutdown_tx),
            join_handle: Some(join_handle),
        });
        Ok(local_addr)
    }

    pub fn build_report_request(&self) -> McpGatewayReportRequest {
        let cfg = self.effective_config();
        let (upstreams, total_memory) = self.pool.runtime_statuses(&cfg, &self.memory);
        let summary = self.machine_summary_with_upstreams(&cfg, &upstreams, total_memory);
        let active_sessions = self.sessions.active_sessions_dto();
        let calls = self.telemetry.drain_pending_summaries();
        let enabled_names: Vec<String> = cfg
            .upstreams
            .values()
            .filter(|ru| ru.def.enabled)
            .map(|ru| ru.def.id.clone())
            .collect();
        let client_statuses = detect_clients(
            &self.opts.client_env,
            &cfg.endpoint_url,
            &cfg.server_key,
            &enabled_names,
        );
        McpGatewayReportRequest {
            machine_id: self.opts.machine_id.clone(),
            machine_name: self.opts.machine_name.clone(),
            platform: self.opts.platform.clone(),
            reported_at_ms: now_epoch_ms(),
            summary,
            upstreams,
            active_sessions,
            calls,
            client_statuses,
        }
    }

    fn machine_summary_with_upstreams(
        &self,
        cfg: &EffectiveConfig,
        upstreams: &[core_types::mcp::McpUpstreamRuntime],
        total_memory_bytes: i64,
    ) -> McpMachineSummary {
        let state = self
            .state
            .read()
            .map(|g| *g)
            .unwrap_or(McpGatewayState::Disabled);
        let (active_sessions, pending_sync_sessions) = self.sessions.counts();
        let mut running_upstreams = 0_usize;
        let mut sleeping_upstreams = 0_usize;
        let mut failed_upstreams = 0_usize;
        let mut total_tools = 0_usize;
        let mut exposed_tools = 0_usize;
        let mut estimated_tokens = 0_usize;

        for up in upstreams {
            match up.status {
                McpUpstreamStatus::Running => running_upstreams += 1,
                McpUpstreamStatus::Sleeping | McpUpstreamStatus::Ready => sleeping_upstreams += 1,
                McpUpstreamStatus::Failed | McpUpstreamStatus::Exited => failed_upstreams += 1,
                _ => {}
            }
            total_tools += up.total_tools;
            exposed_tools += up.exposed_tools;
            estimated_tokens += up.estimated_tokens;
        }

        let listen_addr = self
            .bound_addr
            .read()
            .ok()
            .and_then(|g| g.map(|a| a.to_string()))
            .unwrap_or_else(|| cfg.listen_addr.clone());
        let endpoint_url = format!("http://{listen_addr}/mcp");
        let last_error = self.last_error.read().ok().and_then(|g| g.clone());

        McpMachineSummary {
            enabled: cfg.enabled,
            state,
            listen_addr: Some(listen_addr),
            endpoint_url: Some(endpoint_url),
            server_key: Some(cfg.server_key.clone()),
            config_version: cfg.version,
            config_hash: (!cfg.config_hash.is_empty()).then(|| cfg.config_hash.clone()),
            pending_sync_sessions,
            active_sessions,
            in_flight_calls: self.in_flight_calls.load(Ordering::Acquire),
            upstream_count: upstreams.len(),
            running_upstreams,
            sleeping_upstreams,
            failed_upstreams,
            total_tools,
            exposed_tools,
            estimated_tokens,
            total_memory_bytes,
            last_error,
            updated_at_ms: now_epoch_ms(),
        }
    }

    fn resolve_agent_session_link(&self, req: &SessionLinkRequest) -> SessionLinkResult {
        let Some(ref provider) = self.opts.session_provider else {
            if !req.explicit_session_id.trim().is_empty() {
                return match_agent_session(req, &[]);
            }
            return SessionLinkResult::default();
        };
        let candidates = provider.snapshot_candidates();
        match_agent_session(req, &candidates)
    }

    /// 5 级自动初始项目挂载：
    /// 1) 显式 `X-Qingya-Cwd` / `initialize.params.cwd` 或显式监控会话 cwd；
    /// 2) 回环连接发起进程自身 OS cwd；
    /// 3) 精确 PID 关联到的监控会话 cwd；
    /// 4) 沿祖先 PID 链回溯 cwd；
    /// 5) 同客户端唯一 `working`（或连接进程无独立 cwd 时的唯一活跃）监控会话 cwd。
    fn resolve_auto_initial_project(
        &self,
        cfg: &EffectiveConfig,
        vis_id: &str,
        explicit_cwd: Option<&str>,
        init_link: &SessionLinkResult,
        peer_pid: u32,
        peer_ancestors: &[u32],
    ) -> String {
        if cfg.project_roots.is_empty() {
            return String::new();
        }
        // 1. 显式 cwd 或显式监控会话 cwd
        if let Some(cwd) = explicit_cwd.map(str::trim).filter(|s| !s.is_empty()) {
            if let Some(pid) = cfg.match_project_by_path(cwd, vis_id, true) {
                return pid;
            }
        }
        if init_link.reason == "explicit" && !init_link.cwd.is_empty() {
            if let Some(pid) = cfg.match_project_by_path(&init_link.cwd, vis_id, true) {
                return pid;
            }
        }
        // 2. Peer PID 自身 cwd
        let peer_cwd = if peer_pid > 1 {
            self.opts.cwd_resolver.resolve_cwd(peer_pid).unwrap_or_default()
        } else {
            String::new()
        };
        if !peer_cwd.is_empty() {
            if let Some(pid) = cfg.match_project_by_path(&peer_cwd, vis_id, true) {
                return pid;
            }
        }
        // 3. 精确 PID 关联会话 cwd
        if init_link.confidence == Some(core_types::mcp::McpLinkConfidence::Exact)
            && !init_link.cwd.is_empty()
        {
            if let Some(pid) = cfg.match_project_by_path(&init_link.cwd, vis_id, true) {
                return pid;
            }
        }
        // 4. 祖先进程链 cwd
        for &anc_pid in peer_ancestors {
            if anc_pid <= 1 || anc_pid == peer_pid {
                continue;
            }
            if let Some(anc_cwd) = self.opts.cwd_resolver.resolve_cwd(anc_pid) {
                if let Some(pid) = cfg.match_project_by_path(&anc_cwd, vis_id, true) {
                    return pid;
                }
            }
        }
        // 5. 同客户端唯一 working / unique_active 会话 cwd
        if !init_link.cwd.is_empty()
            && (init_link.reason == "working"
                || (init_link.reason == "unique_active" && is_generic_process_cwd(&peer_cwd)))
        {
            if let Some(pid) = cfg.match_project_by_path(&init_link.cwd, vis_id, true) {
                return pid;
            }
        }
        String::new()
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "单次工具调用的实时会话关联需要完整配置、会话、元数据与参数上下文"
    )]
    fn resolve_and_update_call_session_link(
        &self,
        cfg: &EffectiveConfig,
        sess: &GatewaySession,
        meta: &RequestMeta,
        active_project: &str,
        vis_id: &str,
        display_client: &str,
        args: &serde_json::Map<String, serde_json::Value>,
    ) -> Option<String> {
        let (mut peer_pid, mut peer_anc) = if self.opts.session_provider.is_some() {
            if let Some(info) = self.opts.peer_resolver.resolve_peer(meta.remote_addr, meta.local_addr) {
                sess.set_peer_pid(info.pid, &info.ancestors);
                (info.pid, info.ancestors)
            } else {
                (0, Vec::new())
            }
        } else {
            (0, Vec::new())
        };
        if peer_pid <= 1 {
            (peer_pid, peer_anc) = sess.peer_pid_info();
        }
        let proj_root = if active_project.is_empty() {
            String::new()
        } else {
            cfg.project_root_for(active_project)
        };
        let link = self.resolve_agent_session_link(&SessionLinkRequest {
            explicit_session_id: meta.explicit_agent_session_id.clone(),
            client_kind: vis_id.to_owned(),
            client_name: display_client.to_owned(),
            project_root: proj_root,
            tool_arg_paths: extract_paths_from_tool_args(args),
            peer_pid,
            peer_ancestors: peer_anc,
        });
        if link.is_linked() {
            let _ = sess.set_agent_session_link(&link);
            Some(link.session_id)
        } else {
            None
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "自动挂载尝试需要配置、会话、项目上下文、工具名与调用参数"
    )]
    fn try_auto_mount_for_tool_call(
        &self,
        cfg: &EffectiveConfig,
        sess: &GatewaySession,
        active_project: &str,
        vis_id: &str,
        raw_tool: &str,
        args: &serde_json::Map<String, serde_json::Value>,
        allow_suffix_match: bool,
    ) -> Result<Option<(String, ToolRouteTarget)>, String> {
        if cfg.project_ids.is_empty() {
            return Ok(None);
        }
        let catalogs = self.pool.catalog_snapshot();
        let counts = self.telemetry.recent_tool_counts();

        let resolve_in_project = |pid: &str| -> Result<Option<ToolRouteTarget>, String> {
            let cand_view = build_session_view(cfg, &catalogs, &counts, false, pid, vis_id, None);
            if !allow_suffix_match {
                return Ok(cand_view.mapping.get(raw_tool).cloned());
            }
            resolve_tool_in_mapping(Some(&cand_view), None, raw_tool, &cfg.server_key)
        };

        // 1. 工具参数携带绝对路径且唯一命中某已注册项目
        let arg_paths = extract_paths_from_tool_args(args);
        if let Some(path_proj) = cfg.match_project_by_paths(&arg_paths, vis_id, true) {
            if path_proj != active_project {
                if let Some(tgt) = resolve_in_project(&path_proj)? {
                    if self
                        .sessions
                        .switch_auto_session_project(cfg, &catalogs, &counts, &sess.id, &path_proj)
                        .is_some()
                    {
                        return Ok(Some((path_proj, tgt)));
                    }
                }
            }
        }

        // 2. 当前未挂载项目时，尝试按已关联监控会话的 cwd 挂载
        if active_project.is_empty() {
            let sess_cwd = sess.agent_session_cwd();
            if let Some(cwd_proj) = cfg.match_project_by_path(&sess_cwd, vis_id, true) {
                if let Some(tgt) = resolve_in_project(&cwd_proj)? {
                    if self
                        .sessions
                        .switch_auto_session_project(cfg, &catalogs, &counts, &sess.id, &cwd_proj)
                        .is_some()
                    {
                        return Ok(Some((cwd_proj, tgt)));
                    }
                }
            }
        }

        // 3. 扫描所有已注册项目，检查该工具是否唯一归属某个项目
        let mut hits: Vec<(String, ToolRouteTarget)> = Vec::new();
        for pid in &cfg.project_ids {
            if pid == active_project {
                continue;
            }
            if resolve_visible_upstreams(cfg, false, pid, vis_id).is_empty() {
                continue;
            }
            if let Ok(Some(tgt)) = resolve_in_project(pid) {
                hits.push((pid.clone(), tgt));
            }
        }
        if hits.is_empty() {
            return Ok(None);
        }
        if active_project.is_empty() {
            if hits.len() == 1 {
                if let Some((pid, tgt)) = hits.into_iter().next() {
                    if self
                        .sessions
                        .switch_auto_session_project(cfg, &catalogs, &counts, &sess.id, &pid)
                        .is_some()
                    {
                        return Ok(Some((pid, tgt)));
                    }
                }
            } else {
                let mut ids: Vec<&str> = hits.iter().map(|(p, _)| p.as_str()).collect();
                ids.sort_unstable();
                return Err(format!(
                    "Tool `{raw_tool}` is available in multiple projects ({}). Call `qingya__use_project` with a target project ID or pass `project` to `qingya__call_tool`.",
                    ids.join(", ")
                ));
            }
        } else if hits.len() == 1 {
            if let Some((pid, _)) = hits.first() {
                return Err(format!(
                    "Tool `{raw_tool}` belongs to project `{pid}` (current active project: `{active_project}`). Call `qingya__use_project({{\"project\": {pid:?}}})` or pass `project: {pid:?}` to `qingya__call_tool`."
                ));
            }
        } else {
            let mut ids: Vec<&str> = hits.iter().map(|(p, _)| p.as_str()).collect();
            ids.sort_unstable();
            return Err(format!(
                "Tool `{raw_tool}` is available in other projects ({}; current active project: `{active_project}`). Call `qingya__use_project` or pass `project` to `qingya__call_tool`.",
                ids.join(", ")
            ));
        }
        Ok(None)
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "记录被拦截调用需要完整的会话、客户端、项目与错误摘要上下文"
    )]
    fn record_blocked_call(
        &self,
        session_id: Option<&str>,
        agent_session_id: Option<&str>,
        token: &CompiledEntryToken,
        client_name: &str,
        project_id: &str,
        tool_name: &str,
        reason: &str,
    ) {
        let now = now_epoch_ms();
        let call_id = generate_call_id();
        let redactor = self.redactor();
        let err_summary = redactor.truncate_error_1kb(reason);
        let summary = McpCallSummary {
            call_id: call_id.clone(),
            machine_id: self.opts.machine_id.clone(),
            machine_name: self.opts.machine_name.clone(),
            session_id: session_id.map(str::to_owned),
            agent_session_id: agent_session_id.map(str::to_owned),
            client_name: (!client_name.is_empty()).then(|| client_name.to_owned()),
            client_kind: token.meta.client_kind.clone(),
            token_name: (!token.meta.name.is_empty()).then(|| token.meta.name.clone()),
            project_id: (!project_id.is_empty()).then(|| project_id.to_owned()),
            upstream_id: String::from("gateway"),
            service_id: String::from("global/gateway"),
            tool_name: tool_name.to_owned(),
            original_tool_name: None,
            status: McpCallStatus::Blocked,
            duration_ms: 0,
            error_summary: Some(err_summary.clone()),
            has_detail: false,
            request_bytes: 0,
            response_bytes: 0,
            occurred_at_ms: now,
        };
        self.telemetry.emit_live_event(McpLiveCallEvent {
            call_id,
            machine_id: self.opts.machine_id.clone(),
            machine_name: self.opts.machine_name.clone(),
            session_id: session_id.map(str::to_owned),
            agent_session_id: agent_session_id.map(str::to_owned),
            client_name: (!client_name.is_empty()).then(|| client_name.to_owned()),
            client_kind: token.meta.client_kind.clone(),
            token_name: (!token.meta.name.is_empty()).then(|| token.meta.name.clone()),
            project_id: (!project_id.is_empty()).then(|| project_id.to_owned()),
            upstream_id: String::from("gateway"),
            service_id: String::from("global/gateway"),
            tool_name: tool_name.to_owned(),
            original_tool_name: None,
            phase: McpLiveCallPhase::Finished,
            status: Some(McpCallStatus::Blocked),
            duration_ms: 0,
            error_summary: Some(err_summary),
            started_at_ms: now,
            at_ms: now,
        });
        self.telemetry.record_call(McpCallDetail {
            summary,
            request_json: None,
            response_json: None,
            request_truncated: false,
            response_truncated: false,
            redacted: true,
        });
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "执行上游工具调用并记录脱敏遥测需要完整会话、路由与权限上下文"
    )]
    async fn execute_upstream_tool_call(
        &self,
        cfg: &EffectiveConfig,
        session_id: &str,
        agent_session_id: Option<&str>,
        token: &CompiledEntryToken,
        display_client: &str,
        vis_id: &str,
        active_project: &str,
        auto_mode: bool,
        target: &ToolRouteTarget,
        args_val: serde_json::Value,
    ) -> serde_json::Value {
        // 即便会话工具列表被冻结，每次调用仍按最新配置实时校验权限与开关边界。
        if let Err(err) =
            validate_tool_target_live(cfg, target, vis_id, active_project, auto_mode)
        {
            let msg = err.to_string();
            self.record_blocked_call(
                Some(session_id),
                agent_session_id,
                token,
                display_client,
                active_project,
                &target.exposed_name,
                &msg,
            );
            return error_tool_result(&msg);
        }

        let Some(ru) = cfg.upstreams.get(&target.service_id) else {
            let msg = format!("upstream {} not found", target.service_id);
            return error_tool_result(&msg);
        };

        let call_id = generate_call_id();
        let started_ms = now_epoch_ms();
        let started_inst = Instant::now();
        let redactor = self.redactor();

        let (req_json, req_bytes, req_trunc) = if cfg.settings.record_call_payloads {
            let (s, b, t) = redactor.prepare_payload_for_storage(&args_val);
            (Some(s), b, t)
        } else {
            (None, 0, false)
        };

        self.telemetry.emit_live_event(McpLiveCallEvent {
            call_id: call_id.clone(),
            machine_id: self.opts.machine_id.clone(),
            machine_name: self.opts.machine_name.clone(),
            session_id: Some(session_id.to_owned()),
            agent_session_id: agent_session_id.map(str::to_owned),
            client_name: Some(display_client.to_owned()),
            client_kind: token.meta.client_kind.clone(),
            token_name: Some(token.meta.name.clone()),
            project_id: (!active_project.is_empty()).then(|| active_project.to_owned()),
            upstream_id: target.upstream_id.clone(),
            service_id: target.service_id.clone(),
            tool_name: target.exposed_name.clone(),
            original_tool_name: Some(target.original_name.clone()),
            phase: McpLiveCallPhase::Started,
            status: None,
            duration_ms: 0,
            error_summary: None,
            started_at_ms: started_ms,
            at_ms: started_ms,
        });

        let proj_ctx = if target.scope == MCP_SCOPE_GLOBAL {
            active_project
        } else {
            target.scope.as_str()
        };

        let call_res = match self
            .pool
            .acquire_instance(cfg, ru, proj_ctx, session_id, vis_id)
            .await
        {
            Ok(inst) => {
                inst.inc_in_flight();
                let res = inst
                    .client
                    .call_tool(&target.original_name, args_val)
                    .await;
                inst.dec_in_flight();
                res
            }
            Err(err) => Err(err),
        };

        let duration_ms =
            i64::try_from(started_inst.elapsed().as_millis()).unwrap_or(i64::MAX);
        let finished_ms = now_epoch_ms();

        let (result_payload, status, error_summary, resp_json, resp_bytes, resp_trunc) =
            match call_res {
                Ok(val) => {
                    let is_err = val
                        .get("isError")
                        .and_then(serde_json::Value::as_bool)
                        .unwrap_or(false);
                    let st = if is_err {
                        McpCallStatus::ToolError
                    } else {
                        McpCallStatus::Ok
                    };
                    let err_msg = if is_err {
                        extract_tool_error_text(&val)
                            .map(|t| redactor.truncate_error_1kb(&t))
                    } else {
                        None
                    };
                    let (rj, rb, rt) = if cfg.settings.record_call_payloads {
                        let (s, b, t) = redactor.prepare_payload_for_storage(&val);
                        (Some(s), b, t)
                    } else {
                        (None, 0, false)
                    };
                    (val, st, err_msg, rj, rb, rt)
                }
                Err(err) => {
                    let scrubbed = redactor.truncate_error_1kb(&err.to_string());
                    (
                        error_tool_result(&scrubbed),
                        McpCallStatus::Failed,
                        Some(scrubbed),
                        None,
                        0,
                        false,
                    )
                }
            };

        let summary = McpCallSummary {
            call_id: call_id.clone(),
            machine_id: self.opts.machine_id.clone(),
            machine_name: self.opts.machine_name.clone(),
            session_id: Some(session_id.to_owned()),
            agent_session_id: agent_session_id.map(str::to_owned),
            client_name: Some(display_client.to_owned()),
            client_kind: token.meta.client_kind.clone(),
            token_name: Some(token.meta.name.clone()),
            project_id: (!active_project.is_empty()).then(|| active_project.to_owned()),
            upstream_id: target.upstream_id.clone(),
            service_id: target.service_id.clone(),
            tool_name: target.exposed_name.clone(),
            original_tool_name: Some(target.original_name.clone()),
            status,
            duration_ms,
            error_summary: error_summary.clone(),
            has_detail: req_json.is_some() || resp_json.is_some(),
            request_bytes: req_bytes,
            response_bytes: resp_bytes,
            occurred_at_ms: started_ms,
        };

        self.telemetry.emit_live_event(McpLiveCallEvent {
            call_id,
            machine_id: self.opts.machine_id.clone(),
            machine_name: self.opts.machine_name.clone(),
            session_id: Some(session_id.to_owned()),
            agent_session_id: agent_session_id.map(str::to_owned),
            client_name: Some(display_client.to_owned()),
            client_kind: token.meta.client_kind.clone(),
            token_name: Some(token.meta.name.clone()),
            project_id: (!active_project.is_empty()).then(|| active_project.to_owned()),
            upstream_id: target.upstream_id.clone(),
            service_id: target.service_id.clone(),
            tool_name: target.exposed_name.clone(),
            original_tool_name: Some(target.original_name.clone()),
            phase: McpLiveCallPhase::Finished,
            status: Some(status),
            duration_ms,
            error_summary,
            started_at_ms: started_ms,
            at_ms: finished_ms,
        });

        self.telemetry.record_call(McpCallDetail {
            summary,
            request_json: req_json,
            response_json: resp_json,
            request_truncated: req_trunc,
            response_truncated: resp_trunc,
            redacted: true,
        });

        result_payload
    }
}

impl McpGatewayController for McpGatewayRuntime {
    fn machine_summary(&self) -> McpMachineSummary {
        let cfg = self.effective_config();
        let (upstreams, total_mem) = self.pool.runtime_statuses(&cfg, &self.memory);
        self.machine_summary_with_upstreams(&cfg, &upstreams, total_mem)
    }

    fn apply_sync_envelope<'a>(
        &'a self,
        envelope: McpConfigSyncEnvelope,
    ) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async move {
            let prev_freeze = self.effective_config().settings.freeze_session_tools;
            let next_cfg = Arc::new(resolve_effective_config(
                Some(&envelope),
                std::slice::from_ref(&self.fallback_token),
            ));
            let next_redactor = Arc::new(Redactor::new(next_cfg.known_secrets.clone()));
            self.logs.update_redactor((*next_redactor).clone());

            if let Ok(mut cg) = self.config.write() {
                *cg = Arc::clone(&next_cfg);
            }
            if let Ok(mut rg) = self.redactor.write() {
                *rg = next_redactor;
            }
            if !self.draining.load(Ordering::Acquire) {
                if let Ok(mut sg) = self.state.write() {
                    *sg = if next_cfg.enabled {
                        McpGatewayState::Running
                    } else {
                        McpGatewayState::Disabled
                    };
                }
            }

            let _ = self.pool.reconcile_config(&next_cfg).await;

            if !self.opts.disable_auto_probe && next_cfg.enabled {
                let _ = self.prober.probe_missing(&next_cfg).await;
            }

            let catalogs = self.pool.catalog_snapshot();
            let counts = self.telemetry.recent_tool_counts();
            let force_sync = prev_freeze && !next_cfg.settings.freeze_session_tools;
            let _ = self
                .sessions
                .recompute_views(&next_cfg, &catalogs, &counts, force_sync, None);

            Ok(())
        })
    }

    fn set_live_watch(&self, active: bool) {
        self.telemetry.set_live_watch(active);
    }

    fn sleep_all<'a>(
        &'a self,
        include_always_on: bool,
    ) -> BoxFuture<'a, Result<usize, McpGatewayError>> {
        Box::pin(async move { Ok(self.pool.sleep_all(include_always_on).await) })
    }

    fn shutdown<'a>(&'a self) -> BoxFuture<'a, Result<(), McpGatewayError>> {
        Box::pin(async move {
            self.set_draining(true);
            let drain_secs = u64::from(self.effective_config().settings.drain_timeout_sec).max(1);
            let deadline = Instant::now() + Duration::from_secs(drain_secs);
            while self.in_flight_calls.load(Ordering::Acquire) > 0 && Instant::now() < deadline {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            self.sessions.close_all();
            let _ = self.pool.sleep_all(true).await;

            let mut lg = self.listener.lock().await;
            if let Some(mut handle) = lg.take() {
                if let Some(tx) = handle.shutdown_tx.take() {
                    if let Err(_dropped) = tx.send(()) {
                        // 监听协程已先退出
                    }
                }
                if let Some(jh) = handle.join_handle.take() {
                    if let Err(_timeout) = tokio::time::timeout(Duration::from_secs(3), jh).await {
                        // 超时后由任务自然回收
                    }
                }
            }
            if let Ok(mut sg) = self.state.write() {
                *sg = McpGatewayState::Disabled;
            }
            Ok(())
        })
    }
}

// =========================================================================
// Axum HTTP / SSE / JSON-RPC 2.0 入站处理器
// =========================================================================

#[derive(Debug, Deserialize, Default)]
struct McpQueryParams {
    #[serde(default)]
    project: Option<String>,
    #[serde(default)]
    token: Option<String>,
    #[serde(default)]
    agent_session_id: Option<String>,
}

#[derive(Debug, Clone)]
struct RequestMeta {
    token: CompiledEntryToken,
    project_id: String,
    auto_mode: bool,
    explicit_agent_session_id: String,
    explicit_cwd: Option<String>,
    remote_addr: SocketAddr,
    local_addr: Option<SocketAddr>,
}

async fn handle_health(
    State(gw): State<Arc<McpGatewayRuntime>>,
    ConnectInfo(remote_addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> Response {
    let host = headers
        .get(axum::http::header::HOST)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if !is_loopback_ip(remote_addr.ip()) || !is_loopback_host_header(host) {
        return (StatusCode::FORBIDDEN, "forbidden: loopback only").into_response();
    }
    let summary = gw.machine_summary();
    axum::Json(serde_json::json!({
        "ok": summary.state == McpGatewayState::Running,
        "state": summary.state,
        "listen_addr": summary.listen_addr,
        "config_version": summary.config_version,
        "active_sessions": summary.active_sessions,
        "in_flight_calls": summary.in_flight_calls,
        "pending_sync_sessions": summary.pending_sync_sessions,
    }))
    .into_response()
}

fn validate_inbound_security(
    gw: &McpGatewayRuntime,
    remote_addr: SocketAddr,
    headers: &HeaderMap,
    query: &McpQueryParams,
) -> Result<(Arc<EffectiveConfig>, RequestMeta), Response> {
    if gw.draining.load(Ordering::Acquire) {
        let mut resp = (StatusCode::SERVICE_UNAVAILABLE, "gateway is draining").into_response();
        resp.headers_mut()
            .insert(axum::http::header::RETRY_AFTER, HeaderValue::from_static("2"));
        return Err(resp);
    }

    if !is_loopback_ip(remote_addr.ip()) {
        return Err((
            StatusCode::FORBIDDEN,
            "forbidden: non-loopback remote address",
        )
            .into_response());
    }

    let host = headers
        .get(axum::http::header::HOST)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if !is_loopback_host_header(host) {
        return Err((StatusCode::FORBIDDEN, "forbidden: invalid Host header").into_response());
    }

    if let Some(origin) = headers
        .get(axum::http::header::ORIGIN)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if !is_allowed_loopback_origin(origin) {
            return Err((StatusCode::FORBIDDEN, "forbidden: invalid Origin header").into_response());
        }
    }

    let cfg = gw.effective_config();
    let cand_tok = extract_entry_token(headers, query.token.as_deref());
    let Some(matched_tok) = match_entry_token(&cfg.entry_tokens, &cand_tok).cloned() else {
        let mut resp = (
            StatusCode::UNAUTHORIZED,
            "unauthorized: invalid or missing entry token",
        )
            .into_response();
        resp.headers_mut().insert(
            axum::http::header::WWW_AUTHENTICATE,
            HeaderValue::from_static(r#"Bearer realm="qingya-mcp-gateway""#),
        );
        return Err(resp);
    };

    let project_id = query
        .project
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .to_owned();
    let auto_mode = project_id.is_empty();

    let explicit_agent_session_id = headers
        .get("x-agent-session-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            query
                .agent_session_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
        .unwrap_or("")
        .to_owned();

    let explicit_cwd = headers
        .get("x-qingya-cwd")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let local_addr = gw.bound_addr.read().ok().and_then(|g| *g);

    Ok((
        cfg,
        RequestMeta {
            token: matched_tok,
            project_id,
            auto_mode,
            explicit_agent_session_id,
            explicit_cwd,
            remote_addr,
            local_addr,
        },
    ))
}

async fn handle_mcp_get(
    State(gw): State<Arc<McpGatewayRuntime>>,
    ConnectInfo(remote_addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Query(query): Query<McpQueryParams>,
) -> Response {
    let (cfg, meta) = match validate_inbound_security(&gw, remote_addr, &headers, &query) {
        Ok(pair) => pair,
        Err(resp) => return resp,
    };
    if !meta.auto_mode && !cfg.has_project(&meta.project_id) {
        return (
            StatusCode::NOT_FOUND,
            axum::Json(jsonrpc_error(
                serde_json::Value::Null,
                -32602,
                &format!("unregistered project: {}", meta.project_id),
            )),
        )
            .into_response();
    }

    let session_id = headers
        .get(MCP_SESSION_ID_HEADER)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .unwrap_or("");
    let Some(sess) = gw.sessions.get(session_id) else {
        let status = if !session_id.is_empty() && gw.sessions.is_closed(session_id) {
            StatusCode::NOT_FOUND
        } else {
            StatusCode::BAD_REQUEST
        };
        return (status, "missing or unknown Mcp-Session-Id").into_response();
    };
    let Some(rx) = sess.open_sse_stream() else {
        return (StatusCode::NOT_FOUND, "session closed").into_response();
    };

    let stream = make_session_sse_stream(sess, rx);
    Sse::new(stream)
        .keep_alive(KeepAlive::new().interval(Duration::from_secs(15)).text("ping"))
        .into_response()
}

fn make_session_sse_stream(
    sess: Arc<GatewaySession>,
    rx: tokio::sync::mpsc::Receiver<bytes::Bytes>,
) -> impl Stream<Item = Result<Event, Infallible>> + Send + 'static {
    struct DropGuard(Arc<GatewaySession>);
    impl Drop for DropGuard {
        fn drop(&mut self) {
            self.0.close_sse_stream();
        }
    }
    let guard = DropGuard(sess);
    futures_util::stream::unfold((rx, guard), |(mut receiver, g)| async move {
        let msg = receiver.recv().await?;
        let text = String::from_utf8_lossy(&msg).into_owned();
        let ev = Event::default().event("message").data(text);
        Some((Ok(ev), (receiver, g)))
    })
}

async fn handle_mcp_delete(
    State(gw): State<Arc<McpGatewayRuntime>>,
    ConnectInfo(remote_addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Query(query): Query<McpQueryParams>,
) -> Response {
    if let Err(resp) = validate_inbound_security(&gw, remote_addr, &headers, &query) {
        return resp;
    }
    let session_id = headers
        .get(MCP_SESSION_ID_HEADER)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .unwrap_or("");
    if session_id.is_empty() {
        return (StatusCode::BAD_REQUEST, "missing Mcp-Session-Id").into_response();
    }
    let _ = gw.sessions.close_session(session_id);
    let _ = gw.pool.close_session_instances(session_id).await;
    StatusCode::NO_CONTENT.into_response()
}

async fn handle_mcp_post(
    State(gw): State<Arc<McpGatewayRuntime>>,
    ConnectInfo(remote_addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Query(query): Query<McpQueryParams>,
    body: bytes::Bytes,
) -> Response {
    let (cfg, meta) = match validate_inbound_security(&gw, remote_addr, &headers, &query) {
        Ok(pair) => pair,
        Err(resp) => return resp,
    };

    if !meta.auto_mode && !cfg.has_project(&meta.project_id) {
        let parsed: Option<serde_json::Value> = serde_json::from_slice(&body).ok();
        let rpc_id = parsed
            .as_ref()
            .and_then(|v| v.get("id"))
            .cloned()
            .unwrap_or(serde_json::Value::Null);
        if parsed
            .as_ref()
            .and_then(|v| v.get("method"))
            .and_then(serde_json::Value::as_str)
            == Some("tools/call")
        {
            let tool = parsed
                .as_ref()
                .and_then(|v| v.get("params"))
                .and_then(|p| p.get("name"))
                .and_then(serde_json::Value::as_str)
                .unwrap_or("");
            gw.record_blocked_call(
                None,
                (!meta.explicit_agent_session_id.is_empty())
                    .then_some(meta.explicit_agent_session_id.as_str()),
                &meta.token,
                "",
                &meta.project_id,
                tool,
                &format!("unregistered project: {}", meta.project_id),
            );
        }
        return (
            StatusCode::NOT_FOUND,
            axum::Json(jsonrpc_error(
                rpc_id,
                -32602,
                &format!("unregistered project: {}", meta.project_id),
            )),
        )
            .into_response();
    }

    let session_id = headers
        .get(MCP_SESSION_ID_HEADER)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .unwrap_or("")
        .to_owned();

    let payload: serde_json::Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(_) => {
            return (
                StatusCode::OK,
                axum::Json(jsonrpc_error(
                    serde_json::Value::Null,
                    -32700,
                    "invalid json",
                )),
            )
                .into_response();
        }
    };

    if let serde_json::Value::Array(batch) = payload {
        let mut responses = Vec::with_capacity(batch.len());
        let mut new_sid: Option<String> = None;
        for item in batch {
            let (resp_opt, created_sid, http_status) =
                dispatch_single_rpc(&gw, &session_id, &meta, item).await;
            if let Some(s) = created_sid {
                new_sid = Some(s);
            }
            if http_status == StatusCode::NOT_FOUND {
                return (StatusCode::NOT_FOUND, "session closed").into_response();
            }
            if let Some(r) = resp_opt {
                responses.push(r);
            }
        }
        if responses.is_empty() {
            return StatusCode::ACCEPTED.into_response();
        }
        let mut resp = axum::Json(serde_json::Value::Array(responses)).into_response();
        if let Some(sid) = new_sid {
            if let Ok(hv) = HeaderValue::from_str(&sid) {
                resp.headers_mut().insert(MCP_SESSION_ID_HEADER, hv);
            }
        }
        return resp;
    }

    let (resp_opt, created_sid, http_status) =
        dispatch_single_rpc(&gw, &session_id, &meta, payload).await;
    if http_status == StatusCode::NOT_FOUND {
        return (StatusCode::NOT_FOUND, "session closed").into_response();
    }
    let Some(resp_val) = resp_opt else {
        return StatusCode::ACCEPTED.into_response();
    };
    let canonical_body = canonicalize_json_value(&resp_val);
    let mut resp = (
        http_status,
        [(axum::http::header::CONTENT_TYPE, "application/json")],
        canonical_body,
    )
        .into_response();
    if let Some(sid) = created_sid {
        if let Ok(hv) = HeaderValue::from_str(&sid) {
            resp.headers_mut().insert(MCP_SESSION_ID_HEADER, hv);
        }
    }
    resp
}

async fn dispatch_single_rpc(
    gw: &McpGatewayRuntime,
    session_id: &str,
    meta: &RequestMeta,
    req: serde_json::Value,
) -> (Option<serde_json::Value>, Option<String>, StatusCode) {
    let Some(obj) = req.as_object() else {
        return (
            Some(jsonrpc_error(
                serde_json::Value::Null,
                -32600,
                "invalid json-rpc request",
            )),
            None,
            StatusCode::OK,
        );
    };
    let method = obj
        .get("method")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    let id_opt = obj.get("id").cloned();

    // 通知消息（无 id）
    if id_opt.is_none() {
        if method == "notifications/initialized" {
            if let Some(sess) = gw.sessions.get(session_id) {
                sess.touch();
            }
        }
        return (None, None, StatusCode::ACCEPTED);
    }
    let rpc_id = id_opt.unwrap_or(serde_json::Value::Null);
    let params = obj
        .get("params")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));

    if method == "initialize" {
        let (res, sid) = handle_initialize(gw, meta, &params);
        return (Some(jsonrpc_success(rpc_id, res)), Some(sid), StatusCode::OK);
    }

    let Some(sess) = gw.sessions.get(session_id) else {
        if !session_id.is_empty() && gw.sessions.is_closed(session_id) {
            return (None, None, StatusCode::NOT_FOUND);
        }
        return (
            Some(jsonrpc_error(
                rpc_id,
                -32600,
                "missing or unknown Mcp-Session-Id",
            )),
            None,
            StatusCode::OK,
        );
    };
    sess.touch();

    let cfg = gw.effective_config();
    let Some((view, auto_mode, active_project, vis_id, display_client)) = sess.snapshot_view()
    else {
        return (
            Some(jsonrpc_error(rpc_id, -32603, "session view unavailable")),
            None,
            StatusCode::OK,
        );
    };

    if !auto_mode && !cfg.has_project(&active_project) {
        return (
            Some(jsonrpc_error(
                rpc_id,
                -32602,
                &format!("unregistered project: {active_project}"),
            )),
            None,
            StatusCode::OK,
        );
    }

    match method {
        "ping" => (
            Some(jsonrpc_success(rpc_id, serde_json::json!({}))),
            None,
            StatusCode::OK,
        ),
        "tools/list" => (
            Some(jsonrpc_success(
                rpc_id,
                serde_json::json!({ "tools": view.tools }),
            )),
            None,
            StatusCode::OK,
        ),
        "tools/call" => {
            let res = handle_tools_call(
                gw,
                &cfg,
                &sess,
                &view,
                auto_mode,
                &active_project,
                &vis_id,
                &display_client,
                meta,
                rpc_id,
                &params,
            )
            .await;
            (Some(res), None, StatusCode::OK)
        }
        "resources/list" => {
            let res = handle_resources_list(gw, &cfg, auto_mode, &active_project, &vis_id);
            (Some(jsonrpc_success(rpc_id, res)), None, StatusCode::OK)
        }
        "resources/read" => {
            let res = handle_resources_read(
                gw,
                &cfg,
                &sess.id,
                auto_mode,
                &active_project,
                &vis_id,
                &params,
                rpc_id,
            )
            .await;
            (Some(res), None, StatusCode::OK)
        }
        "prompts/list" => {
            let res = handle_prompts_list(gw, &cfg, auto_mode, &active_project, &vis_id);
            (Some(jsonrpc_success(rpc_id, res)), None, StatusCode::OK)
        }
        "prompts/get" => {
            let res = handle_prompts_get(
                gw,
                &cfg,
                &sess.id,
                auto_mode,
                &active_project,
                &vis_id,
                &params,
                rpc_id,
            )
            .await;
            (Some(res), None, StatusCode::OK)
        }
        other => (
            Some(jsonrpc_error(
                rpc_id,
                -32601,
                &format!("method not supported: {other}"),
            )),
            None,
            StatusCode::OK,
        ),
    }
}

fn handle_initialize(
    gw: &McpGatewayRuntime,
    meta: &RequestMeta,
    params: &serde_json::Value,
) -> (serde_json::Value, String) {
    let client_name = params
        .get("clientInfo")
        .and_then(|c| c.get("name"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .unwrap_or("")
        .to_owned();
    let param_cwd = params
        .get("cwd")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let explicit_cwd = meta.explicit_cwd.as_deref().or(param_cwd);

    let cfg = gw.effective_config();
    let vis_id = resolve_client_visibility_id(
        meta.token.meta.client_kind.as_deref(),
        meta.token.meta.agent.as_deref(),
        Some(meta.token.meta.name.as_str()),
        Some(client_name.as_str()),
    );
    let disp_client = resolve_client_identity(
        meta.token.meta.agent.as_deref(),
        Some(meta.token.meta.name.as_str()),
        Some(client_name.as_str()),
    );

    let (peer_pid, peer_anc) = gw
        .opts
        .peer_resolver
        .resolve_peer(meta.remote_addr, meta.local_addr)
        .map(|info| (info.pid, info.ancestors))
        .unwrap_or((0, Vec::new()));

    let proj_root = if meta.project_id.is_empty() {
        String::new()
    } else {
        cfg.project_root_for(&meta.project_id)
    };
    let mut init_link = gw.resolve_agent_session_link(&SessionLinkRequest {
        explicit_session_id: meta.explicit_agent_session_id.clone(),
        client_kind: vis_id.clone(),
        client_name: disp_client.clone(),
        project_root: proj_root,
        tool_arg_paths: Vec::new(),
        peer_pid,
        peer_ancestors: peer_anc.clone(),
    });

    let mut initial_project_id = meta.project_id.clone();
    if meta.auto_mode && initial_project_id.is_empty() {
        let matched = gw.resolve_auto_initial_project(
            &cfg,
            &vis_id,
            explicit_cwd,
            &init_link,
            peer_pid,
            &peer_anc,
        );
        if !matched.is_empty() {
            initial_project_id = matched.clone();
            if !init_link.is_linked() {
                let auto_root = cfg.project_root_for(&matched);
                if !auto_root.is_empty() {
                    init_link = gw.resolve_agent_session_link(&SessionLinkRequest {
                        explicit_session_id: meta.explicit_agent_session_id.clone(),
                        client_kind: vis_id,
                        client_name: disp_client,
                        project_root: auto_root,
                        tool_arg_paths: Vec::new(),
                        peer_pid,
                        peer_ancestors: peer_anc.clone(),
                    });
                }
            }
        }
    }

    let catalogs = gw.pool.catalog_snapshot();
    let counts = gw.telemetry.recent_tool_counts();
    let sess = gw.sessions.register_initialized_session(
        &cfg,
        &catalogs,
        &counts,
        SessionInitParams {
            client_name,
            client_kind: meta.token.meta.client_kind.clone(),
            bound_agent: meta.token.meta.agent.clone(),
            token_name: Some(meta.token.meta.name.clone()),
            token_suffix: Some(meta.token.meta.token_suffix.clone()),
            color: meta.token.meta.color.clone(),
            auto_mode: meta.auto_mode,
            project_id: initial_project_id,
            peer_pid,
            peer_ancestors: peer_anc,
            initial_link: init_link,
        },
    );

    let instructions = sess
        .snapshot_view()
        .map(|(v, _, _, _, _)| v.instructions.clone())
        .unwrap_or_default();

    let mut result = serde_json::json!({
        "protocolVersion": MCP_PROTOCOL_VERSION,
        "capabilities": {
            "tools": { "listChanged": true },
            "resources": {},
            "prompts": {}
        },
        "serverInfo": {
            "name": "qingya-mcp-gateway",
            "version": "2.0.0"
        }
    });
    if !instructions.is_empty() {
        if let Some(obj) = result.as_object_mut() {
            obj.insert(
                String::from("instructions"),
                serde_json::Value::String(instructions),
            );
        }
    }
    (result, sess.id.clone())
}

#[expect(
    clippy::too_many_arguments,
    reason = "tools/call 分派需要完整的网关、会话、视图与鉴权元数据"
)]
async fn handle_tools_call(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    sess: &GatewaySession,
    view: &SessionView,
    auto_mode: bool,
    active_project: &str,
    vis_id: &str,
    display_client: &str,
    meta: &RequestMeta,
    rpc_id: serde_json::Value,
    params: &serde_json::Value,
) -> serde_json::Value {
    let Some(tool_name) = params
        .get("name")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return jsonrpc_error(rpc_id, -32602, "invalid tools/call parameters");
    };

    let args_val = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    let Some(args_map) = args_val.as_object().cloned() else {
        return jsonrpc_error(rpc_id, -32602, "arguments must be a JSON object");
    };

    if gw.draining.load(Ordering::Acquire) {
        return jsonrpc_error(rpc_id, -32603, "gateway is draining");
    }
    gw.in_flight_calls.fetch_add(1, Ordering::AcqRel);
    sess.inc_in_flight();

    let outcome = async {
        // 1. 内置元工具：qingya__use_project
        if auto_mode && tool_name == MCP_META_TOOL_USE_PROJECT {
            return jsonrpc_success(rpc_id, handle_auto_use_project(gw, cfg, sess, &args_map));
        }

        // 2. 内置元工具：qingya__call_tool
        if auto_mode && tool_name == MCP_META_TOOL_CALL_TOOL {
            let res = handle_auto_call_tool(
                gw,
                cfg,
                sess,
                view,
                active_project,
                vis_id,
                display_client,
                meta,
                &args_map,
            )
            .await;
            return jsonrpc_success(rpc_id, res);
        }

        // 3. 普通暴露工具路由
        let mut eff_project = active_project.to_owned();
        let mut agent_sess_id = gw.resolve_and_update_call_session_link(
            cfg,
            sess,
            meta,
            &eff_project,
            vis_id,
            display_client,
            &args_map,
        );

        let target = if let Some(tgt) = view.mapping.get(tool_name) {
            tgt.clone()
        } else if auto_mode && find_renamed_tool_in_view(Some(view), tool_name).is_none() {
            match gw.try_auto_mount_for_tool_call(
                cfg,
                sess,
                &eff_project,
                vis_id,
                tool_name,
                &args_map,
                false,
            ) {
                Ok(Some((new_proj, resolved))) => {
                    eff_project = new_proj;
                    if agent_sess_id.is_none() {
                        agent_sess_id = gw.resolve_and_update_call_session_link(
                            cfg,
                            sess,
                            meta,
                            &eff_project,
                            vis_id,
                            display_client,
                            &args_map,
                        );
                    }
                    resolved
                }
                Ok(None) => {
                    let diag = diagnose_blocked_tool(Some(view), tool_name);
                    gw.record_blocked_call(
                        Some(&sess.id),
                        agent_sess_id.as_deref(),
                        &meta.token,
                        display_client,
                        &eff_project,
                        tool_name,
                        &diag,
                    );
                    return jsonrpc_success(rpc_id, error_tool_result(&diag));
                }
                Err(diag_msg) => {
                    gw.record_blocked_call(
                        Some(&sess.id),
                        agent_sess_id.as_deref(),
                        &meta.token,
                        display_client,
                        &eff_project,
                        tool_name,
                        &diag_msg,
                    );
                    return jsonrpc_success(rpc_id, error_tool_result(&diag_msg));
                }
            }
        } else {
            let diag = diagnose_blocked_tool(Some(view), tool_name);
            gw.record_blocked_call(
                Some(&sess.id),
                agent_sess_id.as_deref(),
                &meta.token,
                display_client,
                &eff_project,
                tool_name,
                &diag,
            );
            return jsonrpc_success(rpc_id, error_tool_result(&diag));
        };

        let res = gw
            .execute_upstream_tool_call(
                cfg,
                &sess.id,
                agent_sess_id.as_deref(),
                &meta.token,
                display_client,
                vis_id,
                &eff_project,
                auto_mode,
                &target,
                args_val,
            )
            .await;
        jsonrpc_success(rpc_id, res)
    }
    .await;

    sess.dec_in_flight();
    gw.in_flight_calls.fetch_sub(1, Ordering::AcqRel);
    outcome
}

fn handle_auto_use_project(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    sess: &GatewaySession,
    args: &serde_json::Map<String, serde_json::Value>,
) -> serde_json::Value {
    let requested = match args.get("project") {
        None | Some(serde_json::Value::Null) => String::new(),
        Some(serde_json::Value::String(s)) => s.trim().to_owned(),
        Some(_) => return error_tool_result("`project` must be a string or null"),
    };

    let target_id = if requested.is_empty() {
        String::new()
    } else if let Some(proj) = cfg.find_project_case_insensitive(&requested) {
        proj.id.clone()
    } else {
        return error_tool_result(&format!(
            "Unknown project `{requested}`. Available projects: {}",
            if cfg.project_ids.is_empty() {
                String::from("(none)")
            } else {
                cfg.project_ids.join(", ")
            }
        ));
    };

    let catalogs = gw.pool.catalog_snapshot();
    let counts = gw.telemetry.recent_tool_counts();
    let Some(new_view) = gw
        .sessions
        .switch_auto_session_project(cfg, &catalogs, &counts, &sess.id, &target_id)
    else {
        return error_tool_result("Failed to switch active project on this session");
    };
    text_tool_result(&format_use_project_response(cfg, &new_view, &target_id))
}

#[expect(
    clippy::too_many_arguments,
    reason = "qingya__call_tool 支持一步跨项目切换与 3 级工具解析"
)]
async fn handle_auto_call_tool(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    sess: &GatewaySession,
    current_view: &SessionView,
    active_project: &str,
    vis_id: &str,
    display_client: &str,
    meta: &RequestMeta,
    args: &serde_json::Map<String, serde_json::Value>,
) -> serde_json::Value {
    let Some(raw_tool) = args
        .get("tool")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return error_tool_result("`tool` parameter is required");
    };

    let forward_args = match args.get("arguments") {
        None | Some(serde_json::Value::Null) => serde_json::json!({}),
        Some(v) if v.is_object() => v.clone(),
        Some(_) => return error_tool_result("`arguments` must be a JSON object"),
    };

    let mut eff_project = active_project.to_owned();
    let mut working_view = Arc::new(current_view.clone());
    let catalogs = gw.pool.catalog_snapshot();
    let counts = gw.telemetry.recent_tool_counts();

    // 若显式传入 `project`（非 null），先执行一步切换或卸载（"" -> 退回仅全局模式）
    if let Some(proj_val) = args.get("project") {
        if !proj_val.is_null() {
            let Some(proj_str) = proj_val.as_str().map(str::trim) else {
                return error_tool_result("`project` must be a string or null");
            };
            let target_id = if proj_str.is_empty() {
                String::new()
            } else if let Some(p) = cfg.find_project_case_insensitive(proj_str) {
                p.id.clone()
            } else {
                return error_tool_result(&format!("Unknown project `{proj_str}`"));
            };
            if let Some(switched) = gw.sessions.switch_auto_session_project(
                cfg,
                &catalogs,
                &counts,
                &sess.id,
                &target_id,
            ) {
                eff_project = target_id;
                working_view = switched;
            }
        }
    }

    // 即使冻结模式下 `tools/list` 尚未解冻，`qingya__call_tool` 仍可回退到最新视图调用新上线工具
    let fresh_view = build_session_view(
        cfg,
        &catalogs,
        &counts,
        true,
        &eff_project,
        vis_id,
        Some(&working_view.frozen_index),
    );

    let forward_map = forward_args
        .as_object()
        .cloned()
        .unwrap_or_default();
    let agent_sess_id = gw.resolve_and_update_call_session_link(
        cfg,
        sess,
        meta,
        &eff_project,
        vis_id,
        display_client,
        &forward_map,
    );

    let target = match resolve_tool_in_mapping(
        Some(&working_view),
        Some(&fresh_view),
        raw_tool,
        &cfg.server_key,
    ) {
        Ok(Some(tgt)) => tgt,
        Err(ambiguous_msg) => {
            gw.record_blocked_call(
                Some(&sess.id),
                agent_sess_id.as_deref(),
                &meta.token,
                display_client,
                &eff_project,
                raw_tool,
                &ambiguous_msg,
            );
            return error_tool_result(&ambiguous_msg);
        }
        Ok(None) => {
            match gw.try_auto_mount_for_tool_call(
                cfg,
                sess,
                &eff_project,
                vis_id,
                raw_tool,
                &forward_map,
                true,
            ) {
                Ok(Some((new_proj, tgt))) => {
                    eff_project = new_proj;
                    tgt
                }
                Ok(None) => {
                    let diag = diagnose_blocked_tool(Some(&fresh_view), raw_tool);
                    gw.record_blocked_call(
                        Some(&sess.id),
                        agent_sess_id.as_deref(),
                        &meta.token,
                        display_client,
                        &eff_project,
                        raw_tool,
                        &diag,
                    );
                    return error_tool_result(&diag);
                }
                Err(msg) => {
                    gw.record_blocked_call(
                        Some(&sess.id),
                        agent_sess_id.as_deref(),
                        &meta.token,
                        display_client,
                        &eff_project,
                        raw_tool,
                        &msg,
                    );
                    return error_tool_result(&msg);
                }
            }
        }
    };

    gw.execute_upstream_tool_call(
        cfg,
        &sess.id,
        agent_sess_id.as_deref(),
        &meta.token,
        display_client,
        vis_id,
        &eff_project,
        true,
        &target,
        forward_args,
    )
    .await
}

fn handle_resources_list(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    auto_mode: bool,
    active_project: &str,
    vis_id: &str,
) -> serde_json::Value {
    let catalogs = gw.pool.catalog_snapshot();
    let upstreams = resolve_visible_upstreams(cfg, auto_mode, active_project, vis_id);
    let mut resources = Vec::new();
    for ru in upstreams {
        let Some(cat) = catalogs.get(&ru.service_id) else {
            continue;
        };
        for r in &cat.resources {
            let mut item = serde_json::Map::new();
            item.insert(
                String::from("uri"),
                serde_json::Value::String(format_scoped_resource_uri(&ru.def.id, &r.uri)),
            );
            item.insert(
                String::from("name"),
                serde_json::Value::String(format!("{}: {}", ru.def.id, r.name)),
            );
            if let Some(ref desc) = r.description {
                item.insert(
                    String::from("description"),
                    serde_json::Value::String(desc.clone()),
                );
            }
            if let Some(ref mime) = r.mime_type {
                item.insert(
                    String::from("mimeType"),
                    serde_json::Value::String(mime.clone()),
                );
            }
            resources.push(serde_json::Value::Object(item));
        }
    }
    serde_json::json!({ "resources": resources })
}

#[expect(
    clippy::too_many_arguments,
    reason = "resources/read 需要完整的会话与可见上游上下文"
)]
async fn handle_resources_read(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    session_id: &str,
    auto_mode: bool,
    active_project: &str,
    vis_id: &str,
    params: &serde_json::Value,
    rpc_id: serde_json::Value,
) -> serde_json::Value {
    let uri = params
        .get("uri")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    let Some((upstream_id, raw_uri)) = parse_scoped_resource_uri(uri) else {
        return jsonrpc_error(rpc_id, -32602, "invalid scoped resource uri");
    };
    let upstreams = resolve_visible_upstreams(cfg, auto_mode, active_project, vis_id);
    let Some(ru) = upstreams.into_iter().find(|u| u.def.id == upstream_id) else {
        return jsonrpc_error(
            rpc_id,
            -32601,
            &format!("resource upstream {upstream_id:?} not visible"),
        );
    };
    let proj_ctx = if ru.scope == MCP_SCOPE_GLOBAL {
        active_project
    } else {
        ru.scope.as_str()
    };
    match gw
        .pool
        .acquire_instance(cfg, &ru, proj_ctx, session_id, vis_id)
        .await
    {
        Ok(inst) => match inst.client.read_resource(raw_uri).await {
            Ok(v) => jsonrpc_success(rpc_id, v),
            Err(err) => jsonrpc_error(rpc_id, -32603, &gw.redactor().truncate_error_1kb(&err.to_string())),
        },
        Err(err) => jsonrpc_error(rpc_id, -32603, &gw.redactor().truncate_error_1kb(&err.to_string())),
    }
}

fn handle_prompts_list(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    auto_mode: bool,
    active_project: &str,
    vis_id: &str,
) -> serde_json::Value {
    let catalogs = gw.pool.catalog_snapshot();
    let upstreams = resolve_visible_upstreams(cfg, auto_mode, active_project, vis_id);
    let mut prompts = Vec::new();
    for ru in upstreams {
        let Some(cat) = catalogs.get(&ru.service_id) else {
            continue;
        };
        for p in &cat.prompts {
            let mut item = serde_json::Map::new();
            item.insert(
                String::from("name"),
                serde_json::Value::String(format_scoped_prompt_name(&ru.def.id, &p.name)),
            );
            if let Some(ref desc) = p.description {
                item.insert(
                    String::from("description"),
                    serde_json::Value::String(desc.clone()),
                );
            }
            if !p.arguments.is_empty() {
                item.insert(
                    String::from("arguments"),
                    serde_json::Value::Array(p.arguments.clone()),
                );
            }
            prompts.push(serde_json::Value::Object(item));
        }
    }
    serde_json::json!({ "prompts": prompts })
}

#[expect(
    clippy::too_many_arguments,
    reason = "prompts/get 需要完整的会话与可见上游上下文"
)]
async fn handle_prompts_get(
    gw: &McpGatewayRuntime,
    cfg: &EffectiveConfig,
    session_id: &str,
    auto_mode: bool,
    active_project: &str,
    vis_id: &str,
    params: &serde_json::Value,
    rpc_id: serde_json::Value,
) -> serde_json::Value {
    let name = params
        .get("name")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    let Some((upstream_id, raw_prompt)) = parse_scoped_prompt_name(name) else {
        return jsonrpc_error(rpc_id, -32602, "invalid scoped prompt name");
    };
    let upstreams = resolve_visible_upstreams(cfg, auto_mode, active_project, vis_id);
    let Some(ru) = upstreams.into_iter().find(|u| u.def.id == upstream_id) else {
        return jsonrpc_error(
            rpc_id,
            -32601,
            &format!("prompt upstream {upstream_id:?} not visible"),
        );
    };
    let args = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    let proj_ctx = if ru.scope == MCP_SCOPE_GLOBAL {
        active_project
    } else {
        ru.scope.as_str()
    };
    match gw
        .pool
        .acquire_instance(cfg, &ru, proj_ctx, session_id, vis_id)
        .await
    {
        Ok(inst) => match inst.client.get_prompt(raw_prompt, args).await {
            Ok(v) => jsonrpc_success(rpc_id, v),
            Err(err) => jsonrpc_error(rpc_id, -32603, &gw.redactor().truncate_error_1kb(&err.to_string())),
        },
        Err(err) => jsonrpc_error(rpc_id, -32603, &gw.redactor().truncate_error_1kb(&err.to_string())),
    }
}

fn jsonrpc_success(id: serde_json::Value, result: serde_json::Value) -> serde_json::Value {
    serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result
    })
}

fn jsonrpc_error(id: serde_json::Value, code: i64, message: &str) -> serde_json::Value {
    serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message
        }
    })
}

fn text_tool_result(text: &str) -> serde_json::Value {
    serde_json::json!({
        "content": [{ "type": "text", "text": text }],
        "isError": false
    })
}

fn error_tool_result(msg: &str) -> serde_json::Value {
    serde_json::json!({
        "content": [{ "type": "text", "text": msg }],
        "isError": true
    })
}

fn extract_tool_error_text(val: &serde_json::Value) -> Option<String> {
    let arr = val.get("content")?.as_array()?;
    let mut parts = Vec::new();
    for item in arr {
        if let Some(t) = item.get("text").and_then(serde_json::Value::as_str) {
            let trimmed = t.trim();
            if !trimmed.is_empty() {
                parts.push(trimmed);
            }
        }
    }
    (!parts.is_empty()).then(|| parts.join(" "))
}

fn generate_call_id() -> String {
    let mut rnd = [0_u8; 8];
    OsRng.fill_bytes(&mut rnd);
    format!("call_{}", hex::encode(rnd))
}

fn is_generic_process_cwd(raw_cwd: &str) -> bool {
    let Some(norm) = normalize_fs_path_for_match(raw_cwd) else {
        return true;
    };
    if norm == "/" {
        return true;
    }
    if let Some(home) = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")) {
        if let Some(home_norm) = normalize_fs_path_for_match(&home.to_string_lossy()) {
            if norm == home_norm {
                return true;
            }
        }
    }
    false
}
