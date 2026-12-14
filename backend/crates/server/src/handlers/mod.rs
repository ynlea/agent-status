pub mod commands_releases;
pub mod core;
pub mod mcp;
pub mod skills;
pub mod usage_quota;
pub mod ws;

use axum::body::Bytes;
use axum::extract::rejection::{JsonRejection, QueryRejection};
use axum::extract::{FromRequest, FromRequestParts, Query, Request};
use axum::http::request::Parts;
use axum::Json;
use core_types::common::{parse_flex_timestamp_ms, TimestampMs};
use serde::de::DeserializeOwned;

use crate::error::ApiError;

/// 统一 JSON 提取器：将语法或字段错误收敛为标准 v2 `bad_json` 错误信封，避免默认纯文本 400/422 响应。
#[derive(Debug, Clone, Copy, Default)]
pub struct ApiJson<T>(pub T);

impl<S, T> FromRequest<S> for ApiJson<T>
where
    T: DeserializeOwned,
    S: Send + Sync,
{
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, Self::Rejection> {
        match Json::<T>::from_request(req, state).await {
            Ok(Json(value)) => Ok(Self(value)),
            Err(err) => Err(map_json_rejection(err)),
        }
    }
}

/// 可选 JSON 提取器：允许空请求体直接回落为 `T::default()`，非空体则按标准 JSON 严格校验。
#[derive(Debug, Clone, Copy, Default)]
pub struct ApiOptionalJson<T>(pub T);

impl<S, T> FromRequest<S> for ApiOptionalJson<T>
where
    T: DeserializeOwned + Default,
    S: Send + Sync,
{
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, Self::Rejection> {
        let bytes = Bytes::from_request(req, state)
            .await
            .map_err(|e| ApiError::bad_json(e.body_text()))?;
        if bytes.iter().all(u8::is_ascii_whitespace) {
            return Ok(Self(T::default()));
        }
        serde_json::from_slice::<T>(&bytes)
            .map(Self)
            .map_err(|e| ApiError::bad_json(e.to_string()))
    }
}

fn map_json_rejection(err: JsonRejection) -> ApiError {
    ApiError::bad_json(err.body_text())
}

/// 统一查询参数提取器：将非法查询参数收敛为标准 `invalid_request` JSON 错误。
#[derive(Debug, Clone, Copy, Default)]
pub struct ApiQuery<T>(pub T);

impl<S, T> FromRequestParts<S> for ApiQuery<T>
where
    T: DeserializeOwned + Send,
    S: Send + Sync,
{
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        match Query::<T>::from_request_parts(parts, state).await {
            Ok(Query(value)) => Ok(Self(value)),
            Err(err) => Err(map_query_rejection(err)),
        }
    }
}

fn map_query_rejection(err: QueryRejection) -> ApiError {
    ApiError::invalid_request(err.body_text())
}

/// 兼容解析查询字符串中的毫秒时间戳、秒级时间戳或 RFC3339 时间文本。
pub fn parse_query_timestamp_ms(raw: Option<&str>) -> Result<Option<TimestampMs>, ApiError> {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    if let Ok(n) = text.parse::<i64>() {
        if n == 0 {
            return Ok(Some(0));
        }
        // 大于 1e12 视为毫秒，否则按秒换算（兼容 1970 之后测试用小时间戳时优先保持原毫秒）。
        let ms = if n.abs() >= 1_000_000_000_000 {
            n
        } else if n > 1_000_000_000 {
            n.saturating_mul(1000)
        } else {
            n
        };
        return Ok(Some(ms));
    }
    let val = serde_json::Value::String(text.to_owned());
    parse_flex_timestamp_ms(&val)
        .map(Some)
        .ok_or_else(|| ApiError::invalid_request(format!("invalid timestamp query param: {text}")))
}

pub fn parse_bool_flag(raw: Option<&str>) -> bool {
    raw.is_some_and(|s| {
        matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        )
    })
}
