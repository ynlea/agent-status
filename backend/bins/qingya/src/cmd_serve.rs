use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use server::{AppState, ServerConfig, ServerError};
use store::SqliteStore;

use crate::cli::ServeArgs;

/// 规范化监听地址：兼容 Go 习惯的 `:8080` 简写，转为 Rust `TcpListener` 可直接绑定的 `0.0.0.0:8080`。
pub fn normalize_bind_addr(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::from("0.0.0.0:8080");
    }
    if let Some(port) = trimmed.strip_prefix(':') {
        return format!("0.0.0.0:{port}");
    }
    trimmed.to_owned()
}

/// 跨平台优雅停机信号：Unix 同时响应 `SIGINT` 与 `SIGTERM`，Windows 响应 `Ctrl+C`。
pub async fn shutdown_signal() {
    #[cfg(unix)]
    {
        let ctrl_c = async {
            if let Err(err) = tokio::signal::ctrl_c().await {
                tracing::warn!(error = %err, "监听 SIGINT 失败");
            }
        };
        let terminate = async {
            match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                Ok(mut sig) => {
                    let _ = sig.recv().await;
                }
                Err(err) => {
                    tracing::warn!(error = %err, "监听 SIGTERM 失败");
                    std::future::pending::<()>().await;
                }
            }
        };
        tokio::select! {
            () = ctrl_c => {},
            () = terminate => {},
        }
    }

    #[cfg(not(unix))]
    {
        if let Err(err) = tokio::signal::ctrl_c().await {
            tracing::warn!(error = %err, "监听 Ctrl+C 失败");
        }
    }
}

fn resolve_auth_key(cli_key: Option<&str>) -> Option<String> {
    cli_key
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            std::env::var("AGENT_STATUS_KEY")
                .ok()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
        })
}

fn resolve_secret_key(cli_secret: Option<&str>) -> Option<String> {
    cli_secret
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            std::env::var("AGENT_STATUS_SECRET_KEY")
                .ok()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
        })
}

pub async fn run_serve(args: ServeArgs) -> anyhow::Result<()> {
    let auth_key = resolve_auth_key(args.key.as_deref()).ok_or(ServerError::MissingAuthKey)?;
    let secret_key = resolve_secret_key(args.secret_key.as_deref());
    let listen_addr = normalize_bind_addr(&args.addr);

    let db_path = args.db;
    let release_cache_dir = args.release_cache_dir.unwrap_or_else(|| {
        db_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map_or_else(|| PathBuf::from("releases-cache"), |p| p.join("releases-cache"))
    });

    let store = SqliteStore::open(&db_path)?;
    let store = if let Some(ref sk) = secret_key {
        store.with_secret_key(sk)?
    } else {
        store
    };
    let store = Arc::new(store);

    let config = ServerConfig {
        listen_addr: listen_addr.clone(),
        auth_key,
        secret_key,
        db_path: db_path.clone(),
        public_url: args.public_url,
        release_repo: args.release_repo,
        release_cache_dir,
        release_base_url: args.release_base_url,
        history_ttl_sec: args.history_ttl_sec.max(60),
        history_max: args.history_max.max(10),
        offline_after_sec: args.offline_after_sec.max(15),
        cleanup_interval: Duration::from_secs(args.cleanup_every_sec.max(5)),
        pricing_sync_openrouter: args.pricing_sync,
        pricing_sync_litellm: args.pricing_litellm_sync,
        pricing_sync_on_start: args.pricing_sync || args.pricing_litellm_sync,
        pricing_sync_interval: Duration::from_secs(24 * 3600),
    };

    let state = Arc::new(AppState::new(store, config));
    tracing::info!(
        version = env!("QINGYA_BUILD_VERSION"),
        addr = %listen_addr,
        db = %db_path.display(),
        schema_version = store::SCHEMA_VERSION,
        pricing_openrouter = args.pricing_sync,
        pricing_litellm = args.pricing_litellm_sync,
        "轻芽 v2 中心服务端启动"
    );

    server::serve(state, shutdown_signal()).await?;
    Ok(())
}
