use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::ws::{Message, Utf8Bytes, WebSocket, WebSocketUpgrade};
use axum::extract::State;
use axum::response::Response;
use core_types::command::{
    CommandListQuery, CommandProgressRequest, CommandResultRequest, CommandStage,
};
use core_types::common::now_timestamp_ms;
use core_types::ws::{WsEnvelope, WsEvent, WsMcpLiveSnapshotPayload, WsMcpLiveWatchPayload};
use serde::Deserialize;
use tokio::sync::mpsc;

use crate::error::ApiError;
use crate::handlers::ApiQuery;
use crate::hub::MCP_LIVE_ALL_KEY;
use crate::state::AppState;

const WS_PING_INTERVAL: Duration = Duration::from_secs(30);
const WS_READ_TIMEOUT: Duration = Duration::from_secs(90);

#[derive(Debug, Default, Deserialize)]
pub struct WsConnectQuery {
    #[serde(default)]
    pub role: Option<String>,
    #[serde(default)]
    pub machine_id: Option<String>,
}

/// `GET /api/v2/ws` 统一双向实时通道：同时承接 App 端事件广播与采集端常驻双向命令/推流。
pub async fn ws_unified(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<WsConnectQuery>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let is_monitor = q
        .role
        .as_deref()
        .is_some_and(|r| r.eq_ignore_ascii_case("monitor"));
    let initial_machine = q
        .machine_id
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());

    Ok(ws.on_upgrade(move |socket| {
        handle_unified_socket(state, socket, is_monitor, initial_machine)
    }))
}

/// `GET /api/v2/monitor/ws` 采集端专用双向长连接别名。
pub async fn ws_monitor(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<WsConnectQuery>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let initial_machine = q
        .machine_id
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    Ok(ws.on_upgrade(move |socket| handle_unified_socket(state, socket, true, initial_machine)))
}

#[derive(Debug, Default, Deserialize)]
pub struct McpLiveWsQuery {
    #[serde(default)]
    pub machine_id: Option<String>,
}

/// `GET /api/v2/mcp/live/ws` 实时 MCP 工具调用观察者订阅通道（按设备或 `*` 订阅，无观察者自动通知停止推流）。
pub async fn ws_mcp_live(
    State(state): State<Arc<AppState>>,
    ApiQuery(q): ApiQuery<McpLiveWsQuery>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let machine_id = q
        .machine_id
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| String::from(MCP_LIVE_ALL_KEY));
    Ok(ws.on_upgrade(move |socket| handle_mcp_live_socket(state, socket, machine_id)))
}

async fn handle_unified_socket(
    state: Arc<AppState>,
    mut socket: WebSocket,
    initial_monitor: bool,
    initial_machine: Option<String>,
) {
    let (peer_id, mut rx): (u64, mpsc::Receiver<Arc<str>>) = if initial_monitor {
        if let Some(mid) = initial_machine {
            let (pid, rx) = state.hub.register_monitor(&mid);
            notify_monitor_on_connect(&state, &mid);
            (pid, rx)
        } else {
            state.hub.register_client()
        }
    } else {
        state.hub.register_client()
    };

    let mut ping_ticker = tokio::time::interval(WS_PING_INTERVAL);
    ping_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let _ = ping_ticker.tick().await;
    let mut last_activity = Instant::now();

    loop {
        tokio::select! {
            maybe_out = rx.recv() => {
                let Some(payload) = maybe_out else {
                    break;
                };
                if socket
                    .send(Message::Text(Utf8Bytes::from(payload.as_ref().to_owned())))
                    .await
                    .is_err()
                {
                    break;
                }
            }
            _ = ping_ticker.tick() => {
                if last_activity.elapsed() > WS_READ_TIMEOUT {
                    tracing::debug!(peer_id, "WebSocket 心跳超时，主动断开死连接");
                    break;
                }
                if socket.send(Message::Ping(Bytes::new())).await.is_err() {
                    break;
                }
            }
            maybe_in = socket.recv() => {
                let Some(Ok(msg)) = maybe_in else {
                    break;
                };
                last_activity = Instant::now();
                match msg {
                    Message::Text(text) => {
                        handle_client_text_frame(&state, peer_id, text.as_str());
                    }
                    Message::Ping(payload) => {
                        if socket.send(Message::Pong(payload)).await.is_err() {
                            break;
                        }
                    }
                    Message::Pong(_) | Message::Binary(_) => {}
                    Message::Close(_) => break,
                }
            }
        }
    }

    state.hub.unregister_peer(peer_id);
}

