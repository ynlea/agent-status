use std::collections::BTreeMap;
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE, ETAG, IF_NONE_MATCH};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use core_types::common::now_timestamp_ms;
use core_types::error::ApiErrorCode;
use core_types::skill::{
    is_valid_skill_slug, SkillAssignment, SkillAssignmentsListResponse, SkillAuditSeverity,
    SkillBatchAssignmentsRequest, SkillBundleMeta, SkillBundleUploadResponse,
    SkillCheckUpdatesRequest, SkillCheckUpdatesResponse, SkillConfigSnapshot,
    SkillFetchPreviewResponse, SkillFetchRequest, SkillImportCommitRequest,
    SkillImportCommitResponse, SkillInstallRequest, SkillMachineStatus,
    SkillMachinesOverviewResponse, SkillMutationResponse, SkillRecord, SkillRecordsListResponse,
    SkillReportRequest, SkillReportResponse, SkillScope, SkillSearchResponse, SkillSettings,
    SkillSource, SkillSourceUpsertRequest, SkillSourcesListResponse, SkillSyncTriggerRequest,
};
use core_types::ws::{WsEvent, WsSkillStatusUpdatedPayload};
use serde::Deserialize;
use sha2::{Digest, Sha256};

use crate::error::ApiError;
use crate::handlers::{ApiJson, ApiOptionalJson, ApiQuery};
use crate::state::AppState;

fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn empty_mutation(version: i64) -> SkillMutationResponse {
    SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: None,
        assignment: None,
        source: None,
        overrides_cleared: false,
    }
}

fn parse_skill_scope_filter(raw: &str) -> Option<SkillScope> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "global" => Some(SkillScope::Global),
        "device_local" | "device" | "local" => Some(SkillScope::DeviceLocal),
        "project" => Some(SkillScope::Project),
        _ => None,
    }
}

fn sanitize_id_fragment(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.trim().chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_lowercase() || lower.is_ascii_digit() || lower == '-' || lower == '_' {
            out.push(lower);
        } else if !out.ends_with('-') && !out.is_empty() {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        String::from("item")
    } else {
        trimmed.chars().take(32).collect()
    }
}

/// 兼容嵌套 `{ "source": SkillSource, "secret_token" }` 与 Flutter 扁平 `SkillSource + token` JSON 载荷。
#[derive(Debug, Deserialize)]
#[serde(untagged)]
pub enum SkillSourcePayload {
    Wrapped(SkillSourceUpsertRequest),
    Flat {
        #[serde(flatten)]
        source: SkillSource,
        #[serde(default, alias = "token")]
        secret_token: Option<String>,
    },
}

impl SkillSourcePayload {
    fn into_parts(self) -> (SkillSource, Option<String>) {
        match self {
            Self::Wrapped(req) => (req.source, req.secret_token),
            Self::Flat {
                source,
                secret_token,
            } => (source, secret_token),
        }
    }
}

/// `GET /api/v2/skills/config` 获取技能中心库完整配置快照。
pub async fn get_skill_config(
    State(state): State<Arc<AppState>>,
) -> Result<Json<SkillConfigSnapshot>, ApiError> {
    Ok(Json(state.store.get_skill_config_snapshot()?))
}

/// `GET /api/v2/skills/settings` 获取全局技能设置。
pub async fn get_skill_settings(
    State(state): State<Arc<AppState>>,
) -> Result<Json<SkillSettings>, ApiError> {
    Ok(Json(state.store.get_skill_settings()?))
}

/// `PUT/PATCH /api/v2/skills/settings` 更新全局技能设置并推送配置版本变更。
pub async fn update_skill_settings(
    State(state): State<Arc<AppState>>,
    ApiJson(settings): ApiJson<SkillSettings>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let (saved, version) = state.store.update_skill_settings(&settings)?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("settings_updated"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: Some(saved),
        skill: None,
        assignment: None,
        source: None,
        overrides_cleared: false,
    }))
}

#[derive(Debug, Default, Deserialize)]
pub struct SkillRecordsQuery {
    #[serde(default)]
    pub scope: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default, alias = "q")]
    pub query: Option<String>,
}

