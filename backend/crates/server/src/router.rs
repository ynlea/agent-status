use std::future::Future;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::DefaultBodyLimit;
use axum::http::header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE};
use axum::http::{HeaderName, Method};
use axum::middleware;
use axum::routing::{delete, get, patch, post, put};
use axum::Router;
use core_types::common::{now_timestamp_ms, HEADER_AUTH_KEY, HEADER_LEGACY_AUTH_KEY};
use core_types::ws::WsEvent;
use tokio::net::TcpListener;
use tokio::sync::watch;
use tower_http::compression::predicate::{NotForContentType, Predicate, SizeAbove};
use tower_http::compression::CompressionLayer;
use tower_http::cors::{Any, CorsLayer};

use crate::auth::require_auth_middleware;
use crate::error::ApiError;
use crate::handlers::{commands_releases, core, mcp, skills, usage_quota, ws};
use crate::pricing_sync::run_pricing_sync_loop;
use crate::state::AppState;
use crate::{RealtimeHub, ServerError};

const DEFAULT_JSON_BODY_LIMIT: usize = 8 * 1024 * 1024;
const SKILL_BUNDLE_BODY_LIMIT: usize = 24 * 1024 * 1024;

/// 构造完整 v2 HTTP + WebSocket 路由器（含 CORS、选择性 gzip 压缩与 Fail-Closed 统一鉴权）。
pub fn build_router(state: Arc<AppState>) -> Router {
    let public_routes = Router::new()
        .route("/healthz", get(core::healthz))
        .route("/api/v2/openapi.json", get(core::openapi_json))
        .route("/api/v2/install.sh", get(core::install_sh))
        .route("/api/v2/install.ps1", get(core::install_ps1))
        .route(
            "/api/v2/pairing/exchange",
            post(core::exchange_pairing_token),
        )
        .route("/api/v2/pair", post(core::exchange_pairing_token))
        .route(
            "/api/v2/releases/download",
            get(commands_releases::release_download),
        );

    let bundle_routes = Router::new()
        .route(
            "/api/v2/skills/bundles",
            post(skills::upload_skill_bundle_auto),
        )
        .route(
            "/api/v2/skills/bundles/{sha256}",
            get(skills::download_skill_bundle).post(skills::upload_skill_bundle),
        )
        .layer(DefaultBodyLimit::max(SKILL_BUNDLE_BODY_LIMIT));

    let protected_http_routes = Router::new()
        // 配对与设备核心路由
        .route("/api/v2/pairing/tokens", post(core::create_pairing_token))
        .route("/api/v2/pairing-tokens", post(core::create_pairing_token))
        .route("/api/v2/report", post(core::report_heartbeat))
        .route("/api/v2/sessions/sync", post(core::sync_sessions))
        .route("/api/v2/monitor/heartbeat", post(core::monitor_heartbeat))
        .route("/api/v2/machines", get(core::list_machines))
        .route(
            "/api/v2/machines/{id}",
            patch(core::rename_machine)
                .put(core::rename_machine)
                .delete(core::delete_machine),
        )
        .route(
            "/api/v2/machines/{id}/sessions",
            get(core::list_machine_sessions),
        )
        .route("/api/v2/history", get(core::list_history))
        .route("/api/v2/sessions/history", get(core::list_session_history))
        // 用量统计与公开价表
        .route("/api/v2/usage/report", post(usage_quota::report_usage))
        .route("/api/v2/usage/summary", get(usage_quota::usage_summary))
        .route("/api/v2/usage/trends", get(usage_quota::usage_trends))
        .route("/api/v2/usage/heatmap", get(usage_quota::usage_heatmap))
        .route("/api/v2/usage/rhythm", get(usage_quota::usage_rhythm))
        .route("/api/v2/usage/rankings", get(usage_quota::usage_rankings))
        .route("/api/v2/usage/breakdown", get(usage_quota::usage_breakdown))
        .route("/api/v2/usage/insight", get(usage_quota::usage_insight))
        .route("/api/v2/usage/session", get(usage_quota::usage_session))
        .route("/api/v2/usage/events", get(usage_quota::usage_events))
        .route("/api/v2/usage/pricing", get(usage_quota::usage_pricing))
        // 15 渠道订阅额度与窗口用量校验
        .route("/api/v2/quotas/report", post(usage_quota::report_quotas))
        .route("/api/v2/quotas", get(usage_quota::list_quotas))
        .route(
            "/api/v2/quotas/window-usage",
            post(usage_quota::quota_window_usage),
        )
        // 远程命令队列、批量升级与发布源镜像
        .route(
            "/api/v2/machines/{id}/commands",
            post(commands_releases::enqueue_command),
        )
        .route("/api/v2/commands", get(commands_releases::list_commands))
        .route(
            "/api/v2/commands/pull",
            post(commands_releases::pull_commands),
        )
        .route("/api/v2/commands/{id}", get(commands_releases::get_command))
        .route(
            "/api/v2/commands/{id}/progress",
            post(commands_releases::update_command_progress),
        )
        .route(
            "/api/v2/commands/{id}/result",
            post(commands_releases::complete_command),
        )
        .route(
            "/api/v2/commands/{id}/complete",
            post(commands_releases::complete_command),
        )
        .route(
            "/api/v2/upgrades/batch",
            post(commands_releases::batch_upgrade),
        )
        .route(
            "/api/v2/releases",
            get(commands_releases::release_history),
        )
        .route(
            "/api/v2/releases/latest",
            get(commands_releases::release_latest),
        )
        .route("/api/v2/server/info", get(core::server_info))
        .route("/api/v2/server/upgrade", post(core::upgrade_server))
        // 技能中心库控制面
        .route("/api/v2/skills/config", get(skills::get_skill_config))
        .route(
            "/api/v2/skills/settings",
            get(skills::get_skill_settings)
                .put(skills::update_skill_settings)
                .patch(skills::update_skill_settings),
        )
        .route(
            "/api/v2/skills",
            get(skills::list_skills).post(skills::create_skill),
        )
        .route(
            "/api/v2/skills/records",
            get(skills::list_skills).post(skills::create_skill),
        )
        .route(
            "/api/v2/skills/{id}",
            get(skills::get_skill)
                .put(skills::update_skill)
                .patch(skills::update_skill)
                .delete(skills::delete_skill),
        )
        .route(
            "/api/v2/skills/assignments",
            get(skills::list_skill_assignments)
                .put(skills::upsert_skill_assignment)
                .delete(skills::delete_skill_assignment_by_key),
        )
        .route(
            "/api/v2/skills/assignments/batch",
            post(skills::batch_upsert_skill_assignments),
        )
        .route(
            "/api/v2/skills/assignments/{id}",
            delete(skills::delete_skill_assignment),
        )
        .route(
            "/api/v2/skills/sources",
            get(skills::list_skill_sources).post(skills::create_skill_source),
        )
        .route(
            "/api/v2/skills/sources/{id}",
            get(skills::get_skill_source)
                .put(skills::update_skill_source)
                .patch(skills::update_skill_source)
                .delete(skills::delete_skill_source),
        )
        .route("/api/v2/skills/sync", get(skills::sync_skills))
        .route(
            "/api/v2/skills/sync/trigger",
            post(skills::trigger_skill_sync),
        )
        .route("/api/v2/skills/report", post(skills::report_skills))
        .route("/api/v2/skills/machines", get(skills::list_skill_machines))
        .route("/api/v2/skills/overview", get(skills::list_skill_machines))
        .route("/api/v2/skills/devices", get(skills::list_skill_machines))
        .route(
            "/api/v2/skills/machines/{id}",
            get(skills::get_skill_machine_status),
        )
        .route(
            "/api/v2/skills/machines/{id}/status",
            get(skills::get_skill_machine_status),
        )
        .route(
            "/api/v2/skills/devices/{id}",
            get(skills::get_skill_machine_status),
        )
        .route(
            "/api/v2/skills/machines/{id}/sync",
            post(skills::sync_skill_machine),
        )
        .route("/api/v2/skills/discover", get(skills::discover_skills))
        .route("/api/v2/skills/fetch", post(skills::fetch_skill_preview))
        .route("/api/v2/skills/install", post(skills::install_skill))
        .route(
            "/api/v2/skills/import/commit",
            post(skills::commit_skill_import),
        )
        .route(
            "/api/v2/skills/check-updates",
            post(skills::check_skill_updates),
        )
        // MCP 网关控制面
        .route("/api/v2/mcp/config", get(mcp::get_mcp_config))
        .route(
            "/api/v2/mcp/settings",
            get(mcp::get_mcp_settings)
                .put(mcp::update_mcp_settings)
                .patch(mcp::update_mcp_settings),
        )
        .route(
            "/api/v2/mcp/upstreams",
            get(mcp::list_mcp_upstreams).post(mcp::create_mcp_upstream),
        )
        .route(
            "/api/v2/mcp/upstreams/{id}",
            put(mcp::update_mcp_upstream)
                .patch(mcp::update_mcp_upstream)
                .delete(mcp::delete_mcp_upstream),
        )
        .route(
            "/api/v2/mcp/agents/visibility/batch",
            post(mcp::batch_mcp_agent_visibility),
        )
        .route(
            "/api/v2/mcp/projects",
            get(mcp::list_mcp_projects).post(mcp::create_mcp_project),
        )
        .route(
            "/api/v2/mcp/projects/{id}",
            put(mcp::update_mcp_project)
                .patch(mcp::update_mcp_project)
                .delete(mcp::delete_mcp_project),
        )
        .route(
            "/api/v2/mcp/projects/{project_id}/upstreams/{upstream_id}",
            put(mcp::upsert_mcp_project_upstream).delete(mcp::delete_mcp_project_upstream),
        )
        .route("/api/v2/mcp/machines", get(mcp::list_mcp_machines))
        .route("/api/v2/mcp/overview", get(mcp::list_mcp_machines))
        .route("/api/v2/mcp/devices", get(mcp::list_mcp_machines))
        .route(
            "/api/v2/mcp/machines/{id}",
            get(mcp::get_mcp_machine_detail),
        )
        .route(
            "/api/v2/mcp/machines/{id}/status",
            get(mcp::get_mcp_machine_detail),
        )
        .route("/api/v2/mcp/devices/{id}", get(mcp::get_mcp_machine_detail))
        .route(
            "/api/v2/mcp/machines/{id}/override",
            get(mcp::get_mcp_device_override)
                .put(mcp::update_mcp_device_override)
                .patch(mcp::update_mcp_device_override),
        )
        .route(
            "/api/v2/mcp/machines/{id}/sync",
            post(mcp::sync_mcp_machine),
        )
        .route("/api/v2/mcp/secrets", get(mcp::list_mcp_secrets))
        .route(
            "/api/v2/mcp/secrets/{name}",
            put(mcp::upsert_mcp_secret).delete(mcp::delete_mcp_secret),
        )
        .route(
            "/api/v2/mcp/tokens",
            get(mcp::list_mcp_entry_tokens).post(mcp::create_mcp_entry_token),
        )
        .route(
            "/api/v2/mcp/tokens/{id}",
            put(mcp::update_mcp_entry_token)
                .patch(mcp::update_mcp_entry_token)
                .delete(mcp::delete_mcp_entry_token),
        )
        .route(
            "/api/v2/mcp/tokens/{id}/rotate",
            post(mcp::rotate_mcp_entry_token),
        )
        .route(
            "/api/v2/mcp/tokens/{id}/reveal",
            get(mcp::reveal_mcp_entry_token).post(mcp::reveal_mcp_entry_token),
        )
        .route(
            "/api/v2/mcp/tool-overrides",
            get(mcp::list_mcp_tool_overrides)
                .put(mcp::upsert_mcp_tool_override)
                .delete(mcp::delete_mcp_tool_override),
        )
        .route("/api/v2/mcp/sync", get(mcp::sync_mcp))
        .route("/api/v2/mcp/report", post(mcp::report_mcp))
        .route("/api/v2/mcp/import/commit", post(mcp::commit_mcp_import))
        .route(
            "/api/v2/mcp/calls",
            get(mcp::list_mcp_calls).delete(mcp::delete_mcp_calls),
        )
        .route("/api/v2/mcp/analytics", get(mcp::mcp_analytics))
        .route("/api/v2/mcp/live/events", post(mcp::ingest_mcp_live_events))
        .layer(DefaultBodyLimit::max(DEFAULT_JSON_BODY_LIMIT))
        .merge(bundle_routes)
        .route_layer(middleware::from_fn_with_state(
            Arc::clone(&state),
            require_auth_middleware,
        ));

    // HTTP 响应启用选择性 gzip 压缩，显式跳过已压缩的技能包、发布二进制流与 SSE。
    let compress_predicate = SizeAbove::new(256)
        .and(NotForContentType::new("application/gzip"))
        .and(NotForContentType::new("application/octet-stream"))
        .and(NotForContentType::new("text/event-stream"));
    let http_router = public_routes
        .merge(protected_http_routes)
        .layer(CompressionLayer::new().compress_when(compress_predicate));

    // WebSocket 路由独立挂载于压缩层之外，避免升级握手受响应压缩头干扰。
    let ws_routes = Router::new()
        .route("/api/v2/ws", get(ws::ws_unified))
        .route("/api/v2/monitor/ws", get(ws::ws_monitor))
        .route("/api/v2/mcp/live/ws", get(ws::ws_mcp_live))
        .route_layer(middleware::from_fn_with_state(
            Arc::clone(&state),
            require_auth_middleware,
        ));

    let cors = build_cors_layer();

    http_router
        .merge(ws_routes)
        .fallback(|| async { ApiError::not_found("route not found") })
        .layer(cors)
        .with_state(state)
}

