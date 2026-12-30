use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::header::{
    CACHE_CONTROL, CONTENT_DISPOSITION, CONTENT_TYPE, LOCATION,
};
use axum::http::{HeaderMap, HeaderName, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use core_types::command::{
    BatchUpgradeRequest, BatchUpgradeResponse, CommandListQuery, CommandListResponse,
    CommandPayload, CommandProgressRequest, CommandResultRequest, CommandType, CommandsPullRequest,
    CommandsPullResponse, EnqueueCommandRequest, EnqueueCommandResponse, MachineCommand,
    ReleaseHistoryResponse, ReleaseInfoResponse, COMMAND_APP_MONITOR,
};
use serde::Deserialize;
use store::StoreError;

use crate::error::ApiError;
use crate::handlers::{parse_bool_flag, ApiJson, ApiQuery};
use crate::releases::{validate_release_download_url, ReleaseDownloadResolution};
use crate::state::AppState;

const MAX_BATCH_UPGRADE_TARGETS: usize = 100;

/// `POST /api/v2/machines/{id}/commands` 入队单台设备的远程运维命令。
pub async fn enqueue_command(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
    ApiJson(req): ApiJson<EnqueueCommandRequest>,
) -> Result<Json<EnqueueCommandResponse>, ApiError> {
    if req.command_type == CommandType::SelfUpdate {
        if let Some(ref url) = req.payload.download_url {
            validate_release_download_url(url).map_err(ApiError::invalid_request)?;
        }
    }

    match state.store.enqueue_command(&machine_id, &req) {
        Ok(cmd) => {
            state.broadcast_command(&cmd);
            state.push_command_to_monitor(&cmd);
            Ok(Json(EnqueueCommandResponse {
                command_id: cmd.id.clone(),
                status: cmd.status,
                command: Some(cmd),
            }))
        }
        Err(StoreError::UpgradeInProgress(existing)) => {
            // 同一设备已有在途自更新时幂等返回原活跃命令，避免并发覆盖。
            Ok(Json(EnqueueCommandResponse {
                command_id: existing.id.clone(),
                status: existing.status,
                command: Some(*existing),
            }))
        }
        Err(err) => Err(err.into()),
    }
}

#[derive(Debug, Default, Deserialize)]
pub struct CommandListQueryParams {
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default, rename = "type")]
    pub command_type: Option<CommandType>,
    #[serde(default)]
    pub active_only: Option<String>,
    #[serde(default)]
    pub recent_sec: Option<u32>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// `GET /api/v2/commands` 查询远程命令列表（兼容 `active_only=1` 与 `active_only=true`）。
pub async fn list_commands(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<CommandListQueryParams>,
) -> Result<Json<CommandListResponse>, ApiError> {
    let query = CommandListQuery {
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        command_type: raw.command_type,
        active_only: parse_bool_flag(raw.active_only.as_deref()),
        recent_sec: raw.recent_sec,
        limit: raw.limit,
    };
    let commands = state.store.list_commands(&query)?;
    Ok(Json(CommandListResponse { commands }))
}

/// `POST /api/v2/commands/pull` 采集端串行拉取并租用待执行命令。
pub async fn pull_commands(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<CommandsPullRequest>,
) -> Result<Json<CommandsPullResponse>, ApiError> {
    let machine_id = req.machine_id.trim();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    let limit = req.limit.unwrap_or(1).clamp(1, 16);
    let commands = state.store.pull_commands(machine_id, limit)?;
    for cmd in &commands {
        state.broadcast_command(cmd);
    }
    Ok(Json(CommandsPullResponse { commands }))
}

/// `GET /api/v2/commands/{id}` 查询单条远程命令详情。
pub async fn get_command(
    State(state): State<Arc<AppState>>,
    Path(command_id): Path<String>,
) -> Result<Json<MachineCommand>, ApiError> {
    Ok(Json(state.store.get_command(&command_id)?))
}

/// `POST /api/v2/commands/{id}/progress` 采集端上报阶段进度并续期租约。
pub async fn update_command_progress(
    State(state): State<Arc<AppState>>,
    Path(command_id): Path<String>,
    ApiJson(req): ApiJson<CommandProgressRequest>,
) -> Result<Json<MachineCommand>, ApiError> {
    let cmd = state.store.update_command_progress(&command_id, &req)?;
    state.broadcast_command(&cmd);
    Ok(Json(cmd))
}

/// `POST /api/v2/commands/{id}/result`（含别名 `/complete`）采集端回报命令终态。
pub async fn complete_command(
    State(state): State<Arc<AppState>>,
    Path(command_id): Path<String>,
    ApiJson(req): ApiJson<CommandResultRequest>,
) -> Result<Json<MachineCommand>, ApiError> {
    let cmd = state.store.complete_command(&command_id, &req)?;
    state.broadcast_command(&cmd);
    Ok(Json(cmd))
}

