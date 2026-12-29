use std::net::SocketAddr;
use std::sync::Arc;

use axum::extract::{ConnectInfo, Path, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE};
use axum::http::{Extensions, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use core_types::common::{now_timestamp_ms, HealthResponse};
use core_types::session::{
    CreatePairingTokenRequest, DeleteMachineResponse, ExchangePairingTokenRequest,
    ExchangePairingTokenResponse, HistoryListResponse, HistoryQuery, MachineListResponse,
    MachineSessionsResponse, MonitorHeartbeatRequest, MonitorHeartbeatResponse,
    PairingTokenResponse, RenameMachineRequest, RenameMachineResponse, ReportRequest,
    ReportResponse, SessionHistoryQuery, SessionHistoryResponse, SessionHistorySort, SessionState,
    SessionSyncRequest, SessionSyncResponse, DEFAULT_PAIRING_TTL_SEC,
};
use core_types::ws::{
    MachineDeletedPayload, NotificationPayload, SessionRemovedPayload, WsEvent,
    WsMcpStatusUpdatedPayload,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::error::ApiError;
use crate::handlers::{
    parse_bool_flag, parse_query_timestamp_ms, ApiJson, ApiOptionalJson, ApiQuery,
};
use crate::openapi::render_openapi_json;
use crate::scripts::{build_pairing_commands, install_ps1_with_bom, install_sh_bytes};
use crate::state::AppState;
use crate::RealtimeHub;

pub const SERVER_VERSION: &str = env!("QINGYA_BUILD_VERSION");

/// `GET /healthz` 存活探针（匿名可访问）。
pub async fn healthz() -> Json<HealthResponse> {
    Json(HealthResponse {
        status: String::from("ok"),
        version: String::from(SERVER_VERSION),
        timestamp_ms: now_timestamp_ms(),
    })
}

fn server_release_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "amd64",
        "aarch64" => "arm64",
        other => other,
    }
}

fn current_server_binary_sha256() -> String {
    static SHA: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    SHA.get_or_init(|| {
        let Ok(exe) = std::env::current_exe() else {
            return String::new();
        };
        let Ok(bytes) = std::fs::read(exe) else {
            return String::new();
        };
        hex::encode(Sha256::digest(&bytes))
    })
    .clone()
}

