use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use core_types::common::{format_rfc3339_ms, now_timestamp_ms};
use core_types::local::{
    LocalServerReadyInfo, DEFAULT_LOCAL_LISTEN_ADDR, DEFAULT_LOCAL_LISTEN_HOST,
};
use store::QingyaStore;
use tokio::net::TcpListener;
use tokio::sync::watch;
use tokio::task::JoinHandle;

use crate::handlers::core::SERVER_VERSION;
use crate::pricing_sync::run_pricing_sync_loop;
use crate::router::{build_router, run_cleanup_loop};
use crate::state::AppState;
use crate::{RealtimeHub, ServerConfig, ServerError};

/// 桌面内嵌回环本地服务（`qingya local`）启动参数。
#[derive(Debug, Clone)]
pub struct LocalServerOptions {
    pub listen_addr: String,
    pub auth_key: String,
    pub secret_key: Option<String>,
    pub db_path: PathBuf,
    pub ready_file: Option<PathBuf>,
    pub machine_id: String,
    pub version: String,
    pub pricing_sync_enabled: bool,
    pub history_ttl_sec: i64,
    pub history_max: usize,
    pub offline_after_sec: i64,
}

impl Default for LocalServerOptions {
    fn default() -> Self {
        Self {
            listen_addr: String::from(DEFAULT_LOCAL_LISTEN_ADDR),
            auth_key: String::new(),
            secret_key: None,
            db_path: PathBuf::from("qingya-local.db"),
            ready_file: None,
            machine_id: String::from("local"),
            version: String::from(SERVER_VERSION),
            pricing_sync_enabled: false,
            history_ttl_sec: 7 * 24 * 3600,
            history_max: 500,
            offline_after_sec: 180,
        }
    }
}

/// 严格钳制本地内嵌服务的监听地址为本机回环地址，防止误暴露局域网。
pub fn normalize_local_listen_addr(raw: &str) -> Result<String, ServerError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::from(DEFAULT_LOCAL_LISTEN_ADDR));
    }

    if let Some(port_str) = trimmed.strip_prefix(':') {
        let port = parse_port(port_str, trimmed)?;
        return Ok(format!("{DEFAULT_LOCAL_LISTEN_HOST}:{port}"));
    }

    if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        if !sock.ip().is_loopback() {
            return Err(ServerError::InvalidLoopbackAddr(trimmed.to_owned()));
        }
        return Ok(sock.to_string());
    }

    if let Some((host, port_str)) = trimmed.rsplit_once(':') {
        let clean_host = host
            .trim_matches(|c| c == '[' || c == ']')
            .to_ascii_lowercase();
        let port = parse_port(port_str, trimmed)?;
        if clean_host == "localhost" || clean_host == "127.0.0.1" {
            return Ok(format!("{DEFAULT_LOCAL_LISTEN_HOST}:{port}"));
        }
        if clean_host == "::1" {
            return Ok(format!("[::1]:{port}"));
        }
        if let Ok(ip) = clean_host.parse::<IpAddr>() {
            if ip.is_loopback() {
                return Ok(SocketAddr::new(ip, port).to_string());
            }
        }
    }

    Err(ServerError::InvalidLoopbackAddr(trimmed.to_owned()))
}

fn parse_port(port_str: &str, full: &str) -> Result<u16, ServerError> {
    port_str
        .parse::<u16>()
        .map_err(|_| ServerError::InvalidLoopbackAddr(full.to_owned()))
}

/// 绑定本机回环端口：若首选端口（如 `127.0.0.1:29135`）已被占用，自动回退至 `127.0.0.1:0` 临时端口。
pub async fn bind_loopback(preferred_addr: &str) -> Result<TcpListener, ServerError> {
    let normalized = normalize_local_listen_addr(preferred_addr)?;
    match TcpListener::bind(&normalized).await {
        Ok(listener) => Ok(listener),
        Err(err) if err.kind() == std::io::ErrorKind::AddrInUse => {
            let fallback = format!("{DEFAULT_LOCAL_LISTEN_HOST}:0");
            TcpListener::bind(&fallback)
                .await
                .map_err(|source| ServerError::Bind {
                    addr: fallback,
                    source,
                })
        }
        Err(source) => Err(ServerError::Bind {
            addr: normalized,
            source,
        }),
    }
}

/// 桌面内嵌单进程模式运行句柄：管理回环 HTTP/WS 实例、原子 `0600` 就绪文件及有序停机回收。
pub struct LocalEmbeddedServer {
    pub listen_addr: String,
    pub base_url: String,
    pub ready_info: LocalServerReadyInfo,
    pub state: Arc<AppState>,
    ready_file: Option<PathBuf>,
    shutdown_tx: Option<watch::Sender<bool>>,
    handles: Vec<JoinHandle<()>>,
}

