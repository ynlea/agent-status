use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::header::{ETAG, IF_NONE_MATCH};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use core_types::common::now_timestamp_ms;
use core_types::mcp::{
    McpAgentVisibilityBatchRequest, McpAgentVisibilityBatchResponse, McpAnalyticsQuery,
    McpAnalyticsResponse, McpCallStatus, McpCallsListResponse, McpCallsQuery,
    McpClientImportResult, McpConfigSnapshot, McpDeviceOverride, McpEntryTokenUpsertRequest,
    McpEntryTokensListResponse, McpGatewayReportRequest, McpGatewayReportResponse,
    McpGatewaySettings, McpImportCommitRequest, McpLiveCallEvent, McpMachineDetailResponse,
    McpMachinesOverviewResponse, McpMutationResponse, McpProject, McpProjectsListResponse,
    McpSecretUpsertRequest, McpSecretsListResponse, McpToolOverride, McpToolOverridesListResponse,
    McpUpstreamTemplate, McpUpstreamsListResponse, MCP_SCOPE_GLOBAL,
};
use core_types::ws::{WsEvent, WsMcpCallsUpdatedPayload, WsMcpStatusUpdatedPayload};
use serde::{Deserialize, Serialize};
use store::StoreError;

use crate::error::ApiError;
use crate::handlers::{parse_query_timestamp_ms, ApiJson, ApiQuery};
use crate::state::AppState;

const SEVEN_DAYS_MS: i64 = 7 * 24 * 3600 * 1000;

fn empty_mcp_mutation(version: i64) -> McpMutationResponse {
    McpMutationResponse {
        ok: true,
        version,
        settings: None,
        upstream: None,
        project: None,
        device_override: None,
        secret: None,
        token: None,
        tool_override: None,
    }
}

/// `GET /api/v2/mcp/config` 获取脱敏后的 MCP 网关完整配置快照。
pub async fn get_mcp_config(
    State(state): State<Arc<AppState>>,
) -> Result<Json<McpConfigSnapshot>, ApiError> {
    Ok(Json(state.store.get_mcp_config_snapshot()?))
}

/// `GET /api/v2/mcp/settings` 获取 MCP 网关全局设置。
pub async fn get_mcp_settings(
    State(state): State<Arc<AppState>>,
) -> Result<Json<McpGatewaySettings>, ApiError> {
    Ok(Json(state.store.get_mcp_config_snapshot()?.settings))
}