/// `GET /api/v2/skills`（含别名 `/api/v2/skills/records`）列出中心库受管技能（支持作用域/设备/项目/关键词筛选）。
pub async fn list_skills(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<SkillRecordsQuery>,
) -> Result<Json<SkillRecordsListResponse>, ApiError> {
    let version = state.store.get_skill_config_version()?;
    let mut items = state.store.list_skill_records()?;

    if let Some(scope_raw) = q.scope.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(scope) = parse_skill_scope_filter(scope_raw) {
            items.retain(|r| r.scope == scope);
        }
    }
    if let Some(mid) = q
        .machine_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        items.retain(|r| r.machine_id.as_deref() == Some(mid));
    }
    if let Some(pid) = q
        .project_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        items.retain(|r| r.project_id.as_deref() == Some(pid));
    }
    if let Some(needle) = q
        .query
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
    {
        items.retain(|r| {
            r.slug.to_ascii_lowercase().contains(&needle)
                || r.name.to_ascii_lowercase().contains(&needle)
                || r.description
                    .as_deref()
                    .is_some_and(|d| d.to_ascii_lowercase().contains(&needle))
                || r.tags
                    .iter()
                    .any(|t| t.to_ascii_lowercase().contains(&needle))
        });
    }

    Ok(Json(SkillRecordsListResponse { version, items }))
}

/// `POST /api/v2/skills` 新增或更新技能元数据记录。
pub async fn create_skill(
    State(state): State<Arc<AppState>>,
    ApiJson(mut rec): ApiJson<SkillRecord>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    if !is_valid_skill_slug(&rec.slug) {
        return Err(ApiError::invalid_request("invalid skill slug"));
    }
    let now_ms = now_timestamp_ms();
    if rec.id.trim().is_empty() {
        rec.id = format!("sk_{}_{}", rec.slug, now_ms);
    }
    if rec.created_at_ms <= 0 {
        rec.created_at_ms = now_ms;
    }
    if rec.updated_at_ms <= 0 {
        rec.updated_at_ms = now_ms;
    }
    let (saved, version) = state.store.upsert_skill_record(&rec)?;
    state
        .hub
        .notify_skill_config_updated(version, saved.machine_id.as_deref(), Some("skill_upserted"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: Some(saved),
        assignment: None,
        source: None,
        overrides_cleared: false,
    }))
}

/// `GET /api/v2/skills/{id}` 查询单条技能详情。
pub async fn get_skill(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<SkillRecord>, ApiError> {
    Ok(Json(state.store.get_skill_record(&id)?))
}

/// `PUT/PATCH /api/v2/skills/{id}` 按 ID 更新受管技能。
pub async fn update_skill(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(mut rec): ApiJson<SkillRecord>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    if !is_valid_skill_slug(&rec.slug) {
        return Err(ApiError::invalid_request("invalid skill slug"));
    }
    let now_ms = now_timestamp_ms();
    rec.id = id;
    if rec.created_at_ms <= 0 {
        rec.created_at_ms = now_ms;
    }
    rec.updated_at_ms = now_ms;
    let (saved, version) = state.store.upsert_skill_record(&rec)?;
    state
        .hub
        .notify_skill_config_updated(version, saved.machine_id.as_deref(), Some("skill_updated"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: Some(saved),
        assignment: None,
        source: None,
        overrides_cleared: false,
    }))
}

/// `DELETE /api/v2/skills/{id}` 删除受管技能。
pub async fn delete_skill(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let version = state.store.delete_skill_record(&id)?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("skill_deleted"));
    Ok(Json(empty_mutation(version)))
}

#[derive(Debug, Default, Deserialize)]
pub struct SkillAssignmentsQuery {
    #[serde(default)]
    pub skill_id: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
    #[serde(default)]
    pub client_id: Option<String>,
}

/// `GET /api/v2/skills/assignments` 列出技能分配矩阵（支持按技能/设备/客户端过滤）。
pub async fn list_skill_assignments(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<SkillAssignmentsQuery>,
) -> Result<Json<SkillAssignmentsListResponse>, ApiError> {
    let version = state.store.get_skill_config_version()?;
    let mut items = state.store.list_skill_assignments()?;

    if let Some(sid) = q
        .skill_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        items.retain(|a| a.skill_id == sid);
    }
    if let Some(mid) = q
        .machine_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        items.retain(|a| a.machine_id.as_deref() == Some(mid));
    }
    if let Some(cid) = q
        .client_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        items.retain(|a| a.client_id.eq_ignore_ascii_case(cid));
    }

    Ok(Json(SkillAssignmentsListResponse { version, items }))
}