impl LocalEmbeddedServer {
    pub async fn start(
        store: Arc<dyn QingyaStore>,
        opts: LocalServerOptions,
    ) -> Result<Self, ServerError> {
        if opts.auth_key.trim().is_empty() {
            return Err(ServerError::MissingAuthKey);
        }

        if let Some(ref secret) = opts.secret_key {
            let trimmed = secret.trim();
            if !trimmed.is_empty() {
                store.set_secret_master_key(trimmed)?;
            }
        }

        let listener = bind_loopback(&opts.listen_addr).await?;
        let local_addr = listener.local_addr().map_err(|source| ServerError::Bind {
            addr: opts.listen_addr.clone(),
            source,
        })?;
        let listen_addr = local_addr.to_string();
        let base_url = format!("http://{listen_addr}");

        let cache_dir = opts
            .db_path
            .parent()
            .map_or_else(std::env::temp_dir, |p| p.join("releases-cache"));

        let config = ServerConfig {
            listen_addr: listen_addr.clone(),
            auth_key: opts.auth_key.clone(),
            secret_key: opts.secret_key.clone(),
            db_path: opts.db_path.clone(),
            public_url: Some(base_url.clone()),
            release_repo: String::from("ynlea/agent-status"),
            release_cache_dir: cache_dir,
            release_base_url: None,
            history_ttl_sec: opts.history_ttl_sec,
            history_max: opts.history_max,
            offline_after_sec: opts.offline_after_sec,
            cleanup_interval: Duration::from_secs(30),
            pricing_sync_openrouter: opts.pricing_sync_enabled,
            pricing_sync_litellm: opts.pricing_sync_enabled,
            pricing_sync_on_start: opts.pricing_sync_enabled,
            pricing_sync_interval: Duration::from_secs(24 * 3600),
        };

        let state = Arc::new(AppState::new(store, config));
        let router = build_router(Arc::clone(&state));
        let (shutdown_tx, shutdown_rx) = watch::channel(false);

        let mut server_shutdown = shutdown_rx.clone();
        let server_handle = tokio::spawn(async move {
            let res = axum::serve(
                listener,
                router.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .with_graceful_shutdown(async move {
                while !*server_shutdown.borrow() {
                    if server_shutdown.changed().await.is_err() {
                        break;
                    }
                }
            })
            .await;
            if let Err(err) = res {
                tracing::error!(error = %err, "桌面本地内嵌 HTTP 服务异常退出");
            }
        });

        let cleanup_handle =
            tokio::spawn(run_cleanup_loop(Arc::clone(&state), shutdown_rx.clone()));
        let mut handles = vec![server_handle, cleanup_handle];
        if opts.pricing_sync_enabled {
            handles.push(tokio::spawn(run_pricing_sync_loop(
                Arc::clone(&state),
                shutdown_rx,
            )));
        }

        let started_at_ms = now_timestamp_ms();
        let ready_info = LocalServerReadyInfo {
            pid: std::process::id(),
            base_url: base_url.clone(),
            listen_addr: listen_addr.clone(),
            db_path: opts.db_path.to_string_lossy().into_owned(),
            machine_id: opts.machine_id,
            version: opts.version,
            started_at_ms,
            started_at: format_rfc3339_ms(started_at_ms),
        };

        if let Some(ref ready_path) = opts.ready_file {
            if let Ok(bytes) = serde_json::to_vec_pretty(&ready_info) {
                sys::fs_atomic::write_atomic_mode(ready_path, &bytes, 0o600)?;
            }
        }

        Ok(Self {
            listen_addr,
            base_url,
            ready_info,
            state,
            ready_file: opts.ready_file,
            shutdown_tx: Some(shutdown_tx),
            handles,
        })
    }

    /// 按确定顺序优雅停机：先停 HTTP 与广播连接、有限时长回收后台任务，再在校验 PID 归属后移除就绪文件。
    pub async fn shutdown(mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            if let Err(err) = tx.send(true) {
                tracing::debug!(error = %err, "本地服务停机广播无接收端");
            }
        }
        self.state.hub.close_all();

        let join_all = async {
            for handle in self.handles.drain(..) {
                if let Err(err) = handle.await {
                    tracing::debug!(error = %err, "本地服务后台任务回收异常");
                }
            }
        };
        if tokio::time::timeout(Duration::from_secs(2), join_all)
            .await
            .is_err()
        {
            tracing::warn!("本地服务停机等待超时，强制终止残留后台任务");
            for handle in self.handles.drain(..) {
                handle.abort();
            }
        }

        if let Some(ref ready_path) = self.ready_file {
            remove_ready_file_if_owned(ready_path, std::process::id());
        }
    }
}

/// 仅当就绪文件中的 `pid` 等于当前进程 PID 时删除，避免慢退出旧进程误删新实例的就绪文件。
fn remove_ready_file_if_owned(path: &PathBuf, expected_pid: u32) {
    let Ok(bytes) = std::fs::read(path) else {
        return;
    };
    let Ok(info) = serde_json::from_slice::<LocalServerReadyInfo>(&bytes) else {
        return;
    };
    if info.pid == expected_pid {
        if let Err(err) = std::fs::remove_file(path) {
            tracing::debug!(error = %err, "清理本地就绪文件失败");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::normalize_local_listen_addr;

    #[test]
    fn clamps_local_listen_addr_to_loopback_only() {
        assert_eq!(
            normalize_local_listen_addr("").ok().as_deref(),
            Some("127.0.0.1:29135")
        );
        assert_eq!(
            normalize_local_listen_addr(":29135").ok().as_deref(),
            Some("127.0.0.1:29135")
        );
        assert_eq!(
            normalize_local_listen_addr("localhost:30000")
                .ok()
                .as_deref(),
            Some("127.0.0.1:30000")
        );
        assert_eq!(
            normalize_local_listen_addr("[::1]:29135").ok().as_deref(),
            Some("[::1]:29135")
        );
        assert!(normalize_local_listen_addr("0.0.0.0:29135").is_err());
        assert!(normalize_local_listen_addr("192.168.1.10:29135").is_err());
        assert!(normalize_local_listen_addr("example.com:29135").is_err());
    }
}