/// `POST /api/v2/upgrades/batch` 批量为多台设备下发 `self_update` 平滑自更新命令。
pub async fn batch_upgrade(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<BatchUpgradeRequest>,
) -> Result<Json<BatchUpgradeResponse>, ApiError> {
    if req.targets.is_empty() {
        return Err(ApiError::invalid_request("targets must not be empty"));
    }
    if req.targets.len() > MAX_BATCH_UPGRADE_TARGETS {
        return Err(ApiError::invalid_request(format!(
            "targets exceeds max batch size ({MAX_BATCH_UPGRADE_TARGETS})"
        )));
    }

    // 入队前统一完成 SSRF 预校验，任一目标地址不合法则整批拒绝。
    for target in &req.targets {
        if target.machine_id.trim().is_empty() {
            return Err(ApiError::invalid_request("target machine_id is required"));
        }
        if let Some(ref url) = target.download_url {
            validate_release_download_url(url).map_err(ApiError::invalid_request)?;
        }
    }

    let mut commands = Vec::with_capacity(req.targets.len());
    let mut skipped = Vec::new();

    for target in req.targets {
        let mid = target.machine_id.trim().to_owned();
        let enq = EnqueueCommandRequest {
            app: String::from(COMMAND_APP_MONITOR),
            command_type: CommandType::SelfUpdate,
            payload: CommandPayload {
                target_version: target.target_version.or_else(|| req.target_version.clone()),
                download_url: target.download_url,
                sha256: target.sha256,
                ..CommandPayload::default()
            },
        };
        match state.store.enqueue_command(&mid, &enq) {
            Ok(cmd) => {
                state.broadcast_command(&cmd);
                state.push_command_to_monitor(&cmd);
                commands.push(cmd);
            }
            Err(StoreError::UpgradeInProgress(existing)) => {
                skipped.push(mid);
                commands.push(*existing);
            }
            Err(StoreError::MachineNotFound(_)) => {
                skipped.push(mid);
            }
            Err(err) => return Err(err.into()),
        }
    }

    Ok(Json(BatchUpgradeResponse { commands, skipped }))
}

#[derive(Debug, Default, Deserialize)]
pub struct ReleaseLatestQuery {
    #[serde(default)]
    pub refresh: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
pub struct ReleaseHistoryQuery {
    #[serde(default)]
    pub refresh: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// `GET /api/v2/releases` 获取历史发布版本及更新日志列表。
pub async fn release_history(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<ReleaseHistoryQuery>,
) -> Result<Json<ReleaseHistoryResponse>, ApiError> {
    let force = parse_bool_flag(query.refresh.as_deref());
    let limit = query.limit.unwrap_or(20);
    let resp = state
        .releases
        .history(force, limit)
        .await
        .map_err(ApiError::upstream)?;
    Ok(Json(resp))
}

/// `GET /api/v2/releases/latest` 获取软件源最新版本与各平台二进制资产清单。
pub async fn release_latest(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<ReleaseLatestQuery>,
) -> Result<Json<ReleaseInfoResponse>, ApiError> {
    let force = parse_bool_flag(query.refresh.as_deref());
    let info = state
        .releases
        .latest(force)
        .await
        .map_err(ApiError::upstream)?;
    Ok(Json(info))
}

#[derive(Debug, Default, Deserialize)]
pub struct ReleaseDownloadQuery {
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub os: Option<String>,
    #[serde(default)]
    pub arch: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub proxy: Option<String>,
}

/// `GET /api/v2/releases/download` 代理或本地直传发布二进制文件（支持匿名与鉴权访问）。
pub async fn release_download(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<ReleaseDownloadQuery>,
) -> Result<Response, ApiError> {
    let proxy = parse_bool_flag(query.proxy.as_deref());
    let resolved = state
        .releases
        .resolve_download(
            query.version.as_deref(),
            query.os.as_deref(),
            query.arch.as_deref(),
            query.name.as_deref(),
            proxy,
        )
        .await
        .map_err(|msg| {
            if msg.contains("not found") || msg.contains("missing") {
                ApiError::not_found(msg)
            } else {
                ApiError::upstream(msg)
            }
        })?;

    match resolved {
        ReleaseDownloadResolution::Redirect {
            url,
            version,
            sha256,
        } => {
            let mut headers = HeaderMap::new();
            let loc = HeaderValue::from_str(&url)
                .map_err(|_| ApiError::upstream("invalid redirect location"))?;
            headers.insert(LOCATION, loc);
            if let Ok(ver_val) = HeaderValue::from_str(&version) {
                headers.insert(HeaderName::from_static("x-release-version"), ver_val);
            }
            if let Some(hash) = sha256 {
                if let Ok(val) = HeaderValue::from_str(&hash) {
                    headers.insert(HeaderName::from_static("x-checksum-sha256"), val.clone());
                    headers.insert(HeaderName::from_static("x-content-sha256"), val);
                }
            }
            Ok((StatusCode::FOUND, headers).into_response())
        }
        ReleaseDownloadResolution::LocalFile {
            path,
            filename,
            version,
            sha256,
        } => {
            let bytes = tokio::fs::read(&path)
                .await
                .map_err(|e| ApiError::internal(format!("read cached release file: {e}")))?;
            let mut headers = HeaderMap::new();
            headers.insert(
                CONTENT_TYPE,
                HeaderValue::from_static("application/octet-stream"),
            );
            headers.insert(
                CACHE_CONTROL,
                HeaderValue::from_static("public, max-age=300"),
            );
            if let Ok(disp) = HeaderValue::from_str(&format!("attachment; filename=\"{filename}\""))
            {
                headers.insert(CONTENT_DISPOSITION, disp);
            }
            if let Ok(ver_val) = HeaderValue::from_str(&version) {
                headers.insert(HeaderName::from_static("x-release-version"), ver_val);
            }
            if let Some(hash) = sha256 {
                if let Ok(val) = HeaderValue::from_str(&hash) {
                    headers.insert(HeaderName::from_static("x-checksum-sha256"), val.clone());
                    headers.insert(HeaderName::from_static("x-content-sha256"), val);
                }
            }
            Ok((StatusCode::OK, headers, bytes).into_response())
        }
    }
}