fn is_server_upgrade_supported() -> bool {
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    exe.is_file()
        && exe
            .parent()
            .is_some_and(|dir| dir.is_dir())
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerInfoResponse {
    pub version: String,
    pub os: String,
    pub arch: String,
    pub binary_sha256: String,
    pub started_at_ms: i64,
    pub uptime_sec: i64,
    pub machine_count: usize,
    pub online_machine_count: usize,
    pub upgrade_enabled: bool,
    pub upgrade: crate::state::ServerUpgradeStatus,
}

#[derive(Debug, Default, Deserialize)]
pub struct ServerUpgradeRequest {
    #[serde(default)]
    pub target_version: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerUpgradeResponse {
    pub accepted: bool,
    pub upgrade: crate::state::ServerUpgradeStatus,
}

/// `GET /api/v2/server/info` 返回当前中心服务端版本、校验摘要、运行时间与自更新状态。
pub async fn server_info(
    State(state): State<Arc<AppState>>,
) -> Result<Json<ServerInfoResponse>, ApiError> {
    let machines = state.store.list_machines().unwrap_or_default();
    let online_count = machines.iter().filter(|m| m.online).count();
    let now_ms = now_timestamp_ms();
    let uptime_sec = now_ms.saturating_sub(state.started_at_ms).max(0) / 1000;
    Ok(Json(ServerInfoResponse {
        version: String::from(SERVER_VERSION),
        os: String::from(std::env::consts::OS),
        arch: String::from(server_release_arch()),
        binary_sha256: current_server_binary_sha256(),
        started_at_ms: state.started_at_ms,
        uptime_sec,
        machine_count: machines.len(),
        online_machine_count: online_count,
        upgrade_enabled: is_server_upgrade_supported(),
        upgrade: state.server_upgrade_status(),
    }))
}

/// `POST /api/v2/server/upgrade` 触发中心服务端后台自更新（校验 SHA-256 + 试跑 `--version` + 原子替换 + 退出码 42 交由 systemd 重启）。
pub async fn upgrade_server(
    State(state): State<Arc<AppState>>,
    ApiOptionalJson(req): ApiOptionalJson<ServerUpgradeRequest>,
) -> Result<Json<ServerUpgradeResponse>, ApiError> {
    if !is_server_upgrade_supported() {
        return Err(ApiError::invalid_request(
            "当前运行环境不支持中心服务端自更新",
        ));
    }
    let current = state.server_upgrade_status();
    if current.is_active() {
        return Ok(Json(ServerUpgradeResponse {
            accepted: false,
            upgrade: current,
        }));
    }

    let target_ver = req
        .target_version
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let initial = crate::state::ServerUpgradeStatus {
        state: String::from("downloading"),
        target_version: target_ver.clone(),
        message: Some(String::from("正在获取并校验目标版本安装包")),
        progress: 15,
        updated_at_ms: now_timestamp_ms(),
    };
    state.set_server_upgrade_status(initial.clone());

    let task_state = Arc::clone(&state);
    tokio::spawn(async move {
        let res = perform_server_self_upgrade(&task_state, target_ver.as_deref()).await;
        if let Err(err) = res {
            tracing::error!(error = %err, "中心服务端远程自更新失败");
            task_state.set_server_upgrade_status(crate::state::ServerUpgradeStatus {
                state: String::from("failed"),
                target_version: target_ver,
                message: Some(err),
                progress: 0,
                updated_at_ms: now_timestamp_ms(),
            });
        }
    });

    Ok(Json(ServerUpgradeResponse {
        accepted: true,
        upgrade: initial,
    }))
}

async fn perform_server_self_upgrade(
    state: &AppState,
    target_version: Option<&str>,
) -> Result<(), String> {
    let exe_path = std::env::current_exe().map_err(|e| format!("无法解析可执行文件路径: {e}"))?;
    let resolved = state
        .releases
        .resolve_download(
            target_version,
            Some(std::env::consts::OS),
            Some(server_release_arch()),
            None,
            true,
        )
        .await
        .map_err(|e| format!("解析发布包失败: {e}"))?;

    let (bytes, resolved_version, expected_sha) = match resolved {
        crate::releases::ReleaseDownloadResolution::LocalFile {
            path,
            version,
            sha256,
            ..
        } => {
            let data = tokio::fs::read(&path)
                .await
                .map_err(|e| format!("读取发布包失败: {e}"))?;
            (data, version, sha256)
        }
        crate::releases::ReleaseDownloadResolution::Redirect {
            url,
            version,
            sha256,
        } => {
            let (data, _) = state
                .releases
                .fetch_asset_with_mirrors(&url, sha256.as_deref())
                .await
                .map_err(|e| format!("下载发布包失败: {e}"))?;
            (data, version, sha256)
        }
    };

    let actual_sha = hex::encode(Sha256::digest(&bytes));
    if let Some(exp) = expected_sha
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
    {
        if actual_sha != exp {
            return Err(format!("SHA-256 校验失败: 期望 {exp}，实际 {actual_sha}"));
        }
    }

    state.set_server_upgrade_status(crate::state::ServerUpgradeStatus {
        state: String::from("verifying"),
        target_version: Some(resolved_version.clone()),
        message: Some(format!("校验通过，正在自检 {resolved_version}")),
        progress: 75,
        updated_at_ms: now_timestamp_ms(),
    });

    let new_path = std::path::PathBuf::from(format!("{}.new", exe_path.display()));
    let bak_path = std::path::PathBuf::from(format!("{}.bak", exe_path.display()));
    sys::fs_atomic::write_atomic_mode(&new_path, &bytes, 0o755)
        .map_err(|e| format!("写入暂存程序失败: {e}"))?;

    let preflight = tokio::time::timeout(
        std::time::Duration::from_secs(15),
        tokio::process::Command::new(&new_path)
            .arg("--version")
            .output(),
    )
    .await
    .map_err(|_| String::from("新版本试跑自检超时"))?
    .map_err(|e| format!("启动新版本自检失败: {e}"))?;
    if !preflight.status.success() {
        let _ = std::fs::remove_file(&new_path);
        return Err(format!("新版本自检异常退出 ({})", preflight.status));
    }

    // 原子替换可执行文件并保留 `.bak` 备份（Unix 下替换运行中的 inode 安全无中断）。
    if bak_path.exists() {
        let _ = std::fs::remove_file(&bak_path);
    }
    if exe_path.exists() {
        std::fs::rename(&exe_path, &bak_path).map_err(|e| format!("备份旧程序失败: {e}"))?;
    }
    if let Err(e) = std::fs::rename(&new_path, &exe_path) {
        if bak_path.exists() {
            let _ = std::fs::rename(&bak_path, &exe_path);
        }
        return Err(format!("替换可执行文件失败: {e}"));
    }

    state.set_server_upgrade_status(crate::state::ServerUpgradeStatus {
        state: String::from("restarting"),
        target_version: Some(resolved_version.clone()),
        message: Some(format!("替换完成，服务端正在重启至 {resolved_version}")),
        progress: 98,
        updated_at_ms: now_timestamp_ms(),
    });
    tracing::info!(target = %resolved_version, sha256 = %actual_sha, "中心服务端自更新替换完成，准备退出交由 systemd 重启");

    tokio::time::sleep(std::time::Duration::from_millis(800)).await;
    std::process::exit(sys::relaunch::EXIT_CODE_LEGACY_SYSTEMD_RESTART);
}

/// `GET /api/v2/openapi.json` 导出当前运行时完整 OpenAPI v2 JSON 规范（匿名可访问）。
pub async fn openapi_json() -> Result<Response, ApiError> {
    let raw = render_openapi_json(false)
        .map_err(|e| ApiError::internal(format!("render openapi json failed: {e}")))?;
    Ok((
        StatusCode::OK,
        [(
            CONTENT_TYPE,
            HeaderValue::from_static("application/json; charset=utf-8"),
        )],
        raw,
    )
        .into_response())
}

/// `GET /api/v2/install.sh` Linux 一键安装与配对脚本（匿名可访问）。
pub async fn install_sh() -> Response {
    (
        StatusCode::OK,
        [
            (
                CONTENT_TYPE,
                HeaderValue::from_static("text/x-shellscript; charset=utf-8"),
            ),
            (CACHE_CONTROL, HeaderValue::from_static("no-cache")),
        ],
        install_sh_bytes(),
    )
        .into_response()
}

/// `GET /api/v2/install.ps1` Windows PowerShell 安装脚本，强制带 UTF-8 BOM（`\xEF\xBB\xBF`）。
pub async fn install_ps1() -> Response {
    (
        StatusCode::OK,
        [
            (
                CONTENT_TYPE,
                HeaderValue::from_static("text/plain; charset=utf-8"),
            ),
            (CACHE_CONTROL, HeaderValue::from_static("no-cache")),
        ],
        install_ps1_with_bom(),
    )
        .into_response()
}

/// `POST /api/v2/pairing/tokens`（含别名 `/api/v2/pairing-tokens`）生成 10 分钟一次性配对令牌。
pub async fn create_pairing_token(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    ApiOptionalJson(req): ApiOptionalJson<CreatePairingTokenRequest>,
) -> Result<Json<PairingTokenResponse>, ApiError> {
    let ttl_sec = req
        .ttl_seconds
        .unwrap_or(DEFAULT_PAIRING_TTL_SEC)
        .clamp(60, 3600);
    let label = req
        .label
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let (token, expires_at_ms) = state.store.create_pairing_token(ttl_sec, label)?;
    let server_url = state.resolve_public_base_url(&headers);
    let (linux_cmd, windows_cmd) = build_pairing_commands(&server_url, &token);

    Ok(Json(PairingTokenResponse {
        token,
        label: label.map(str::to_owned),
        expires_at_ms,
        ttl_seconds: ttl_sec,
        server_url,
        linux_cmd,
        windows_cmd,
    }))
}

fn extract_client_ip(headers: &HeaderMap, peer: Option<SocketAddr>) -> String {
    if let Some(xff) = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()) {
        if let Some(first) = xff.split(',').next().map(str::trim) {
            if !first.is_empty() {
                return first.to_owned();
            }
        }
    }
    if let Some(xri) = headers.get("x-real-ip").and_then(|v| v.to_str().ok()) {
        let trimmed = xri.trim();
        if !trimmed.is_empty() {
            return trimmed.to_owned();
        }
    }
    peer.map_or_else(|| String::from("unknown"), |addr| addr.ip().to_string())
}

/// `POST /api/v2/pairing/exchange`（含别名 `/api/v2/pair`）匿名一次性配对兑换，按源 IP 限流。
pub async fn exchange_pairing_token(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    extensions: Extensions,
    ApiJson(req): ApiJson<ExchangePairingTokenRequest>,
) -> Result<Json<ExchangePairingTokenResponse>, ApiError> {
    let peer = extensions
        .get::<ConnectInfo<SocketAddr>>()
        .map(|ConnectInfo(addr)| *addr);
    let client_ip = extract_client_ip(&headers, peer);
    if !state.pairing_limiter.allow(&client_ip) {
        return Err(ApiError::rate_limited(
            "too many pairing exchange attempts, please retry later",
        ));
    }

    let raw_token = req.token.trim();
    if raw_token.is_empty() {
        return Err(ApiError::unauthorized("missing pairing token"));
    }

    let exchanged = state.store.exchange_pairing_token(
        raw_token,
        req.machine_id.as_deref(),
        req.machine_name.as_deref(),
        req.platform.as_deref(),
        req.arch.as_deref(),
    )?;

    let Some((machine_id, machine_name)) = exchanged else {
        return Err(ApiError::unauthorized(
            "pairing token is invalid, expired, or already used",
        ));
    };

    let server_url = state.resolve_public_base_url(&headers);
    Ok(Json(ExchangePairingTokenResponse {
        server_url,
        key: state.config.auth_key.clone(),
        machine_id,
        machine_name,
    }))
}

/// `POST /api/v2/report` 采集端心跳与活跃会话快照上报。
pub async fn report_heartbeat(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<ReportRequest>,
) -> Result<Json<ReportResponse>, ApiError> {
    let machine_id = req.machine_id.trim().to_owned();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = machine_id.clone();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }

    let outcome = state.store.apply_report_detailed(&req)?;

    // 若设备处于自更新 awaiting_online 阶段，心跳版本号/二进制哈希校验通过即自动确认升级成功。
    if let Some(confirmed_cmd) = state.store.confirm_self_update_online(
        &machine_id,
        req.version.as_deref(),
        req.binary_sha256.as_deref(),
        now_ms,
    )? {
        state.broadcast_command(&confirmed_cmd);
    }

    let machine = state.store.get_machine(&machine_id)?;
    let display_machine_name = machine
        .as_ref()
        .map(|m| m.machine_name.clone())
        .or_else(|| {
            let trimmed = req.machine_name.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_owned())
            }
        });

    if !outcome.was_online {
        if let Some(m) = machine {
            state.broadcast_event(WsEvent::MachineOnline(m));
        }
    }

    if let Some(summary) = req.mcp_gateway {
        state.broadcast_event(WsEvent::McpStatusUpdated(WsMcpStatusUpdatedPayload {
            machine_id: machine_id.clone(),
            summary,
            at_ms: now_ms,
        }));
    }

    for session in &outcome.changed {
        state.broadcast_event(WsEvent::SessionUpsert(session.clone()));

        // 子代理会话（parent_session_id 非空）只更新状态列表，绝不触发顶部提醒通知。
        let is_root = session
            .parent_session_id
            .as_deref()
            .map_or(true, |p| p.trim().is_empty());
        if is_root && matches!(session.state, SessionState::Confirm | SessionState::Done) {
            state.broadcast_event(WsEvent::Notification(NotificationPayload {
                machine_id: session.machine_id.clone(),
                machine_name: session
                    .machine_name
                    .clone()
                    .or_else(|| display_machine_name.clone()),
                agent: session.agent.clone(),
                session_id: session.session_id.clone(),
                display_name: Some(session.display_name.clone()),
                parent_session_id: None,
                state: session.state,
                confidence: session.confidence,
                attention_reason: session.attention_reason.clone(),
                color: String::from(session.state.color()),
                message: session.message.clone(),
                at_ms: now_ms,
            }));
        }
    }

    for (agent, session_id) in outcome.removed_sessions {
        state.broadcast_event(WsEvent::SessionRemove(SessionRemovedPayload {
            machine_id: machine_id.clone(),
            agent,
            session_id,
            at_ms: now_ms,
        }));
    }

    let pending_commands = state.store.count_pending_commands(&machine_id).unwrap_or(0);
    let mcp_config_version = state.store.get_mcp_config_version().unwrap_or(0);
    let skill_config_version = state.store.get_skill_config_version().unwrap_or(0);

    Ok(Json(ReportResponse {
        ok: true,
        changed: outcome.changed.len(),
        server_time_ms: now_ms,
        pending_commands,
        mcp_config_version,
        skill_config_version,
    }))
}