/// `PUT /api/v2/skills/assignments` 写入或更新单条技能分配规则。
pub async fn upsert_skill_assignment(
    State(state): State<Arc<AppState>>,
    ApiJson(assignment): ApiJson<SkillAssignment>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    if assignment.skill_id.trim().is_empty() || assignment.client_id.trim().is_empty() {
        return Err(ApiError::invalid_request(
            "skill_id and client_id are required",
        ));
    }
    let cleared = assignment.clear_machine_overrides;
    let (saved, version) = state.store.upsert_skill_assignment(&assignment)?;
    state.hub.notify_skill_config_updated(
        version,
        saved.machine_id.as_deref(),
        Some("assignment_upserted"),
    );
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: None,
        assignment: Some(saved),
        source: None,
        overrides_cleared: cleared,
    }))
}

/// `POST /api/v2/skills/assignments/batch` 批量更新技能分配规则。
pub async fn batch_upsert_skill_assignments(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<SkillBatchAssignmentsRequest>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let version = state
        .store
        .batch_upsert_skill_assignments(&req.items, req.clear_machine_overrides)?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("assignments_batch"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: None,
        assignment: None,
        source: None,
        overrides_cleared: req.clear_machine_overrides,
    }))
}

#[derive(Debug, Default, Deserialize)]
pub struct DeleteSkillAssignmentQuery {
    pub skill_id: String,
    #[serde(default)]
    pub machine_id: Option<String>,
    pub client_id: String,
    #[serde(default)]
    pub target_key: Option<String>,
    #[serde(default)]
    pub scope: Option<String>,
    #[serde(default)]
    pub project_id: Option<String>,
}

/// `DELETE /api/v2/skills/assignments` 按复合业务键删除技能分配。
pub async fn delete_skill_assignment_by_key(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<DeleteSkillAssignmentQuery>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let scope = q.scope.as_deref().unwrap_or("global");
    let version = state.store.delete_skill_assignment_by_key(
        &q.skill_id,
        q.machine_id.as_deref(),
        &q.client_id,
        q.target_key.as_deref(),
        scope,
        q.project_id.as_deref(),
    )?;
    state.hub.notify_skill_config_updated(
        version,
        q.machine_id.as_deref(),
        Some("assignment_deleted"),
    );
    Ok(Json(empty_mutation(version)))
}

/// `DELETE /api/v2/skills/assignments/{id}` 按 ID 删除技能分配。
pub async fn delete_skill_assignment(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let version = state.store.delete_skill_assignment(&id)?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("assignment_deleted"));
    Ok(Json(empty_mutation(version)))
}

/// `GET /api/v2/skills/sources` 列出已注册技能源（脱敏）。
pub async fn list_skill_sources(
    State(state): State<Arc<AppState>>,
) -> Result<Json<SkillSourcesListResponse>, ApiError> {
    let version = state.store.get_skill_config_version()?;
    let items = state.store.list_skill_sources()?;
    Ok(Json(SkillSourcesListResponse { version, items }))
}

/// `POST /api/v2/skills/sources` 新增或更新技能源（兼容嵌套与扁平 JSON 载荷及可选加密凭据）。
pub async fn create_skill_source(
    State(state): State<Arc<AppState>>,
    ApiJson(payload): ApiJson<SkillSourcePayload>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let (mut source, secret_token) = payload.into_parts();
    let now_ms = now_timestamp_ms();
    if source.id.trim().is_empty() {
        source.id = format!("src_{}_{}", sanitize_id_fragment(&source.name), now_ms);
    }
    if source.created_at_ms <= 0 {
        source.created_at_ms = now_ms;
    }
    if source.updated_at_ms <= 0 {
        source.updated_at_ms = now_ms;
    }
    let (saved, version) = state
        .store
        .upsert_skill_source(&source, secret_token.as_deref())?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("source_upserted"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: None,
        assignment: None,
        source: Some(saved),
        overrides_cleared: false,
    }))
}

