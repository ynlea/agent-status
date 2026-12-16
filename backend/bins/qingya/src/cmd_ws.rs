//! 采集端双向 WebSocket 长连接客户端（`/api/v2/monitor/ws`）：承接即时命令唤醒、MCP/技能配置热推与实时工具调用流转发。

use std::sync::Arc;
use std::time::{Duration, Instant};

use core_types::common::{now_timestamp_ms, API_V2_PREFIX, HEADER_AUTH_KEY};
use core_types::ws::{
    MonitorHelloPayload, WsEnvelope, WsEvent, WsMcpLiveSnapshotPayload,
};
use futures_util::{SinkExt, StreamExt};
use mcp_gateway::server::McpGatewayRuntime;
use mcp_gateway::McpGatewayController;
use providers::config::SharedMonitorConfig;
use tokio::sync::{mpsc, watch};
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::Message;
use url::Url;

const WS_PING_INTERVAL: Duration = Duration::from_secs(30);
const WS_INITIAL_BACKOFF: Duration = Duration::from_secs(1);
const WS_MAX_BACKOFF: Duration = Duration::from_secs(30);

/// 采集端双向 WebSocket 客户端启动参数。
pub struct MonitorWsOptions {
    pub cfg: SharedMonitorConfig,
    pub build_version: String,
    pub binary_sha256: Option<String>,
    pub mcp_runtime: Option<Arc<McpGatewayRuntime>>,
    pub cmd_wake_tx: mpsc::Sender<()>,
    pub mcp_wake_tx: mpsc::Sender<()>,
    pub skill_wake_tx: mpsc::Sender<()>,
    pub shutdown_rx: watch::Receiver<bool>,
}

/// 将 `http(s)://...` 服务端地址转换为 `/api/v2/monitor/ws?machine_id=...` WebSocket 连接地址。
pub fn build_monitor_ws_url(server_url: &str, machine_id: &str) -> Option<String> {
    let base = server_url.trim().trim_end_matches('/');
    if base.is_empty() || machine_id.trim().is_empty() {
        return None;
    }
    let mut parsed = Url::parse(base).ok()?;
    let ws_scheme = match parsed.scheme().to_ascii_lowercase().as_str() {
        "https" => "wss",
        "http" => "ws",
        "ws" => "ws",
        "wss" => "wss",
        _ => return None,
    };
    if parsed.set_scheme(ws_scheme).is_err() {
        return None;
    }
    let base_path = parsed.path().trim_end_matches('/').to_owned();
    parsed.set_path(&format!("{base_path}{API_V2_PREFIX}/monitor/ws"));
    parsed
        .query_pairs_mut()
        .clear()
        .append_pair("machine_id", machine_id.trim());
    Some(parsed.to_string())
}