/// `PUT/PATCH /api/v2/mcp/settings` 更新 MCP 网关全局设置并推送版本变更。
pub async fn update_mcp_settings(
    State(state): State<Arc<AppState>>,
    ApiJson(settings): ApiJson<McpGatewaySettings>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (saved, version) = state.store.update_mcp_settings(&settings)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("settings_updated"));
    Ok(Json(McpMutationResponse {
        settings: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

/// `GET /api/v2/mcp/upstreams` 列出全部全局上游 MCP 模板。
pub async fn list_mcp_upstreams(
    State(state): State<Arc<AppState>>,
) -> Result<Json<McpUpstreamsListResponse>, ApiError> {
    let snap = state.store.get_mcp_config_snapshot()?;
    Ok(Json(McpUpstreamsListResponse {
        version: snap.version,
        items: snap.upstreams,
    }))
}

/// `POST /api/v2/mcp/upstreams` 创建或更新上游 MCP 模板。
pub async fn create_mcp_upstream(
    State(state): State<Arc<AppState>>,
    ApiJson(upstream): ApiJson<McpUpstreamTemplate>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (saved, version) = state.store.upsert_mcp_upstream(&upstream)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("upstream_upserted"));
    Ok(Json(McpMutationResponse {
        upstream: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

/// `PUT/PATCH /api/v2/mcp/upstreams/{id}` 更新指定上游 MCP 模板。
pub async fn update_mcp_upstream(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(mut upstream): ApiJson<McpUpstreamTemplate>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    upstream.id = id;
    let (saved, version) = state.store.upsert_mcp_upstream(&upstream)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("upstream_updated"));
    Ok(Json(McpMutationResponse {
        upstream: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

#[derive(Debug, Default, Deserialize)]
pub struct ScopeQuery {
    #[serde(default)]
    pub scope: Option<String>,
}

/// `DELETE /api/v2/mcp/upstreams/{id}` 删除上游 MCP 模板。
pub async fn delete_mcp_upstream(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiQuery(q): ApiQuery<ScopeQuery>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let scope = q.scope.as_deref().unwrap_or(MCP_SCOPE_GLOBAL);
    let version = state.store.delete_mcp_upstream(scope, &id)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("upstream_deleted"));
    Ok(Json(empty_mcp_mutation(version)))
}

/// `POST /api/v2/mcp/agents/visibility/batch` 批量更新客户端维度 MCP 可见性规则。
pub async fn batch_mcp_agent_visibility(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<McpAgentVisibilityBatchRequest>,
) -> Result<Json<McpAgentVisibilityBatchResponse>, ApiError> {
    let resp = state.store.batch_update_mcp_agent_visibility(&req)?;
    state
        .hub
        .notify_mcp_config_updated(resp.version, None, Some("agent_visibility_batch"));
    Ok(Json(resp))
}

/// `GET /api/v2/mcp/projects` 列出全部 MCP 项目分组及其绑定上游。
pub async fn list_mcp_projects(
    State(state): State<Arc<AppState>>,
) -> Result<Json<McpProjectsListResponse>, ApiError> {
    let snap = state.store.get_mcp_config_snapshot()?;
    Ok(Json(McpProjectsListResponse {
        version: snap.version,
        items: snap.projects,
    }))
}

/// `POST /api/v2/mcp/projects` 创建或更新 MCP 项目分组。
pub async fn create_mcp_project(
    State(state): State<Arc<AppState>>,
    ApiJson(project): ApiJson<McpProject>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (saved, version) = state.store.upsert_mcp_project(&project)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("project_upserted"));
    Ok(Json(McpMutationResponse {
        project: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

/// `PUT/PATCH /api/v2/mcp/projects/{id}` 更新指定 MCP 项目分组。
pub async fn update_mcp_project(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(mut project): ApiJson<McpProject>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    project.id = id;
    let (saved, version) = state.store.upsert_mcp_project(&project)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("project_updated"));
    Ok(Json(McpMutationResponse {
        project: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

/// `DELETE /api/v2/mcp/projects/{id}` 删除 MCP 项目分组。
pub async fn delete_mcp_project(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let version = state.store.delete_mcp_project(&id)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("project_deleted"));
    Ok(Json(empty_mcp_mutation(version)))
}

/// `PUT /api/v2/mcp/projects/{project_id}/upstreams/{upstream_id}` 写入项目作用域专属 MCP 上游。
pub async fn upsert_mcp_project_upstream(
    State(state): State<Arc<AppState>>,
    Path((project_id, upstream_id)): Path<(String, String)>,
    ApiJson(mut upstream): ApiJson<McpUpstreamTemplate>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    upstream.id = upstream_id;
    upstream.scope = Some(project_id);
    let (saved, version) = state.store.upsert_mcp_upstream(&upstream)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("project_upstream_upserted"));
    Ok(Json(McpMutationResponse {
        upstream: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

/// `DELETE /api/v2/mcp/projects/{project_id}/upstreams/{upstream_id}` 删除项目作用域专属 MCP 上游。
pub async fn delete_mcp_project_upstream(
    State(state): State<Arc<AppState>>,
    Path((project_id, upstream_id)): Path<(String, String)>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let version = state.store.delete_mcp_upstream(&project_id, &upstream_id)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("project_upstream_deleted"));
    Ok(Json(empty_mcp_mutation(version)))
}

/// `GET /api/v2/mcp/machines`（含别名 `/overview`、`/devices`）列出多设备 MCP 网关运行概览。
pub async fn list_mcp_machines(
    State(state): State<Arc<AppState>>,
) -> Result<Json<McpMachinesOverviewResponse>, ApiError> {
    Ok(Json(state.store.list_mcp_machines()?))
}

/// `GET /api/v2/mcp/machines/{id}`（含别名 `/status`、`/devices/{id}`）获取单机 MCP 网关详情。
pub async fn get_mcp_machine_detail(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<McpMachineDetailResponse>, ApiError> {
    Ok(Json(state.store.get_mcp_machine_detail(&machine_id)?))
}

/// `GET /api/v2/mcp/machines/{id}/override` 查询单机 MCP 配置覆盖项。
pub async fn get_mcp_device_override(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<McpDeviceOverride>, ApiError> {
    Ok(Json(state.store.get_mcp_device_override(&machine_id)?))
}

/// `PUT/PATCH /api/v2/mcp/machines/{id}/override` 更新单机 MCP 覆盖配置并定向推送同步通知。
pub async fn update_mcp_device_override(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
    ApiJson(mut ov): ApiJson<McpDeviceOverride>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    ov.machine_id = machine_id.clone();
    let (saved, version) = state.store.upsert_mcp_device_override(&ov)?;
    state.hub.notify_mcp_config_updated(
        version,
        Some(&machine_id),
        Some("device_override_updated"),
    );
    Ok(Json(McpMutationResponse {
        device_override: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

/// `POST /api/v2/mcp/machines/{id}/sync` 触发单机 MCP 网关配置同步。
pub async fn sync_mcp_machine(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let version = state.store.get_mcp_config_version()?;
    state
        .hub
        .notify_mcp_config_updated(version, Some(&machine_id), Some("machine_sync"));
    Ok(Json(empty_mcp_mutation(version)))
}

/// `GET /api/v2/mcp/secrets` 列出密钥库脱敏元数据（绝不回传明文）。
pub async fn list_mcp_secrets(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<ScopeQuery>,
) -> Result<Json<McpSecretsListResponse>, ApiError> {
    let version = state.store.get_mcp_config_version()?;
    let items = state.store.list_mcp_secrets(q.scope.as_deref())?;
    Ok(Json(McpSecretsListResponse { version, items }))
}

/// `PUT /api/v2/mcp/secrets/{name}` 以 HKDF + AES-256-GCM 写入中心密钥库。
pub async fn upsert_mcp_secret(
    State(state): State<Arc<AppState>>,
    Path(name): Path<String>,
    ApiJson(req): ApiJson<McpSecretUpsertRequest>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let scope = req.scope.as_deref().unwrap_or(MCP_SCOPE_GLOBAL);
    let (meta, version) =
        state
            .store
            .upsert_mcp_secret(scope, &name, req.description.as_deref(), &req.value)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("secret_upserted"));
    Ok(Json(McpMutationResponse {
        secret: Some(meta),
        ..empty_mcp_mutation(version)
    }))
}

/// `DELETE /api/v2/mcp/secrets/{name}` 删除密钥条目。
pub async fn delete_mcp_secret(
    State(state): State<Arc<AppState>>,
    Path(name): Path<String>,
    ApiQuery(q): ApiQuery<ScopeQuery>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let scope = q.scope.as_deref().unwrap_or(MCP_SCOPE_GLOBAL);
    let version = state.store.delete_mcp_secret(scope, &name)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("secret_deleted"));
    Ok(Json(empty_mcp_mutation(version)))
}

/// `GET /api/v2/mcp/tokens` 列出入口访问令牌（掩码形式；若密钥库就绪则确保默认令牌存在）。
pub async fn list_mcp_entry_tokens(
    State(state): State<Arc<AppState>>,
) -> Result<Json<McpEntryTokensListResponse>, ApiError> {
    match state.store.ensure_default_mcp_entry_token() {
        Ok((_, version, created)) if created => {
            state
                .hub
                .notify_mcp_config_updated(version, None, Some("default_token_created"));
        }
        Ok(_) | Err(StoreError::SecretKeyMissing) => {}
        Err(err) => return Err(err.into()),
    }
    let version = state.store.get_mcp_config_version()?;
    let items = state.store.list_mcp_entry_tokens()?;
    Ok(Json(McpEntryTokensListResponse { version, items }))
}

/// `POST /api/v2/mcp/tokens` 创建新的客户端入口令牌。
pub async fn create_mcp_entry_token(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<McpEntryTokenUpsertRequest>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (tok, version) = state.store.create_mcp_entry_token(&req, false)?;
    state
        .hub
        .notify_mcp_config_updated(version, tok.machine_id.as_deref(), Some("token_created"));
    Ok(Json(McpMutationResponse {
        token: Some(tok),
        ..empty_mcp_mutation(version)
    }))
}

/// `PUT/PATCH /api/v2/mcp/tokens/{id}` 更新入口令牌元信息。
pub async fn update_mcp_entry_token(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(req): ApiJson<McpEntryTokenUpsertRequest>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (tok, version) = state.store.update_mcp_entry_token(&id, &req)?;
    state
        .hub
        .notify_mcp_config_updated(version, tok.machine_id.as_deref(), Some("token_updated"));
    Ok(Json(McpMutationResponse {
        token: Some(tok),
        ..empty_mcp_mutation(version)
    }))
}

/// `POST /api/v2/mcp/tokens/{id}/rotate` 轮换入口令牌密文并返回新明文（一次性展示）。
pub async fn rotate_mcp_entry_token(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (tok, version) = state.store.rotate_mcp_entry_token(&id)?;
    state
        .hub
        .notify_mcp_config_updated(version, tok.machine_id.as_deref(), Some("token_rotated"));
    Ok(Json(McpMutationResponse {
        token: Some(tok),
        ..empty_mcp_mutation(version)
    }))
}

/// `GET /api/v2/mcp/tokens/{id}/reveal` 解密并返回指定入口令牌明文供复制配置。
pub async fn reveal_mcp_entry_token(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let tok = state.store.reveal_mcp_entry_token(&id)?;
    let version = state.store.get_mcp_config_version()?;
    Ok(Json(McpMutationResponse {
        token: Some(tok),
        ..empty_mcp_mutation(version)
    }))
}

/// `DELETE /api/v2/mcp/tokens/{id}` 删除入口令牌。
pub async fn delete_mcp_entry_token(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let version = state.store.delete_mcp_entry_token(&id)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("token_deleted"));
    Ok(Json(empty_mcp_mutation(version)))
}

#[derive(Debug, Default, Deserialize)]
pub struct ToolOverrideListQuery {
    #[serde(default)]
    pub service_id: Option<String>,
}

/// `GET /api/v2/mcp/tool-overrides` 列出工具别名与描述覆盖配置。
pub async fn list_mcp_tool_overrides(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<ToolOverrideListQuery>,
) -> Result<Json<McpToolOverridesListResponse>, ApiError> {
    let version = state.store.get_mcp_config_version()?;
    let items = state
        .store
        .list_mcp_tool_overrides(q.service_id.as_deref())?;
    Ok(Json(McpToolOverridesListResponse { version, items }))
}

/// `PUT /api/v2/mcp/tool-overrides` 写入或更新工具名称/描述覆盖。
pub async fn upsert_mcp_tool_override(
    State(state): State<Arc<AppState>>,
    ApiJson(ov): ApiJson<McpToolOverride>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let (saved, version) = state.store.upsert_mcp_tool_override(&ov)?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("tool_override_upserted"));
    Ok(Json(McpMutationResponse {
        tool_override: Some(saved),
        ..empty_mcp_mutation(version)
    }))
}

#[derive(Debug, Deserialize)]
pub struct DeleteToolOverrideQuery {
    pub service_id: String,
    pub original_tool_name: String,
    #[serde(default)]
    pub scope_type: Option<String>,
    #[serde(default)]
    pub scope_id: Option<String>,
}

/// `DELETE /api/v2/mcp/tool-overrides` 删除工具覆盖条目。
pub async fn delete_mcp_tool_override(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<DeleteToolOverrideQuery>,
) -> Result<Json<McpMutationResponse>, ApiError> {
    let scope_type = q.scope_type.as_deref().unwrap_or("default");
    let version = state.store.delete_mcp_tool_override(
        &q.service_id,
        &q.original_tool_name,
        scope_type,
        q.scope_id.as_deref(),
    )?;
    state
        .hub
        .notify_mcp_config_updated(version, None, Some("tool_override_deleted"));
    Ok(Json(empty_mcp_mutation(version)))
}

#[derive(Debug, Default, Deserialize)]
pub struct McpSyncQuery {
    pub machine_id: String,
    #[serde(default)]
    pub version: Option<i64>,
    #[serde(default)]
    pub hash: Option<String>,
}

/// `GET /api/v2/mcp/sync` 采集端拉取含解密凭据的 MCP 同步信封（版本/哈希未变时返回 `304`）。
pub async fn sync_mcp(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    ApiQuery(q): ApiQuery<McpSyncQuery>,
) -> Result<Response, ApiError> {
    let machine_id = q.machine_id.trim();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    let envelope = state.store.build_mcp_sync_envelope(machine_id)?;

    let if_none_match = headers
        .get(IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().trim_matches('"'));

    let hash_matched = q
        .hash
        .as_deref()
        .is_some_and(|h| h.trim() == envelope.config_hash)
        || if_none_match.is_some_and(|h| h == envelope.config_hash);
    let version_matched = q.version.is_some_and(|v| v == envelope.version && v > 0);

    if hash_matched || version_matched {
        let mut resp_headers = HeaderMap::new();
        if let Ok(etag) = HeaderValue::from_str(&format!("\"{}\"", envelope.config_hash)) {
            resp_headers.insert(ETAG, etag);
        }
        return Ok((StatusCode::NOT_MODIFIED, resp_headers).into_response());
    }

    let mut resp_headers = HeaderMap::new();
    if let Ok(etag) = HeaderValue::from_str(&format!("\"{}\"", envelope.config_hash)) {
        resp_headers.insert(ETAG, etag);
    }
    Ok((StatusCode::OK, resp_headers, Json(envelope)).into_response())
}

/// `POST /api/v2/mcp/report` 采集端上报本地 MCP 网关运行态与脱敏调用摘要。
pub async fn report_mcp(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<McpGatewayReportRequest>,
) -> Result<Json<McpGatewayReportResponse>, ApiError> {
    let machine_id = req.machine_id.trim().to_owned();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = machine_id.clone();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }

    let (calls_accepted, config_version) = state.store.apply_mcp_gateway_report(&req)?;
    state.broadcast_event(WsEvent::McpStatusUpdated(WsMcpStatusUpdatedPayload {
        machine_id: machine_id.clone(),
        summary: req.summary,
        at_ms: now_ms,
    }));
    if calls_accepted > 0 {
        state.broadcast_event(WsEvent::McpCallsUpdated(WsMcpCallsUpdatedPayload {
            machine_id,
            accepted: calls_accepted,
            at_ms: now_ms,
        }));
    }

    Ok(Json(McpGatewayReportResponse {
        ok: true,
        calls_accepted,
        config_version,
    }))
}

/// `POST /api/v2/mcp/import/commit` 提交客户端本地旧 MCP 配置一键收编结果。
pub async fn commit_mcp_import(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<McpImportCommitRequest>,
) -> Result<Json<McpClientImportResult>, ApiError> {
    let resp = state.store.commit_mcp_import(&req)?;
    state.hub.notify_mcp_config_updated(
        resp.config_version,
        Some(&req.machine_id),
        Some("import_committed"),
    );
    Ok(Json(resp))
}

#[derive(Debug, Default, Deserialize)]
pub struct McpCallsQueryParams {
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub agent_session_id: Option<String>,
    #[serde(default)]
    pub client: Option<String>,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub upstream_id: Option<String>,
    #[serde(default)]
    pub tool: Option<String>,
    #[serde(default)]
    pub status: Option<McpCallStatus>,
    #[serde(default, alias = "q")]
    pub keyword: Option<String>,
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub offset: Option<usize>,
}

/// `GET /api/v2/mcp/calls` 分页查询脱敏 MCP 工具调用日志与状态计数。
pub async fn list_mcp_calls(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<McpCallsQueryParams>,
) -> Result<Json<McpCallsListResponse>, ApiError> {
    let from_ms = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?;
    let to_ms = parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?;
    let query = McpCallsQuery {
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        session_id: raw.session_id.filter(|s| !s.trim().is_empty()),
        agent_session_id: raw.agent_session_id.filter(|s| !s.trim().is_empty()),
        client: raw.client.filter(|s| !s.trim().is_empty()),
        project_id: raw.project_id.filter(|s| !s.trim().is_empty()),
        upstream_id: raw.upstream_id.filter(|s| !s.trim().is_empty()),
        tool: raw.tool.filter(|s| !s.trim().is_empty()),
        status: raw.status,
        keyword: raw.keyword.filter(|s| !s.trim().is_empty()),
        from_ms,
        to_ms,
        limit: raw.limit,
        cursor: raw.cursor.filter(|s| !s.trim().is_empty()),
        offset: raw.offset,
    };
    Ok(Json(state.store.list_mcp_calls(&query)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct DeleteMcpCallsQuery {
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub before_ms: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct DeleteMcpCallsResponse {
    pub ok: bool,
    pub deleted: u64,
}

/// `DELETE /api/v2/mcp/calls` 按设备或截止时间清理历史 MCP 调用摘要。
pub async fn delete_mcp_calls(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<DeleteMcpCallsQuery>,
) -> Result<Json<DeleteMcpCallsResponse>, ApiError> {
    let before_ms = parse_query_timestamp_ms(raw.before_ms.as_deref())?;
    let deleted = state
        .store
        .delete_mcp_calls(raw.machine_id.as_deref(), before_ms)?;
    Ok(Json(DeleteMcpCallsResponse { ok: true, deleted }))
}

#[derive(Debug, Default, Deserialize)]
pub struct McpAnalyticsQueryParams {
    #[serde(default)]
    pub from_ms: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to_ms: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub agent_session_id: Option<String>,
    #[serde(default)]
    pub client: Option<String>,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub upstream_id: Option<String>,
    #[serde(default)]
    pub group_by: Option<String>,
    #[serde(default)]
    pub tz_offset_min: Option<i32>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// `GET /api/v2/mcp/analytics` 多维 MCP 工具调用耗时与错误率聚合分析。
pub async fn mcp_analytics(
    State(state): State<Arc<AppState>>,
    ApiQuery(raw): ApiQuery<McpAnalyticsQueryParams>,
) -> Result<Json<McpAnalyticsResponse>, ApiError> {
    let now_ms = now_timestamp_ms();
    let to_ms =
        parse_query_timestamp_ms(raw.to_ms.as_deref().or(raw.to.as_deref()))?.unwrap_or(now_ms);
    let from_ms = parse_query_timestamp_ms(raw.from_ms.as_deref().or(raw.from.as_deref()))?
        .unwrap_or_else(|| to_ms.saturating_sub(SEVEN_DAYS_MS));

    let query = McpAnalyticsQuery {
        from_ms,
        to_ms,
        machine_id: raw.machine_id.filter(|s| !s.trim().is_empty()),
        session_id: raw.session_id.filter(|s| !s.trim().is_empty()),
        agent_session_id: raw.agent_session_id.filter(|s| !s.trim().is_empty()),
        client: raw.client.filter(|s| !s.trim().is_empty()),
        project_id: raw.project_id.filter(|s| !s.trim().is_empty()),
        upstream_id: raw.upstream_id.filter(|s| !s.trim().is_empty()),
        group_by: raw.group_by.filter(|s| !s.trim().is_empty()),
        tz_offset_min: raw.tz_offset_min.unwrap_or(0),
        limit: raw.limit,
    };
    Ok(Json(state.store.mcp_analytics(&query)?))
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
pub enum McpLiveIngestPayload {
    Batch { events: Vec<McpLiveCallEvent> },
    Single(Box<McpLiveCallEvent>),
}

#[derive(Debug, Serialize)]
pub struct McpLiveIngestResponse {
    pub ok: bool,
    pub accepted: usize,
    pub watch_active: bool,
}

/// `POST /api/v2/mcp/live/events` HTTP 兜底实时工具调用推流入口（转发给当前活跃观察者）。
pub async fn ingest_mcp_live_events(
    State(state): State<Arc<AppState>>,
    ApiJson(payload): ApiJson<McpLiveIngestPayload>,
) -> Json<McpLiveIngestResponse> {
    let events = match payload {
        McpLiveIngestPayload::Batch { events } => events,
        McpLiveIngestPayload::Single(ev) => vec![*ev],
    };
    let mut accepted = 0_usize;
    let mut watch_active = false;
    for ev in events {
        let mid = ev.machine_id.clone();
        let no_watchers = state.hub.broadcast_mcp_live_call(&mid, ev);
        accepted += 1;
        if !no_watchers {
            watch_active = true;
        }
    }
    Json(McpLiveIngestResponse {
        ok: true,
        accepted,
        watch_active,
    })
}