/// `GET /api/v2/skills/sources/{id}` 获取单个技能源详情。
pub async fn get_skill_source(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<SkillSource>, ApiError> {
    Ok(Json(state.store.get_skill_source(&id)?))
}

/// `PUT/PATCH /api/v2/skills/sources/{id}` 更新单个技能源（兼容嵌套与扁平载荷）。
pub async fn update_skill_source(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(payload): ApiJson<SkillSourcePayload>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let (mut source, secret_token) = payload.into_parts();
    let now_ms = now_timestamp_ms();
    source.id = id;
    if source.created_at_ms <= 0 {
        source.created_at_ms = now_ms;
    }
    source.updated_at_ms = now_ms;
    let (saved, version) = state
        .store
        .upsert_skill_source(&source, secret_token.as_deref())?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("source_updated"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: None,
        assignment: None,
        source: Some(saved),
        overrides_cleared: false,
    }))
}

/// `DELETE /api/v2/skills/sources/{id}` 删除技能源。
pub async fn delete_skill_source(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let version = state.store.delete_skill_source(&id)?;
    state
        .hub
        .notify_skill_config_updated(version, None, Some("source_deleted"));
    Ok(Json(empty_mutation(version)))
}

/// `POST /api/v2/skills/bundles` 无预设哈希归档上传入口（支持 `.tar.gz` 与 `.zip`，自动静态审计并重打包为内容寻址 `.tar.gz`）。
pub async fn upload_skill_bundle_auto(
    State(state): State<Arc<AppState>>,
    body: Bytes,
) -> Result<Json<SkillBundleUploadResponse>, ApiError> {
    handle_upload_skill_bundle(&state, None, body)
}

/// `POST /api/v2/skills/bundles/{sha256}` 上传内容寻址 `.tar.gz` 技能归档包（严格校验 SHA-256、静态安全审计与压缩体积上限）。
pub async fn upload_skill_bundle(
    State(state): State<Arc<AppState>>,
    Path(sha256): Path<String>,
    body: Bytes,
) -> Result<Json<SkillBundleUploadResponse>, ApiError> {
    let clean_sha = sha256.trim().to_ascii_lowercase();
    if !is_valid_sha256_hex(&clean_sha) {
        return Err(ApiError::invalid_request(
            "sha256 must be 64 lowercase hex characters",
        ));
    }
    handle_upload_skill_bundle(&state, Some(clean_sha), body)
}

