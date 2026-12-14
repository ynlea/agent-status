use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use core_types::error::{ApiErrorCode, ErrorBody};
use store::StoreError;

/// 服务端 HTTP 接口统一错误包装，自动映射为标准 `{ "error": { "code", "message" } }` JSON 响应。
#[derive(Debug)]
pub struct ApiError {
    pub code: ApiErrorCode,
    pub message: String,
    pub status_override: Option<StatusCode>,
}

impl ApiError {
    pub fn new(code: ApiErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            status_override: None,
        }
    }

    pub fn with_status(
        status: StatusCode,
        code: ApiErrorCode,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            message: message.into(),
            status_override: Some(status),
        }
    }

    pub fn unauthorized(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::Unauthorized, message)
    }

    pub fn bad_json(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::BadJson, message)
    }

    pub fn invalid_request(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::InvalidRequest, message)
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::NotFound, message)
    }

    pub fn conflict(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::Conflict, message)
    }

    pub fn high_risk_blocked(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::HighRiskBlocked, message)
    }

    pub fn rate_limited(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::RateLimited, message)
    }

    pub fn upstream(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::UpstreamError, message)
    }

    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(ApiErrorCode::InternalError, message)
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let status = self.status_override.unwrap_or_else(|| {
            StatusCode::from_u16(self.code.http_status())
                .unwrap_or(StatusCode::INTERNAL_SERVER_ERROR)
        });
        (status, Json(ErrorBody::new(self.code, self.message))).into_response()
    }
}

impl From<StoreError> for ApiError {
    fn from(err: StoreError) -> Self {
        match err {
            StoreError::MachineNotFound(msg)
            | StoreError::CommandNotFound(msg)
            | StoreError::SkillNotFound(msg)
            | StoreError::McpNotFound(msg) => Self::not_found(msg),
            StoreError::InvalidInput(msg) => Self::invalid_request(msg),
            StoreError::Conflict(msg) => Self::conflict(msg),
            StoreError::UpgradeInProgress(_) => {
                Self::new(ApiErrorCode::UpgradeInProgress, "self_update already in progress")
            }
            StoreError::SecretKeyMissing => Self::new(
                ApiErrorCode::SecretKeyMissing,
                "secret master key not configured",
            ),
            StoreError::Crypto(msg) => {
                tracing::error!(error = %msg, "密钥库加解密失败");
                Self::internal("secret vault crypto failure")
            }
            StoreError::Database(db_err) => {
                tracing::error!(error = %db_err, "SQLite 存储操作失败");
                Self::internal("internal store error")
            }
            StoreError::Json(json_err) => {
                tracing::error!(error = %json_err, "存储层 JSON 编解码失败");
                Self::internal("internal store serialization error")
            }
            StoreError::Io(io_err) => {
                tracing::error!(error = %io_err, "存储层文件 I/O 失败");
                Self::internal("internal store I/O error")
            }
        }
    }
}