fn handle_client_text_frame(state: &AppState, peer_id: u64, raw: &str) {
    let event = match serde_json::from_str::<WsEnvelope>(raw) {
        Ok(env) => env.event,
        Err(_) => match serde_json::from_str::<WsEvent>(raw) {
            Ok(ev) => ev,
            Err(err) => {
                tracing::debug!(peer_id, error = %err, "忽略无法解析的上行 WebSocket 帧");
                return;
            }
        },
    };

    match event {
        WsEvent::MonitorHello(hello) => {
            let mid = hello.machine_id.trim();
            if !mid.is_empty() {
                state.hub.promote_client_to_monitor(peer_id, mid);
                notify_monitor_on_connect(state, mid);
            }
        }
        WsEvent::MonitorCommandAck(ack) => {
            let cmd_result = if ack.status.is_terminal() {
                state.store.complete_command(
                    &ack.command_id,
                    &CommandResultRequest {
                        machine_id: ack.machine_id,
                        status: ack.status,
                        stage: ack.stage,
                        stage_message: ack.stage_message,
                        error_message: ack.error_message,
                        result_json: ack.result_json,
                    },
                )
            } else {
                state.store.update_command_progress(
                    &ack.command_id,
                    &CommandProgressRequest {
                        machine_id: ack.machine_id,
                        stage: ack.stage.unwrap_or(CommandStage::Syncing),
                        stage_message: ack.stage_message,
                        progress: ack.progress,
                        extend_sec: None,
                        result_json: ack.result_json,
                    },
                )
            };
            if let Ok(updated) = cmd_result {
                state.broadcast_command(&updated);
            }
        }
        WsEvent::McpLiveCall(ev) => {
            let mid = ev.machine_id.clone();
            let no_watchers = state.hub.broadcast_mcp_live_call(&mid, ev);
            if no_watchers {
                state.hub.notify_monitor_mcp_live_watch(&mid, false);
            }
        }
        WsEvent::McpLiveSnapshot(snap) => {
            let mid = snap.machine_id.clone();
            let no_watchers = state.hub.broadcast_mcp_live_snapshot(&mid, snap.in_flight);
            if no_watchers {
                state.hub.notify_monitor_mcp_live_watch(&mid, false);
            }
        }
        WsEvent::McpLiveWatch(watch) => {
            let target = watch.machine_id.trim();
            if target.is_empty() || target == MCP_LIVE_ALL_KEY {
                let env = state.hub.wrap_event(WsEvent::McpLiveWatch(WsMcpLiveWatchPayload {
                    machine_id: String::from(MCP_LIVE_ALL_KEY),
                    active: watch.active,
                    at_ms: now_timestamp_ms(),
                }));
                let _ = state.hub.broadcast_monitors(env);
            } else {
                state.hub.notify_monitor_mcp_live_watch(target, watch.active);
            }
        }
        _ => {}
    }
}

fn notify_monitor_on_connect(state: &AppState, machine_id: &str) {
    // 采集端重连上线后立即补推排队中的远程命令，避免等待下次 HTTP 轮询。
    if let Ok(cmds) = state.store.list_commands(&CommandListQuery {
        machine_id: Some(machine_id.to_owned()),
        command_type: None,
        active_only: true,
        recent_sec: None,
        limit: Some(8),
    }) {
        for cmd in cmds {
            state.push_command_to_monitor(&cmd);
        }
    }
    if state.hub.has_mcp_live_watchers(machine_id) {
        state.hub.notify_monitor_mcp_live_watch(machine_id, true);
    }
}

async fn handle_mcp_live_socket(state: Arc<AppState>, mut socket: WebSocket, machine_id: String) {
    let (wid, mut rx, activated_machines, snapshot) = state.hub.add_mcp_live_watcher(&machine_id);
    for mid in activated_machines {
        state.hub.notify_monitor_mcp_live_watch(&mid, true);
    }

    // 建连后立刻下发当前在途工具调用快照，让观察页面无需等待下一条增量事件。
    let init_env = state.hub.wrap_event(WsEvent::McpLiveSnapshot(
        WsMcpLiveSnapshotPayload {
            machine_id: machine_id.clone(),
            in_flight: snapshot,
            at_ms: now_timestamp_ms(),
        },
    ));
    if let Ok(text) = serde_json::to_string(&init_env) {
        if socket.send(Message::Text(Utf8Bytes::from(text))).await.is_err() {
            let deactivated = state.hub.remove_mcp_live_watcher(wid);
            for mid in deactivated {
                state.hub.notify_monitor_mcp_live_watch(&mid, false);
            }
            return;
        }
    }

    let mut ping_ticker = tokio::time::interval(WS_PING_INTERVAL);
    ping_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let _ = ping_ticker.tick().await;
    let mut last_activity = Instant::now();

    loop {
        tokio::select! {
            maybe_out = rx.recv() => {
                let Some(payload) = maybe_out else {
                    break;
                };
                if socket
                    .send(Message::Text(Utf8Bytes::from(payload.as_ref().to_owned())))
                    .await
                    .is_err()
                {
                    break;
                }
            }
            _ = ping_ticker.tick() => {
                if last_activity.elapsed() > WS_READ_TIMEOUT {
                    break;
                }
                if socket.send(Message::Ping(Bytes::new())).await.is_err() {
                    break;
                }
            }
            maybe_in = socket.recv() => {
                let Some(Ok(msg)) = maybe_in else {
                    break;
                };
                last_activity = Instant::now();
                match msg {
                    Message::Ping(payload) => {
                        if socket.send(Message::Pong(payload)).await.is_err() {
                            break;
                        }
                    }
                    Message::Close(_) => break,
                    _ => {}
                }
            }
        }
    }

    let deactivated = state.hub.remove_mcp_live_watcher(wid);
    for mid in deactivated {
        state.hub.notify_monitor_mcp_live_watch(&mid, false);
    }
}