fn build_cors_layer() -> CorsLayer {
    let mut allowed_headers = vec![AUTHORIZATION, CONTENT_TYPE, ACCEPT];
    for custom in [HEADER_AUTH_KEY, HEADER_LEGACY_AUTH_KEY] {
        if let Ok(name) = HeaderName::from_bytes(custom.as_bytes()) {
            allowed_headers.push(name);
        }
    }
    CorsLayer::new()
        .allow_origin(Any)
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PUT,
            Method::PATCH,
            Method::DELETE,
            Method::OPTIONS,
        ])
        .allow_headers(allowed_headers)
}

/// 后台定时巡检协程：每周期判定离线设备、回落僵尸活跃会话、清理超期历史并标记超时远程命令。
pub async fn run_cleanup_loop(state: Arc<AppState>, mut shutdown_rx: watch::Receiver<bool>) {
    let interval = if state.config.cleanup_interval.is_zero() {
        Duration::from_secs(30)
    } else {
        state.config.cleanup_interval
    };

    let mut ticker = tokio::time::interval(interval);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let _ = ticker.tick().await;

    loop {
        tokio::select! {
            changed = shutdown_rx.changed() => {
                if changed.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            _ = ticker.tick() => {
                run_cleanup_once(&state);
            }
        }
    }
}

pub fn run_cleanup_once(state: &AppState) {
    let now_ms = now_timestamp_ms();
    match state.store.cleanup_stale(
        state.config.history_ttl_sec,
        state.config.history_max,
        state.config.offline_after_sec,
        now_ms,
    ) {
        Ok(res) => {
            for machine in res.offline_machines {
                state.broadcast_event(WsEvent::MachineOffline(machine));
            }
            for session in res.reset_sessions {
                state.broadcast_event(WsEvent::SessionUpsert(session));
            }
        }
        Err(err) => {
            tracing::warn!(error = %err, "定时巡检清理离线设备与历史记录失败");
        }
    }

    match state.store.expire_commands(now_ms) {
        Ok(expired) => {
            for cmd in expired {
                state.broadcast_command(&cmd);
            }
        }
        Err(err) => {
            tracing::warn!(error = %err, "定时巡检超时远程命令失败");
        }
    }
}

/// 启动中心服务端（`qingya serve`）：绑定监听端口、启动清理与价表同步后台协程并支持优雅停机。
pub async fn serve<F>(state: Arc<AppState>, shutdown: F) -> Result<(), ServerError>
where
    F: Future<Output = ()> + Send + 'static,
{
    if state.config.auth_key.trim().is_empty() {
        return Err(ServerError::MissingAuthKey);
    }

    if let Some(ref secret) = state.config.secret_key {
        let trimmed = secret.trim();
        if !trimmed.is_empty() {
            state.store.set_secret_master_key(trimmed)?;
        }
    }

    let listener = TcpListener::bind(&state.config.listen_addr)
        .await
        .map_err(|source| ServerError::Bind {
            addr: state.config.listen_addr.clone(),
            source,
        })?;

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let cleanup_handle = tokio::spawn(run_cleanup_loop(Arc::clone(&state), shutdown_rx.clone()));
    let pricing_handle = tokio::spawn(run_pricing_sync_loop(Arc::clone(&state), shutdown_rx));

    let router = build_router(Arc::clone(&state));
    let hub = Arc::clone(&state.hub);

    let serve_result = axum::serve(
        listener,
        router.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        shutdown.await;
        if let Err(err) = shutdown_tx.send(true) {
            tracing::debug!(error = %err, "停机广播无活跃接收端");
        }
        hub.close_all();
    })
    .await;

    if let Err(err) = cleanup_handle.await {
        tracing::debug!(error = %err, "清理协程回收异常");
    }
    if let Err(err) = pricing_handle.await {
        tracing::debug!(error = %err, "价表同步协程回收异常");
    }

    serve_result.map_err(|source| ServerError::Bind {
        addr: state.config.listen_addr.clone(),
        source,
    })
}