fn handle_upload_skill_bundle(
    state: &AppState,
    expected_sha256: Option<String>,
    body: Bytes,
) -> Result<Json<SkillBundleUploadResponse>, ApiError> {
    if body.is_empty() {
        return Err(ApiError::invalid_request("empty bundle payload"));
    }

    let settings = state.store.get_skill_settings()?;
    if settings.max_bundle_compressed_bytes > 0
        && (body.len() as i64) > settings.max_bundle_compressed_bytes
    {
        return Err(ApiError::new(
            ApiErrorCode::PayloadTooLarge,
            format!(
                "bundle exceeds max compressed size ({} bytes)",
                settings.max_bundle_compressed_bytes
            ),
        ));
    }

    if let Some(ref clean_sha) = expected_sha256 {
        let actual_sha = hex::encode(Sha256::digest(&body));
        if actual_sha != *clean_sha {
            return Err(ApiError::invalid_request(format!(
                "bundle sha256 mismatch: expected {clean_sha}, got {actual_sha}"
            )));
        }
    }

    let repack_canonical = expected_sha256.is_none();
    if let Some(ref auditor) = state.skill_auditor {
        let inspected = auditor
            .inspect_bundle(
                &body,
                repack_canonical,
                settings.max_bundle_uncompressed_bytes,
                settings.max_bundle_file_count,
            )
            .map_err(ApiError::invalid_request)?;

        let (bytes_to_store, store_sha) = if let Some(ref canonical) = inspected.canonical_tar_gz {
            (canonical.as_slice(), inspected.bundle.sha256.clone())
        } else {
            let sha = expected_sha256
                .clone()
                .unwrap_or_else(|| hex::encode(Sha256::digest(&body)));
            (body.as_ref(), sha)
        };

        let (_, reused) = state
            .store
            .put_skill_bundle(Some(&store_sha), bytes_to_store)?;
        let mut bundle_meta = inspected.bundle;
        bundle_meta.sha256 = store_sha;
        if bundle_meta.compressed_bytes == 0 {
            bundle_meta.compressed_bytes = bytes_to_store.len() as i64;
        }

        return Ok(Json(SkillBundleUploadResponse {
            ok: true,
            bundle: bundle_meta,
            reused,
            audit: Some(inspected.audit),
            suggested_slug: inspected.suggested_slug,
            name: inspected.name,
            description: inspected.description,
            license: inspected.license,
            compatibility: inspected.compatibility,
            allowed_tools: inspected.allowed_tools,
            metadata: inspected.metadata,
            extensions: inspected.extensions,
            markdown_body: inspected.markdown_body,
            truncated: inspected.truncated,
            warnings: inspected.warnings,
        }));
    }

    let store_sha = expected_sha256.unwrap_or_else(|| hex::encode(Sha256::digest(&body)));
    let (_, reused) = state.store.put_skill_bundle(Some(&store_sha), &body)?;
    Ok(Json(SkillBundleUploadResponse {
        ok: true,
        bundle: SkillBundleMeta {
            sha256: store_sha,
            tree_sha256: None,
            compressed_bytes: body.len() as i64,
            uncompressed_bytes: 0,
            file_count: 0,
            estimated_tokens: None,
            files: Vec::new(),
            created_at_ms: Some(now_timestamp_ms()),
        },
        reused,
        audit: None,
        suggested_slug: None,
        name: None,
        description: None,
        license: None,
        compatibility: None,
        allowed_tools: Vec::new(),
        metadata: BTreeMap::new(),
        extensions: BTreeMap::new(),
        markdown_body: None,
        truncated: false,
        warnings: Vec::new(),
    }))
}

/// `GET /api/v2/skills/bundles/{sha256}` 下载不可变内容寻址技能包。
pub async fn download_skill_bundle(
    State(state): State<Arc<AppState>>,
    Path(sha256): Path<String>,
) -> Result<Response, ApiError> {
    let clean_sha = sha256.trim().to_ascii_lowercase();
    if !is_valid_sha256_hex(&clean_sha) {
        return Err(ApiError::invalid_request("invalid bundle sha256"));
    }
    let bytes = state.store.get_skill_bundle(&clean_sha)?;
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/gzip"));
    headers.insert(
        CACHE_CONTROL,
        HeaderValue::from_static("public, max-age=31536000, immutable"),
    );
    if let Ok(etag) = HeaderValue::from_str(&format!("\"{clean_sha}\"")) {
        headers.insert(ETAG, etag);
    }
    Ok((StatusCode::OK, headers, bytes).into_response())
}

#[derive(Debug, Default, Deserialize)]
pub struct SkillSyncQuery {
    pub machine_id: String,
    #[serde(default)]
    pub version: Option<i64>,
    #[serde(default)]
    pub hash: Option<String>,
}

