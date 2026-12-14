use std::sync::Arc;

use axum::extract::{Request, State};
use axum::http::header::{AUTHORIZATION, HeaderName};
use axum::http::HeaderMap;
use axum::middleware::Next;
use axum::response::Response;
use core_types::common::{HEADER_AUTH_KEY, HEADER_LEGACY_AUTH_KEY};
use sha2::{Digest, Sha256};

use crate::error::ApiError;
use crate::state::AppState;

/// 基于双端 SHA-256 摘要的恒定时间预共享密钥比对，避免明文长度与逐字节短路泄露时序侧信道。
pub fn verify_pre_shared_key(provided: &str, expected: &str) -> bool {
    let expected_trimmed = expected.trim();
    let provided_trimmed = provided.trim();
    if expected_trimmed.is_empty() || provided_trimmed.is_empty() {
        return false;
    }
    let d1 = Sha256::digest(provided_trimmed.as_bytes());
    let d2 = Sha256::digest(expected_trimmed.as_bytes());
    let mut diff = 0_u8;
    for (a, b) in d1.iter().zip(d2.iter()) {
        diff |= a ^ b;
    }
    std::hint::black_box(diff) == 0
}

/// 从请求头（`Authorization: Bearer`、`X-Qingya-Key`、`X-Agent-Status-Key`）或可选查询参数（`?key=`）提取鉴权密钥。
pub fn extract_request_key(headers: &HeaderMap, raw_query: Option<&str>) -> Option<String> {
    if let Some(auth) = headers.get(AUTHORIZATION).and_then(|v| v.to_str().ok()) {
        let trimmed = auth.trim();
        if let Some(rest) = trimmed
            .strip_prefix("Bearer ")
            .or_else(|| trimmed.strip_prefix("bearer "))
        {
            let token = rest.trim();
            if !token.is_empty() {
                return Some(token.to_owned());
            }
        }
    }

    for hdr in [HEADER_AUTH_KEY, HEADER_LEGACY_AUTH_KEY] {
        if let Ok(name) = HeaderName::from_bytes(hdr.as_bytes()) {
            if let Some(val) = headers.get(&name).and_then(|v| v.to_str().ok()) {
                let token = val.trim();
                if !token.is_empty() {
                    return Some(token.to_owned());
                }
            }
        }
    }

    if let Some(q) = raw_query {
        for (k, v) in url::form_urlencoded::parse(q.as_bytes()) {
            if k == "key" {
                let token = v.trim();
                if !token.is_empty() {
                    return Some(token.to_owned());
                }
            }
        }
    }

    None
}

pub fn check_auth(headers: &HeaderMap, raw_query: Option<&str>, expected_key: &str) -> bool {
    let Some(provided) = extract_request_key(headers, raw_query) else {
        return false;
    };
    verify_pre_shared_key(&provided, expected_key)
}

/// Fail-Closed 统一鉴权中间件；校验失败返回标准 `401 Unauthorized` `ErrorBody`。
pub async fn require_auth_middleware(
    State(state): State<Arc<AppState>>,
    request: Request,
    next: Next,
) -> Result<Response, ApiError> {
    let ok = check_auth(
        request.headers(),
        request.uri().query(),
        &state.config.auth_key,
    );
    if !ok {
        tracing::warn!(path = %request.uri().path(), "接口鉴权失败");
        return Err(ApiError::unauthorized("invalid or missing key"));
    }
    Ok(next.run(request).await)
}

#[cfg(test)]
mod tests {
    use axum::http::HeaderValue;

    use super::{check_auth, verify_pre_shared_key};

    #[test]
    fn constant_time_key_verification_is_strict() {
        assert!(verify_pre_shared_key("secret-123", "secret-123"));
        assert!(!verify_pre_shared_key("secret-124", "secret-123"));
        assert!(!verify_pre_shared_key("", "secret-123"));
        assert!(!verify_pre_shared_key("secret-123", ""));
    }

    #[test]
    fn extracts_bearer_header_legacy_header_and_query_key() {
        let mut h1 = axum::http::HeaderMap::new();
        if let Ok(v) = HeaderValue::from_str("Bearer top-secret") {
            h1.insert(axum::http::header::AUTHORIZATION, v);
        }
        assert!(check_auth(&h1, None, "top-secret"));

        let mut h2 = axum::http::HeaderMap::new();
        if let Ok(v) = HeaderValue::from_str("top-secret") {
            h2.insert("x-qingya-key", v);
        }
        assert!(check_auth(&h2, None, "top-secret"));

        let empty = axum::http::HeaderMap::new();
        assert!(check_auth(&empty, Some("machine_id=m1&key=top-secret"), "top-secret"));
        assert!(!check_auth(&empty, Some("key=wrong"), "top-secret"));
    }
}
