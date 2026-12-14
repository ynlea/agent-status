use serde::{Deserialize, Serialize};
use utoipa::ToSchema;

/// v2 网络接口统一错误码枚举。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum ApiErrorCode {
    Unauthorized,
    BadJson,
    InvalidRequest,
    InvalidState,
    NotFound,
    MethodNotAllowed,
    Conflict,
    RateLimited,
    UpgradeInProgress,
    HighRiskBlocked,
    SecretKeyMissing,
    PayloadTooLarge,
    UpstreamError,
    InternalError,
}

impl ApiErrorCode {
    /// 返回与该错误码对应的标准 HTTP 状态码。
    pub const fn http_status(self) -> u16 {
        match self {
            Self::Unauthorized => 401,
            Self::BadJson | Self::InvalidRequest | Self::InvalidState => 400,
            Self::NotFound => 404,
            Self::MethodNotAllowed => 405,
            Self::Conflict | Self::UpgradeInProgress => 409,
            Self::HighRiskBlocked => 422,
            Self::PayloadTooLarge => 413,
            Self::RateLimited => 429,
            Self::UpstreamError => 502,
            Self::SecretKeyMissing | Self::InternalError => 500,
        }
    }
}

/// 标准错误明细对象。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ErrorDetail {
    pub code: ApiErrorCode,
    pub message: String,
}

/// v2 接口统一错误外层包装：`{ "error": { "code": "...", "message": "..." } }`。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, ToSchema)]
pub struct ErrorBody {
    pub error: ErrorDetail,
}

impl ErrorBody {
    pub fn new(code: ApiErrorCode, message: impl Into<String>) -> Self {
        Self {
            error: ErrorDetail {
                code,
                message: message.into(),
            },
        }
    }
}