/// `POST /api/v2/sessions/sync` 处理监测端基线与增量状态同步。
pub async fn sync_sessions(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<SessionSyncRequest>,
) -> Result<Json<SessionSyncResponse>, ApiError> {
    let machine_id = req.machine_id.trim().to_owned();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = machine_id.clone();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }

    let outcome = state.store.apply_session_sync(&req)?;
    if let Some(confirmed_cmd) = state.store.confirm_self_update_online(
        &machine_id,
        req.version.as_deref(),
        req.binary_sha256.as_deref(),
        now_ms,
    )? {
        state.broadcast_command(&confirmed_cmd);
    }
    if let Some(summary) = req.mcp_gateway.clone() {
        state.broadcast_event(WsEvent::McpStatusUpdated(WsMcpStatusUpdatedPayload {
            machine_id: machine_id.clone(),
            summary,
            at_ms: now_ms,
        }));
    }
    if !outcome.was_online || !outcome.changed.is_empty() || !outcome.removed_sessions.is_empty() {
        broadcast_session_changes(
            &state,
            &machine_id,
            &req.machine_name,
            outcome.was_online,
            &outcome.changed,
            &outcome.removed_sessions,
            now_ms,
        )?;
    }
    let response = match outcome.response {
        Some(response) => response,
        None => return Err(ApiError::internal("sync response missing")),
    };
    Ok(Json(response))
}