/// 启动常驻自动重连的采集端 WebSocket 循环，在收到停机信号时优雅关闭连接。
pub async fn run_monitor_ws_loop(mut opts: MonitorWsOptions) {
    let mut backoff = WS_INITIAL_BACKOFF;

    loop {
        if *opts.shutdown_rx.borrow() {
            break;
        }

        let cfg_snap = opts.cfg.read().map(|g| g.clone()).unwrap_or_default();
        let Some(ws_url) = build_monitor_ws_url(&cfg_snap.server_url, &cfg_snap.machine_id) else {
            tokio::select! {
                _ = opts.shutdown_rx.changed() => break,
                _ = tokio::time::sleep(Duration::from_secs(5)) => continue,
            }
        };

        let mut req = match ws_url.as_str().into_client_request() {
            Ok(r) => r,
            Err(err) => {
                tracing::debug!(error = %err, "构造采集端 WebSocket 握手请求失败");
                tokio::select! {
                    _ = opts.shutdown_rx.changed() => break,
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(WS_MAX_BACKOFF);
                continue;
            }
        };
        let key = cfg_snap.key.trim();
        if !key.is_empty() {
            if let Ok(hv) = HeaderValue::from_str(key) {
                req.headers_mut().insert(HEADER_AUTH_KEY, hv);
            }
            if let Ok(bv) = HeaderValue::from_str(&format!("Bearer {key}")) {
                req.headers_mut().insert("Authorization", bv);
            }
        }

        let connected_at = Instant::now();
        let ws_stream = tokio::select! {
            _ = opts.shutdown_rx.changed() => break,
            res = tokio::time::timeout(Duration::from_secs(15), connect_async(req)) => {
                match res {
                    Ok(Ok((stream, _))) => stream,
                    Ok(Err(err)) => {
                        tracing::debug!(error = %err, "采集端 WebSocket 建连失败，将指数退避重试");
                        tokio::select! {
                            _ = opts.shutdown_rx.changed() => break,
                            _ = tokio::time::sleep(backoff) => {}
                        }
                        backoff = (backoff * 2).min(WS_MAX_BACKOFF);
                        continue;
                    }
                    Err(_) => {
                        tracing::debug!("采集端 WebSocket 建连超时，将指数退避重试");
                        tokio::select! {
                            _ = opts.shutdown_rx.changed() => break,
                            _ = tokio::time::sleep(backoff) => {}
                        }
                        backoff = (backoff * 2).min(WS_MAX_BACKOFF);
                        continue;
                    }
                }
            }
        };

        tracing::info!(machine_id = %cfg_snap.machine_id, "采集端双向 WebSocket 已建连");
        let (mut sink, mut stream) = ws_stream.split();

        let hello = WsEnvelope {
            seq: None,
            at_ms: now_timestamp_ms(),
            event: WsEvent::MonitorHello(MonitorHelloPayload {
                machine_id: cfg_snap.machine_id.clone(),
                machine_name: cfg_snap.machine_name.clone(),
                platform: cfg_snap.platform.clone(),
                arch: Some(String::from(std::env::consts::ARCH)),
                version: opts.build_version.clone(),
                binary_sha256: opts.binary_sha256.clone(),
            }),
        };
        if let Ok(txt) = serde_json::to_string(&hello) {
            if sink.send(Message::Text(txt.into())).await.is_err() {
                continue;
            }
        }

        let mut live_rx = opts
            .mcp_runtime
            .as_ref()
            .map(|rt| rt.telemetry().subscribe_live());
        let mut ping_ticker = tokio::time::interval(WS_PING_INTERVAL);
        ping_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let _ = ping_ticker.tick().await;

        loop {
            tokio::select! {
                _ = opts.shutdown_rx.changed() => {
                    if let Err(_err) = sink.send(Message::Close(None)).await {}
                    if let Some(ref rt) = opts.mcp_runtime {
                        rt.set_live_watch(false);
                    }
                    return;
                }
                _ = ping_ticker.tick() => {
                    if sink.send(Message::Ping(Vec::new().into())).await.is_err() {
                        break;
                    }
                }
                live_ev = async {
                    match live_rx.as_mut() {
                        Some(rx) => Some(rx.recv().await),
                        None => std::future::pending().await,
                    }
                } => {
                    match live_ev {
                        Some(Ok(ev)) => {
                            let env = WsEnvelope {
                                seq: None,
                                at_ms: now_timestamp_ms(),
                                event: WsEvent::McpLiveCall(ev),
                            };
                            if let Ok(txt) = serde_json::to_string(&env) {
                                if sink.send(Message::Text(txt.into())).await.is_err() {
                                    break;
                                }
                            }
                        }
                        Some(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => {}
                        Some(Err(tokio::sync::broadcast::error::RecvError::Closed)) | None => {
                            live_rx = None;
                        }
                    }
                }
                maybe_msg = stream.next() => {
                    let Some(Ok(msg)) = maybe_msg else {
                        break;
                    };
                    match msg {
                        Message::Text(text) => {
                            if let Some(reply) = handle_inbound_ws_frame(
                                text.as_str(),
                                &cfg_snap.machine_id,
                                opts.mcp_runtime.as_ref(),
                                &opts.cmd_wake_tx,
                                &opts.mcp_wake_tx,
                                &opts.skill_wake_tx,
                            ) {
                                if let Ok(txt) = serde_json::to_string(&reply) {
                                    if sink.send(Message::Text(txt.into())).await.is_err() {
                                        break;
                                    }
                                }
                            }
                        }
                        Message::Ping(payload) => {
                            if sink.send(Message::Pong(payload)).await.is_err() {
                                break;
                            }
                        }
                        Message::Pong(_) | Message::Binary(_) | Message::Frame(_) => {}
                        Message::Close(_) => break,
                    }
                }
            }
        }

        if let Some(ref rt) = opts.mcp_runtime {
            rt.set_live_watch(false);
        }

        if connected_at.elapsed() >= Duration::from_secs(10) {
            backoff = WS_INITIAL_BACKOFF;
        } else {
            backoff = (backoff * 2).min(WS_MAX_BACKOFF);
        }
        tokio::select! {
            _ = opts.shutdown_rx.changed() => break,
            _ = tokio::time::sleep(backoff) => {}
        }
    }
}

fn handle_inbound_ws_frame(
    raw: &str,
    machine_id: &str,
    mcp_runtime: Option<&Arc<McpGatewayRuntime>>,
    cmd_wake_tx: &mpsc::Sender<()>,
    mcp_wake_tx: &mpsc::Sender<()>,
    skill_wake_tx: &mpsc::Sender<()>,
) -> Option<WsEnvelope> {
    let event = match serde_json::from_str::<WsEnvelope>(raw) {
        Ok(env) => env.event,
        Err(_) => serde_json::from_str::<WsEvent>(raw).ok()?,
    };

    match event {
        WsEvent::MonitorCommand(_) => {
            if let Err(_full) = cmd_wake_tx.try_send(()) {}
            None
        }
        WsEvent::McpConfigUpdated(p) => {
            let matches_self = p
                .machine_id
                .as_deref()
                .map(str::trim)
                .map_or(true, |mid| mid.is_empty() || mid == "*" || mid == machine_id);
            if matches_self {
                if let Err(_full) = mcp_wake_tx.try_send(()) {}
            }
            None
        }
        WsEvent::SkillConfigUpdated(p) => {
            let matches_self = p
                .machine_id
                .as_deref()
                .map(str::trim)
                .map_or(true, |mid| mid.is_empty() || mid == "*" || mid == machine_id);
            if matches_self {
                if let Err(_full) = skill_wake_tx.try_send(()) {}
            }
            None
        }
        WsEvent::McpLiveWatch(w) => {
            let target = w.machine_id.trim();
            if !target.is_empty() && target != "*" && target != machine_id {
                return None;
            }
            let rt = mcp_runtime?;
            rt.set_live_watch(w.active);
            if w.active {
                let in_flight = rt.in_flight_live_snapshot();
                return Some(WsEnvelope {
                    seq: None,
                    at_ms: now_timestamp_ms(),
                    event: WsEvent::McpLiveSnapshot(WsMcpLiveSnapshotPayload {
                        machine_id: machine_id.to_owned(),
                        in_flight,
                        at_ms: now_timestamp_ms(),
                    }),
                });
            }
            None
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::build_monitor_ws_url;

    #[test]
    fn build_monitor_ws_url_handles_schemes_and_base_paths() {
        assert_eq!(
            build_monitor_ws_url("https://status.example.com/sub/", "m-1").as_deref(),
            Some("wss://status.example.com/sub/api/v2/monitor/ws?machine_id=m-1")
        );
        assert_eq!(
            build_monitor_ws_url("http://127.0.0.1:9000", "dev").as_deref(),
            Some("ws://127.0.0.1:9000/api/v2/monitor/ws?machine_id=dev")
        );
        assert!(build_monitor_ws_url("", "m-1").is_none());
        assert!(build_monitor_ws_url("https://status.example.com", "  ").is_none());
    }
}