/// `GET /api/v2/skills/sync` 采集端拉取期望投影配置信封（支持版本/哈希一致时返回 `304 Not Modified`）。
pub async fn sync_skills(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    ApiQuery(q): ApiQuery<SkillSyncQuery>,
) -> Result<Response, ApiError> {
    let machine_id = q.machine_id.trim();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    let envelope = state.store.build_skill_sync_envelope(machine_id)?;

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

/// `POST /api/v2/skills/sync/trigger` 手动触发全部或指定设备立即同步技能配置。
pub async fn trigger_skill_sync(
    State(state): State<Arc<AppState>>,
    ApiOptionalJson(req): ApiOptionalJson<SkillSyncTriggerRequest>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let version = state.store.get_skill_config_version()?;
    let reason = req.reason.as_deref().unwrap_or("manual_trigger");
    state
        .hub
        .notify_skill_config_updated(version, req.machine_id.as_deref(), Some(reason));
    Ok(Json(empty_mutation(version)))
}

/// `POST /api/v2/skills/machines/{id}/sync` 触发单台设备技能投影重同步。
pub async fn sync_skill_machine(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    let version = state.store.get_skill_config_version()?;
    state
        .hub
        .notify_skill_config_updated(version, Some(&machine_id), Some("machine_sync"));
    Ok(Json(empty_mutation(version)))
}

/// `POST /api/v2/skills/report` 采集端回报本机各编码代理的技能投影状态与冲突清单。
pub async fn report_skills(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<SkillReportRequest>,
) -> Result<Json<SkillReportResponse>, ApiError> {
    let machine_id = req.machine_id.trim().to_owned();
    if machine_id.is_empty() {
        return Err(ApiError::invalid_request("machine_id is required"));
    }
    req.machine_id = machine_id.clone();
    let now_ms = now_timestamp_ms();
    if req.reported_at_ms <= 0 {
        req.reported_at_ms = now_ms;
    }

    let config_version = state.store.apply_skill_report(&req)?;
    state.broadcast_event(WsEvent::SkillStatusUpdated(WsSkillStatusUpdatedPayload {
        machine_id,
        status: req.status,
        at_ms: now_ms,
    }));

    Ok(Json(SkillReportResponse {
        ok: true,
        config_version,
    }))
}

/// `GET /api/v2/skills/machines`（含别名 `/overview`、`/devices`）列出多设备技能同步概览。
pub async fn list_skill_machines(
    State(state): State<Arc<AppState>>,
) -> Result<Json<SkillMachinesOverviewResponse>, ApiError> {
    Ok(Json(state.store.list_skill_machines()?))
}

/// `GET /api/v2/skills/machines/{id}`（含别名 `/status`、`/devices/{id}`）查询单机技能投影明细。
pub async fn get_skill_machine_status(
    State(state): State<Arc<AppState>>,
    Path(machine_id): Path<String>,
) -> Result<Json<SkillMachineStatus>, ApiError> {
    Ok(Json(state.store.get_skill_machine_status(&machine_id)?))
}

#[derive(Debug, Default, Deserialize)]
pub struct SkillDiscoverQuery {
    #[serde(default, alias = "q")]
    pub query: String,
    #[serde(default)]
    pub source: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// `GET /api/v2/skills/discover` 搜索公共技能市场（支持 `source` 与 `limit` 筛选）。
pub async fn discover_skills(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<SkillDiscoverQuery>,
) -> Result<Json<SkillSearchResponse>, ApiError> {
    let settings = state.store.get_skill_settings()?;
    if !settings.enable_public_markets {
        return Ok(Json(SkillSearchResponse {
            query: q.query,
            enabled: false,
            items: Vec::new(),
            warnings: vec![String::from("public skill markets disabled in settings")],
        }));
    }

    if let Some(ref discovery) = state.skill_discovery {
        let limit = q.limit.unwrap_or(20).clamp(1, 50);
        let resp = discovery
            .search_markets(
                &q.query,
                q.source.as_deref(),
                limit,
                settings.enable_skills_sh,
                settings.enable_clawhub,
            )
            .await
            .map_err(ApiError::upstream)?;
        return Ok(Json(resp));
    }

    Ok(Json(SkillSearchResponse {
        query: q.query,
        enabled: true,
        items: Vec::new(),
        warnings: vec![String::from("skill marketplace search provider not attached")],
    }))
}

/// `POST /api/v2/skills/fetch` 拉取远端技能预览并执行静态安全审计（同时持久化打包后的归档以便后续直接安装）。
pub async fn fetch_skill_preview(
    State(state): State<Arc<AppState>>,
    ApiJson(mut req): ApiJson<SkillFetchRequest>,
) -> Result<Json<SkillFetchPreviewResponse>, ApiError> {
    let source = if let Some(sid) = req
        .source_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(state.store.get_skill_source(sid)?)
    } else {
        None
    };

    if req.source_input.trim().is_empty() {
        if let Some(ref src) = source {
            if !src.repo_url.trim().is_empty() {
                req.source_input = src.repo_url.clone();
            }
        }
    }
    if req.source_input.trim().is_empty() {
        return Err(ApiError::invalid_request("source_input is required"));
    }

    let token = if let Some(ref src) = source {
        state
            .store
            .resolve_skill_source_token(&src.id, req.fetcher_machine_id.as_deref())?
    } else {
        None
    };
    let settings = state.store.get_skill_settings()?;

    if let Some(ref discovery) = state.skill_discovery {
        let (preview, bundle_bytes) = discovery
            .fetch_preview(req, settings, source, token)
            .await
            .map_err(ApiError::upstream)?;
        if let Some(bytes) = bundle_bytes {
            let clean_sha = preview.bundle.sha256.trim().to_ascii_lowercase();
            if is_valid_sha256_hex(&clean_sha) {
                let _ = state.store.put_skill_bundle(Some(&clean_sha), &bytes)?;
            }
        }
        return Ok(Json(preview));
    }

    Err(ApiError::upstream("skill fetch engine not attached"))
}

/// `POST /api/v2/skills/install` 将已上传并审计的技能写入中心库（默认拦截未显式放行的高风险包 `422 HighRiskBlocked`）。
pub async fn install_skill(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<SkillInstallRequest>,
) -> Result<Json<SkillMutationResponse>, ApiError> {
    if !is_valid_skill_slug(&req.slug) {
        return Err(ApiError::invalid_request("invalid skill slug"));
    }
    let bundle_sha = req.bundle_sha256.trim().to_ascii_lowercase();
    if !is_valid_sha256_hex(&bundle_sha) {
        return Err(ApiError::invalid_request("invalid bundle_sha256"));
    }
    let bundle_bytes = match state.store.get_skill_bundle(&bundle_sha) {
        Ok(bytes) => bytes,
        Err(_) => {
            return Err(ApiError::invalid_request(
                "skill bundle must be uploaded before install",
            ));
        }
    };

    let settings = state.store.get_skill_settings()?;
    let inspected = state.skill_auditor.as_ref().and_then(|auditor| {
        auditor
            .inspect_bundle(
                &bundle_bytes,
                false,
                settings.max_bundle_uncompressed_bytes,
                settings.max_bundle_file_count,
            )
            .ok()
    });

    // 合并服务端静态审计与调用方上报审计（取更严格的风险等级，既防止空审计绕过也保留上层高风险标记）。
    let mut audit = if let Some(ref info) = inspected {
        let req_empty = req.audit.findings.is_empty()
            && req.audit.high_count == 0
            && req.audit.medium_count == 0
            && req.audit.low_count == 0
            && !req.audit.blocked_by_default
            && req.audit.risk_level == SkillAuditSeverity::None;
        let mut merged = if req_empty || info.audit.risk_level > req.audit.risk_level {
            info.audit.clone()
        } else {
            req.audit.clone()
        };
        if info.audit.blocked_by_default {
            merged.blocked_by_default = true;
        }
        if info.audit.high_count > merged.high_count {
            merged.high_count = info.audit.high_count;
        }
        if req.audit.acknowledged {
            merged.acknowledged = true;
            merged.acknowledged_at_ms = req.audit.acknowledged_at_ms;
        }
        merged
    } else {
        req.audit
    };

    let is_high_risk = audit.risk_level == SkillAuditSeverity::High
        || audit.blocked_by_default
        || audit.high_count > 0;
    if is_high_risk && settings.block_high_risk_by_default && !req.allow_high_risk {
        return Err(ApiError::high_risk_blocked(
            "high-risk skill blocked; explicit allow_high_risk confirmation required",
        ));
    }

    let now_ms = now_timestamp_ms();
    if is_high_risk && req.allow_high_risk {
        audit.acknowledged = true;
        audit.acknowledged_at_ms = Some(now_ms);
    }

    // 检查是否存在同 slug 同作用域技能；未启用 overwrite 时返回 409 Conflict。
    let existing = state.store.list_skill_records()?.into_iter().find(|item| {
        item.slug == req.slug
            && item.scope == req.scope
            && item.machine_id == req.machine_id
            && item.project_id == req.project_id
    });
    if existing.is_some() && !req.overwrite {
        return Err(ApiError::conflict(format!(
            "skill '{}' already exists in this scope",
            req.slug
        )));
    }

    let skill_id = existing.as_ref().map_or_else(
        || format!("sk_{}_{}", req.slug, now_ms),
        |old| old.id.clone(),
    );
    let created_at_ms = existing.as_ref().map_or(now_ms, |old| old.created_at_ms);

    let (
        inspected_name,
        inspected_desc,
        license,
        compatibility,
        allowed_tools,
        metadata,
        extensions,
        inspected_tree_sha,
        file_count,
        total_bytes,
        files,
    ) = if let Some(info) = inspected {
        (
            info.name,
            info.description,
            info.license,
            info.compatibility,
            info.allowed_tools,
            info.metadata,
            info.extensions,
            info.bundle.tree_sha256,
            info.bundle.file_count,
            info.bundle.uncompressed_bytes,
            info.bundle.files,
        )
    } else {
        (
            None,
            None,
            None,
            None,
            Vec::new(),
            BTreeMap::new(),
            BTreeMap::new(),
            None,
            0,
            0,
            Vec::new(),
        )
    };

    let record = SkillRecord {
        id: skill_id.clone(),
        slug: req.slug.clone(),
        name: req
            .name
            .filter(|s| !s.trim().is_empty())
            .or(inspected_name)
            .unwrap_or_else(|| req.slug.clone()),
        description: req
            .description
            .filter(|s| !s.trim().is_empty())
            .or(inspected_desc),
        license,
        compatibility,
        allowed_tools,
        metadata,
        extensions,
        scope: req.scope,
        machine_id: req.machine_id.clone(),
        project_id: req.project_id,
        tags: req.tags,
        deploy_mode: req.deploy_mode,
        enabled: true,
        bundle_sha256: Some(bundle_sha),
        tree_sha256: req.tree_sha256.or(inspected_tree_sha),
        version: None,
        file_count,
        total_bytes,
        files,
        origin: req.origin,
        audit,
        update_available: false,
        latest_remote_ref: None,
        latest_remote_commit: None,
        last_checked_at_ms: None,
        created_at_ms,
        updated_at_ms: now_ms,
    };

    let (saved, mut version) = state.store.upsert_skill_record(&record)?;
    if !req.assignments.is_empty() {
        let mut bound: Vec<SkillAssignment> = req.assignments;
        for item in &mut bound {
            if item.skill_id.trim().is_empty() {
                item.skill_id = saved.id.clone();
            }
        }
        version = state.store.batch_upsert_skill_assignments(&bound, false)?;
    }

    state
        .hub
        .notify_skill_config_updated(version, saved.machine_id.as_deref(), Some("skill_installed"));
    Ok(Json(SkillMutationResponse {
        ok: true,
        version,
        settings: None,
        skill: Some(saved),
        assignment: None,
        source: None,
        overrides_cleared: false,
    }))
}

/// `POST /api/v2/skills/import/commit` 提交采集端扫描收编的本地技能清单。
pub async fn commit_skill_import(
    State(state): State<Arc<AppState>>,
    ApiJson(req): ApiJson<SkillImportCommitRequest>,
) -> Result<Json<SkillImportCommitResponse>, ApiError> {
    let resp = state.store.commit_skill_import(&req)?;
    state.hub.notify_skill_config_updated(
        resp.config_version,
        Some(&req.machine_id),
        Some("import_committed"),
    );
    Ok(Json(resp))
}

/// `POST /api/v2/skills/check-updates` 检查受管技能上游是否有新提交。
pub async fn check_skill_updates(
    State(state): State<Arc<AppState>>,
    ApiOptionalJson(req): ApiOptionalJson<SkillCheckUpdatesRequest>,
) -> Result<Json<SkillCheckUpdatesResponse>, ApiError> {
    if let Some(ref discovery) = state.skill_discovery {
        let resp = discovery
            .check_updates(req)
            .await
            .map_err(ApiError::upstream)?;
        if resp.updates_found > 0 {
            if let Ok(version) = state.store.get_skill_config_version() {
                state
                    .hub
                    .notify_skill_config_updated(version, None, Some("updates_checked"));
            }
        }
        return Ok(Json(resp));
    }
    Ok(Json(SkillCheckUpdatesResponse {
        ok: true,
        checked_count: 0,
        updates_found: 0,
        items: Vec::new(),
        checked_at_ms: now_timestamp_ms(),
    }))
}