/// `POST /api/v2/monitor/heartbeat` 处理不携带会话快照的轻量心跳。
pub async fn monitor_heartbeat(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<MonitorHeartbeatRequest>,
) -> Result<Json<MonitorHeartbeatResponse>, ApiError> {
    if req.machine_id.trim().is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = req.machine_id.trim().to_owned();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }
    let was_online = state
        .store
        .get_machine(&req.machine_id)?
        .is_some_and(|machine| machine.online);
    let response = state.store.apply_monitor_heartbeat(&req)?;
    if !was_online {
        if let Some(machine) = state.store.get_machine(&req.machine_id)? {
            state.broadcast_event(WsEvent::MachineOnline(machine));
        }
    }
    Ok(Json(response))
}

fn broadcast_session_changes(
    state: &AppState,
    machine_id: &str,
    request_machine_name: &str,
    was_online: bool,
    changed: &[core_types::session::Session],
    removed_sessions: &[(String, String)],
    now_ms: i64,
) -> Result<(), ApiError> {
    let machine = state.store.get_machine(machine_id)?;
    let display_machine_name = machine
        .as_ref()
        .map(|m| m.machine_name.clone())
        .or_else(|| {
            let trimmed = request_machine_name.trim();
            (!trimmed.is_empty()).then_some(trimmed.to_owned())
        });
    if !was_online {
        if let Some(m) = machine {
            state.broadcast_event(WsEvent::MachineOnline(m));
        }
    }
    for session in changed {
        state.broadcast_event(WsEvent::SessionUpsert(session.clone()));
        let is_root = session
            .parent_session_id
            .as_deref()
            .map_or(true, |p| p.trim().is_empty());
        if is_root && matches!(session.state, SessionState::Confirm | SessionState::Done) {
            state.broadcast_event(WsEvent::Notification(NotificationPayload {
                machine_id: session.machine_id.clone(),
                machine_name: session
                    .machine_name
                    .clone()
                    .or_else(|| display_machine_name.clone()),
                agent: session.agent.clone(),
                session_id: session.session_id.clone(),
                display_name: Some(session.display_name.clone()),
                parent_session_id: None,
                state: session.state,
                confidence: session.confidence,
                attention_reason: session.attention_reason.clone(),
                color: String::from(session.state.color()),
                message: session.message.clone(),
                at_ms: now_ms,
            }));
        }
    }
    for (agent, session_id) in removed_sessions {
        state.broadcast_event(WsEvent::SessionRemove(SessionRemovedPayload {
            machine_id: machine_id.to_owned(),
            agent: agent.clone(),
            session_id: session_id.clone(),
            at_ms: now_ms,
        }));
    }
    Ok(())
}

