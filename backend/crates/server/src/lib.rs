//! 轻芽中心服务端与桌面内嵌回环服务：Axum v2 路由挂载、统一 `/api/v2/ws` 有界广播中心、
//! 10 分钟一次性配对、OpenRouter + LiteLLM 公开价表同步与三后端软件源镜像缓存。

pub mod auth;
pub mod error;
pub mod handlers;
pub mod hub;
pub mod local;
pub mod openapi;
pub mod pricing_sync;
pub mod releases;
pub mod router;
pub mod scripts;
pub mod state;

use std::path::PathBuf;
use std::time::Duration;

use core_types::ws::WsEnvelope;
use thiserror::Error;

pub use crate::error::ApiError;
pub use crate::hub::WsHub;
pub use crate::local::{LocalEmbeddedServer, LocalServerOptions};
pub use crate::router::{build_router, serve};
pub use crate::state::{AppState, SkillBundleAuditorHook, SkillDiscoveryHook};

#[derive(Debug, Error)]
pub enum ServerError {
    #[error("服务端必须配置非空预共享密钥 (--key 或 QINGYA_KEY)")]
    MissingAuthKey,

    #[error("桌面本地内嵌模式仅允许绑定本机回环地址: {0}")]
    InvalidLoopbackAddr(String),

    #[error("网络监听绑定失败 ({addr}): {source}")]
    Bind {
        addr: String,
        #[source]
        source: std::io::Error,
    },

    #[error("存储层错误: {0}")]
    Store(#[from] store::StoreError),

    #[error("底层系统原语错误: {0}")]
    Sys(#[from] sys::error::SysError),
}

/// 中心服务端（`qingya serve`）启动配置。
#[derive(Debug, Clone)]
pub struct ServerConfig {
    pub listen_addr: String,
    pub auth_key: String,
    pub secret_key: Option<String>,
    pub db_path: PathBuf,
    pub public_url: Option<String>,
    pub release_repo: String,
    pub release_cache_dir: PathBuf,
    pub release_base_url: Option<String>,
    pub history_ttl_sec: i64,
    pub history_max: usize,
    pub offline_after_sec: i64,
    pub cleanup_interval: Duration,
    pub pricing_sync_openrouter: bool,
    pub pricing_sync_litellm: bool,
    pub pricing_sync_on_start: bool,
    pub pricing_sync_interval: Duration,
}

impl Default for ServerConfig {
    fn default() -> Self {
        Self {
            listen_addr: String::from("0.0.0.0:8080"),
            auth_key: String::new(),
            secret_key: None,
            db_path: PathBuf::from("qingya.db"),
            public_url: None,
            release_repo: String::from("ynlea/agent-status"),
            release_cache_dir: PathBuf::from("releases-cache"),
            release_base_url: None,
            history_ttl_sec: 7 * 24 * 3600,
            history_max: 500,
            offline_after_sec: 180,
            cleanup_interval: Duration::from_secs(30),
            pricing_sync_openrouter: true,
            pricing_sync_litellm: true,
            pricing_sync_on_start: true,
            pricing_sync_interval: Duration::from_secs(24 * 3600),
        }
    }
}

/// 有界双向 `WebSocket` 广播中心接口（禁用无界通道，慢连接按背压策略丢弃或断连）。
pub trait RealtimeHub: Send + Sync {
    fn broadcast(&self, event: WsEnvelope);
    fn push_to_monitor(&self, machine_id: &str, event: WsEnvelope);
    fn disconnect_monitor(&self, machine_id: &str);
    fn close_all(&self);
}

#[cfg(test)]
mod tests {
    use crate::openapi::render_openapi_json;

    #[test]
    fn openapi_v2_spec_renders_valid_json() -> Result<(), Box<dyn std::error::Error>> {
        let raw = render_openapi_json(false)?;
        let doc: serde_json::Value = serde_json::from_str(&raw)?;
        assert_eq!(
            doc.get("info")
                .and_then(|i| i.get("version"))
                .and_then(serde_json::Value::as_str),
            Some("2.0.0")
        );
        assert!(doc.get("paths").and_then(|p| p.get("/api/v2/ws")).is_some());
        assert!(doc
            .get("paths")
            .and_then(|p| p.get("/api/v2/usage/heatmap"))
            .is_some());
        Ok(())
    }
}