/// `GET /api/v2/machines` 列出全部已注册设备。
pub async fn list_machines(
    State(state): State<Arc<AppState>>,
) -> Result<Json<MachineListResponse>, ApiError> {
    let machines = state.store.list_machines()?;
    Ok(Json(MachineListResponse { machines }))
}

/// `PATCH /api/v2/machines/{id}` 重命名设备并锁定自定义名称（`name_locked = true`）。
pub async fn rename_machine(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
    ApiJson(req): ApiJson<RenameMachineRequest>,
) -> Result<Json<RenameMachineResponse>, ApiError> {
    let trimmed = req.machine_name.trim();
    if trimmed.is_empty() {
        return Err(ApiError::invalid_request("machine_name is required"));
    }
    let machine = state.store.rename_machine(&machine_id, trimmed)?;
    state.broadcast_event(WsEvent::MachineOnline(machine.clone()));
    Ok(Json(RenameMachineResponse { machine }))
}

/// `DELETE /api/v2/machines/{id}` 级联删除设备并断开其常驻采集端长连接。
pub async fn delete_machine(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<DeleteMachineResponse>, ApiError> {
    state.store.delete_machine(&machine_id)?;
    state.hub.disconnect_monitor(&machine_id);
    state.broadcast_event(WsEvent::MachineDeleted(MachineDeletedPayload {
        machine_id: machine_id.clone(),
        at_ms: now_timestamp_ms(),
    }));
    Ok(Json(DeleteMachineResponse {
        ok: true,
        machine_id,
    }))
}

/// `GET /api/v2/machines/{id}/sessions` 查询指定设备的当前活跃会话列表。
pub async fn list_machine_sessions(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<MachineSessionsResponse>, ApiError> {
    let sessions = state.store.list_sessions(&machine_id)?;
    Ok(Json(MachineSessionsResponse {
        machine_id,
        sessions,
    }))
}

/// `GET /api/v2/history` 游标分页查询状态流转历史。
pub async fn list_history(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<HistoryQuery>,
) -> Result<Json<HistoryListResponse>, ApiError> {
    let resp = state.store.list_history(&query)?;
    Ok(Json(resp))
}

#[derive(Debug, Default, Deserialize)]
pub struct SessionHistoryQueryParams {
    #[serde(default, alias = "q")]
    pub query: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub sort: Option<SessionHistorySort>,
    #[serde(default)]
    pub rollup_subagents: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub offset: Option<usize>,
}

/// `GET /api/v2/sessions/history` 合并子代理归档会话历史查询（支持 FTS5 trigram 搜索与游标分页）。
pub async fn list_session_history(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<SessionHistoryQueryParams>,
) -> Result<Json<SessionHistoryResponse>, ApiError> {
    let from_ms = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to_ms = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let rollup_subagents = raw
        .rollup_subagents
        .as_deref()
        .map_or(true, |v| parse_bool_flag(Some(v)));

    let query = SessionHistoryQuery {
        query: raw.query,
        machine_id: raw.machine_id,
        agent: raw.agent,
        from_ms,
        to_ms,
        sort: raw.sort.unwrap_or_default(),
        rollup_subagents,
        limit: raw.limit,
        cursor: raw.cursor,
        offset: raw.offset,
    };
    let resp = state.store.list_session_history(&query)?;
    Ok(Json(resp))
}
